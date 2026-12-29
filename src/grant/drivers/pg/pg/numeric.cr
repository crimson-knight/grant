module Grant::PG
  # The Postgres numeric type has arbitrary precision, and can be NaN, "not a
  # number".
  #
  # The default version of `Numeric` in this driver only has `#to_f` which
  # provides approximate conversion. To get true arbitrary precision, there is
  # an optional extension `pg_ext/big_rational`, however LibGMP must be
  # installed.
  struct Numeric
    # :nodoc:
    enum Sign
      Pos =  0x0000
      Neg =  0x4000
      Nan = -0x4000
    end

    # The size of `#digits`. PostgreSQL's largest numeric takes 36,864.
    getter ndigits : UInt16

    # location of decimal point in digits array
    # can be negative for small numbers such as 0.0000001
    getter weight : Int16

    # positive, negative, or nan
    getter sign : Sign

    # number of decimal point digits shown
    # 1.10 is and 1.100 would only differ here
    getter dscale : Int16

    # array of numbers from 0-10,000 representing the numeric
    # (not an array of individual digits!)
    getter digits : Array(Int16)

    def initialize(@ndigits : UInt16, @weight : Int16, sign, @dscale : Int16, @digits : Array(Int16))
      @sign = Sign.from_value(sign)
    end

    # Returns `true` if the numeric is not a number.
    def nan?
      sign == Sign::Nan
    end

    # Returns `true` if the numeric is negative.
    def neg?
      sign == Sign::Neg
    end

    # The same as `#to_f64`.
    def to_f : Float64
      to_f64
    end

    # The `Float64` nearest to the numeric. A value too large for a `Float64`
    # is infinity and one too small is zero, each with the numeric's sign. Only
    # NaN gives NaN.
    #
    # A `Float64` holds 15 to 17 significant digits. For every digit, require
    # the optional big_rational support and use `#to_big_r`.
    def to_f64 : Float64
      return Float64::NAN if nan?

      # All digits as one whole number with a power of ten, which the parser
      # rounds once. Arithmetic in Float64 rounds at each step and leaves the
      # range of the type on a long numeric.
      text = String.build(digits.size * 4 + 8) do |io|
        io << '0'
        digits.each do |group|
          io << '0' if group < 1000
          io << '0' if group < 100
          io << '0' if group < 10
          io << group
        end
        io << 'e' << 4 * (weight.to_i32 + 1 - digits.size)
      end
      # The parser answers nil past either end of the range.
      magnitude = text.to_f64? || (weight < 0 ? 0.0 : Float64::INFINITY)
      neg? ? -magnitude : magnitude
    end

    def inspect(io : IO)
      to_s(io)
    end

    def to_s(io : IO)
      if ndigits == 0
        if nan?
          io << "NaN"
        else
          io << '0'
          if dscale > 0
            io << '.'
            dscale.times { io << '0' }
          end
        end

        return
      end

      io << '-' if neg?

      pos = 0

      if weight >= 0
        io << digits[0].to_s
        pos += 1
        (1..weight).each do |idx|
          pos += 1
          str = digits[idx]?.to_s
          (4 - str.size).times { io << '0' }
          io << str
        end
      end

      return if dscale <= 0

      io << '0' if weight < 0
      io << '.'

      count = 0
      (-1 - weight).times do
        io << "0000"
        count += 4
      end

      # A group is four digits. Only the last one can reach past the scale, so
      # it is cut there; the zeros the server left out are added after it.
      (pos...ndigits).each do |idx|
        str = digits[idx].to_s.rjust(4, '0')[0, (dscale - count).clamp(0, 4)]
        io << str
        count += str.size
      end

      (dscale - count).times { io << '0' }
    end
  end
end
