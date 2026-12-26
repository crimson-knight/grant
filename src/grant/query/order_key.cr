require "../strict_annotations"

# :nodoc:
# Reads the ORDER BY values that a merge of several result sets compares.
#
# A model or a plain `pluck` reads a column by its declared type. A merge has
# only the result set, so a decimal needs care here: PostgreSQL hands NUMERIC
# over as `Grant::PG::Numeric`, and the MySQL driver rounds DECIMAL to a
# `Float64`. Both adapters add `read_with_exact_decimal` to their result sets,
# which keeps every digit and compares as a number.
module Grant::Query::OrderKey
  {% if Grant::BIG_DECIMAL_SUPPORT %}
    alias ExactDecimal = ::BigDecimal
  {% else %}
    alias ExactDecimal = Grant::Decimal128
  {% end %}

  # Raised for an ORDER BY value that cannot be compared outside its database.
  class UnsupportedValueError < Grant::ErrorBase
  end

  # The next column of *result* as a value the merge can compare.
  # collar: none, only the merging executors call it; order_key_spec.cr (reading the key of a row) covers it with both limits.
  def self.read(result : ::DB::ResultSet) : Grant::Columns::Type
    value = result.responds_to?(:read_with_exact_decimal) ? result.read_with_exact_decimal : result.read
    return value if value.is_a?(Grant::Columns::Type)
    raise UnsupportedValueError.new("Cannot merge rows ordered by a #{value.class} value; order by a number, text, time, boolean or UUID column")
  end

  {% if Grant::BIG_DECIMAL_SUPPORT %}
    # The exact number written as *text* by a NUMERIC or DECIMAL column. NaN
    # raises.
    @[TypeOnce]
    def self.decimal(text : String) : ExactDecimal
      ::BigDecimal.new(text)
    rescue InvalidBigDecimalException
      raise UnsupportedValueError.new("Cannot merge rows ordered by the decimal #{text}")
    end
  {% else %}
    # The exact number written as *text* by a NUMERIC or DECIMAL column. NaN
    # and a number past 38 digits raise.
    @[TypeOnce]
    def self.decimal(text : String) : ExactDecimal
      Grant::Decimal128.parse?(text) || raise UnsupportedValueError.new("Cannot merge rows ordered by the decimal #{text}; without `require \"big\"` before Grant it holds up to 38 digits")
    end
  {% end %}
end
