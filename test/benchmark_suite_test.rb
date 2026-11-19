# frozen_string_literal: true

require_relative "test_helper"
require_relative "../benchmark/suite"
require "tmpdir"
require "fileutils"
require "stringio"

class BenchmarkSuiteTest < Minitest::Test
  CONFIG = BenchmarkSuite::Corpus::DEFAULT.merge("rows" => 40, "runs" => 2, "group_rows" => 10).freeze

  def setup
    @directory = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_worktree_comparison_runs_all_scenarios_and_reports_raw_samples
    candidate = File.join(@directory, "candidate")
    FileUtils.mkdir_p(candidate)
    File.write(File.join(candidate, "herringbone.rb"), <<~RUBY)
      require #{File.join(BenchmarkSuite::ROOT, "lib/herringbone.rb").inspect}
      File.write(#{File.join(@directory, "loaded").inspect}, "candidate")
      BenchmarkSuite::Corpus.prepend(Module.new do
        def record(*args, **options)
          raise "record generation inside timer" if caller_locations.any? { |frame| frame.base_label == "measure_operation" }
          super
        end
      end)
    RUBY
    runner = BenchmarkSuite::Runner.new(config: CONFIG, libraries: [File.join(BenchmarkSuite::ROOT, "lib"), candidate], output: File.join(@directory, "results"), corpus: File.join(@directory, "inputs"))
    passed = nil
    capture_io { passed = runner.run }
    assert passed
    assert_equal "candidate", File.read(File.join(@directory, "loaded"))
    jobs = File.readlines(File.join(runner.output, "results.jsonl")).map { |line| JSON.parse(line) }
    cases = jobs.select { |job| job["action"] == "case" }
    assert_equal 48, cases.size
    assert_equal BenchmarkSuite::CASES, cases.map { |job| job["scenario"] }.uniq
    assert_equal [File.join(BenchmarkSuite::ROOT, "lib"), candidate, candidate, File.join(BenchmarkSuite::ROOT, "lib")], cases.first(4).map { |job| job["library"] }
    cases.each do |job|
      assert job["passed"]
      validated = job["records"].find { |event| event["event"] == "validated" }
      assert_equal((job["scenario"] == "delete") ? 36 : 40, validated["rows"])
    end
    summary = JSON.parse(File.read(File.join(runner.output, "summary.json")))
    summary["summaries"].each do |item|
      samples = cases.select { |job| job.values_at("scenario", "library") == item.values_at("scenario", "library") }.map { |job| job["records"].find { |event| event["event"] == "measured" } }
      fastest = samples.min_by { |sample| sample["seconds"] }
      assert_equal fastest["seconds"], item["min_seconds"]
      assert_equal fastest["allocated_objects"], item["allocated_objects"]
      baseline = summary["summaries"].find { |other| other["scenario"] == item["scenario"] && other["library"] == File.join(BenchmarkSuite::ROOT, "lib") }
      assert_in_delta (item["min_seconds"] / baseline["min_seconds"] - 1) * 100, item["delta_percent"], 0.000001
    end
    assert_empty Dir[File.join(runner.output, "trial-*")]
  end

  def test_linked_worktrees_share_the_default_corpus
    repository = File.join(@directory, "repository")
    FileUtils.mkdir_p(repository)
    FileUtils.cp_r(File.join(BenchmarkSuite::ROOT, "benchmark"), repository)
    File.symlink(File.join(BenchmarkSuite::ROOT, "lib"), File.join(repository, "lib"))
    commands = [
      ["git", "init", repository],
      ["git", "-C", repository, "add", "benchmark", "lib"],
      ["git", "-C", repository, "-c", "user.name=Benchmark Test", "-c", "user.email=test@example.com", "commit", "-m", "fixture"],
      ["git", "-C", repository, "worktree", "add", "--detach", File.join(@directory, "linked")]
    ]
    commands.each do |command|
      _, stderr, status = Open3.capture3(*command)
      assert status.success?, stderr
    end
    corpus_paths = [repository, File.join(@directory, "linked")].map do |checkout|
      script = File.join(checkout, "benchmark/suite.rb")
      code = "config = BenchmarkSuite::Corpus::DEFAULT.merge(\"rows\" => 40, \"runs\" => 1); exit(BenchmarkSuite::Runner.new(config: config).run ? 0 : 1)"
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-r", script, "-e", code)
      assert status.success?, stderr
      stdout.lines.find { |line| line.start_with?("Corpus:") }.split(": ", 2).last.strip
    end
    assert_equal corpus_paths.first, corpus_paths.last
    assert File.directory?(File.join(repository, ".git", "benchmark"))
  end

  def test_failed_library_does_not_stop_the_baseline
    candidate = File.join(@directory, "broken")
    FileUtils.mkdir_p(candidate)
    File.write(File.join(candidate, "herringbone.rb"), <<~RUBY)
      require #{File.join(BenchmarkSuite::ROOT, "lib/herringbone.rb").inspect}
      Herringbone::Writer.prepend(Module.new do
        def <<(row)
          raise "broken candidate"
        end
      end)
    RUBY
    runner = BenchmarkSuite::Runner.new(config: CONFIG.merge("runs" => 1), libraries: [File.join(BenchmarkSuite::ROOT, "lib"), candidate], output: File.join(@directory, "results"), corpus: File.join(@directory, "inputs"))
    passed = nil
    capture_io { passed = runner.run }
    refute passed
    jobs = File.readlines(File.join(runner.output, "results.jsonl")).map { |line| JSON.parse(line) }
    assert_equal 12, jobs.count { |job| job["action"] == "case" && job["passed"] && job["library"] != candidate }
    failure = jobs.find { |job| job["scenario"] == "write_typed" && job["library"] == candidate }
    assert Dir.exist?(failure.fetch("scratch"))
    assert jobs.any? { |job| job["stderr"].include?("broken candidate") }
  end
end
