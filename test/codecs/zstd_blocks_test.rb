# frozen_string_literal: true

require_relative "../test_helper"

# Hand-built frames and compressed blocks, each aimed at one check of the decoder. Corrupt
# blocks come last in the input, so a check that is skipped reads past the end and fails
# differently.
class ZstdBlocksTest < Minitest::Test
  Z = Herringbone::Codecs::Zstd
  HISTORY = "0123456789abcdef"

  def frame(blocks, descriptor: 0x00, header: "\x00")
    [Z::MAGIC].pack("V") + descriptor.chr + header + blocks
  end

  def block(type, body, size: body.bytesize, last: true)
    [(size << 3) | (type << 1) | (last ? 1 : 0)].pack("V").byteslice(0, 3) + body.b
  end

  def raw_block(data, last: true) = block(0, data, last: last)

  def decode(data, limit = 1 << 20) = Z.decompress(data.b, limit)

  def decode_block(body, limit = 1 << 20) = decode(frame(block(2, body)), limit)

  # The block follows a raw block, so its matches have something to copy from
  def decode_after_history(body) = decode(frame(raw_block(HISTORY, last: false) + block(2, body)))

  def raw_literals(data) = ((data.bytesize << 3).chr + data).b

  def rle_literals(byte, size)
    [1 | (3 << 2) | ((size & 15) << 4), (size >> 4) & 0xFF, size >> 12].pack("C*") + byte
  end

  # A sequences section whose three tables are RLE, so every sequence has the same codes
  def rle_sequences(count, ll:, of:, ml:, bits: "")
    count.chr.b + "\x54".b + [ll, of, ml].pack("C*") + backward_bits(bits)
  end

  # A stream read backwards, giving +bits+ (a string of 0 and 1) in reading order
  def backward_bits(bits)
    value = ("1" + bits).to_i(2)
    Array.new((bits.size + 8) / 8) { |i| (value >> (8 * i)) & 0xFF }.pack("C*")
  end

  def assert_corrupt(message, &block)
    error = assert_raises(Z::Error, &block)
    assert_match message, error.message
  end

  # -- frames --

  def test_keeps_non_binary_input_binary
    out = Z.decompress(frame(raw_block("\xFF".b)).force_encoding(Encoding::UTF_8), 1)
    assert_equal "\xFF".b, out
    assert_equal Encoding::BINARY, out.encoding
  end

  def test_rejects_four_bytes_that_are_not_a_magic_number
    assert_corrupt(/Not Zstandard data/) { decode("PAR1") }
  end

  def test_accepts_an_empty_skippable_frame_at_the_end
    assert_equal "abc", decode(frame(raw_block("abc")) + [Z::SKIPPABLE_MAGIC, 0].pack("VV"))
  end

  def test_rejects_a_truncated_skippable_frame_after_a_frame
    data = frame(raw_block("abc")) + [Z::SKIPPABLE_MAGIC].pack("V") + "\x00\x00\x00"
    assert_corrupt(/skippable frame at offset 12 is truncated/) { decode(data) }
  end

  def test_rejects_a_truncated_frame_header
    assert_corrupt(/frame header at offset 5 needs 5 bytes, but only 2 are left/) do
      decode(frame("", descriptor: 0x03, header: "\x00\x00"))
    end
  end

  def test_checks_the_content_size_against_what_is_left_of_the_limit
    second = frame(raw_block("def"), descriptor: 0x20, header: "\x03")
    assert_corrupt(/declares 3 bytes of content, more than the 1 bytes left of the 4 expected/) do
      decode(frame(raw_block("abc")) + second, 4)
    end
  end

  def test_reports_where_a_reserved_block_type_is
    assert_corrupt(/block at offset 6 has the reserved block type/) { decode(frame(block(3, "x"))) }
  end

  def test_rejects_an_rle_block_without_its_byte
    assert_corrupt(/RLE block at offset 9 needs 1 bytes/) { decode(frame(block(1, "", size: 5))) }
  end

  def test_rejects_an_oversized_compressed_block
    assert_corrupt(/compressed block of 131073 bytes is larger/) do
      decode(frame(block(2, "\x00" * (Z::BLOCK_MAX + 1))))
    end
  end

  def test_accepts_a_full_block
    assert_equal Z::BLOCK_MAX, decode_block(rle_literals("a", Z::BLOCK_MAX) + "\x00").bytesize
  end

  def test_rejects_a_block_that_decompresses_past_the_block_maximum
    body = rle_literals("a", Z::BLOCK_MAX) + rle_sequences(1, ll: 1, of: 0, ml: 0)
    assert_corrupt(/block decompressed to 131075 bytes/) { decode_after_history(body) }
  end

  # -- literals sections --

  def test_rejects_truncated_literals
    {
      "" => /block is empty, expected a literals section/,
      "\x04" => /literals header is truncated/,
      "\x04\x00" => /ends before its sequences section/,
      "\x18ab" => /raw literals run past the end of the block/,
      "\x18abc" => /ends before its sequences section/,
      "\x09" => /RLE literals are truncated/,
      "\x02\x00" => /literals header is truncated/,
      "\x02\x00\x00" => /Huffman tree description is missing/,
      "\x03\x00\x00" => /reuses the Huffman table, but no earlier block has one/
    }.each do |body, message|
      assert_corrupt(message) { decode_block(body) }
    end
  end

  def test_rejects_more_literals_than_a_block_holds
    assert_corrupt(/131073 literals, more than the 131072 allowed/) do
      decode_block(rle_literals("a", Z::BLOCK_MAX + 1) + "\x00")
    end

    compressed = ->(size) { [2 | (3 << 2) | (size << 4)].pack("Q<").byteslice(0, 5) }
    assert_corrupt(/131073 literals, more than the 131072 allowed/) { decode_block(compressed.call(Z::BLOCK_MAX + 1)) }
    assert_corrupt(/Huffman tree description is missing/) { decode_block(compressed.call(Z::BLOCK_MAX)) }
  end

  # -- sequences sections --

  def test_rejects_truncated_sequences_sections
    {
      "\x00\x80" => /sequence count is truncated/,
      "\x00\xFF\x00" => /sequence count is truncated/,
      "\x00\xFF\x00\x00" => /no compression modes byte/,
      "\x00\x01" => /no compression modes byte/,
      "\x00\x01\x01" => /reserved mode bits/,
      "\x00\x01\x40" => /RLE table for literal lengths is truncated/,
      "\x00\x00xy" => /has 2 bytes after an empty sequences section/,
      "\x00\x01\x00" => /bitstream is empty/,
      "\x00\x01\x00\x00" => /does not end with a marker bit/
    }.each do |body, message|
      assert_corrupt(message) { decode_block(body) }
    end
  end

  def test_rejects_rle_codes_past_the_largest
    assert_corrupt(/literal lengths uses code 36, the largest is 35/) { decode_block("\x00\x01\x40\x24") }
    assert_corrupt(/match lengths uses code 53, the largest is 52/) { decode_block("\x00\x01\x04\x35") }
  end

  def test_accepts_the_largest_rle_code
    out = decode_block(raw_literals("a") + rle_sequences(1, ll: 1, of: 0, ml: 52, bits: "0" * 16))
    assert_equal "a" * 65_540, out
  end

  def test_decodes_a_three_byte_sequence_count
    body = rle_literals("a", 32_768) + "\xFF\x00\x01".b + "\x54".b + [1, 0, 0].pack("C*") + "\x01"
    assert_equal "a" * 131_072, decode_block(body)
  end

  def test_rotates_the_repeat_offsets
    # Offset values 2, 3, 2, 2 with no literals: repeat offset 3, then repeat offset 1 minus one,
    # then repeat offset 3 twice
    out = decode_after_history("\x00" + rle_sequences(4, ll: 0, of: 1, ml: 0, bits: "0100"))
    assert_equal "#{HISTORY}89acdeeee9ac", out
  end

  def test_rejects_a_sequences_bitstream_that_runs_out
    body = raw_literals("ab") + rle_sequences(2, ll: 1, of: 1, ml: 0, bits: "0")
    assert_corrupt(/bitstream is too short for 2 sequences/) { decode_after_history(body) }
  end

  def test_rejects_a_sequences_bitstream_with_bits_left
    body = raw_literals("a") + rle_sequences(1, ll: 1, of: 0, ml: 0, bits: "0")
    assert_corrupt(/bitstream has bits left after 1 sequences/) { decode_block(body) }
  end

  def test_rejects_a_sequence_that_needs_more_literals_than_there_are
    body = raw_literals("abc") + rle_sequences(2, ll: 2, of: 0, ml: 0)
    assert_corrupt(/sequence 1 needs 2 literals, but only 1 are left/) { decode_block(body) }
  end

  def test_rejects_a_sequence_past_the_limit_before_copying_it
    # The second sequence lacks a literal: decoding the first must already have stopped
    body = raw_literals("a") + rle_sequences(2, ll: 1, of: 0, ml: 0)
    assert_corrupt(/more than the 3 bytes expected/) { decode_block(body, 3) }
  end

  def test_rejects_literals_left_over_past_the_limit
    body = raw_literals("abcd") + rle_sequences(1, ll: 1, of: 0, ml: 0)
    assert_corrupt(/more than the 4 bytes expected/) { decode_block(body, 4) }
  end

  def test_does_not_copy_from_an_earlier_frame
    second = frame(block(2, "\x00" + rle_sequences(1, ll: 0, of: 0, ml: 0)))
    assert_corrupt(/sequence 0 copies from 4 bytes back, but the frame has only 0 bytes so far/) do
      decode(frame(raw_block("abc")) + second)
    end
  end
end
