# frozen_string_literal: true

module Herringbone
  module Codecs
    module Zstd
      # Decodes a sequence block and appends its literals and matches to the frame's output
      #
      # @api private
      class SequenceDecoder
        # @param bits [BackwardBits] newly opened sequences bitstream
        # @param ll_table [FSETable] literal length codes
        # @param of_table [FSETable] offset codes
        # @param ml_table [FSETable] match length codes
        # @param reps [Array<Integer>] repeat offsets carried from the previous block
        def initialize(bits, ll_table, of_table, ml_table, reps)
          @bits = bits
          @ll_table = ll_table
          @of_table = of_table
          @ml_table = ml_table
          @reps = reps
        end

        # @param count [Integer] number of sequences in the block
        # @param literals [String] decoded literals to copy in sequence order
        # @param out [String] binary output to append to
        # @param base [Integer] start of this frame in the output
        # @param limit [Integer] size the output may not exceed
        # @return [Array<Integer>] repeat offsets for the next block
        # @raise [Error] if the sequences are corrupt or would exceed the output limit
        def decode(count, literals, out, base, limit)
          ll_t = @ll_table
          of_t = @of_table
          ml_t = @ml_table
          ll_symbols = ll_t.symbols
          ll_nbits = ll_t.nbits
          ll_base = ll_t.base
          of_symbols = of_t.symbols
          of_nbits = of_t.nbits
          of_base = of_t.base
          ml_symbols = ml_t.symbols
          ml_nbits = ml_t.nbits
          ml_base = ml_t.base
          ll_state = @bits.read(ll_t.log)
          of_state = @bits.read(of_t.log)
          ml_state = @bits.read(ml_t.log)
          src, start, cursor, available, buffer, overflow = @bits.snapshot
          r1, r2, r3 = @reps
          lit_pos = 0
          lit_size = literals.bytesize
          i = 0
          while i < count
            of_code = of_symbols[of_state]
            ll_code = ll_symbols[ll_state]
            ml_code = ml_symbols[ml_state]
            match_width = ML_BITS[ml_code]
            literal_width = LL_BITS[ll_code]

            # Offset and match extras fit in 47 bits; literal extras and states fit in 42
            width = of_code + match_width
            if width == 0
              values = 0
            else
              if available < width
                while available <= 48 && cursor > start
                  cursor -= 1
                  buffer = (buffer << 8) | src.getbyte(cursor)
                  available += 8
                end
              end
              if available < width
                overflow += width - available
                buffer <<= width - available
                available = width
              end
              available -= width
              values = buffer >> available
              buffer &= (1 << available) - 1
            end
            if match_width == 0
              offset_value = (1 << of_code) + values
              match_len = ML_BASE[ml_code]
            else
              offset_value = (1 << of_code) + (values >> match_width)
              match_len = ML_BASE[ml_code] + (values & ((1 << match_width) - 1))
            end

            ll_width = ml_width = of_width = 0
            if i + 1 < count
              ll_width = ll_nbits[ll_state]
              ml_width = ml_nbits[ml_state]
              of_width = of_nbits[of_state]
            end
            state_width = ll_width + ml_width + of_width
            width = literal_width + state_width
            if width == 0
              values = 0
            else
              if available < width
                while available <= 48 && cursor > start
                  cursor -= 1
                  buffer = (buffer << 8) | src.getbyte(cursor)
                  available += 8
                end
              end
              if available < width
                overflow += width - available
                buffer <<= width - available
                available = width
              end
              available -= width
              values = buffer >> available
              buffer &= (1 << available) - 1
            end
            if literal_width == 0
              lit_len = LL_BASE[ll_code]
            else
              lit_len = LL_BASE[ll_code] + (values >> state_width)
              values &= (1 << state_width) - 1
            end

            if offset_value > 3
              offset = offset_value - 3
              r3 = r2
              r2 = r1
              r1 = offset
            else
              case offset_value - ((lit_len == 0) ? 0 : 1)
              when 0
                offset = r1
              when 1
                offset = r2
                r2 = r1
                r1 = offset
              when 2
                offset = r3
                r3 = r2
                r2 = r1
                r1 = offset
              else
                offset = r1 - 1
                raise Error, "Zstandard sequence #{i} repeats an offset of 0" if offset == 0
                r3 = r2
                r2 = r1
                r1 = offset
              end
            end

            i += 1
            if i < count
              if state_width == 0
                ll_state = ll_base[ll_state]
                ml_state = ml_base[ml_state]
                of_state = of_base[of_state]
              else
                ll_state = ll_base[ll_state] + (values >> (ml_width + of_width))
                ml_state = ml_base[ml_state] + ((values >> of_width) & ((1 << ml_width) - 1))
                of_state = of_base[of_state] + (values & ((1 << of_width) - 1))
              end
            end
            raise Error, "Zstandard sequences bitstream is too short for #{count} sequences" if overflow > 0
            if lit_pos + lit_len > lit_size
              raise Error, "Zstandard sequence #{i - 1} needs #{lit_len} literals, but only #{lit_size - lit_pos} are left"
            end
            at = out.bytesize
            if at + lit_len + match_len > limit
              raise Error, "Zstandard data decompresses to more than the #{limit} bytes expected"
            end
            out << literals.byteslice(lit_pos, lit_len) if lit_len > 0
            lit_pos += lit_len
            at += lit_len
            if offset > at - base
              raise Error, "Zstandard sequence #{i - 1} copies from #{offset} bytes back, but the frame has only #{at - base} bytes so far"
            end
            if offset >= match_len
              out << out.byteslice(at - offset, match_len)
            else
              pattern = out.byteslice(at - offset, offset)
              out << (pattern * (match_len / offset)) << pattern.byteslice(0, match_len % offset)
            end
          end
          unless available == 0 && cursor == start && overflow == 0
            raise Error, "Zstandard sequences bitstream has bits left after #{count} sequences"
          end
          rest = lit_size - lit_pos
          if out.bytesize + rest > limit
            raise Error, "Zstandard data decompresses to more than the #{limit} bytes expected"
          end
          out << literals.byteslice(lit_pos, rest) if rest > 0
          [r1, r2, r3]
        end
      end
    end
  end
end
