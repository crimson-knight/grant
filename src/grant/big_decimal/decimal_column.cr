require "../counters"
require "../strict_annotations"

# :nodoc:
# How an amount is added to a `BigDecimal` column: in memory for the record, and
# in one `UPDATE` for the row. Both reach the same decimal.
#
# 1. The new value is the exact sum, rounded to the declared `scale:` as an
#    assignment rounds it, half away from zero. Null counts as 0.
# 2. PostgreSQL and MySQL add decimals exactly, so they get the amount as it is.
# 3. SQLite keeps a whole decimal as an integer and adds those exactly.
# 4. SQLite keeps any other decimal as a REAL, right to 15 digits. Its sum is
#    rounded at the scale, or at the 15th digit counted from the first digit of
#    the larger number when that comes first. That gives the REAL of the exact
#    sum whenever both numbers end by that digit.
struct Grant::Counters::DecimalColumn
  # The decimals of the largest `ROUND` in SQLite. A smaller sum stays a REAL.
  SQLITE_ROUND_LIMIT = 30_u8

  # The most decimals a MySQL `DECIMAL` has.
  MYSQL_SCALE_LIMIT = 30_u8

  # *name* is the column's name and *scale* its declared `scale:`, from -1000 to
  # 1000 as in PostgreSQL, whose scale -2 rounds to hundreds. It is nil without one.
  def initialize(@name : String, @scale : Int16?)
  end

  # The value in memory after *amount* is added; the setter rounds it.
  # collar: none, Transactions#increment and #increment! alone call it; "#sum" in decimal_column_spec.cr covers its boundary
  def sum(stored : BigDecimal?, amount : Grant::Columns::Type | Number) : BigDecimal
    (stored || BigDecimal.new(0)) + exact(amount)
  end

  # The SQL of the new value of the *quoted* column, and the texts that its
  # placeholders bind. The first placeholder has the number *index*, at most
  # 65535, the last one of PostgreSQL and MySQL.
  # collar: none, __apply_counter_update alone calls it; "#assignment" in decimal_column_spec.cr covers its boundary
  def assignment(adapter : Grant::Adapter::Base, quoted : String, amount : Grant::Columns::Type | Number, index : UInt16) : {String, Array(String)}
    exact_amount = exact(amount)
    stored = "COALESCE(#{quoted}, 0)"
    return sqlite_assignment(stored, exact_amount, index) if adapter.sqlite?

    placeholder = adapter.parameter_placeholder(index.to_i32)
    placeholder = "CAST(#{placeholder} AS DECIMAL(65, #{MYSQL_SCALE_LIMIT}))" if adapter.mysql?
    {"#{stored} + #{placeholder}", [text(exact_amount)]}
  end

  @[TypeOnce]
  # collar: none, #assignment calls it; "#assignment" in decimal_column_spec.cr covers a half and its neighbors
  private def sqlite_assignment(stored : String, amount : BigDecimal, index : UInt16) : {String, Array(String)}
    lower, upper = neighbors(amount)
    if lower == upper
      added = "?#{index}"
      list_of_texts = [text(lower)]
    else
      # The sum ends in a half: away from zero is down below zero, else up.
      added = "CASE WHEN #{stored} + ?#{index} < 0 THEN ?#{index} ELSE ?#{index + 1} END"
      list_of_texts = [text(lower), text(upper)]
    end
    {sqlite_sum(stored, added), list_of_texts}
  end

  @[TypeOnce]
  # collar: none, #sqlite_assignment calls it; the walk in decimal_column_spec.cr runs its SQL
  private def sqlite_sum(stored : String, added : String) : String
    sum = "#{stored} + #{added}"
    # The decimals up to the 15th digit of the larger number.
    decimals = "14 - CAST(SUBSTR(PRINTF('%.14e', MAX(ABS(#{stored}), ABS(#{added}))), 18) AS INTEGER)"
    both_end_there = "ROUND(#{stored}, #{decimals}) = #{stored} AND ROUND(#{added}, #{decimals}) = #{added} + 0"
    scale = @scale
    if scale && scale <= SQLITE_ROUND_LIMIT
      rounded = "WHEN #{both_end_there} THEN ROUND(#{sum}, MIN(#{scale}, #{decimals})) ELSE ROUND(#{sum}, #{scale})"
    else
      rounded = "WHEN #{decimals} <= #{SQLITE_ROUND_LIMIT} AND #{both_end_there} THEN ROUND(#{sum}, #{decimals}) ELSE #{sum}"
    end
    "CASE WHEN TYPEOF(#{sum}) = 'integer' THEN #{sum} #{rounded} END"
  end

  # The two amounts with the column's scale that are nearest to *amount*, the
  # lower one first. They differ only when *amount* is halfway between them.
  @[TypeOnce]
  # collar: none, #sqlite_assignment calls it; "#assignment" in decimal_column_spec.cr covers a half and its neighbors
  private def neighbors(amount : BigDecimal) : {BigDecimal, BigDecimal}
    return {amount, amount} unless scale = @scale
    away = amount.round(scale, mode: :ties_away)
    toward = amount.round(scale, mode: :to_zero)
    return {away, away} unless amount - toward == away - amount
    away < toward ? {away, toward} : {toward, away}
  end

  # *amount* as a decimal: a float is the shortest decimal that names it.
  # collar: none, #sum and #assignment call it; "#sum" in decimal_column_spec.cr covers each kind of amount
  private def exact(amount : Grant::Columns::Type | Number) : BigDecimal
    if amount.is_a?(BigDecimal)
      amount
    elsif amount.is_a?(Int)
      BigDecimal.new(amount)
    elsif amount.is_a?(String)
      Grant::Converters::Decimal.parse(amount)
    elsif amount.is_a?(Grant::Decimal128) || (amount.is_a?(Float::Primitive) && amount.finite?)
      BigDecimal.new(amount.to_s)
    else
      raise ArgumentError.new("Cannot add #{amount.inspect} to the decimal column #{@name}")
    end
  end

  # A whole amount without a decimal point, so that SQLite adds it as an integer.
  @[TypeOnce]
  # collar: none, #assignment calls it; "#assignment" in decimal_column_spec.cr covers whole amounts
  private def text(amount : BigDecimal) : String
    amount.integer? ? amount.to_big_i.to_s : amount.to_s
  end
end

module Grant::Counters::ClassMethods
  # How amounts are added to *column* when it is a `BigDecimal` column that
  # Grant stores as a decimal, else nil.
  #
  # :nodoc:
  # collar: none, __apply_counter_update and #increment ask it; "the declaration of a column" in decimal_column_spec.cr reads each kind of column
  def __decimal_column(column : String) : Grant::Counters::DecimalColumn?
    {% for ivar in @type.instance_vars %}
      {% ann = ivar.annotation(Grant::Column) %}
      {% if ann && ann[:converter] && ann[:converter].stringify.gsub(/^::/, "") == "Grant::Converters::Decimal" %}
        return Grant::Counters::DecimalColumn.new(column, ({{ann[:scale]}}).try(&.to_i16)) if column == {{ivar.name.stringify}}
      {% end %}
    {% end %}
  end
end
