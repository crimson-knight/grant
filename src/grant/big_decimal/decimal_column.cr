require "../counters"
require "../strict_annotations"

# :nodoc:
# A BigDecimal column whose database can honor its declared scale.
struct Grant::Counters::DecimalColumn
  SQLITE_SCALE   =   15_u16
  MYSQL_SCALE    =   30_u16
  POSTGRES_SCALE = 1000_u16

  # Places that MySQL keeps past the scale while it adds, for a row that holds
  # more than the model. The rest of its 65 digits stands before the point.
  MYSQL_SPARE_PLACES = 15_u16

  # Stores a scale checked against the adapter before narrowing.
  def initialize(@scale : UInt16, @sqlite : Bool, @postgres : Bool = false)
  end

  # The rule for a declared *scale*, or nil without one that the database supports.
  # collar: none, records and models call it. decimal_column_spec.cr checks each limit and the scale past it.
  def self.for(scale : Int32?, adapter : Grant::Adapter::Base) : self?
    return unless scale
    limit = if adapter.sqlite?
              SQLITE_SCALE
            elsif adapter.postgres?
              POSTGRES_SCALE
            else
              MYSQL_SCALE
            end
    new(scale.to_u16, adapter.sqlite?, adapter.postgres?) if 0 <= scale <= limit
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

  # Builds the expression that adds *amount*, and the text to bind to its
  # placeholder. SQLite uses decimal arithmetic inside the atomic UPDATE,
  # including on rows written by raw SQL.
  # The servers round here too: the table may hold more places than the model.
  # The column of the table can be a floating-point one, which no server rounds
  # like a decimal, so both numbers become decimals by their text first.
  # collar: none, __apply_counter_update calls it. decimal_counters_spec.cr checks mixed binds with touch, decimal_table_types_spec.cr each type of the table.
  def assignment(quoted : String, placeholder : String, amount : BigDecimal) : {String, String}
    if @sqlite
      {"grant_decimal_add(COALESCE(#{quoted}, 0), #{placeholder}, #{@scale})", amount.to_s}
    elsif @postgres
      # The amount keeps all its digits, so the sum is rounded once. A column of
      # whole numbers refuses a fraction, as it does in a plain sum. The empty
      # text keeps PostgreSQL from reading the amount as a whole number earlier.
      stored = "COALESCE(#{quoted}, 0)"
      whole = "(#{placeholder}::text || left(#{stored}::text, 0))::bigint"
      added = "CASE WHEN pg_typeof(#{stored})::text IN ('integer', 'bigint') THEN #{whole} ELSE #{placeholder}::text::numeric END"
      {"ROUND(#{stored}::text::numeric + #{added}, #{@scale})", amount.to_s}
    else
      mysql_assignment(quoted, placeholder, amount)
    end
  end

  # MySQL has to be told how many places a decimal has, and it has 30 at most.
  # An amount with more places is added in tenths or hundredths of the last one,
  # so that the sum is rounded once.
  # collar: none, assignment calls it. decimal_table_types_spec.cr checks the last place that MySQL has and the ones past it.
  private def mysql_assignment(quoted : String, placeholder : String, amount : BigDecimal) : {String, String}
    # Half of the 30th place is a 31st one. Of all digits past it the sum only needs to know that there are some.
    if amount.scale > MYSQL_SCALE + 1
      unit = BigInt.new(10) ** (amount.scale - MYSQL_SCALE - 1)
      amount = BigDecimal.new(amount.value.tdiv(unit) * 10 + amount.value.remainder(unit).sign, MYSQL_SCALE + 2)
    end
    type = "DECIMAL(65, #{{@scale + MYSQL_SPARE_PLACES, amount.scale}.max.clamp(..MYSQL_SCALE)})"
    stored = "CAST(COALESCE(#{mysql_text(quoted)}, '0') AS #{type})"
    past = amount.scale > MYSQL_SCALE ? (amount.scale - MYSQL_SCALE).to_i : 0
    return {"CAST(#{stored} + CAST(#{placeholder} AS #{type}) AS DECIMAL(65, #{@scale}))", amount.to_s} if past == 0
    unit = 10 ** past
    {"CAST(ROUND(#{stored} * #{unit} + CAST(#{placeholder} AS #{type}), #{@scale.to_i - past}) / #{unit} AS DECIMAL(65, #{@scale}))", (amount * unit).to_s}
  end

  # The number in a MySQL column as text with all its digits. MySQL writes six
  # digits of a FLOAT, which is right for 1.3 and wrong for 1234567. It is
  # right when it differs from the column by less than a FLOAT can tell apart.
  private def mysql_text(quoted : String) : String
    short = "CAST(#{quoted} AS CHAR)"
    "IF(ABS(#{short} - #{quoted}) <= ABS(#{quoted}) * 5.9e-8, #{short}, CAST(#{quoted} + 0 AS CHAR))"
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

