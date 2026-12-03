# frozen_string_literal: true

require_relative "../test_helper"

class ZstdSequenceDecoderTest < Minitest::Test
  Z = Herringbone::Codecs::Zstd

  def table(symbol, width: 0, size: 1)
    Z::FSETable.new(0, Array.new(size, symbol), Array.new(size, width), Array.new(size, 0))
  end

  def stream(fields)
    bits = fields.map { |value, width| value.to_s(2).rjust(width, "0") if width > 0 }.compact.join
    partial = bits.length % 8
    marker = (1 << partial) | (partial.zero? ? 0 : bits[0, partial].to_i(2))
    data = bits[partial..].scan(/.{8}/).map { |byte| byte.to_i(2) }.reverse.pack("C*") + marker.chr(Encoding::BINARY)
    Z::BackwardBits.new(data, 0, data.bytesize)
  end

  def decode(bits, count: 1, literal: 1, offset: 0, match: 0, reps: [2, 4, 8], literals: nil)
    decoder = Z::SequenceDecoder.new(bits, table(literal), table(offset), table(match), reps)
    out = "abcdefgh".b
    result = decoder.decode(count, literals || "x" * (literal * count), out, 0, 128)
    [out, result]
  end

  def test_repeat_offsets_depend_on_whether_literals_are_empty
    assert_equal ["abcdefghxhxh", [2, 4, 8]], decode(stream([]))
    assert_equal ["abcdefghefg", [4, 2, 8]], decode(stream([]), literal: 0)
    assert_equal ["abcdefghhhh", [1, 2, 4]], decode(stream([[1, 1]]), literal: 0, offset: 1)
  end

  def test_new_offsets_are_carried_to_the_next_sequence_without_mutating_the_input
    reps = [2, 4, 8]
    assert_equal ["abcdefghxfghyghy", [3, 4, 2]],
      decode(stream([[3, 2], [2, 2]]), count: 2, offset: 2, reps: reps, literals: "xy")
    assert_equal [2, 4, 8], reps
  end

  def test_truncation_is_reported_before_copying_the_sequence
    decoder = Z::SequenceDecoder.new(stream([]), table(1), table(2), table(0), [1, 4, 8])
    out = "abcdefgh".b
    error = assert_raises(Z::Error) { decoder.decode(1, "x", out, 0, 128) }
    assert_equal "Zstandard sequences bitstream is too short for 1 sequences", error.message
    assert_equal "abcdefgh", out
  end

  def test_rejects_leftover_bits_and_zero_repeat_offsets
    error = assert_raises(Z::Error) { decode(stream([[1, 1]])) }
    assert_equal "Zstandard sequences bitstream has bits left after 1 sequences", error.message
    error = assert_raises(Z::Error) { decode(stream([[1, 1]]), literal: 0, offset: 1, reps: [1, 4, 8]) }
    assert_equal "Zstandard sequence 0 repeats an offset of 0", error.message
  end

  def test_reads_wide_groups_across_refill_boundaries
    literal = table(Z::LL_BASE.length - 1, width: 9, size: 512)
    offset = table(31, width: 8, size: 256)
    match = table(Z::ML_BASE.length - 1, width: 9, size: 512)
    fields = [[0x12345678, 31], [0xBEEF, 16], [0xABCD, 16], [0x155, 9], [0x1AA, 9], [0x5A, 8],
      [0x12345678, 31], [0xBEEF, 16], [0xABCD, 16]]
    decoder = Z::SequenceDecoder.new(stream(fields), literal, offset, match, [1, 4, 8])
    literal_length = Z::LL_BASE.last + 0xABCD
    match_length = Z::ML_BASE.last + 0xBEEF
    distance = (1 << 31) + 0x12345678 - 3
    size = 1 << 32
    initial = size
    history = Object.new
    history.define_singleton_method(:bytesize) { size }
    history.define_singleton_method(:<<) do |bytes|
      size += bytes.bytesize
      self
    end
    history.define_singleton_method(:byteslice) { |_pos, length| "m" * length }
    limit = initial + 2 * (literal_length + match_length)
    assert_equal [distance, distance, 1], decoder.decode(2, "l" * (2 * literal_length), history, 0, limit)
    assert_equal limit, history.bytesize
  end

  def test_literal_extras_do_not_leak_into_fse_state_transitions
    literal = Z::FSETable.new(0, [16, 2], [1, 1], [0, 0])
    offset = Z::FSETable.new(0, [2, 3], [1, 1], [0, 0])
    match = Z::FSETable.new(0, [0, 1], [1, 1], [0, 0])
    fields = [[0, 2], [1, 1], [1, 1], [1, 1], [1, 1], [5, 3]]
    decoder = Z::SequenceDecoder.new(stream(fields), literal, offset, match, [2, 4, 8])
    out = "abcdefgh".b
    assert_equal [10, 1, 2], decoder.decode(2, "l" * 17 + "XX", out, 0, 128)
    assert_equal "abcdefgh" + "l" * 20 + "XXllll", out
  end

  def test_zero_bit_transitions_still_apply_the_next_state_base
    literal = Z::FSETable.new(0, [1, 2], [0, 0], [1, 0])
    decoder = Z::SequenceDecoder.new(stream([]), literal, table(0), table(0), [2, 4, 8])
    out = "abcdefgh".b
    assert_equal [2, 4, 8], decoder.decode(2, "xyz", out, 0, 128)
    assert_equal "abcdefghxhxhyzyzy", out
  end

  def test_zero_and_nonzero_state_widths_can_be_mixed_with_literal_extras
    [0, 1].repeated_permutation(3) do |ll_width, ml_width, of_width|
      tables = [[16, 2], [0, 1], [0, 1]].zip([ll_width, of_width, ml_width]).map do |symbols, width|
        Z::FSETable.new(0, symbols, [width, width], (width == 0) ? [1, 0] : [0, 0])
      end
      fields = [[1, 1], [1, ll_width], [1, ml_width], [1, of_width], [0, 1]]
      decoder = Z::SequenceDecoder.new(stream(fields), *tables, [2, 4, 8])
      out = "abcdefgh".b
      assert_equal [4, 2, 8], decoder.decode(2, "A" * 17 + "XY", out, 0, 128)
      assert_equal "abcdefgh" + "A" * 20 + "XYAAXY", out
    end
  end

  def test_snapshot_can_be_read_without_consuming_bits
    bits = stream([[5, 3]])
    before = bits.snapshot
    assert_equal before, bits.snapshot
    assert_equal 5, bits.read(3)
    assert bits.finished?
  end

  def test_matches_cannot_reach_into_an_earlier_frame
    decoder = Z::SequenceDecoder.new(stream([[3, 2]]), table(1), table(2), table(0), [1, 4, 8])
    out = "earlier!".b
    error = assert_raises(Z::Error) { decoder.decode(1, "x", out, out.bytesize, 128) }
    assert_equal "Zstandard sequence 0 copies from 4 bytes back, but the frame has only 1 bytes so far", error.message
  end

  def test_output_limit_is_checked_before_copying_a_sequence
    decoder = Z::SequenceDecoder.new(stream([]), table(1), table(0), table(0), [2, 4, 8])
    out = "abcdefgh".b
    assert_raises(Z::Error) { decoder.decode(1, "x", out, 0, 11) }
    assert_equal "abcdefgh", out
  end

  def test_remaining_literals_cannot_exceed_the_output_limit
    decoder = Z::SequenceDecoder.new(stream([]), table(1), table(0), table(0), [2, 4, 8])
    out = "abcdefgh".b
    assert_raises(Z::Error) { decoder.decode(1, "xyz", out, 0, 13) }
    assert_equal 12, out.bytesize
  end
end
