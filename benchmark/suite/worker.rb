# frozen_string_literal: true

module BenchmarkSuite
  class Worker
    def initialize(job)
      @job = job
      @corpus = Corpus.new(job.fetch("corpus"), job.fetch("config"))
    end

    def run
      $stdout.sync = true
      Herringbone::Codecs::Snappy.backend = :ruby
      Herringbone.eager_load!
      if @job.fetch("action") == "prepare"
        @corpus.prepare
        emit("prepared")
      else
        run_case
      end
    end

    private

    def run_case
      @scenario = @job.fetch("scenario")
      @output = @job.fetch("scratch")
      Dir.mkdir(@output)
      @paths = []
      @reports = []
      @rewrite_options = @corpus.writer_options.except(:row_group_rows, :row_group_bytes)

      if @scenario.start_with?("write_")
        @rows = 4.times.map do |shard|
          @corpus.range(shard).map { |index| @corpus.record(index, coercible: @scenario == "write_coercible") }
        end
      end
      measurement = measure_operation
      emit("measured", **measurement,
        input_rows: @corpus.config.fetch("rows"),
        rows_per_second: @corpus.config.fetch("rows") / measurement.fetch(:seconds),
        output_bytes: @paths.sum { |path| File.size(path) },
        reports: @reports, ruby: RUBY_DESCRIPTION, herringbone: Herringbone::VERSION,
        snappy: Herringbone::Codecs::Snappy.backend.to_s)

      rows = @corpus.verify(@paths, @scenario)
      emit("validated", rows: rows)
      FileUtils.remove_entry(@output)
    end

    def measure_operation
      GC.start
      allocated = GC.stat(:total_allocated_objects)
      cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      case @scenario
      when "write_typed", "write_coercible" then write
      when "read", "read_batches", "read_columns", "read_projected" then read
      when "same", "union", "intersection" then combine
      else redact
      end

      seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      cpu_seconds = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
      allocated_objects = GC.stat(:total_allocated_objects) - allocated
      {seconds: seconds, cpu_seconds: cpu_seconds, allocated_objects: allocated_objects}
    end

    def write
      4.times do |shard|
        @paths << File.join(@output, "#{shard}.parquet")
        @corpus.write(@paths.last, shard, rows: @rows.fetch(shard))
      end
    end

    def read
      count = 0
      @paths = 4.times.map { |shard| @corpus.path(shard) }
      @paths.each do |path|
        File.open(path, "rb") do |io|
          reader = Herringbone::Reader.new(io)
          case @scenario
          when "read" then reader.each_row { count += 1 }
          when "read_projected" then reader.each_row(columns: %w[id amount notes]) { count += 1 }
          when "read_batches" then reader.each_batch(1000) { |batch| count += batch.size }
          when "read_columns" then reader.each_batch(1000, as: :columns) { |batch| count += batch.fetch("id").size }
          end
        end
      end
      raise "read row count mismatch" unless count == @corpus.config.fetch("rows")
    end

    def combine
      inputs = []
      begin
        4.times do |shard|
          inputs << File.open(@corpus.path(shard, legacy: @scenario != "same" && shard.even?), "rb")
        end
        @paths << File.join(@output, "combined.parquet")
        schema_mode = {"same" => nil, "union" => :union, "intersection" => :intersect}.fetch(@scenario)
        report = File.open(@paths.last, "wb") do |io|
          Herringbone.combine(inputs, io, schema: schema_mode, **@rewrite_options)
        end
        @reports << report.to_h
      ensure
        inputs.each(&:close)
      end
    end

    def redact
      4.times do |shard|
        @paths << File.join(@output, "#{shard}.parquet")
        report = File.open(@corpus.path(shard), "rb") do |input|
          File.open(@paths.last, "wb") do |output|
            Herringbone.redact(input, output, **@rewrite_options) do |redaction|
              case @scenario
              when "replace_rows" then redaction.where(bucket: 0).replace(email: nil)
              when "replace_column" then redaction.replace(email: nil)
              when "delete" then redaction.where(bucket: 0).delete
              else raise "unknown scenario #{@scenario}"
              end
            end
          end
        end
        @reports << report.to_h
      end
    end

    def emit(event, **values)
      puts JSON.generate({event: event}.merge(values))
    end
  end
end