# :nodoc:
# What the `scale:` of a BigDecimal column is made of, for counters that have a
# model and no record.
module Grant::Bulk::DecimalScale
  # Every kind of expression that a scale may hold, with the parts to look at.
  # Four parts are answers: `record` asks the record, `self` asks it when the
  # variable is `self`, `name` when a method of the record has that name, and
  # `class` asks the class of the record.
  # A kind without a row stops the build.
  PARTS = {
    "NumberLiteral"       => %w(),
    "StringLiteral"       => %w(),
    "CharLiteral"         => %w(),
    "SymbolLiteral"       => %w(),
    "BoolLiteral"         => %w(),
    "NilLiteral"          => %w(),
    "Nop"                 => %w(),
    "RegexLiteral"        => %w(source),
    "StringInterpolation" => %w(expressions),
    "ArrayLiteral"        => %w(elements),
    "TupleLiteral"        => %w(elements),
    "NamedTupleLiteral"   => %w(values),
    "HashLiteral"         => %w(keys values),
    "RangeLiteral"        => %w(begin end),
    "Path"                => %w(),
    "Generic"             => %w(),
    "SizeOf"              => %w(),
    "ClassVar"            => %w(class),
    "InstanceVar"         => %w(record),
    "ReadInstanceVar"     => %w(obj),
    "Var"                 => %w(self),
    "Call"                => %w(name receiver args named_args block block_arg),
    "NamedArgument"       => %w(value),
    "Block"               => %w(body),
    "ProcLiteral"         => %w(body),
    "ProcPointer"         => %w(name obj),
    "Next"                => %w(exp),
    "Break"               => %w(exp),
    "Splat"               => %w(exp),
    "DoubleSplat"         => %w(exp),
    "Expressions"         => %w(expressions),
    "Assign"              => %w(target value),
    "If"                  => %w(cond then else),
    "While"               => %w(cond body),
    "Case"                => %w(cond whens else),
    "When"                => %w(conds body),
    "And"                 => %w(left right),
    "Or"                  => %w(left right),
    "Not"                 => %w(exp),
    "IsA"                 => %w(receiver),
    "RespondsTo"          => %w(receiver),
    "Cast"                => %w(obj),
    "NilableCast"         => %w(obj),
    "ExceptionHandler"    => %w(body rescues else ensure),
    "Rescue"              => %w(body),
  }
end

