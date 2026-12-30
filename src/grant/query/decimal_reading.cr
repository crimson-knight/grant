require "../strict_annotations"

module Grant
  # Raised when SQLite would compare different representations of two amounts.
  class DecimalKeyMismatch < ErrorBase
  end

  # Raised by `pluck`, `pick`, `ids`, `min`, `max` and the keys of `group` for a
  # decimal in the database that its Crystal type cannot hold: `NaN`, more than
  # 38 digits in a `Grant::Decimal128`, digits past the `scale:` of the column,
  # or a floating-point number stored in a `Grant::Decimal128` column. The
  # connection stays usable.
  class DecimalReadError < ErrorBase
    def initialize(text : String, reason : String)
      super("Cannot read the decimal #{text}: #{reason}. To get it as text, cast it: pluck(\"CAST(price AS TEXT)\"), on MySQL CHAR instead of TEXT")
    end
  end
end

# Decides how a decimal that is read without its model becomes a value of
# `Grant::Columns::Type`: for `pluck`, `pick`, `ids`, `min`, `max`, the keys of
# `group`, and the ORDER BY values that a merge compares.
#
# Each database hands a decimal over in its own form: PostgreSQL as
# `Grant::PG::Numeric`, MySQL as text that its driver would round to a
# `Float64`, SQLite as an integer, a float or text. `.value` alone turns that
# form into the type of the column.
#
# :nodoc:
module Grant::Query::DecimalReading
  {% if Grant::BIG_DECIMAL_SUPPORT %}
    # The type of a decimal that no column declares, such as `price * 2`.
    alias ExactDecimal = ::BigDecimal
  {% else %}
    alias ExactDecimal = Grant::Decimal128
  {% end %}

  # A NUMERIC or DECIMAL as the exact text the database server wrote.
  record ServerDecimal, text : String

  alias DriverValue = Grant::Columns::Type | ServerDecimal

  # The decimal type a column is declared with.
  enum Kind : UInt8
    # No decimal column: an expression, a raw joined table, any other type.
    Undeclared
    # `BigDecimal`
    Big
    # `Grant::Decimal128`, and the amount of a `Grant::Money`
    Fixed
  end

  # What a model declares about one column. *precision* and *scale* count only
  # for `Kind::Fixed`.
  record Declaration, kind : Kind = Kind::Undeclared, precision : UInt8 = 0_u8, scale : UInt8 = 0_u8 do
    # Whether SQLite keeps the column as text, which it compares character by
    # character ("9.5" after "100.5").
    # collar: none, Builder#aggregate_rows and DecimalReading.value ask it; decimal_reading_spec.cr covers precision 18 and 19
    def text_on_sqlite? : Bool
      kind.fixed? && !integer_on_sqlite?
    end

    # Identifies a column that stores integer coefficients on SQLite.
    # collar: none, the declaration walk checks both storage formats in decimal_scale_spec.cr.
    def integer_on_sqlite? : Bool
      kind.fixed? && precision <= Grant::Converters::SQLITE_INTEGER_DIGITS
    end

    # Returns the scale of a stored integer coefficient, including scale zero.
    # collar: none, Aggregate queries use this declaration. decimal_scale_spec.cr tests precisions 18 and 19.
    def coefficient_scale(on_sqlite : Bool) : UInt8?
      scale if on_sqlite && integer_on_sqlite?
    end

    # Converts a mean of stored values to a mean of amounts, keeping fractions
    # smaller than the last digit of the column.
    # collar: none, Builder#avg calls this on the declaration. decimal_scale_spec.cr checks every legal shape.
    def average(stored : Float64?, on_sqlite : Bool) : Float64?
      return unless stored
      places = coefficient_scale(on_sqlite)
      places ? stored / (10_u64 ** places) : stored
    end

    # A key matches only if the destination can store the amount exactly.
    # Nil signals a miss. Callers handle explicit SQL NULL separately.
    # collar: none, model key binding calls it. decimal_key_lookup_spec.cr checks exact limits and inexact misses.
    def stored_key(value : Grant::Columns::Type, on_sqlite : Bool, *, assigning : Bool = false) : Grant::Columns::Type
      return value unless kind.fixed?
      amount = key_amount(value) || return
      scaled = amount.rescale(scale.to_i32)
      if scaled.precision > precision
        raise Grant::Decimal128::OverflowError.new("#{amount} does not fit precision #{precision} and scale #{scale}") if assigning
        return
      end
      on_sqlite && integer_on_sqlite? ? scaled.coefficient.to_i64 : scaled.to_s
    rescue error : Grant::Decimal128::InexactError | Grant::Decimal128::OverflowError
      raise error if assigning
      nil
    end

    # collar: none, stored_key calls it. decimal_key_lookup_spec.cr checks each input type.
    private def key_amount(value : Grant::Columns::Type) : Grant::Decimal128?
      return value if value.is_a?(Grant::Decimal128)
      return value.decimal if value.is_a?(Grant::StoredDecimal)
      return value.amount if value.is_a?(Grant::Money)
      Grant::Decimal128.parse?(value.to_s) if value.is_a?(String) || value.is_a?(Number)
    end

    # Converts one amount to the units of a comparison, assignment or delta.
    # Floats take the shortest round-tripping spelling before scaling. Server
    # numeric comparisons keep extra digits. An explicit Decimal128 or Money
    # retains the exact rescale contract of the column converter.
    # collar: none, The model binds through this declaration. decimal_scale_spec.cr checks valid and inexact amounts.
    def comparison(value : Grant::Columns::Type, on_sqlite : Bool) : Grant::Columns::Type
      return value unless integer_on_sqlite?
      amount = if value.is_a?(Grant::Decimal128)
                 value.rescale(scale.to_i32)
               elsif value.is_a?(Grant::Money)
                 value.amount.rescale(scale.to_i32)
               elsif value.is_a?(Number) || value.is_a?(String)
                 Grant::Decimal128.parse(value.to_s)
               else
                 return value
               end
      if places = coefficient_scale(on_sqlite)
        amount.rescale(places.to_i32).coefficient.to_i64
      else
        amount.to_s
      end
    end
  end

  # A rejected amount compares false with a set column and unknown with NULL.
  # `IS NULL AND NULL` keeps that third truth value under NOT, and unlike
  # `column <> column` it lets every database answer without reading a row.
  # collar: none, statement renderers call it. decimal_condition_spec.cr checks both signs and NULL.
  def self.misfit_sql(field : String, operator : Symbol) : String?
    case operator
    when :misfit_eq, :misfit_in   then "(#{field} IS NULL AND NULL)"
    when :misfit_not, :misfit_nin then "#{field} = #{field}"
    end
  end

  # Checks a column pair only when SQL compares the stored values directly.
  # collar: none, joins and through subqueries call it. decimal_key_lookup_spec.cr checks both declarations in the error.
  def self.check_key_pair(left : Grant::Base.class, column : String?, right : Grant::Base.class, other : String?) : Nil
    return unless column && other
    first = left.__decimal_declaration(column, decimal_only: true)
    return unless first.kind.fixed?
    second = right.__decimal_declaration(other, decimal_only: true)
    return unless second.kind.fixed?
    return if first.scale == second.scale && (first.scale.zero? || first.integer_on_sqlite? == second.integer_on_sqlite?)
    return unless left.decimal_sqlite?

    raise Grant::DecimalKeyMismatch.new("SQLite cannot compare #{left.name}.#{column} (precision #{first.precision}, scale #{first.scale}) with #{right.name}.#{other} (precision #{second.precision}, scale #{second.scale}). Give both columns the same declaration.")
  end

  # What the model behind *field* declares about it: a column of *model*, or
  # `table.column` of the model or of a joined table that an association knows.
  @[TypeOnce]
  # collar: none, the reading queries call it; decimal_reading_spec.cr covers every kind of column and qualifier
  def self.declaration(model : Grant::Base.class, field : String) : Declaration
    qualifier, _, column = field.rpartition('.')
    owner = qualifier.empty? || qualifier == model.table_name ? model : JoinedColumns.model_for(model.name, qualifier)
    owner ? owner.__decimal_declaration(column) : Declaration.new
  end

  # What a condition on *field* was given, out of the value it binds: SQLite
  # compares 1999 for 19.99, and a new record takes the amount.
  @[TypeOnce]
  # collar: none, Finders#scope_attributes calls it; decimal_comparison_spec.cr creates a record from each kind of condition
  def self.amount_text(model : Grant::Base.class, field : String, bound : Grant::Columns::Type) : Grant::Columns::Type
    return bound unless bound.is_a?(Int64)
    shape = declaration(model, field)
    shape.integer_on_sqlite? ? Grant::Decimal128.new(bound.to_i128, shape.scale.to_i32).to_s : bound
  end

  # The same for each of *fields*, in their order.
  @[TypeOnce]
  # collar: none, the reading queries call it; decimal_pluck_spec.cr covers it
  def self.declarations(model : Grant::Base.class, fields : Array(String)) : Array(Declaration)
    fields.map { |field| declaration(model, field) }
  end

  # The next column of *result* as the driver has it, a server's decimal as its
  # exact text.
  # collar: none, .read and OrderKey.read call it; order_key_spec.cr and decimal_pluck_spec.cr cover it on every database
  def self.driver_value(result : ::DB::ResultSet)
    result.responds_to?(:read_with_exact_decimal) ? result.read_with_exact_decimal : result.read
  end

  # The next column of *result* in the type its *declaration* names. A value
  # outside `Grant::Columns::Type` raises as `result.read` does.
  @[TypeOnce]
  # collar: none, the executors call it; decimal_pluck_spec.cr covers it on every database
  def self.read(result : ::DB::ResultSet, declaration : Declaration) : Grant::Columns::Type
    index = result.next_column_index
    found = driver_value(result)
    return value(found, declaration) if found.is_a?(DriverValue)

    raise ::DB::ColumnTypeMismatchError.new(
      context: "#{result.class}#read",
      column_index: index,
      column_name: result.column_name(index),
      column_type: found.class.to_s,
      expected_type: Grant::Columns::Type.to_s
    )
  end

  # The next columns of *result*, one for each of *declarations*. The array
  # names its type, because Crystal 1.19 and 1.21 give `.read` only the types it
  # finds, and an Array of those is no Array(Grant::Columns::Type).
  @[TypeOnce]
  # collar: none, the executors call it; decimal_pluck_spec.cr covers it on every database
  def self.read_row(result : ::DB::ResultSet, declarations : Array(Declaration)) : Array(Grant::Columns::Type)
    Array(Grant::Columns::Type).new(declarations.size) { |index| read(result, declarations[index]) }
  end

  # The one decision: *found*, as the driver gives it, in the type that
  # *declaration* names.
  @[TypeOnce]
  # collar: none, .read calls it; decimal_reading_spec.cr walks it over every driver value and declaration
  def self.value(found : DriverValue, declaration : Declaration) : Grant::Columns::Type
    return if found.nil?
    case declaration.kind
    in .undeclared? then found.is_a?(ServerDecimal) ? exact(found.text) : found
    in .big?        then exact(text_of(found)) # SQLite keeps the column as an integer or a float
    in .fixed?      then fixed(found, declaration)
    end
  end

  # Every digit of *text*.
  @[TypeOnce]
  def self.exact(text : String) : ExactDecimal
    {% if Grant::BIG_DECIMAL_SUPPORT %}
      begin
        ::BigDecimal.new(text.strip)
      rescue ::InvalidBigDecimalException
        raise DecimalReadError.new(text, "it is not a number")
      end
    {% else %}
      decimal128(text)
    {% end %}
  end

  # A `Grant::Decimal128` at the scale of its column.
  @[TypeOnce]
  # collar: none, .value calls it; decimal_reading_spec.cr walks it over every driver value and declaration
  private def self.fixed(found : DriverValue, declaration : Declaration) : Grant::Decimal128
    # SQLite keeps 19.99 of a column with up to 18 digits as 1999. In a wider
    # column an integer is a whole number.
    if found.is_a?(Int)
      return Grant::Decimal128.new(found.to_i128, declaration.scale.to_i32) unless declaration.text_on_sqlite?
      return at_scale(Grant::Decimal128.new(found.to_i128), declaration.scale)
    end
    text = text_of(found)
    raise DecimalReadError.new(text, "a Grant::Decimal128 column holds a floating-point number, and its exact digits are lost") if found.is_a?(Float)

    at_scale(decimal128(text), declaration.scale)
  end

  @[TypeOnce]
  # collar: none, .exact and .fixed call it; decimal_reading_spec.cr walks it over every driver value and declaration
  private def self.decimal128(text : String) : Grant::Decimal128
    Grant::Decimal128.parse(text.strip)
  rescue Grant::Decimal128::OverflowError
    raise DecimalReadError.new(text, "a Grant::Decimal128 holds up to 38 digits")
  rescue Grant::Decimal128::ParseError
    raise DecimalReadError.new(text, "it is not a number")
  end

  @[TypeOnce]
  # collar: none, .fixed calls it; decimal_reading_spec.cr walks it over every driver value and declaration
  private def self.at_scale(decimal : Grant::Decimal128, scale : UInt8) : Grant::Decimal128
    decimal.rescale(scale.to_i32)
  rescue Grant::Decimal128::InexactError
    raise DecimalReadError.new(decimal.to_s, "the column declares scale #{scale}, and the number has more digits after the point")
  rescue Grant::Decimal128::OverflowError
    raise DecimalReadError.new(decimal.to_s, "a Grant::Decimal128 of scale #{scale} holds up to #{38 - scale} digits before the point")
  end

  @[TypeOnce]
  # collar: none, .value and .fixed call it; decimal_reading_spec.cr walks it over every driver value and declaration
  private def self.text_of(found : DriverValue) : String
    case found
    when ServerDecimal then found.text
    when Bytes         then String.new(found)
    else                    found.to_s
    end
  end
end
