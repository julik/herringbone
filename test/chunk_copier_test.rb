# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/writer_helpers"

# Reader::ChunkCopier, which Herringbone.combine and Redaction copy column chunks with, on
# footers that misstate the chunks
class ChunkCopierTest < Minitest::Test
  include WriterHelpers

  SCHEMA = Herringbone::Schema.define do |s|
    s.int64 :id, null: false
    s.string :name
  end

  def bytes(**options)
    rows = Array.new(100) { |i| {"id" => i, "name" => "name #{i % 7}"} }
    write_to_string(SCHEMA, rows, page_rows: 25, bloom_filters: %w[name], **options)
  end

  def copier(bytes) = Herringbone::Reader::ChunkCopier.new(@reader = reader_for(bytes))

  def meta(column) = @reader.row_groups[0].columns[@reader.schema.column(column).index].meta_data

  def stored(bytes, column)
    m = meta(column)
    bytes.byteslice(m.dictionary_page_offset || m.data_page_offset, m.total_compressed_size)
  end

  def test_copies_the_pages_whatever_total_compressed_size_says
    file = bytes
    [-1, -40, 100].each do |error|
      c = copier(file)
      expected = stored(file, "id")
      meta("id").total_compressed_size += error
      assert_equal expected, c.copy(0, @reader.schema.column("id")).bytes, "total_compressed_size off by #{error}"
    end
  end

  def test_copies_the_pages_of_the_offset_index_past_num_values
    file = bytes
    c = copier(file)
    expected = stored(file, "id")
    meta("id").num_values = 1
    assert_equal expected, c.copy(0, @reader.schema.column("id")).bytes
  end

  def test_page_overrunning_the_file
    io = StringIO.new(bytes)
    c = Herringbone::Reader::ChunkCopier.new(@reader = Herringbone::Reader.new(io))
    io.truncate(meta("name").dictionary_page_offset + meta("name").total_compressed_size - 1)
    error = assert_raises(Herringbone::FormatError) { c.copy(0, @reader.schema.column("name")) }
    assert_equal "Column name: page overruns the file", error.message
  end

  def test_negative_page_size
    file = bytes(dictionary: false)
    offset = reader_for(file).row_groups[0].columns[0].meta_data.data_page_offset
    header, body = Herringbone::Format::PageHeader.decode(file, offset)
    header.compressed_page_size = -header.compressed_page_size
    encoded = header.encode
    assert_equal body - offset, encoded.bytesize
    file = file.dup
    file[offset, encoded.bytesize] = encoded
    error = assert_raises(Herringbone::FormatError) { copier(file).copy(0, @reader.schema.column("id")) }
    assert_equal "Negative page size in id", error.message
  end

  def test_chunks_in_external_files_are_refused
    c = copier(bytes)
    @reader.row_groups[0].columns[0].file_path = "other.parquet"
    assert_raises(Herringbone::UnsupportedError) { c.copy(0, @reader.schema.column("id")) }
  end

  def test_bloom_filters_that_cannot_be_read_are_left_out
    c = copier(bytes)
    name = @reader.schema.column("name")
    assert c.copy(0, name).bloom_filter
    meta("name").bloom_filter_length = 0
    assert_nil c.copy(0, name).bloom_filter
    meta("name").bloom_filter_length = @reader.io.size
    assert_nil c.copy(0, name).bloom_filter
  end

  def test_bloom_filters_without_a_length_are_decoded
    io = StringIO.new(bytes)
    c = Herringbone::Reader::ChunkCopier.new(@reader = Herringbone::Reader.new(io))
    name = @reader.schema.column("name")
    stored = c.copy(0, name).bloom_filter
    meta("name").bloom_filter_length = nil
    assert_equal stored, c.copy(0, name).bloom_filter
    io.truncate(meta("name").bloom_filter_offset + 20)
    assert_nil c.copy(0, name).bloom_filter, "a truncated filter is left out"
  end

  def test_recode_settings_of_an_unreadable_chunk
    key = "K" * 16
    file = bytes(encryption: {footer_key: key, columns: {"name" => {key: "N" * 16, key_metadata: "n"}}})
    c = Herringbone::Reader::ChunkCopier.new(reader = Herringbone::Reader.new(StringIO.new(file), decryption: {footer_key: key}))
    assert_nil c.recode_settings(0, reader.schema.column("name"))
    assert_equal [Herringbone::Format::Codec::SNAPPY, false], c.recode_settings(0, reader.schema.column("id"))
  end
end