module Grant::Counters::ClassMethods
  # :nodoc:
  # The declared scale of a BigDecimal column, which its setter rounds to on
  # every database, or nil. Raises for a scale that asks the record: there is
  # none here, and an amount must not be stored unrounded. An abstract model
  # answers only with a scale that every model below it has. Another model with
  # models below it answers unless the scale asks the class of the record.
  # collar: none, `__decimal_column` calls it. decimal_column_spec.cr reads it for missing and unsupported scales.
  def __decimal_scale(column : String) : Int32?
    {% for ivar in @type.instance_vars %}
      {% ann = ivar.annotation(Grant::Column) %}
      {% if ann && @type.has_method?("__decimal_scale_of_#{ivar.name}") %}
        if column == {{ ivar.name.stringify }}
          {% parts_of = Grant::Bulk::DecimalScale::PARTS; asks_the_record = false; asks_the_class = false; nodes = @type.abstract? ? [] of Nil : [ann[:scale]]; written = ann[:scale].stringify.gsub(/\s*\n\s*/, "; ") %}
          {% for node in nodes %}
            {% parts = parts_of[node.class_name] %}
            {% ann[:scale].raise "Grant cannot tell whether `scale: #{written.id}` of #{@type.name}##{ivar.name} asks the record: it holds #{node.stringify.empty? ? "a part".id : "`#{node.stringify.gsub(/\s*\n\s*/, "; ").id}`".id} (#{node.class_name.id}). Give the scale as a number, a constant or a class method" if parts == nil %}
            {% asks_the_record = true if parts.includes?("record") || (parts.includes?("self") && node.id == "self") %}
            {% caller = parts.includes?("receiver") ? node.receiver : (parts.includes?("name") ? node.obj : nil) %}
            {% if parts.includes?("name") && !caller && !node.global? %}
              {% if @type.has_method?(node.name.stringify) %}
                {% asks_the_record = true %}
              {% elsif !@top_level.has_method?(node.name.stringify) %}
                {% ann[:scale].raise "Grant cannot tell whether `scale: #{written.id}` of #{@type.name}##{ivar.name} asks the record: it finds no method `#{node.name}`, or a private one. Give the scale as a number, a constant or a class method" %}
              {% end %}
            {% end %}
            # `self.class` is a class, so it asks nothing else of the record.
            {% of_class = parts.includes?("receiver") && caller && caller.id == "self" && node.name == "class" %}
            {% asks_the_class = true if of_class || parts.includes?("class") %}
            {% nodes << caller if parts.includes?("receiver") && caller && !of_class %}
            {% nodes << node.block if parts.includes?("block") && node.block %}
            {% nodes << node.block_arg if parts.includes?("block_arg") && node.block_arg %}
            {% nodes << node.obj if parts.includes?("obj") && node.obj %}
            {% nodes << node.exp if parts.includes?("exp") %}
            {% nodes << node.body if parts.includes?("body") %}
            {% nodes << node.cond if parts.includes?("cond") && node.cond %}
            {% nodes << node.then if parts.includes?("then") %}
            {% nodes << node.else if parts.includes?("else") && node.else %}
            {% nodes << node.ensure if parts.includes?("ensure") && node.ensure %}
            {% nodes << node.left if parts.includes?("left") %}
            {% nodes << node.right if parts.includes?("right") %}
            {% nodes << node.begin if parts.includes?("begin") %}
            {% nodes << node.end if parts.includes?("end") %}
            {% nodes << node.source if parts.includes?("source") %}
            {% nodes << node.target if parts.includes?("target") %}
            {% nodes << node.value if parts.includes?("value") %}
            {% node.args.each { |part| nodes << part } if parts.includes?("args") %}
            {% node.named_args.each { |part| nodes << part } if parts.includes?("named_args") && node.named_args %}
            {% node.expressions.each { |part| nodes << part } if parts.includes?("expressions") %}
            {% node.each { |part| nodes << part } if parts.includes?("elements") %}
            {% node.keys.each { |part| nodes << part } if parts.includes?("keys") %}
            {% node.values.each { |part| nodes << part } if parts.includes?("values") %}
            {% node.whens.each { |part| nodes << part } if parts.includes?("whens") %}
            {% node.conds.each { |part| nodes << part } if parts.includes?("conds") %}
            {% node.rescues.each { |part| nodes << part } if parts.includes?("rescues") && node.rescues %}
          {% end %}
          {% if asks_the_record %}
            raise ArgumentError.new({{ "The scale of #{ivar.name} asks the record (`scale: #{written.id}`), so #{@type.name} cannot round it for a row alone. Call increment! or decrement! on the record" }})
          {% elsif asks_the_class && !@type.all_subclasses.empty? %}
            raise ArgumentError.new({{ "The scale of #{ivar.name} (`scale: #{written.id}`) is not known for a row of #{@type.name}: a model that inherits from it can give another. Call increment! or decrement! on the record" }})
          {% elsif !@type.abstract? %}
            # It reads nothing of the record, so an empty one answers like any other.
            return self.allocate.__decimal_scale_of_{{ ivar.name.id }}
          {% elsif @type.class.has_method?("__shared_decimal_scale_of_#{ivar.name}") %}
            return self.__shared_decimal_scale_of_{{ ivar.name.id }}
          {% else %}
            raise ArgumentError.new({{ "The scale of #{ivar.name} (`scale: #{written.id}`) is not known for the abstract #{@type.name}. Call it on a model that inherits from it" }})
          {% end %}
        end
      {% end %}
    {% end %}
    # The table can have a column that only a model below this one declares.
    {% begin %}
      {% below = [] of Nil %}
      {% for model in @type.all_subclasses %}
        {% model.instance_vars.each { |ivar| below << ivar.name.stringify if model.has_method?("__decimal_scale_of_#{ivar.name}") && !@type.has_method?("__decimal_scale_of_#{ivar.name}") } %}
      {% end %}
      {% unless below.empty? %}
        raise ArgumentError.new("The scale of #{column} is not known for #{name}. Call it on a model that declares the column") if { {{ below.uniq.splat }} }.includes?(column)
      {% end %}
    {% end %}
    nil
  end

  # :nodoc:
  # Returns the rule only for a scale that the model's database supports.
  # collar: none, model counters call it. decimal_column_spec.cr checks each limit and the scale past it.
  def __decimal_column(column : String) : Grant::Counters::DecimalColumn?
    Grant::Counters::DecimalColumn.for(__decimal_scale(column), adapter)
  end
end
