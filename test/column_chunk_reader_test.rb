# frozen_string_literal: true

require_relative "test_helper"

# Page headers and encrypted modules read by ColumnChunkReader, from hand-written chunks of one
# required INT32 column
class ColumnChunkReaderTest < Minitest::Test
  F = Herringbone::Format
  SCHEMA = Herringbone::Schema.define { |s| s.int32 :x, null: false }
  VALUE = [5].pack("l<")

  # Decryption that only strips the length prefix, so that "encrypted" modules can be written by hand
  class PlainModules
    def decrypt(_type, mod, _ordinal = nil) = mod.byteslice(4..)
  end

  def header(size, statistics: nil)
    F::PageHeader.new(
      type: F::PageType::DATA_PAGE, uncompressed_page_size: VALUE.bytesize, compressed_page_size: size,
      data_page_header: F::DataPageHeader.new(num_values: 1, encoding: F::Encoding::PLAIN,
        definition_level_encoding: F::Encoding::RLE, repetition_level_encoding: F::Encoding::RLE, statistics: statistics)
    ).encode
  end

  def mod(bytes) = [bytes.bytesize].pack("V") + bytes

  def read(bytes, crypto: nil)
    meta = F::ColumnMetaData.new(type: F::Type::INT32, encodings: [F::Encoding::PLAIN], path_in_schema: ["x"],
      codec: F::Codec::UNCOMPRESSED, num_values: 1, total_uncompressed_size: bytes.bytesize,
      total_compressed_size: bytes.bytesize, data_page_offset: 0)
    chunk = F::ColumnChunk.new(file_offset: 0, meta_data: meta)
    Herringbone::Reader::ColumnChunkReader.new(StringIO.new(bytes), chunk, SCHEMA.column("x"), crypto: crypto).read
  end

  def test_page_header_larger_than_the_first_read
    stats = F::Statistics.new(min_value: "a" * 3000, max_value: "b" * 3000)
    assert_equal [nil, nil, [5]], read(header(4, statistics: stats) + VALUE)
  end

  def test_corrupt_page_header
    assert_raises(Herringbone::FormatError) { read("\xFF".b * 16) }
  end

  def test_encrypted_page
    assert_equal [nil, nil, [5]], read(mod(header(8)) + mod(VALUE), crypto: PlainModules.new)
  end

  def test_encrypted_page_with_a_negative_size
    error = assert_raises(Herringbone::FormatError) { read(mod(header(-1)) + mod(VALUE), crypto: PlainModules.new) }
    assert_match(/Negative page size/, error.message)
  end

  def test_encrypted_page_body_overrunning_the_file
    error = assert_raises(Herringbone::FormatError) { read(mod(header(9)) + mod(VALUE), crypto: PlainModules.new) }
    assert_match(/page overruns the file/, error.message)
  end

  def test_encrypted_page_header_overrunning_the_file
    ["\x01\x00".b, [100_000].pack("V") + header(8)].each do |bytes|
      error = assert_raises(Herringbone::FormatError) { read(bytes, crypto: PlainModules.new) }
      assert_match(/encrypted page header overruns the file/, error.message)
    end
  end
end
