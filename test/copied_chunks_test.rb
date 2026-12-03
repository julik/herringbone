# frozen_string_literal: true

require_relative "test_helper"

# Column chunks that Herringbone.combine copies byte for byte get metadata of their own
class CopiedChunksTest < Minitest::Test
  F = Herringbone::Format
  SCHEMA = Herringbone::Schema.define do |s|
    s.int64 :a
    s.string :b
  end

  def source
    io = StringIO.new("".b)
    Herringbone::Writer.open(io, SCHEMA, bloom_filters: ["a"]) { |w| 100.times { |i| w << [i, "x#{i}"] } }
    io.string
  end

  # +bytes+ with its footer changed by the block
  def rewrite_footer(bytes)
    len = bytes.byteslice(-8, 4).unpack1("V")
    start = bytes.bytesize - 8 - len
    meta = F::FileMetaData.decode(bytes.byteslice(start, len)).first
    yield meta
    footer = meta.encode
    bytes.byteslice(0, start) + footer + [footer.bytesize].pack("V") + "PAR1"
  end

  def test_offsets_sizes_and_page_indexes_of_copied_chunks
    size = nil
    odd = rewrite_footer(source) do |file|
      meta = file.row_groups[0].columns[0].meta_data
      size = meta.total_compressed_size
      meta.total_compressed_size += 7
      meta.index_page_offset = meta.data_page_offset
      # Not a bloom filter, so it is not copied
      meta.bloom_filter_offset = meta.data_page_offset
      meta.bloom_filter_length = nil
    end
    out = StringIO.new("".b)
    Herringbone.combine([StringIO.new(source), StringIO.new(odd)], out)
    reader = Herringbone::Reader.new(StringIO.new(out.string))
    first, second = reader.row_groups.map { |rg| rg.columns[0] }
    refute_nil first.meta_data.bloom_filter_offset
    assert_nil second.meta_data.bloom_filter_offset
    assert_equal second.meta_data.data_page_offset, second.meta_data.index_page_offset
    assert_equal size, second.meta_data.total_compressed_size
    assert(reader.row_groups.all? { |rg| rg.columns.all?(&:column_index_offset) })
    assert_equal 200, reader.read.size
  end
end
