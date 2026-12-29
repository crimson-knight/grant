require "../counters"
require "../strict_annotations"

# :nodoc:
# A BigDecimal column whose database can honor its declared scale.
struct Grant::Counters::DecimalColumn
  SQLITE_SCALE   =   15_u16
  MYSQL_SCALE    =   30_u16
  POSTGRES_SCALE = 1000_u16

  # Stores a scale checked against the adapter before narrowing.
  def initialize(@scale : UInt16, @sqlite : Bool)
  end

  # Converts a supported amount before the record or the row changes.
  # collar: none, the record and the statement call it. decimal_amounts_spec.cr checks every bind family.
  def self.amount(column : String, value : Grant::Columns::Type | Number) : BigDecimal
    if value.is_a?(BigDecimal)
      value
    elsif value.is_a?(Int)
      BigDecimal.new(value)
    elsif value.is_a?(String)
      Grant::Converters::Decimal.parse(value)
    elsif value.is_a?(Float::Primitive) && value.finite?
      BigDecimal.new(value.to_s)
    else
      raise ArgumentError.new("Cannot add #{value.inspect} to the decimal column #{column}")
    end
  end

  # Checks the rounded magnitude but retains every digit for the addition.
  # collar: none, the record and the statement call it. decimal_column_spec.cr checks both signed endpoints and precision.
  def checked(amount : BigDecimal) : BigDecimal
    return amount unless @sqlite
    limit_value = rounded(amount)
    if limit_value.zero? || limit_value.integer?
      text = limit_value.to_big_i.to_s
      return amount if text.to_i64?
    else
      return amount if limit_value.value.abs.to_s.rstrip('0').size <= 15
      text = limit_value.to_s
    end
    raise ArgumentError.new("SQLite amount #{text} must fit Int64 or have at most 15 significant digits with a fraction")
  end

  # Rounds the combined value the same way as a column setter.
  def rounded(value : BigDecimal) : BigDecimal
    value.round(@scale.to_i32, mode: :ties_away)
  end

  # Builds an expression for a decimal text bind. SQLite uses decimal
  # arithmetic inside the atomic UPDATE, including on rows written by raw SQL.
  # collar: none, __apply_counter_update calls it. decimal_counters_spec.cr checks mixed binds with touch.
  def assignment(quoted : String, placeholder : String) : String
    stored = "COALESCE(#{quoted}, 0)"
    @sqlite ? "grant_decimal_add(#{stored}, #{placeholder}, #{@scale})" : "#{stored} + #{placeholder}"
  end

  alias SQLiteValue = (Int64 | Float64 | String | Bytes)?

  # Adds inside either SQLite engine. Return whole values as integers so the
  # last bits survive beyond the range of consecutive Float64 integers.
  # collar: none, the SQLite connection registers it. The .sqlite_sum examples cover both scale limits and missing arguments.
  def self.sqlite_sum(stored : SQLiteValue, delta : SQLiteValue, scale : SQLiteValue) : Int64 | Float64
    unless scale.is_a?(Int64) && 0 <= scale <= SQLITE_SCALE && delta.is_a?(String)
      raise ArgumentError.new("grant_decimal_add expects decimal text and a scale from 0 to 15")
    end
    value = Grant::Converters::Decimal.from_db(stored) || raise ArgumentError.new("grant_decimal_add expects a stored decimal")
    result = new(scale.to_u16, true).rounded(value + Grant::Converters::Decimal.parse(delta))
    if result.zero? || result.integer?
      return result.to_big_i.to_s.to_i64? || result.to_f64
    end
    result.to_f64
  end
end

module Grant::Counters::ClassMethods
  # :nodoc:
  # The declared scale of a BigDecimal column, which its setter rounds to on
  # every database, or nil.
  # collar: none, a record's counter step calls it. decimal_column_spec.cr reads it for missing and unsupported scales.
  def __decimal_scale(column : String) : Int32?
    {% for ivar in @type.instance_vars %}
      {% ann = ivar.annotation(Grant::Column) %}
      {% if ann && ann[:scale] && ann[:converter] && ann[:converter].stringify.gsub(/^::/, "") == "Grant::Converters::Decimal" %}
        return {{ ann[:scale] }}.to_i32 if column == {{ ivar.name.stringify }}
      {% end %}
    {% end %}
    nil
  end

  # :nodoc:
  # Returns the rule only for a scale that the model's database supports.
  # collar: none, model counters call it. decimal_column_spec.cr checks each limit and the scale past it.
  def __decimal_column(column : String) : Grant::Counters::DecimalColumn?
    return unless scale = __decimal_scale(column)
    limit = if adapter.sqlite?
              Grant::Counters::DecimalColumn::SQLITE_SCALE
            elsif adapter.postgres?
              Grant::Counters::DecimalColumn::POSTGRES_SCALE
            else
              Grant::Counters::DecimalColumn::MYSQL_SCALE
            end
    Grant::Counters::DecimalColumn.new(scale.to_u16, adapter.sqlite?) if 0 <= scale <= limit
  end
end
