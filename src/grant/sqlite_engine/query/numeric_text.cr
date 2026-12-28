module Grant::SQLiteEngine::Query
  # SQLite's conversions between numbers and text, ported from the 3.55.0
  # sources (util.c `sqlite3AtoF`, `sqlite3Atoi64`, `sqlite3FpDecode`, and
  # printf.c's `%!.17g`), so a value converts exactly as C SQLite converts it.
  module NumericText
    LARGEST_UINT64   = UInt64::MAX
    SMALLEST_INT64   = Int64::MIN
    LARGEST_INT64    = Int64::MAX
    POWERSOF10_FIRST = -348
    POWERSOF10_LAST  =  347

    # Most significant 64 bits of 10^p for p in 0..26, left-aligned (util.c).
    POWER_OF_TEN_BASE = StaticArray[
      0x8000000000000000_u64, 0xa000000000000000_u64, 0xc800000000000000_u64,
      0xfa00000000000000_u64, 0x9c40000000000000_u64, 0xc350000000000000_u64,
      0xf424000000000000_u64, 0x9896800000000000_u64, 0xbebc200000000000_u64,
      0xee6b280000000000_u64, 0x9502f90000000000_u64, 0xba43b74000000000_u64,
      0xe8d4a51000000000_u64, 0x9184e72a00000000_u64, 0xb5e620f480000000_u64,
      0xe35fa931a0000000_u64, 0x8e1bc9bf04000000_u64, 0xb1a2bc2ec5000000_u64,
      0xde0b6b3a76400000_u64, 0x8ac7230489e80000_u64, 0xad78ebc5ac620000_u64,
      0xd8d726b7177a8000_u64, 0x878678326eac9000_u64, 0xa968163f0a57b400_u64,
      0xd3c21bcecceda100_u64, 0x84595161401484a0_u64, 0xa56fa5b99019a5c8_u64,
    ]

    # Most significant 64 bits of 10^(27*(g-13)) (and 10^-1 at index 13).
    POWER_OF_TEN_SCALE = StaticArray[
      0x8049a4ac0c5811ae_u64, 0xcf42894a5dce35ea_u64, 0xa76c582338ed2621_u64,
      0x873e4f75e2224e68_u64, 0xda7f5bf590966848_u64, 0xb080392cc4349dec_u64,
      0x8e938662882af53e_u64, 0xe65829b3046b0afa_u64, 0xba121a4650e4ddeb_u64,
      0x964e858c91ba2655_u64, 0xf2d56790ab41c2a2_u64, 0xc428d05aa4751e4c_u64,
      0x9e74d1b791e07e48_u64, 0xcccccccccccccccc_u64, 0xcecb8f27f4200f3a_u64,
      0xa70c3c40a64e6c51_u64, 0x86f0ac99b4e8dafd_u64, 0xda01ee641a708de9_u64,
      0xb01ae745b101e9e4_u64, 0x8e41ade9fbebc27d_u64, 0xe5d3ef282a242e81_u64,
      0xb9a74a0637ce2ee1_u64, 0x95f83d0a1fb69cd9_u64, 0xf24a01a73cf2dccf_u64,
      0xc3b8358109e84f07_u64, 0x9e19db92b4e31ba9_u64,
    ]

    # Next 32 significant bits for each entry of POWER_OF_TEN_SCALE.
    POWER_OF_TEN_SCALE_LO = StaticArray[
      0x205b896d_u32, 0x52064cad_u32, 0xaf2af2b8_u32, 0x5a7744a7_u32,
      0xaf39a475_u32, 0xbd8d794e_u32, 0x547eb47b_u32, 0x0cb4a5a3_u32,
      0x92f34d62_u32, 0x3a6a07f9_u32, 0xfae27299_u32, 0xaa97e14c_u32,
      0x775ea265_u32, 0xcccccccc_u32, 0x00000000_u32, 0x999090b6_u32,
      0x69a028bb_u32, 0xe80e6f48_u32, 0x5ec05dd0_u32, 0x14588f14_u32,
      0x8f1668c9_u32, 0x6d953e2c_u32, 0x4abdaf10_u32, 0xbc633b39_u32,
      0x0a862f81_u32, 0x6c07a2c2_u32,
    ]

    # Result of `ato_f`: the value and SQLite 3.55.0's bitmask verdict:
    #
    # * > 0: the whole text is a valid number (bit 0: digits seen, bit 1:
    #   decimal point / exponent / Inf, bit 2: exact zero, bit 3: >19 digits,
    #   bit 4: special value Inf)
    # * 0: no valid numeric prefix
    # * < 0: trailing non-whitespace after a valid prefix (0xfffffff0 | state)
    record RealParse, value : Float64, kind : Int32

    # Result of `atoi64`: the value (clamped) and SQLite's code: 0 the whole
    # text is an integer that fits, 1 extra text follows the digits, 2 too
    # large, 3 exactly 9223372036854775808, -1 no digits at all.
    record IntegerParse, value : Int64, code : Int32

    # sqlite3Isspace: space, tab, newline, vertical tab, form feed, return.
    @[AlwaysInline]
    def self.space?(byte : UInt8) : Bool
      byte == 0x20_u8 || (byte >= 0x09_u8 && byte <= 0x0d_u8)
    end

    @[AlwaysInline]
    def self.digit?(byte : UInt8) : Bool
      byte >= 0x30_u8 && byte <= 0x39_u8
    end

    @[AlwaysInline]
    # collar: none, only ato_f calls it; select_spec.cr and printf_spec.cr cover it against C
    private def self.byte_at(bytes : Bytes, position : Int32) : UInt8
      position < bytes.size ? bytes.unsafe_fetch(position) : 0_u8
    end

    @[AlwaysInline]
    private def self.multiply_128(left : UInt64, right : UInt64) : {UInt64, UInt64}
      product = left.to_u128 * right.to_u128
      {(product >> 64).to_u64, product.to_u64!}
    end

    @[AlwaysInline]
    private def self.multiply_160(left_hi : UInt64, left_lo : UInt32, right : UInt64) : {UInt64, UInt32}
      product = left_hi.to_u128 * right.to_u128 + ((left_lo.to_u128 * right.to_u128) >> 32)
      {(product >> 64).to_u64, ((product >> 32) & 0xffffffff_u128).to_u32}
    end

    @[AlwaysInline]
    private def self.pwr10_to_2(power : Int32) : Int32
      (power * 108853) >> 15
    end

    @[AlwaysInline]
    private def self.pwr2_to_10(power : Int32) : Int32
      (power * 78913) >> 18
    end

    # powerOfTen from util.c: top 64 bits and next 32 bits of 10^power.
    # collar: none, only fp2_convert10 and fp10_convert2 call it; printf_spec.cr and select_spec.cr cover it against C
    private def self.power_of_ten(power : Int32) : {UInt64, UInt32}
      if power < 0
        if power == -1
          return {POWER_OF_TEN_SCALE[13], POWER_OF_TEN_SCALE_LO[13]}
        end
        group = power // 27
        index = power % 27
      elsif power < 27
        return {POWER_OF_TEN_BASE[power], 0_u32}
      else
        group = power // 27
        index = power % 27
      end
      scale = POWER_OF_TEN_SCALE[group + 13]
      scale_lo = POWER_OF_TEN_SCALE_LO[group + 13]
      return {scale, scale_lo} if index == 0
      high, low = multiply_160(scale, scale_lo, POWER_OF_TEN_BASE[index])
      if (high & (1_u64 << 63)) == 0
        high = (high << 1) | ((low >> 31) & 1_u32).to_u64
        low = (low << 1) | 1_u32
      end
      {high, low}
    end

    # sqlite3Fp2Convert10 from util.c.
    # collar: none, only fp_decode calls it; printf_spec.cr and select_spec.cr cover it against C
    private def self.fp2_convert10(mantissa : UInt64, exponent : Int32, digits : Int32) : {UInt64, Int32}
      power = digits - 1 - pwr2_to_10(exponent + 63)
      power_hi, _ = power_of_ten(power)
      high, _ = multiply_128(mantissa, power_hi)
      decimal = if digits == 18
                  shifted = high >> -(exponent + pwr10_to_2(power) + 2)
                  (shifted + ((shifted << 1) & 2_u64)) >> 1
                else
                  high >> -(exponent + pwr10_to_2(power) + 1)
                end
      {decimal, -power}
    end

    # sqlite3Fp10Convert2 from util.c (Ross Cox's fpfmt algorithm).
    # collar: none, only ato_f and fp_decode call it; printf_spec.cr and select_spec.cr cover it against C
    private def self.fp10_convert2(decimal : UInt64, exponent : Int64) : Float64
      return 0.0 if exponent < POWERSOF10_FIRST
      return Float64::INFINITY if exponent > POWERSOF10_LAST
      power = exponent.to_i32
      bits = 64 - decimal.leading_zeros_count.to_i32
      log2_power = pwr10_to_2(power)
      binary_exponent = 53 - bits - log2_power
      if binary_exponent > 1074
        return 0.0 if binary_exponent >= 1130
        binary_exponent = 1074
      end
      shift = -(binary_exponent - (64 - bits) + log2_power + 3)
      pwr10h, pwr10l = power_of_ten(power)
      if pwr10l != 0_u32
        pwr10h &+= 1_u64
        pwr10l = ~pwr10l
      end
      shifted_decimal = decimal << (64 - bits)
      hi, lo = multiply_128(shifted_decimal, pwr10h)
      mid1 = (lo >> 32).to_u32
      sticky = 1_u64
      if (hi & ((1_u64 << shift) - 1_u64)) == 0
        mid2_hi, _ = multiply_128(shifted_decimal, pwr10l.to_u64 << 32)
        mid2 = (mid2_hi >> 32).to_u32
        sticky = (mid1 &- mid2) > 1_u32 ? 1_u64 : 0_u64
        hi &-= 1_u64 if mid1 < mid2
      end
      rounded = (hi >> shift) | sticky
      if rounded >= (1_u64 << 55) - 2_u64
        rounded = (rounded >> 1) | (rounded & 1_u64)
        binary_exponent -= 1
      end
      mantissa = (rounded + 1_u64 + ((rounded >> 2) & 1_u64)) >> 2
      return Float64::INFINITY if binary_exponent <= -972
      if (mantissa & (1_u64 << 52)) != 0
        mantissa = (mantissa & ~(1_u64 << 52)) | ((1075 - binary_exponent).to_u64 << 52)
      end
      mantissa.unsafe_as(Float64)
    end

    # collar: none, select_spec.cr and printf_spec.cr cover it against C
    def self.ato_f(text : String) : RealParse
      ato_f(text.to_slice)
    end

    # sqlite3AtoF for UTF-8 bytes (stops at NUL, as C strings do).
    # collar: none, select_spec.cr and printf_spec.cr cover it against C
    def self.ato_f(bytes : Bytes) : RealParse
      position = 0
      while space?(byte_at(bytes, position))
        position += 1
      end
      negative = false
      significand = 0_u64
      shift = 0_i64
      state = 0
      limit = (LARGEST_UINT64 - 9_u64) // 10_u64
      byte = byte_at(bytes, position)
      if byte == '-'.ord
        negative = true
        position += 1
        byte = byte_at(bytes, position)
      elsif byte == '+'.ord
        position += 1
        byte = byte_at(bytes, position)
      end
      if digit?(byte)
        state = 1
        significand = (byte - 0x30_u8).to_u64
        position += 1
        loop do
          byte = byte_at(bytes, position)
          break unless digit?(byte)
          significand = significand * 10_u64 + (byte - 0x30_u8).to_u64
          position += 1
          if significand >= limit
            state = 9
            while digit?(byte_at(bytes, position))
              position += 1
              shift += 1
            end
            break
          end
        end
      end
      byte = byte_at(bytes, position)
      if byte == '.'.ord
        position += 1
        byte = byte_at(bytes, position)
        if digit?(byte)
          state |= 1
          loop do
            if significand < limit
              significand = significand * 10_u64 + (byte - 0x30_u8).to_u64
              shift -= 1
            else
              state = 11
            end
            position += 1
            byte = byte_at(bytes, position)
            break unless digit?(byte)
          end
        elsif state == 0
          return RealParse.new(0.0, 0)
        end
        state |= 2
      elsif state == 0
        if (byte == 'i'.ord || byte == 'I'.ord) &&
           ((b1 = byte_at(bytes, position + 1)) == 'n'.ord || b1 == 'N'.ord) &&
           ((b2 = byte_at(bytes, position + 2)) == 'f'.ord || b2 == 'F'.ord) &&
           byte_at(bytes, position + 3) == 0_u8
          return RealParse.new(negative ? -Float64::INFINITY : Float64::INFINITY, 0x13)
        end
        return RealParse.new(0.0, 0)
      end
      byte = byte_at(bytes, position)
      if byte == 'e'.ord || byte == 'E'.ord
        position += 1
        byte = byte_at(bytes, position)
        exponent_sign = 1_i64
        if byte == '-'.ord
          exponent_sign = -1_i64
          position += 1
          byte = byte_at(bytes, position)
        elsif byte == '+'.ord
          position += 1
          byte = byte_at(bytes, position)
        end
        if digit?(byte)
          exponent = (byte - 0x30_u8).to_u64
          position += 1
          state |= 2
          loop do
            byte = byte_at(bytes, position)
            break unless digit?(byte)
            exponent = exponent &* 10_u64 &+ (byte - 0x30_u8).to_u64 &+ (exponent & (0xff_u64 << 32))
            position += 1
          end
          shift = shift &+ exponent_sign &* (exponent & ((1_u64 << 48) - 1_u64)).to_i64!
        else
          position -= 1
        end
      end
      value = if significand == 0_u64
                state |= 4
                0.0
              else
                fp10_convert2(significand, shift)
              end
      value = -value if negative
      return RealParse.new(value, state) if byte_at(bytes, position) == 0_u8
      while space?(byte_at(bytes, position))
        position += 1
      end
      return RealParse.new(value, state) if byte_at(bytes, position) == 0_u8
      RealParse.new(value, -16 | state)
    end

    def self.atoi64(text : String) : IntegerParse
      atoi64(text.to_slice)
    end

    # sqlite3Atoi64 for UTF-8 bytes.
    def self.atoi64(bytes : Bytes) : IntegerParse
      finish = bytes.size
      position = 0
      negative = false
      while position < finish && space?(bytes.unsafe_fetch(position))
        position += 1
      end
      if position < finish
        if bytes.unsafe_fetch(position) == '-'.ord
          negative = true
          position += 1
        elsif bytes.unsafe_fetch(position) == '+'.ord
          position += 1
        end
      end
      start = position
      while position < finish && bytes.unsafe_fetch(position) == '0'.ord
        position += 1
      end
      accumulated = 0_u64
      count = 0
      while position + count < finish && digit?(bytes.unsafe_fetch(position + count))
        accumulated = accumulated &* 10 &+ (bytes.unsafe_fetch(position + count) - 0x30_u8)
        count += 1
      end
      value = if accumulated > LARGEST_INT64.to_u64
                negative ? SMALLEST_INT64 : LARGEST_INT64
              elsif negative
                -(accumulated.to_i64)
              else
                accumulated.to_i64
              end
      code = 0
      if count == 0 && start == position
        code = -1
      elsif position + count < finish
        rest = position + count
        while rest < finish
          unless space?(bytes.unsafe_fetch(rest))
            code = 1
            break
          end
          rest += 1
        end
      end
      return IntegerParse.new(value, code) if count < 19
      comparison = count > 19 ? 1 : compare_to_two_to_the_63(bytes, position)
      return IntegerParse.new(value, code) if comparison < 0
      clamped = negative ? SMALLEST_INT64 : LARGEST_INT64
      return IntegerParse.new(clamped, 2) if comparison > 0
      IntegerParse.new(clamped, negative ? code : 3)
    end

    private def self.compare_to_two_to_the_63(bytes : Bytes, position : Int32) : Int32
      pow63 = "922337203685477580"
      comparison = 0
      index = 0
      while comparison == 0 && index < 18
        comparison = (bytes[position + index].to_i32 - pow63.byte_at(index).to_i32) * 10
        index += 1
      end
      comparison = bytes[position + 18].to_i32 - '8'.ord if comparison == 0
      comparison
    end

    # sqlite3RealToI64: the closest integer, clamped to the Int64 range.
    def self.real_to_i64(real : Float64) : Int64
      return SMALLEST_INT64 if real < -9223372036854774784.0
      return LARGEST_INT64 if real > 9223372036854774784.0
      return 0_i64 if real.nan?
      real.to_i64!
    end

    # sqlite3RealSameAsInt: the real equals the integer and the integer fits
    # in 51 bits (or the real is zero).
    def self.real_same_as_int?(real : Float64, integer : Int64) : Bool
      real == 0.0 || (integer.to_f64.unsafe_as(UInt64) == real.unsafe_as(UInt64) &&
        integer >= -2251799813685248_i64 && integer < 2251799813685248_i64)
    end

    # sqlite3Int64ToText.
    def self.integer_text(value : Int64) : String
      value.to_s
    end

    # A REAL as SQLite 3.55.0 renders it when converting to text:
    # `sqlite3_str_appendf("%!.17g")` in vdbeMemRenderNum.
    def self.real_text(value : Float64) : String
      format_float(value, FloatFormat::Generic, 17, alternate_form_2: true)
    end

    # The significant digits of a double, from sqlite3FpDecode.
    struct Decoded
      getter sign : Char
      getter digits : String
      # Position of the decimal point relative to the first digit.
      getter decimal_point : Int32
      # 0 for a finite number, 1 for infinity, 2 for NaN.
      getter special : Int32

      def initialize(@sign : Char, @digits : String, @decimal_point : Int32, @special : Int32)
      end
    end

    # sqlite3FpDecode(r, iRound, mxRound) from SQLite 3.55.0 util.c.
    # collar: none, printf_spec.cr and select_spec.cr cover it against C
    def self.fp_decode(real : Float64, round : Int32, max_round : Int32) : Decoded
      bits = real.unsafe_as(UInt64)
      if (bits >> 63) != 0_u64
        sign = '-'
        bits &= 0x7fffffffffffffff_u64
      else
        sign = '+'
      end
      if bits == 0_u64
        return Decoded.new(sign, "0", 1, 0)
      end
      exp2 = ((bits >> 52) & 0x7ff_u64).to_i32
      if exp2 == 0x7ff
        return Decoded.new(sign, "", 0, bits != 0x7ff0000000000000_u64 ? 2 : 1)
      end
      mantissa = bits & 0x000fffffffffffff_u64
      if exp2 == 0
        leading = mantissa.leading_zeros_count.to_i32
        mantissa <<= leading
        exp2 = -1074 - leading
      else
        mantissa = (mantissa << 11) | (1_u64 << 63)
        exp2 -= 1086
      end
      wanted = (round <= 0 || round >= 16) ? 18 : round + 3
      whole, exponent = fp2_convert10(mantissa, exp2, wanted)
      digits = whole.to_s.to_slice.dup
      count = digits.size
      decimal_point = count + exponent
      if round <= 0
        round = decimal_point - round
        if round == 0 && digits[0] >= '5'.ord
          round = 1
          digits = Bytes.new(count + 1) { |index| index == 0 ? '0'.ord.to_u8 : digits[index - 1] }
          count += 1
          decimal_point += 1
        end
      end
      if round > 0 && (round < count || count > max_round)
        round = max_round if round > max_round
        if round == 17
          if digits[15] == '9'.ord && digits[14] == '9'.ord
            jj = 14
            while jj > 0 && digits[jj - 1] == '9'.ord
              jj -= 1
            end
            v2 = if jj == 0
                   1_u64
                 else
                   acc = (digits[0] - 0x30_u8).to_u64
                   kk = 1
                   while kk < jj
                     acc = acc * 10_u64 + (digits[kk] - 0x30_u8).to_u64
                     kk += 1
                   end
                   acc + 1_u64
                 end
            if real == fp10_convert2(v2, (exponent + count - jj).to_i64)
              round = jj + 1
            end
          elsif decimal_point >= count || (digits[15] == '0'.ord && digits[14] == '0'.ord && digits[13] == '0'.ord)
            jj = 13
            while digits[jj - 1] == '0'.ord
              jj -= 1
            end
            v2 = (digits[0] - 0x30_u8).to_u64
            kk = 1
            while kk < jj
              v2 = v2 * 10_u64 + (digits[kk] - 0x30_u8).to_u64
              kk += 1
            end
            if real == fp10_convert2(v2, (exponent + count - jj).to_i64)
              round = jj + 1
            end
          end
        end
        carry_out = false
        if digits[round] >= '5'.ord
          position = round - 1
          loop do
            digits[position] += 1
            break if digits[position] <= '9'.ord
            digits[position] = '0'.ord.to_u8
            if position == 0
              carry_out = true
              break
            end
            position -= 1
          end
        end
        count = round
        if carry_out
          digits = Bytes.new(count + 1) { |index| index == 0 ? '1'.ord.to_u8 : digits[index - 1] }
          count += 1
          decimal_point += 1
        end
      end
      while count > 1 && digits[count - 1] == '0'.ord
        count -= 1
      end
      Decoded.new(sign, String.new(digits[0, count]), decimal_point, 0)
    end

    enum FloatFormat
      Fixed       # %f
      Exponential # %e
      Generic     # %g
    end

    # printf's %f, %e and %g conversions of SQLite's printf.c with
    # *precision* and the `!` / `#` flags, without width or other flags.
    def self.format_float(value : Float64, format : FloatFormat, precision : Int32, alternate_form_2 : Bool,
                          alternate_form : Bool = false) : String
      round = case format
              in .fixed? then -precision
              in .generic?
                precision = 1 if precision == 0
                precision
              in .exponential? then precision + 1
              end
      decoded = fp_decode(value, round, alternate_form_2 ? 20 : 16)
      return "NaN" if decoded.special == 2
      return decoded.sign == '-' ? "-Inf" : "Inf" if decoded.special == 1
      negative = decoded.sign == '-'
      if negative && alternate_form && format.fixed? && decoded.decimal_point <= round
        negative = false
      end
      exponent = decoded.decimal_point - 1
      use_exponent = format.exponential?
      if format.generic?
        precision -= 1
        trim_zeros = !alternate_form
        if exponent < -4 || exponent > precision
          use_exponent = true
        else
          precision -= exponent
        end
      else
        trim_zeros = alternate_form_2
      end
      digits = decoded.digits
      e2 = use_exponent ? 0 : decoded.decimal_point - 1
      with_point = precision > 0 || alternate_form || alternate_form_2
      String.build do |io|
        io << '-' if negative
        body = String::Builder.new
        index = 0
        if e2 < 0
          body << '0'
        else
          while e2 >= 0
            if index < digits.bytesize
              body << digits.byte_at(index).unsafe_chr
              index += 1
            else
              body << '0'
            end
            e2 -= 1
          end
        end
        body << '.' if with_point
        e2 += 1
        while e2 < 0 && precision > 0
          body << '0'
          precision -= 1
          e2 += 1
        end
        while precision > 0
          if index < digits.bytesize
            body << digits.byte_at(index).unsafe_chr
            index += 1
          else
            body << '0'
          end
          precision -= 1
        end
        text = body.to_s
        if trim_zeros && with_point
          text = text.rstrip('0')
          text = alternate_form_2 ? "#{text}0" : text.rchop if text.ends_with?('.')
        end
        io << text
        if use_exponent
          written = decoded.decimal_point - 1
          io << 'e' << (written < 0 ? '-' : '+')
          written = written.abs
          if written >= 100
            io << written // 100
            written %= 100
          end
          io << written // 10 << written % 10
        end
      end
    end
  end
end
