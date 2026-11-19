# frozen_string_literal: true

require_relative "test_helper"
require_relative "../benchmark/suite"

class BenchmarkCorpusTest < Minitest::Test
  def test_reuse_preserves_inputs_and_row_counts_reject_incomplete_output
    Dir.mktmpdir do |directory|
      config = BenchmarkSuite::Corpus::DEFAULT.merge("rows" => 40, "group_rows" => 10)
      corpus = BenchmarkSuite::Corpus.new(directory, config)
      corpus.prepare
      path = corpus.path(0)
      before = [File.binread(path), File.mtime(path)]
      corpus.prepare
      assert_equal before, [File.binread(path), File.mtime(path)]
      assert_equal 10, corpus.verify([path], "read", shards: [0])
      corpus.write(path, 0, rows: [corpus.record(0)])
      assert_raises(RuntimeError) { corpus.verify([path], "read", shards: [0]) }
    end
  end
end
