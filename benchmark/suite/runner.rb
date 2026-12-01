# frozen_string_literal: true

module BenchmarkSuite
  class Runner
    COMPLETION_EVENTS = {"prepare" => "prepared", "case" => "validated"}.freeze

    attr_reader :output

    def initialize(config: Corpus::DEFAULT, corpus: nil, output: nil, libraries: [])
      @config = config
      @corpus_path = corpus && File.expand_path(corpus)
      @output = output && File.expand_path(output)
      @libraries = libraries.empty? ? [File.join(ROOT, "lib")] : libraries.map { |path| File.expand_path(path) }
      @libraries.each { |path| raise "missing herringbone.rb in #{path}" unless File.file?(File.join(path, "herringbone.rb")) }
    end

    def run
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      prepare_output
      @jobs = []
      puts "Results: #{output}\nCorpus: #{@corpus_path}"

      File.open(File.join(output, "results.jsonl"), "w") do |log|
        @log = log
        setup = execute(base_job.merge("action" => "prepare"))
        run_trials(@libraries, setup["passed"])
        summaries = summarize
        passed = setup["passed"] && @jobs.all? { |job| job["passed"] }
        summary = {
          passed: passed,
          config: @config,
          total_seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started,
          summaries: summaries
        }
        File.write(File.join(output, "summary.json"), JSON.pretty_generate(summary))
        puts format("Total including generation and validation: %.2fs", summary[:total_seconds])
        passed
      end
    end

    def time_prefix
      @time_prefix ||= begin
        prefix = if File.executable?("/usr/bin/time") && RUBY_PLATFORM.match?(/darwin|linux/)
          ["/usr/bin/time", RUBY_PLATFORM.include?("darwin") ? "-l" : "-v"]
        else
          []
        end
        _, _, status = Open3.capture3(*prefix, RbConfig.ruby, "-e", "exit")
        status.success? ? prefix : []
      end
    end

    private

    def prepare_output
      @output ||= Dir.mktmpdir("herringbone-benchmark-")
      raise "output directory must be empty" if Dir.exist?(output) && !Dir.empty?(output)

      FileUtils.mkdir_p(output)
      unless @corpus_path
        common, error, status = Open3.capture3("git", "-C", ROOT, "rev-parse", "--git-common-dir")
        raise error unless status.success?

        settings = @config.except("runs").values.join("-")
        @corpus_path = File.join(File.expand_path(common.strip, ROOT), "benchmark", "corpus-#{settings}")
      end
    end

    def run_trials(implementations, corpus_ready)
      CASES.each do |scenario|
        @config.fetch("runs").times do |trial|
          implementations.rotate(trial % implementations.length).each do |implementation|
            job = base_job.merge(
              "action" => "case",
              "scenario" => scenario,
              "trial" => trial + 1,
              "library" => implementation,
              "scratch" => File.join(output, "trial-#{@jobs.length}")
            )
            result = if corpus_ready || scenario.start_with?("write_")
              execute(job)
            else
              job.merge("event" => "blocked", "passed" => false).tap { |blocked| record_job(blocked) }
            end
            @jobs << result
            puts "#{result["passed"] ? "ok" : "FAILED"} #{scenario} #{implementation} trial #{trial + 1}"
          end
        end
      end
    end

    def summarize
      puts "| Scenario | Library | Min seconds | Rows/s | Allocations | Peak RSS MiB | Delta | Samples |"
      puts "|---|---|---:|---:|---:|---:|---:|---:|"
      groups = @jobs.group_by { |job| job.values_at("scenario", "library") }
      baseline = {}
      groups.filter_map do |(scenario, library), jobs|
        successful = jobs.select { |job| job["passed"] }
        if successful.empty?
          puts "| #{scenario} | #{library} | FAILED | | | | | 0/#{jobs.size} |"
          next
        end
        samples = successful.map { |job| job["records"].find { |event| event["event"] == "measured" } }
        fastest = samples.min_by { |sample| sample.fetch("seconds") }
        seconds = fastest.fetch("seconds")
        baseline[scenario] = seconds if library == @libraries.first
        delta = baseline[scenario] && (seconds / baseline[scenario] - 1) * 100
        rss = successful.filter_map { |job| job["worker_peak_rss_bytes"] }.max
        cells = [scenario, library, format("%.3f", seconds), (@config["rows"] / seconds).round,
          fastest["allocated_objects"], rss ? format("%.1f", rss / 1048576.0) : "n/a",
          delta ? format("%+.1f%%", delta) : "n/a", "#{successful.size}/#{jobs.size}"]
        puts "| #{cells.join(" | ")} |"
        {scenario: scenario, library: library, samples: successful.size, attempted: jobs.size,
         min_seconds: seconds, allocated_objects: fastest["allocated_objects"],
         worker_peak_rss_bytes: rss, delta_percent: delta}
      end
    end

    def base_job
      {"config" => @config, "corpus" => @corpus_path, "library" => @libraries.first}
    end

    def execute(job)
      command = time_prefix + [RbConfig.ruby, SCRIPT, "__worker", JSON.generate(job)]
      stdout, stderr, status = Open3.capture3({"LC_ALL" => "C"}, *command)
      events = parse_events(stdout)
      completed = events.any? { |event| event["event"] == COMPLETION_EVENTS.fetch(job["action"]) }
      record = job.merge(
        "event" => "job",
        "command" => command,
        "stdout" => stdout,
        "stderr" => stderr,
        "status" => status.exitstatus,
        "passed" => status.success? && completed,
        "records" => events,
        "worker_peak_rss_bytes" => peak_rss(stderr)
      )
      record_job(record)
      record
    end

    def parse_events(stdout)
      stdout.lines.filter_map do |line|
        event = JSON.parse(line)
        event if event.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end
    end

    def peak_rss(stderr)
      if RUBY_PLATFORM.include?("darwin")
        stderr[/([0-9]+)\s+maximum resident set size/, 1]&.to_i
      elsif RUBY_PLATFORM.include?("linux")
        value = stderr[/Maximum resident set size \(kbytes\):\s*(\d+)/, 1]
        value.to_i * 1024 if value
      end
    end

    def record_job(record)
      @log.puts(JSON.generate(record))
      @log.flush
    end
  end
end
