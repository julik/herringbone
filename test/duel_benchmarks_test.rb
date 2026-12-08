# frozen_string_literal: true

require_relative "test_helper"
require_relative "../duel/duel_helper"
require_relative "../duel/zstd_corpus"

# Duel measures the benchmarks in duel/ but checks nothing about what they produce, and it only
# runs on Ruby 3.4+. These checks stand in for both: that the committed corpus still matches the
# recipe that generated it, that every scenario does what its name says, and that every benchmark
# body runs. Duel's own DSL is stubbed, so this needs neither the gem nor a baseline to compare to.
class DuelBenchmarksTest < Minitest::Test
  BENCHMARKS = Dir[File.expand_path("../duel/*_duel.rb", __dir__)].sort

  # Enough of Duel's DSL to collect the benchmarks in a file and run each one once.
  class Harness
    attr_reader :bodies

    def initialize
      @bodies = {}
    end

    def duel(name, **options, &body) = @bodies[name] = body

    # A process benchmark has no block: Duel runs the code in a fresh Ruby of its own.
    def duel_process(name, *command, code: nil, **options) = @bodies[name] = nil

    def once(&block) = block.call

    def untimed(&block) = block.call

    def load(path) = instance_eval(File.read(path), path)
  end

  def test_the_corpus_matches_the_recipe_that_generated_it
    refute_empty Corpus.files
    Corpus.files.each do |shard, legacy|
      reader = Herringbone::Reader.new(StringIO.new(Corpus.bytes(shard, legacy: legacy)))
      assert_equal Corpus::ROWS_PER_SHARD, reader.num_rows, Corpus.path(shard, legacy: legacy)
      assert_equal names_of(Corpus.schema(legacy)), names_of(reader.schema)
      # Timing the row group and page machinery takes a corpus that spans more than one of each
      assert_operator reader.row_groups.size, :>, 1
    end
  end

  def test_the_legacy_shards_are_the_ones_combining_reconciles
    legacy = Corpus.files.select { |_, legacy| legacy }.map(&:first)

    assert_equal [0, 2], legacy
    assert_equal Corpus.mixed, [0, 1, 2, 3].map { |shard| Corpus.bytes(shard, legacy: shard.even?) }
    refute_includes names_of(Corpus.schema(true)), "segment"
  end

  def test_zstd_inputs_are_read_in_full_by_the_pure_ruby_decoder
    decompress = ->(bytes, size) { Herringbone::Codecs::Zstd.decompress(bytes, size) }
    Herringbone::Compression.stub(:unzstd, decompress) do
      ZstdCorpus::KINDS.each do |kind|
        input = ZstdCorpus.bytes(kind)
        reader = Herringbone::Reader.new(StringIO.new(input))
        codecs = reader.instance_variable_get(:@file_metadata).row_groups.flat_map do |group|
          group.columns.map { |column| column.meta_data.codec }
        end.uniq

        assert_equal [Herringbone::Format::Codec::ZSTD], codecs
        assert_operator reader.row_groups.size, :>, 1
        assert_equal ZstdCorpus::ROWS.times.map { |index| ZstdCorpus.expected(kind, index) }, reader.each_row.to_a
        assert_equal ZstdCorpus::ROWS, Scenarios.read_rows(input)
      end
    end
  end

  def test_writing_produces_the_rows_it_was_given
    [false, true].each do |coercible|
      rows = Corpus.rows(0, coercible: coercible)

      assert_equal Corpus::ROWS_PER_SHARD, rows.size
      written = Scenarios.write(Corpus.schema, rows)
      reader = Herringbone::Reader.new(StringIO.new(written))

      assert_equal Corpus::ROWS_PER_SHARD, reader.num_rows
      # Coercing the strings back must land on the typed rows the schema describes
      assert_equal Corpus.expected(0)["email"], reader.each_row.first["email"]
    end
  end

  def test_reading_sees_every_row
    input = Corpus.bytes(0)

    assert_equal Corpus::ROWS_PER_SHARD, Scenarios.read_rows(input)
    assert_equal Corpus::ROWS_PER_SHARD, Scenarios.read_batches(input)
    assert_equal Corpus::ROWS_PER_SHARD, Scenarios.read_columns(input)
    assert_equal Corpus::ROWS_PER_SHARD, Scenarios.read_projected(input)
  end

  def test_redacting_replaces_and_deletes_what_it_selected
    input = Corpus.bytes(0)
    selected = Corpus.range(0).count { |index| index % 10 == 0 }

    rows = rows_of(Scenarios.replace_rows(input))
    assert_equal Corpus::ROWS_PER_SHARD, rows.size
    assert_equal selected, rows.count { |row| row["email"].nil? }

    assert_equal Corpus::ROWS_PER_SHARD, rows_of(Scenarios.replace_column(input)).count { |row| row["email"].nil? }
    assert_equal Corpus::ROWS_PER_SHARD - selected, rows_of(Scenarios.delete_rows(input)).size
  end

  def test_combining_reconciles_the_schemas_it_was_asked_to
    total = Corpus::SHARDS * Corpus::ROWS_PER_SHARD

    assert_equal total, rows_of(Scenarios.combine(Corpus.current)).size
    union = Herringbone::Reader.new(StringIO.new(Scenarios.combine(Corpus.mixed, schema: :union)))

    assert_equal total, union.num_rows
    assert_includes names_of(union.schema), "segment"
    intersection = Herringbone::Reader.new(StringIO.new(Scenarios.combine(Corpus.mixed, schema: :intersect)))

    assert_equal total, intersection.num_rows
    refute_includes names_of(intersection.schema), "segment"
  end

  def test_every_benchmark_body_runs
    refute_empty BENCHMARKS
    names = BENCHMARKS.flat_map do |path|
      harness = Harness.new
      harness.load(path)

      refute_empty harness.bodies, path
      harness.bodies.each do |name, body|
        next unless body

        if name.start_with?("read: zstd ") && defined?(::Zstd)
          error = assert_raises(RuntimeError) { harness.instance_exec(&body) }
          assert_match(/pure-Ruby decoder/, error.message)
        else
          harness.instance_exec(&body)
        end
      end
      harness.bodies.keys
    end
    # Duel takes a benchmark's name as its identity, and fails on a duplicate
    assert_equal names, names.uniq
    # `duel --filter` picks out an area by the prefix every name carries
    names.each { |name| assert_match(/\A[a-z]+: \S/, name) }
  end

  private

  def rows_of(bytes) = Herringbone::Reader.new(StringIO.new(bytes)).each_row.to_a

  def names_of(schema) = schema.columns.map { |column| column.path.join(".") }
end
