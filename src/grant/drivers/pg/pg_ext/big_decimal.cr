require "big"

module Grant::PG
  struct Numeric
    # Returns a BigDecimal representation of the numeric. This retains all
    # precision, but requires LibGMP installed.
    def to_big_d
      return BigDecimal.new(0, 0) if nan? || ndigits == 0

      ten_k = BigInt.new(10_000)
      num = digits.reduce(BigInt.new(0)) { |a, i| a*ten_k + BigInt.new(i) }
      exponent = ndigits.to_i32 - 1 - weight
      # Groups of zeros at the end are not sent, so the point of a whole number
      # can lie past the last group.
      quot = exponent < 0 ? BigDecimal.new(num * ten_k**(-exponent), 0) : BigDecimal.new(num, 4 * exponent)
      neg? ? -quot : quot
    end
  end

  class ResultSet
    def read(t : BigDecimal.class)
      read(PG::Numeric).to_big_d
    end

    def read(t : BigDecimal?.class)
      read(PG::Numeric?).try &.to_big_d
    end
  end
end
