module Grant::SQLiteEngine::Query
  # The printf() SQL function and its other name, format(): printfFunc
  # (func.c) and `sqlite3_str_vappendf` (printf.c) of SQLite 3.55.0 in
  # SQLITE_PRINTF_SQLFUNC mode, where each conversion takes its value from
  # the next SQL argument. The output matches C byte for byte, including its
  # limits: a result that would pass SQLITE_LIMIT_LENGTH (1,000,000,000
  # bytes) raises "string or blob too big" (SQLITE_TOOBIG), as C's
  # `sqlite3_result_str` gives it.
  #
  # The forms C reserves for its own internal use or that only make sense in
  # C (the `!` flag and the `%n`, `%p`, `%r`, `%T` and `%S` conversions)
  # raise `UnsupportedSQL` naming the form. A format is scanned as C's parser
  # reads it before any output, so a refused form that C would reach refuses
  # the whole call, and one after a conversion C stops at (an unknown
  # letter) does not. See docs/decisions/0001-sqlite-engine-printf-and-format.md.
  module PrintfFunction
    # The conversions the engine refuses.
    REFUSED_CONVERSIONS = Bytes['n'.ord, 'p'.ord, 'r'.ord, 'T'.ord, 'S'.ord]

    # One `%` directive as C's flag loop reads it.
    private struct Directive
      getter? left_justify : Bool
      # '+', ' ' or 0 for no sign flag.
      getter sign_flag : UInt8
      getter? alternate_form : Bool
      getter? alternate_form_2 : Bool
      getter? zero_pad : Bool
      getter? thousands : Bool
      getter? width_from_argument : Bool
      getter? precision_from_argument : Bool
      # The fixed width, at most 2,147,483,647.
      getter width : UInt32
      # The fixed precision, at most 2,147,483,647; nil when none is given.
      getter precision : UInt32?
      # The conversion letter; 0 when the format ends inside the directive.
      getter conversion : UInt8
      # The index of the conversion letter in the format.
      getter conversion_index : UInt32

      def initialize(@left_justify : Bool, @sign_flag : UInt8, @alternate_form : Bool, @alternate_form_2 : Bool,
                     @zero_pad : Bool, @thousands : Bool, @width_from_argument : Bool, @precision_from_argument : Bool,
                     @width : UInt32, @precision : UInt32?, @conversion : UInt8, @conversion_index : UInt32)
      end

      # The `UnsupportedSQL` error for a refused form, naming *name*; nil
      # for a form the engine implements.
      def refusal(name : String) : UnsupportedSQL?
        return UnsupportedSQL.new("#{name}() flag !") if @alternate_form_2
        return unless REFUSED_CONVERSIONS.includes?(@conversion)
        UnsupportedSQL.new("#{name}() conversion %#{@conversion.unsafe_chr}")
      end

      # The most bytes this directive can add to the text or ask for as
      # scratch, whatever its argument is; nil when that depends on the
      # argument (a text, a `*`) or C stops here (an unknown letter).
      def static_bound : UInt64?
        return if @width_from_argument || @precision_from_argument
        width = @width.to_u64
        case @conversion
        when '%'.ord
          width + 1
        when 'd'.ord, 'i'.ord, 'u'.ord, 'x'.ord, 'X'.ord, 'o'.ord
          # Digits (at most 22), sign, prefix and separators, or the
          # zero-padded precision with its separators.
          precision = (@precision || 0_u32).to_u64
          width + precision + precision // 3 + 40
        when 'f'.ord, 'e'.ord, 'E'.ord, 'g'.ord, 'G'.ord
          # At most 1,000 digits before the point (a zero-padded infinity),
          # their separators, the precision (capped) and the exponent.
          precision = Math.min((@precision || 6_u32).to_u64, 100_000_000_u64)
          width + precision + 1_400
        end
      end

      # The flag loop of sqlite3_str_vappendf, from *start* (the byte after
      # the `%`). The `l` and `ll` length flags are read and have no effect.
      def self.read(format : Bytes, start : UInt32) : Directive
        left_justify = alternate_form = alternate_form_2 = zero_pad = thousands = false
        width_from_argument = precision_from_argument = false
        sign_flag = 0_u8
        width = 0_u32
        precision : UInt32? = nil
        position = start
        byte = byte_at(format, position)
        loop do
          done = false
          case byte
          when '-'.ord then left_justify = true
          when '+'.ord then sign_flag = '+'.ord.to_u8
          when ' '.ord then sign_flag = ' '.ord.to_u8
          when '#'.ord then alternate_form = true
          when '!'.ord then alternate_form_2 = true
          when '0'.ord then zero_pad = true
          when ','.ord then thousands = true
          when 'l'.ord
            position += 1
            byte = byte_at(format, position)
            if byte == 'l'.ord
              position += 1
              byte = byte_at(format, position)
            end
            done = true
          when '1'.ord..'9'.ord
            # The width wraps as C's unsigned arithmetic does, then keeps 31 bits.
            accumulated = (byte - '0'.ord).to_u32
            position += 1
            byte = byte_at(format, position)
            while byte >= '0'.ord && byte <= '9'.ord
              accumulated = accumulated &* 10 &+ (byte - '0'.ord)
              position += 1
              byte = byte_at(format, position)
            end
            width = accumulated & 0x7fffffff_u32
            if byte != '.'.ord && byte != 'l'.ord
              done = true
            else
              position -= 1
            end
          when '*'.ord
            width_from_argument = true
            following = byte_at(format, position + 1)
            if following != '.'.ord && following != 'l'.ord
              position += 1
              byte = byte_at(format, position)
              done = true
            end
          when '.'.ord
            position += 1
            byte = byte_at(format, position)
            if byte == '*'.ord
              precision_from_argument = true
              position += 1
              byte = byte_at(format, position)
            else
              accumulated = 0_u32
              while byte >= '0'.ord && byte <= '9'.ord
                accumulated = accumulated &* 10 &+ (byte - '0'.ord)
                position += 1
                byte = byte_at(format, position)
              end
              precision = accumulated & 0x7fffffff_u32
            end
            if byte == 'l'.ord
              position -= 1
            else
              done = true
            end
          else
            done = true
          end
          break if done
          position += 1
          byte = byte_at(format, position)
          break if byte == 0
        end
        new(left_justify, sign_flag, alternate_form, alternate_form_2, zero_pad, thousands,
          width_from_argument, precision_from_argument, width, precision, byte, position)
      end

      # The byte at *index*, or 0 past the end, as C reads its terminator.
      @[AlwaysInline]
      private def self.byte_at(format : Bytes, index : UInt32) : UInt8
        index < format.size ? format.unsafe_fetch(index) : 0_u8
      end
    end

    # SQLITE_LIMIT_LENGTH, the most text a call may give.
    DEFAULT_LIMIT = Limits::MAX_VALUE_BYTES.to_u32

    # printfFunc: NULL without a format or with a NULL one; otherwise the
    # formatted text. *name* is the name the call used, for the refusal
    # message. Raises `UnsupportedSQL` at the first refused form the format
    # reaches while the text is still whole, and "string or blob too big"
    # when the text or a scratch buffer would pass *limit* (mxAlloc).
    def self.format_arguments(arguments : Array(Value), name : String, limit : UInt32 = DEFAULT_LIMIT) : Value
      return if arguments.empty?
      format = RenderFormatWithArguments.c_text(arguments[0])
      return unless format
      RenderFormatWithArguments.new(format, arguments, name, limit).perform
    end

    # The check a literal format gets at prepare: raises `UnsupportedSQL`
    # naming the first refused form in *format* (the text up to its first
    # zero byte) that C reaches whatever the arguments are. The scan ends,
    # leaving the decision to the call, at the first conversion where C
    # might stop or drop the text first: an unknown letter, a `*`, a text
    # conversion, or numbers that could add up to *limit* bytes.
    def self.refuse_unsupported_forms(format : Bytes, name : String, limit : UInt32 = DEFAULT_LIMIT) : Nil
      cut = format.index(0_u8)
      format = format[0, cut] if cut
      position = 0_u32
      # The most bytes the text can hold before the current directive.
      bound = 0_u64
      while position < format.size
        if format[position] != '%'.ord
          position += 1
          bound += 1
          next
        end
        return if position + 1 >= format.size
        directive = Directive.read(format, position + 1)
        refusal = directive.refusal(name)
        raise refusal if refusal
        return unless addition = directive.static_bound
        bound += addition
        return if bound + 1 > limit
        position = directive.conversion_index + 1
      end
    end

    # sqlite3_str (StrAccum) as printfFunc sets it up: no initial buffer and
    # SQLITE_LIMIT_LENGTH as the most it may allocate. Tracks the size C has
    # allocated (sqlite3DbMallocSize of the 8-byte-aligned request), since
    # that decides when the text is too big. After an error the text is
    # gone and every later append is ignored.
    private class TextAccumulator
      # nChar: bytes written, below the limit.
      getter size : UInt32 = 0_u32
      # nAlloc: bytes allocated, at most the limit.
      getter allocated : UInt32 = 0_u32
      getter? failed : Bool = false
      @buffer : Pointer(UInt8) = Pointer(UInt8).null

      # *limit* is mxAlloc, SQLITE_LIMIT_LENGTH.
      def initialize(@limit : UInt32)
      end

      # sqlite3StrAccumEnlarge: room for *count* more bytes; false (and the
      # text dropped) when that would pass the limit.
      def enlarge(count : UInt64) : Bool
        return false if @failed
        wanted = @size.to_u64 + count + 1
        wanted += @size if wanted + @size <= @limit
        if wanted > @limit
          fail
          return false
        end
        allocation = TextAccumulator.allocation_size(wanted)
        @buffer = @buffer.null? ? Pointer(UInt8).malloc(allocation) : @buffer.realloc(allocation)
        @allocated = allocation.to_u32
        true
      end

      # sqlite3_str_append.
      def append(bytes : Bytes) : Nil
        count = bytes.size.to_u64
        return if @size.to_u64 + count >= @allocated && !enlarge(count)
        return if count == 0
        (@buffer + @size).copy_from(bytes.to_unsafe, count)
        @size += count
      end

      # sqlite3_str_appendchar for one byte.
      def append_byte(byte : UInt8) : Nil
        return if @size.to_u64 + 1 >= @allocated && !enlarge(1_u64)
        @buffer[@size] = byte
        @size += 1
      end

      # sqlite3_str_appendchar: *count* copies of *byte*.
      def append_repeated(byte : UInt8, count : UInt64) : Nil
        return if @size.to_u64 + count >= @allocated && !enlarge(count)
        Slice.new(@buffer + @size, count).fill(byte)
        @size += count
      end

      # Reserves *count* writable bytes at the end of the accumulator for
      # direct rendering (used by float conversions). Returns nil and marks
      # the accumulator failed if enlarging would pass the limit.
      def reserve_writable(count : UInt64) : Bytes?
        return if @failed
        if @size.to_u64 + count >= @allocated && !enlarge(count)
          return
        end
        Slice.new(@buffer + @size, count)
      end

      # Commits *count* bytes written into the slice returned by
      # `reserve_writable`.
      def advance(count : UInt64) : Nil
        @size += count
      end

      # Moves *length* bytes at *start* right by *spaces* bytes and fills
      # the gap with ASCII spaces (for right-justified %j/%J).
      def shift_right(start : UInt32, length : Int64, spaces : Int64) : Nil
        Slice.new(@buffer + start, length).move_to(Slice.new(@buffer + start + spaces, length))
        Slice.new(@buffer + start, spaces).fill(' '.ord.to_u8)
      end

      # Appends the last *count* bytes again (the doubling copy of %c).
      def append_tail(count : UInt64) : Nil
        enlarge(count) if @size.to_u64 + count >= @allocated
        return if @failed
        append(Slice.new(@buffer + @size - count, count))
      end

      # sqlite3DbMallocSize of a request for *wanted* bytes as the Linux
      # reference build reports it: SQLite rounds every request to 8 bytes
      # and records that size itself. (On macOS it asks malloc_size, which
      # depends on what the process freed before, so the macOS build's
      # answer near the limit cannot be predicted; see decision 0001.)
      def self.allocation_size(wanted : UInt64) : UInt64
        (wanted + 7) & ~7_u64
      end

      # printfTempBuf's check: whether a scratch buffer of *count* bytes is
      # allowed. Drops the text when it is not.
      def scratch_allowed?(count : UInt64) : Bool
        return false if @failed
        if count > @allocated && count > @limit
          fail
          return false
        end
        true
      end

      # sqlite3_result_str as printfFunc returns it: raises SQLITE_TOOBIG
      # after an error or when the text passed the limit; empty string when
      # nothing was appended.
      def result : Value
        raise SQLError.new("string or blob too big", SQLError::TOO_BIG) if @failed || @size > @limit
        return "" if @size == 0 || @buffer.null?
        String.new(Slice.new(@buffer, @size))
      end

      private def fail : Nil
        @failed = true
        @size = 0_u32
        @allocated = 0_u32
        @buffer = Pointer(UInt8).null
      end
    end

    # The conversion loop of sqlite3_str_vappendf for one call.
    private class RenderFormatWithArguments
      # SQLITE_PRINT_BUF_SIZE (etBUFSIZE).
      BUFFER_SIZE = 70_i64
      # SQLITE_FP_PRECISION_LIMIT.
      FLOAT_PRECISION_LIMIT = 100_000_000_i64
      LOWER_DIGITS          = "0123456789abcdef".to_slice
      UPPER_DIGITS          = "0123456789ABCDEF".to_slice
      JSON_CONTROL_ESCAPES  = "btn?fr".to_slice

      # The next argument to read (argument 0 is the format).
      @used : UInt32 = 1_u32

      # sqlite3_value_text as a C string: the text up to its first zero byte;
      # nil for NULL.
      def self.c_text(value : Value) : Bytes?
        bytes = case value
                when Nil    then return
                when Bytes  then value
                when String then value.to_slice
                else             ValueSemantics.text_of_number(value).to_slice
                end
        cut = bytes.index(0_u8)
        cut ? bytes[0, cut] : bytes
      end

      def initialize(@format : Bytes, @arguments : Array(Value), @name : String, limit : UInt32)
        @output = TextAccumulator.new(limit)
      end

      def perform : Value
        position = 0_u32
        while position < @format.size
          byte = @format[position]
          if byte != '%'.ord
            start = position
            while position < @format.size && @format[position] != '%'.ord
              position += 1
            end
            @output.append(@format[start, position - start])
            break if position >= @format.size
          end
          if position + 1 >= @format.size
            @output.append("%".to_slice)
            break
          end
          directive = Directive.read(@format, position + 1)
          # Reached with the text whole: the engine refuses. (After a step
          # past the limit the loop has already broken out to raise
          # SQLITE_TOOBIG.)
          if refusal = directive.refusal(@name)
            raise refusal
          end
          break unless convert(directive)
          # After a failed step C keeps reading the format, but its result
          # is SQLITE_TOOBIG whatever follows, a refused form included.
          break if @output.failed?
          position = directive.conversion_index + 1
        end
        @output.result
      end

      # getIntArg: 0 once the arguments run out.
      private def integer_argument : Int64
        return 0_i64 if @used >= @arguments.size
        value = @arguments[@used]
        @used += 1
        ValueSemantics.integer_value(value)
      end

      # getDoubleArg.
      private def real_argument : Float64
        return 0.0 if @used >= @arguments.size
        value = @arguments[@used]
        @used += 1
        ValueSemantics.real_value(value)
      end

      # getTextArg: nil once the arguments run out or for NULL.
      private def text_argument : Bytes?
        return if @used >= @arguments.size
        value = @arguments[@used]
        @used += 1
        RenderFormatWithArguments.c_text(value)
      end

      # One directive; false where C stops formatting (an unknown
      # conversion, or a scratch buffer past the limit).
      private def convert(directive : Directive) : Bool
        left_justify = directive.left_justify?
        width = directive.width.to_i64
        if directive.width_from_argument?
          given = integer_argument.to_i32!.to_i64
          if given < 0
            left_justify = true
            given = given >= -2147483647 ? -given : 0_i64
          end
          width = given
        end
        precision = directive.precision.try(&.to_i64) || -1_i64
        if directive.precision_from_argument?
          given = integer_argument.to_i32!.to_i64
          given = given >= -2147483647 ? -given : -1_i64 if given < 0
          precision = given
        end
        case directive.conversion
        when 'd'.ord, 'i'.ord, 'u'.ord, 'x'.ord, 'X'.ord, 'o'.ord
          field = integer_field(directive, width, precision)
          return false unless field
          emit(field, width, left_justify)
        when 'f'.ord, 'e'.ord, 'E'.ord, 'g'.ord, 'G'.ord
          return real_field(directive, width, precision, left_justify)
        when '%'.ord
          emit("%".to_slice, width, left_justify)
        when 'c'.ord
          character(directive, width, precision, left_justify)
        when 's'.ord, 'z'.ord
          text = text_argument || Bytes.empty
          length = precision >= 0 ? Math.min(precision, text.size.to_i64) : text.size.to_i64
          emit(text[0, length], width, left_justify)
        when 'j'.ord, 'J'.ord
          json_escaped(directive, width, precision, left_justify)
        when 'q'.ord, 'Q'.ord, 'w'.ord
          field = escaped_field(directive, precision)
          return false unless field
          emit(field, width, left_justify)
        else
          return false
        end
        true
      end

      # The output step after the switch: the field, padded with spaces to
      # *width* bytes.
      private def emit(field : Bytes, width : Int64, left_justify : Bool) : Nil
        padding = width - field.size
        if padding > 0
          @output.append_repeated(' '.ord.to_u8, padding.to_u64) unless left_justify
          @output.append(field)
          @output.append_repeated(' '.ord.to_u8, padding.to_u64) if left_justify
        else
          @output.append(field)
        end
      end

      # etDECIMAL and etRADIX.
      private def integer_field(directive : Directive, width : Int64, precision : Int64) : Bytes?
        conversion = directive.conversion
        decimal = conversion == 'd'.ord || conversion == 'i'.ord || conversion == 'u'.ord
        thousands = decimal && directive.thousands?
        alternate_form = directive.alternate_form?
        value = integer_argument
        prefix = 0_u8
        if conversion == 'd'.ord || conversion == 'i'.ord
          if value < 0
            magnitude = 0_u64 &- value.to_u64!
            prefix = '-'.ord.to_u8
          else
            magnitude = value.to_u64
            prefix = directive.sign_flag
          end
        else
          magnitude = value.to_u64!
        end
        alternate_form = false if magnitude == 0
        has_prefix = prefix != 0 ? 1_i64 : 0_i64
        if directive.zero_pad?
          if alternate_form
            prefix_size = case conversion
                          when 'x'.ord, 'X'.ord then 2_i64
                          when 'o'.ord          then 1_i64
                          else                       0_i64
                          end
            width -= prefix_size
          end
          precision = width - has_prefix if precision < width - has_prefix
        end
        if precision < BUFFER_SIZE - 10 - BUFFER_SIZE // 3
          size = BUFFER_SIZE
        else
          size = precision + 10
          size += precision // 3 if thousands
          return unless @output.scratch_allowed?(size.to_u64)
        end
        buffer = Bytes.new(size)
        cursor = size - 1
        base = case conversion
               when 'x'.ord, 'X'.ord then 16_u64
               when 'o'.ord          then 8_u64
               else                       10_u64
               end
        digits = conversion == 'X'.ord ? UPPER_DIGITS : LOWER_DIGITS
        loop do
          cursor -= 1
          buffer[cursor] = digits[magnitude % base]
          magnitude //= base
          break if magnitude == 0
        end
        length = size - 1 - cursor
        while precision > length
          cursor -= 1
          buffer[cursor] = '0'.ord.to_u8
          length += 1
        end
        if thousands
          commas = (length - 1) // 3
          group = (length - 1) % 3 + 1
          cursor -= commas
          index = 0_i64
          while commas > 0
            buffer[cursor + index] = buffer[cursor + index + commas]
            group -= 1
            if group == 0
              index += 1
              buffer[cursor + index] = ','.ord.to_u8
              commas -= 1
              group = 3
            end
            index += 1
          end
        end
        if prefix != 0
          cursor -= 1
          buffer[cursor] = prefix
        end
        if alternate_form
          alternate_prefix = case conversion
                             when 'x'.ord then "0x"
                             when 'X'.ord then "0X"
                             when 'o'.ord then "0"
                             else              ""
                             end
          alternate_prefix.to_slice.reverse_each do |character|
            cursor -= 1
            buffer[cursor] = character
          end
        end
        buffer[cursor, size - 1 - cursor]
      end

      # etFLOAT, etEXP and etGENERIC. Renders directly into `@output` as C
      # 3.55.0 does (returning false on limit overflow).
      private def real_field(directive : Directive, width : Int64, precision : Int64, left_justify : Bool) : Bool
        conversion = directive.conversion
        alternate_form = directive.alternate_form?
        zero_pad = directive.zero_pad?
        sign_flag = directive.sign_flag
        real = real_argument
        precision = 6_i64 if precision < 0
        precision = FLOAT_PRECISION_LIMIT if precision > FLOAT_PRECISION_LIMIT
        kind = case conversion
               when 'f'.ord then NumericText::FloatFormat::Fixed
               when 'g'.ord, 'G'.ord
                 NumericText::FloatFormat::Generic
               else
                 NumericText::FloatFormat::Exponential
               end
        exponent_letter = conversion == 'E'.ord || conversion == 'G'.ord ? 'E'.ord.to_u8 : 'e'.ord.to_u8
        round = case kind
                in .fixed? then -precision
                in .generic?
                  precision = 1_i64 if precision == 0
                  precision
                in .exponential? then precision + 1
                end
        decoded = NumericText.fp_decode(real, round.to_i32, 16)
        digits = decoded.digits.to_slice
        decimal_point = decoded.decimal_point.to_i64
        if decoded.special == 2
          emit((zero_pad ? "null" : "NaN").to_slice, width, left_justify)
          return true
        elsif decoded.special == 1
          if zero_pad
            # C writes infinity zero-padded as 9 followed by 999 zeros.
            digits = "9".to_slice
            decimal_point = 1000_i64
          else
            special = if decoded.sign == '-'
                        "-Inf".to_slice
                      elsif sign_flag != 0
                        Bytes[sign_flag, 'I'.ord, 'n'.ord, 'f'.ord]
                      else
                        "Inf".to_slice
                      end
            emit(special, width, left_justify)
            return true
          end
        end
        if decoded.sign == '-'
          prefix = alternate_form && sign_flag == 0 && kind.fixed? && decimal_point <= round ? 0_u8 : '-'.ord.to_u8
        else
          prefix = sign_flag
        end
        exponent = decimal_point - 1
        if kind.generic?
          precision -= 1
          trim_zeros = !alternate_form
          if exponent < -4 || exponent > precision
            kind = NumericText::FloatFormat::Exponential
          else
            precision -= exponent
            kind = NumericText::FloatFormat::Fixed
          end
        else
          trim_zeros = false
        end
        e2 = kind.exponential? ? 0_i64 : decimal_point - 1
        needed = Math.max(e2, 0_i64) + precision + width + 10
        needed += (e2 + 2) // 3 if directive.thousands? && e2 > 0
        buffer = @output.reserve_writable(needed.to_u64)
        return false unless buffer
        cursor = 0_i64
        with_point = precision > 0 || alternate_form
        if prefix != 0
          buffer[cursor] = prefix
          cursor += 1
        end
        index = 0
        if e2 < 0
          buffer[cursor] = '0'.ord.to_u8
          cursor += 1
        else
          while e2 >= 0
            buffer[cursor] = index < digits.size ? digits[index] : '0'.ord.to_u8
            index += 1 if index < digits.size
            cursor += 1
            if directive.thousands? && e2 % 3 == 0 && e2 > 1
              buffer[cursor] = ','.ord.to_u8
              cursor += 1
            end
            e2 -= 1
          end
        end
        if with_point
          buffer[cursor] = '.'.ord.to_u8
          cursor += 1
        end
        e2 += 1
        while e2 < 0 && precision > 0
          buffer[cursor] = '0'.ord.to_u8
          cursor += 1
          precision -= 1
          e2 += 1
        end
        if precision > 0
          remaining = Math.min(precision, (digits.size - index).to_i64)
          if remaining > 0
            buffer[cursor, remaining].copy_from(digits[index, remaining])
            cursor += remaining
          end
          unless trim_zeros
            zeros = precision - Math.max(remaining, 0_i64)
            buffer[cursor, zeros].fill('0'.ord.to_u8)
            cursor += zeros
          end
        end
        if trim_zeros && with_point
          while buffer[cursor - 1] == '0'.ord
            cursor -= 1
          end
          cursor -= 1 if buffer[cursor - 1] == '.'.ord
        end
        if kind.exponential?
          written = decimal_point - 1
          buffer[cursor] = exponent_letter
          buffer[cursor + 1] = written < 0 ? '-'.ord.to_u8 : '+'.ord.to_u8
          cursor += 2
          written = written.abs
          if written >= 100
            buffer[cursor] = (written // 100 + '0'.ord).to_u8
            cursor += 1
            written %= 100
          end
          buffer[cursor] = (written // 10 + '0'.ord).to_u8
          buffer[cursor + 1] = (written % 10 + '0'.ord).to_u8
          cursor += 2
        end
        length = cursor
        if length < width
          padding = width - length
          if left_justify
            buffer[length, padding].fill(' '.ord.to_u8)
          elsif !zero_pad
            buffer[0, length].move_to(buffer[padding, length])
            buffer[0, padding].fill(' '.ord.to_u8)
          else
            adjust = prefix != 0 ? 1_i64 : 0_i64
            buffer[adjust, length - adjust].move_to(buffer[padding + adjust, length - adjust])
            buffer[adjust, padding].fill('0'.ord.to_u8)
          end
          length = width
        end
        @output.advance(length.to_u64)
        true
      end

      # etESCAPE_j (%j: JSON string without quotes; NULL -> empty) and
      # etESCAPE_J (%J: JSON string with quotes; NULL -> null).
      private def json_escaped(directive : Directive, width : Int64, precision : Int64, left_justify : Bool) : Nil
        quoted = directive.conversion == 'J'.ord
        text = text_argument
        start = @output.size
        if text.nil?
          @output.append("null".to_slice) if quoted
        else
          @output.append_byte('"'.ord.to_u8) if quoted
          limit = precision < 0 ? 0x7fffffff_i64 : precision
          limit = text.size.to_i64 if text.size < limit
          copied = 0_i64
          index = 0_i64
          while index < limit
            byte = text.unsafe_fetch(index)
            if byte <= 0x1f_u8 || byte == '"'.ord || byte == '\\'.ord
              @output.append(text[copied, index - copied]) if copied < index
              copied = index + 1
              @output.append_byte('\\'.ord.to_u8)
              if byte > 0x1f_u8
                @output.append_byte(byte)
              elsif ((1_u32 << byte) & 0x3700_u32) != 0
                @output.append_byte(JSON_CONTROL_ESCAPES.unsafe_fetch(byte - 8))
              else
                @output.append("u00".to_slice)
                @output.append_byte(LOWER_DIGITS.unsafe_fetch(byte >> 4))
                @output.append_byte(LOWER_DIGITS.unsafe_fetch(byte & 0x0f_u8))
              end
            end
            index += 1
          end
          @output.append(text[copied, index - copied]) if copied < index
          @output.append_byte('"'.ord.to_u8) if quoted
        end
        if width > 0 && !@output.failed?
          written = @output.size.to_i64 - start.to_i64
          if width > written
            spaces = width - written
            @output.append_repeated(' '.ord.to_u8, spaces.to_u64)
            if !left_justify && written > 0 && !@output.failed?
              @output.shift_right(start, written, spaces)
            end
          end
        end
      end

      # etCHARX: the first character of the argument's text, *precision*
      # times. An empty or NULL argument gives a zero byte.
      private def character(directive : Directive, width : Int64, precision : Int64, left_justify : Bool) : Nil
        text = text_argument
        bytes = Bytes.new(4)
        length = 1
        if text && !text.empty?
          bytes[0] = text[0]
          if text[0] & 0xc0 == 0xc0
            while length < 4 && length < text.size && text[length] & 0xc0 == 0x80
              bytes[length] = text[length]
              length += 1
            end
          end
        end
        field = bytes[0, length]
        if precision > 1
          prior = 1_i64
          width -= precision - 1
          if width > 1 && !left_justify
            @output.append_repeated(' '.ord.to_u8, (width - 1).to_u64)
            width = 0_i64
          end
          @output.append(field)
          precision -= 1
          while precision > 1
            prior = precision - 1 if prior > precision - 1
            copy = length * prior
            @output.append_tail(copy.to_u64)
            break if @output.failed?
            precision -= prior
            prior *= 2
          end
        end
        # The `!` behavior C turns on for %c: the width counts characters.
        field.each { |byte| width += 1 if byte & 0xc0 == 0x80 } if width > 0
        emit(field, width, left_justify)
      end

      # etESCAPE_q, etESCAPE_Q and etESCAPE_w.
      private def escaped_field(directive : Directive, precision : Int64) : Bytes?
        conversion = directive.conversion
        text = text_argument
        need_quote = 0
        if text
          need_quote = 1 if conversion == 'Q'.ord
        else
          text = (conversion == 'Q'.ord ? "NULL" : "(NULL)").to_slice
        end
        quote = conversion == 'w'.ord ? '"'.ord.to_u8 : '\''.ord.to_u8
        alternate_form = conversion == 'w'.ord ? false : directive.alternate_form?
        remaining = precision
        taken = 0_i64
        extra = 0_i64
        while remaining != 0 && taken < text.size
          extra += 1 if text[taken] == quote
          taken += 1
          remaining -= 1
        end
        if alternate_form
          backslashes = 0_i64
          controls = 0_i64
          text[0, taken].each do |byte|
            if byte == '\\'.ord
              backslashes += 1
            elsif byte <= 0x1f
              controls += 1
            end
          end
          if controls > 0 || conversion == 'q'.ord
            extra += backslashes + 5 * controls
            if conversion == 'Q'.ord
              extra += 10
              need_quote = 2
            end
          else
            alternate_form = false
          end
        end
        size = extra + taken + 3
        return if size > BUFFER_SIZE && !@output.scratch_allowed?(size.to_u64)
        io = IO::Memory.new(size)
        if need_quote == 2
          io << "unistr('"
        elsif need_quote == 1
          io.write_byte('\''.ord.to_u8)
        end
        text[0, taken].each do |byte|
          if alternate_form && byte != quote && byte != '\\'.ord && byte <= 0x1f
            io << "\\u00" << (byte >= 0x10 ? '1' : '0') << LOWER_DIGITS[byte & 0xf].unsafe_chr
            next
          end
          io.write_byte(byte)
          io.write_byte(byte) if byte == quote || (alternate_form && byte == '\\'.ord)
        end
        if need_quote > 0
          io.write_byte('\''.ord.to_u8)
          io.write_byte(')'.ord.to_u8) if need_quote == 2
        end
        io.to_slice
      end
    end
  end
end
