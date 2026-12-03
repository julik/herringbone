# frozen_string_literal: true

require_relative "../test_helper"
require "timeout"

# The bitstream, FSE and Huffman readers of the Zstandard decoder, called directly with
# descriptions that are hard to reach through a whole frame
class ZstdTablesTest < Minitest::Test
  Z = Herringbone::Codecs::Zstd

  # Fields packed least significant bit first, as FSE table descriptions are
  def forward_bits(fields)
    value = 0
    offset = 0
    fields.each do |field, n|
      value |= field << offset
      offset += n
    end
    Array.new((offset + 7) / 8) { |i| (value >> (8 * i)) & 0xFF }.pack("C*")
  end

  # An FSE table description with accuracy +log+: an Integer item is a normalized count (-1 for
  # "less than one"), an Array item the 2-bit repeat field that follows a count of 0
  def fse_description(log, items)
    fields = [[log - 5, 4]]
    remaining = (1 << log) + 1
    threshold = 1 << log
    nbits = log + 1
    items.each do |item|
      next fields << [item.first, 2] if item.is_a?(Array)
      value = item + 1
      max = 2 * threshold - 1 - remaining
      fields << if value < max
        [value, nbits - 1]
      elsif value < threshold
        [value, nbits]
      else
        [value + max, nbits]
      end
      remaining -= item.abs
      while remaining < threshold
        nbits -= 1
        threshold >>= 1
      end
    end
    forward_bits(fields)
  end

  def backward_bits(bits)
    value = ("1" + bits).to_i(2)
    Array.new((bits.size + 8) / 8) { |i| (value >> (8 * i)) & 0xFF }.pack("C*")
  end

  def read_counts(src, stop = src.bytesize) = Z.read_fse_counts(src, 0, stop, 15, 6)

  def assert_corrupt(message, &block)
    error = assert_raises(Z::Error, &block)
    assert_match message, error.message
  end

  # Two weights of 1, so codes are 1 bit: 0 for symbol 0, 1 for symbol 1
  def one_bit_table = Z.build_huffman_table([1])

  # -- bitstreams --

  def test_rejects_empty_and_unmarked_bitstreams
    assert_corrupt(/bitstream is empty/) { Z::BackwardBits.new("ab", 1, 1) }
    assert_corrupt(/does not end with a marker bit/) { Z::BackwardBits.new("\x00", 0, 1) }
  end

  # -- FSE tables --

  def test_rejects_an_accuracy_log_over_the_maximum
    assert_corrupt(/accuracy log 7, the largest allowed here is 6/) { read_counts("\x02\x00\x00") }
  end

  def test_accepts_zero_counts_up_to_the_last_symbol
    description = fse_description(5, [1, 1, 0, [3], [3], [3], [3], [0], 30])
    assert_equal [[1, 1] + [0] * 13 + [30], 5, description.bytesize], read_counts(description)
  end

  def test_rejects_zero_counts_past_the_last_symbol
    assert_corrupt(/more zero counts than symbols/) { read_counts(fse_description(5, [1] * 13 + [0, [2]])) }
  end

  def test_rejects_counts_past_the_last_symbol
    assert_corrupt(/counts for more than 16 symbols/) { read_counts(fse_description(5, [1] * 16 + [16])) }
  end

  def test_rejects_a_description_that_runs_past_its_end
    description = fse_description(5, [15, 15, 1, 1])
    assert_equal [[15, 15, 1, 1], 5, 3], read_counts(description)
    assert_corrupt(/description runs past its end/) { read_counts(description, 2) }
  end

  def test_reads_zeros_past_the_end_of_a_description
    # Read as zeros, the bits make every symbol "less than one"
    assert_corrupt(/counts for more than 16 symbols/) { read_counts("\x00\xFF\xFF\xFF\xFF", 1) }
  end

  # -- Huffman tables --

  def test_reads_huffman_weights_stored_directly
    table, pos = Z.read_huffman_table("\x80\x10", 0, 2)
    assert_equal [1, [0, 1], [1, 1], 2], [table.max_bits, table.symbols, table.lengths, pos]

    table, pos = Z.read_huffman_table("\x83\x21\x10", 0, 3)
    assert_equal [3, [1, 2, 0, 0, 4, 4, 4, 4], [3, 3, 2, 2, 1, 1, 1, 1], 3], [table.max_bits, table.symbols, table.lengths, pos]
  end

  def test_rejects_huffman_weights_past_the_end
    assert_corrupt(/weights run past the end of the literals/) { Z.read_huffman_table("\x83\x21\x10", 0, 2) }
    assert_corrupt(/weights have a compressed size of 0/) { Z.read_huffman_table("\x00\x00", 0, 2) }

    weights = fse_description(5, [16, 16]) + backward_bits("0" * 264)
    src = weights.bytesize.chr + weights
    assert_corrupt(/weights run past the end of the literals/) { Z.read_huffman_table(src, 0, src.bytesize - 1) }
    assert_corrupt(/more than 255 symbols/) { Z.read_huffman_table(src, 0, src.bytesize) }
  end

  def test_stops_huffman_weights_at_255
    # Each weight takes one bit, and the bits run out right after the 255th
    weights = fse_description(5, [16, 16]) + backward_bits("0" * 264)
    assert_corrupt(/more than 255 symbols/) { Z.decode_huffman_weights(weights, 0, weights.bytesize) }

    # Each weight takes no bits, so only the count stops them
    weights = fse_description(5, [32]) + backward_bits("0" * 10)
    Timeout.timeout(5) do
      assert_corrupt(/more than 255 symbols/) { Z.decode_huffman_weights(weights, 0, weights.bytesize) }
    end
  end

  def test_limits_huffman_codes_to_11_bits
    assert_equal 11, Z.build_huffman_table([11]).max_bits
    assert_corrupt(/codes would be 12 bits long/) { Z.build_huffman_table([12]) }
  end

  # -- Huffman streams --

  def test_rejects_a_huffman_stream_with_whole_bytes_left
    # 56 one-bit literals use up the 7 bytes before the marker, leaving the first byte unread
    src = "\x00" * 8 + "\x01"
    assert_corrupt(/stream has bits left after 56 literals/) { Z.decode_huffman_stream(one_bit_table, src, 0, src.bytesize, 56) }
  end

  def test_decodes_four_streams_with_an_empty_last_one
    src = "\x01\x00" * 3 + "\x02\x02\x02\x01"
    assert_equal "\x00\x00\x00".b, Z.decode_huffman_literals(one_bit_table, src, 0, src.bytesize, 3, 4)
  end

  def test_rejects_broken_jump_tables
    assert_corrupt(/jump table is truncated/) { Z.decode_huffman_literals(one_bit_table, "\x00" * 10, 0, 5, 3, 4) }
    assert_corrupt(/jump table points past the end/) { Z.decode_huffman_literals(one_bit_table, "\x00" * 6, 0, 6, 3, 4) }

    src = "\x01\x00\x01\x00\x02\x00" + "\x02\x02\x02\x01"
    assert_corrupt(/jump table points past the end/) { Z.decode_huffman_literals(one_bit_table, src, 0, src.bytesize, 3, 4) }

    src = "\x01\x00" * 3 + "\x02\x02\x02\x01"
    assert_corrupt(/too few literals \(5\) for 4 streams/) { Z.decode_huffman_literals(one_bit_table, src, 0, src.bytesize, 5, 4) }
  end
end
