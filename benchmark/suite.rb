# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "tmpdir"
require_relative "suite/corpus"
require_relative "suite/worker"
require_relative "suite/runner"

module BenchmarkSuite
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.expand_path(__FILE__)
  CASES = %w[write_typed write_coercible read read_batches read_columns read_projected replace_rows replace_column delete same union intersection].freeze

  def self.cli(argv)
    options = {}
    parser = OptionParser.new do |option|
      option.banner = "Usage: ruby benchmark/suite.rb [options] [BASELINE_LIB CANDIDATE_LIB ...]"
      option.on("--long", "1M rows, five repetitions, no time cap") { options[:config] = Corpus::LONG }
      option.on("--corpus DIR", "Override the shared corpus directory") { |path| options[:corpus] = path }
      option.on("--output DIR", "New or empty results directory") { |path| options[:output] = path }
      option.on("-h", "--help", "Show help") {
        puts option
        return 0
      }
    end
    parser.parse!(argv)
    Runner.new(libraries: argv, **options).run ? 0 : 1
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    if ARGV.first == "__worker"
      job = JSON.parse(ARGV.fetch(1))
      $LOAD_PATH.unshift(job.fetch("library"))
      require File.join(job.fetch("library"), "herringbone.rb")
      BenchmarkSuite::Worker.new(job).run
    else
      exit BenchmarkSuite.cli(ARGV)
    end
  rescue => error
    warn "#{error.class}: #{error.message}\n#{error.backtrace.first(8).join("\n")}"
    exit 1
  end
end
