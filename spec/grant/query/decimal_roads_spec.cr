require "../../spec_helper"

# A scale of 18 leaves no whole digits. One half and zero are representable
# there. At the other scales the same price is ten in every input form.
class RoadProduct < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table road_products
  column id : Int64, primary: true
  column marked : String?

  {% for places in [0, 2, 4, 18] %}
    {% text = places == 18 ? "0.5" : "10" %}
    column decimal_{{ places }} : Grant::Decimal128? = Grant::Decimal128.parse({{ text }}), precision: 18, scale: {{ places }}
    column money_{{ places }} : Grant::Money? = Grant::Money.new({{ text }}, "USD"), precision: 18, scale: {{ places }}
    {% for precision in [18, 19, 38] %}
      {% if precision > 18 %}
        column money_{{ precision }}_{{ places }} : Grant::Money? = Grant::Money.new({{ text }}, "USD"), precision: {{ precision }}, scale: {{ places }}
      {% end %}
      column fixed_{{ precision }}_{{ places }} : Grant::Money? = Grant::Money.new({{ text }}, "USD"), precision: {{ precision }}, scale: {{ places }}, currency: "USD"
    {% end %}
  {% end %}
end

# The public operations, inputs and independent answers of the amount table.
# Primary keys identify the negative row, target, larger row and (where it
# fits) a smaller amount that would match an unconverted coefficient.
private struct DecimalRoad
  alias Value = Grant::Columns::Type
  alias Amount = Grant::Decimal128

  INPUTS = {:own, :big, :int, :float, :text, :nil}
  READS  = {:find_by, :exists, :equal, :eq, :neq, :gt, :gteq, :lt, :lteq, :closed, :exclusive, :between,
            :in, :not_in, :not, :or, :order, :sum, :typed_sum, :sum_pair, :avg_pair, :avg, :average, :calculate, :async_avg, :min, :max, :group, :pluck, :having, :raw_where}
  WRITES = {:create, :save, :update, :update_column, :update_columns, :update_all, :insert_all, :insert_all_bang, :insert, :insert_bang, :upsert, :upsert_all, :update_counters,
            :increment, :decrement, :default, :form, :raw_update, :import, :import_ignore, :import_update, :import_default, :upsert_only}
  BULK         = {:insert, :insert_bang, :insert_all, :insert_all_bang, :upsert, :upsert_all, :update_all, :update_column, :update_columns, :update_counters}
  RECORD_STEPS = {:increment, :decrement}

  LOOKUPS      = {:equal, :eq, :neq, :gt, :gteq, :lt, :lteq, :closed, :exclusive, :between, :in, :not_in, :not, :or}
  REPLACEMENTS = {:save, :update, :update_column, :update_columns, :update_all, :upsert, :upsert_all, :import_update, :upsert_only, :update_counters}
  MODEL_INPUTS = {:import, :import_ignore, :import_update, :import_default, :upsert_only}
  alias Physical = Tuple(Int64, String?, String?, String?)

  getter field : String
  getter scale : UInt8
  getter kind : Symbol
  getter? money : Bool
  @factor : Int64
  @target : Int64?
  @value : Value
  @wrong = [] of String

  def initialize(@scale : UInt8, @money : Bool, @kind : Symbol, @absent : Bool = false, @replace : Bool = false,
                 @precision : UInt8 = 18_u8, @fixed : Bool = false)
    @field = if @fixed
               "fixed_#{@precision}_#{scale}"
             elsif @precision > 18
               "money_#{@precision}_#{scale}"
             else
               "#{money? ? "money" : "decimal"}_#{scale}"
             end
    @factor = 10_i64 ** scale
    @target = target_coefficient unless kind == :nil
    @value = input
  end

  # The expected side uses only signed coefficients, scale and currency text.
  # At 0 the coefficient is the amount. At 18 every amount is strictly
  # between -1 and 1. Zero is the only integer and collides only with itself.
  private def target_coefficient : Int64
    return 1000_i64 * @factor if @absent
    return 10_i64 * @factor unless scale == 18
    kind == :int ? 0_i64 : @factor // 2
  end

  private def digits(units : Int64?) : String
    return "NULL" unless units
    return units.to_s if scale.zero?
    text = units.abs.to_s.rjust(scale.to_i32 + 1, '0')
    point = text.size - scale
    "#{'-' if units < 0}#{text[0, point]}.#{text[point..]}"
  end

  private def code : String
    @replace ? "EUR" : "USD"
  end

  private def input : Value
    units = @target
    return unless units
    text = digits(units)
    case kind
    when :own   then native(units, code)
    when :big   then BigDecimal.new(text)
    when :int   then (units // @factor).to_i32
    when :float then text.to_f64
    when :text  then scale == 18 ? text : (units // @factor).to_s
    end
  end

  # Only the measured calls and their fixtures construct Grant values.
  private def native(units : Int64?, currency : String = "USD") : Value
    return unless units
    amount = Amount.new(units, scale.to_i32)
    money? ? Grant::Money.new(amount, currency) : amount
  end

  private def attributes(id : Int64, value : Value) : Grant::ModelArgs
    {"id" => id, field => value} of String | Symbol => Value
  end

  private def rows : Array({Int64, Int64?})
    if @absent
      # 0.1000 stands as 1000. Asking for 1000 must leave that row alone.
      return [{1_i64, 950_i64 * (@factor // 100)}, {2_i64, 1999_i64 * (@factor // 100)},
              {3_i64, 100_i64 * @factor}, {4_i64, 1000_i64}] of {Int64, Int64?}
    end
    low = scale == 18 ? -(@factor // 4) : -@factor
    high = scale == 18 ? (@factor // 4) * 3 : 11_i64 * @factor
    list = [{1_i64, low}, {2_i64, @target}, {3_i64, high}] of {Int64, Int64?}
    list << {4_i64, 10_i64} if scale == 2 || scale == 4
    list << {5_i64, nil} if @target
    list
  end

  private def prepare : Nil
    RoadProduct.all.delete_all
    rows.each { |id, units| RoadProduct.create!(attributes(id, native(units))) }
  end

  # A scalar SQL aggregate and pluck expose the amount. A model read also
  # needs its currency, including after a write that changes the currency.
  private def number(value : Value) : String
    return "NULL" if value.nil?
    amount = value.is_a?(Grant::Money) ? value.amount : Amount.parse(value.to_s)
    amount.rescale(scale.to_i32).to_s
  end

  private def saved(record : RoadProduct) : String
    value = record.read_attribute(field)
    return number(value) unless money?
    if @fixed
      return "NULL" if value.nil?
      raise "Expected a Money value" unless value.is_a?(Grant::Money)
      return "#{number(value)} #{value.currency.code}"
    end
    code = record.read_attribute("#{field}_currency")
    return "NULL" if value.nil? && code.nil?
    "#{number(value)} #{code}"
  end

  private def written(units : Int64?, raw : Bool = false) : String
    return "NULL" unless units
    text = raw && coefficient? ? units.to_s : digits(units)
    return text if raw && @fixed
    money? ? "#{text} #{code}" : text
  end

  private def coefficient? : Bool
    CURRENT_ADAPTER == "sqlite" && @precision == 18
  end

  private def expected_read(road : Symbol) : String
    return digits(@target) if {:avg, :average, :calculate, :async_avg, :min, :max, :group, :pluck}.includes?(road)
    return digits(@target || 0_i64) if {:sum, :typed_sum}.includes?(road)
    if {:sum_pair, :avg_pair}.includes?(road)
      total = rows.sum { |id, units| id == 1 || id == 3 ? (units || 0_i64) : 0_i64 }
      return digits(road == :sum_pair ? total : total // 2)
    end
    return (!@absent).to_s if road == :exists
    if road == :order
      ordered = rows.compact_map { |id, value| {value, id} if value }
      return ordered.sort.map(&.[1]).join(',')
    end
    selected_ids(road, false)
  end

  private def selected_ids(road : Symbol, remaining : Bool) : String
    rows.compact_map { |id, value| id if matches?(road, id, value) != remaining }.join(',')
  end

  private def matches?(road : Symbol, id : Int64, value : Int64?) : Bool
    target = @target
    return true if road == :or && id == 1
    return true if !target && {:closed, :exclusive}.includes?(road)
    if {:neq, :not, :not_in}.includes?(road)
      return !value.nil? && value != target
    end
    return value == target unless value && target

    ordered_match?(road, value, target)
  end

  private def ordered_match?(road : Symbol, value : Int64, target : Int64) : Bool
    case road
    when :gt             then value > target
    when :gteq           then value >= target
    when :lt, :exclusive then value < target
    when :lteq           then value <= target
    else                      value == target
    end
  end

  private def restriction(road : Symbol) : {String, String}?
    if road == :raw_update && @precision == 18 && scale == 18 && kind == :int
      case CURRENT_ADAPTER
      when "pg"    then return {"Grant::StatementInvalid", "numeric field overflow"}
      when "mysql" then return {"Grant::StatementInvalid", "Out of range value for column"}
      end
    end
    if @target.nil? && {:gt, :gteq, :lt, :lteq, :between}.includes?(road)
      operator = road == :between ? :gteq : road
      return {"ArgumentError", "Operator #{operator.inspect} does not support nil values"}
    end
    if RECORD_STEPS.includes?(road)
      return {"ArgumentError", "Cannot increment non-numeric attribute #{field}"}
    end
    assignment_error(road)
  end

  private def assignment_error(road : Symbol) : {String, String}?
    return replacement_error(road) if @replace
    return if {:own, :nil}.includes?(kind)
    if money? && BULK.includes?(road)
      return {"ArgumentError", "give Grant::Money for #{field}"}
    end
    if {:update_column, :update_columns}.includes?(road)
      return {"Exception", "Type mismatch for #{field}:"}
    end
    return if @fixed && kind == :text
    if {:create, :save, :update}.includes?(road) && (money? || kind == :big)
      reason = kind == :text ? "names no currency" : "Expected #{field} to be"
      return {"Grant::RecordInvalid", reason}
    end
    nil
  end

  private def replacement_error(road : Symbol) : {String, String}?
    if @fixed
      case road
      when :save, :import_update then return {"Grant::DecimalColumnError", "holds USD only"}
      when :update               then return {"Grant::RecordInvalid", "holds USD only"}
      else                            return {"ArgumentError", "#{field} requires Grant::Money in USD"}
      end
    end
    {"ArgumentError", "cannot add EUR to #{field} in USD"} if road == :update_counters
  end

  private def expected_units(road : Symbol) : Int64?
    target = @target
    if road == :raw_update && target
      step = coefficient? ? 1_i64 : @factor
      return scale == 18 ? target - step : target + step
    end
    target
  end

  private def ids(query : Grant::Query::Builder(RoadProduct)) : String
    query.order(:id).ids.join(',')
  end

  private def list_query(value : Value, negated : Bool) : Grant::Query::Builder(RoadProduct)
    {% for type in [Grant::Decimal128, Grant::Money, BigDecimal, Int32, Float64, String] %}
      if value.is_a?({{ type }})
        return negated ? RoadProduct.where.not_in(field, [value]) : RoadProduct.where({field => [value]})
      end
    {% end %}
    empty = [nil] of String?
    negated ? RoadProduct.where.not_in(field, empty) : RoadProduct.where({field => empty})
  end

  private def lookup(road : Symbol) : Grant::Query::Builder(RoadProduct)
    value = @value
    case road
    when :equal       then RoadProduct.where({field => value})
    when :closed      then RoadProduct.where({field => value..value})
    when :exclusive   then RoadProduct.where({field => ...value})
    when :between     then RoadProduct.where.between(field, value..value)
    when :in, :not_in then list_query(value, road == :not_in)
    when :not         then RoadProduct.all.where_not({field => value})
    when :or          then RoadProduct.where(id: 1_i64).or(field, :eq, value)
    else                   RoadProduct.where(field, road, value)
    end
  end

  private def compare(road : Symbol) : String
    case road
    when :find_by then RoadProduct.find_by({field => @value} of String | Symbol => Value).try(&.id).to_s
    when :exists  then RoadProduct.exists?(attributes(2_i64, @value)).to_s
    when :order   then RoadProduct.where(field, :neq, nil).order(field, :asc).ids.join(',')
    else               ids(lookup(road))
    end
  end

  private def amount_result(value : Grant::Query::Builder::CalculationResult) : String
    raise "Expected a scalar" unless value.is_a?(Value)
    number(value)
  end

  private def read(road : Symbol) : String
    return sql_read(road) if {:having, :raw_where}.includes?(road)
    if {:avg_pair, :sum_pair}.includes?(road)
      pair = RoadProduct.where(id: [1_i64, 3_i64])
      return amount_result(road == :avg_pair ? pair.avg(field) : pair.sum(field))
    end
    aggregate(road)
  end

  private def aggregate(road : Symbol) : String
    row = RoadProduct.where(id: 2_i64)
    case road
    when :sum       then amount_result(row.sum(field))
    when :async_avg then number(row.async_avg(field).wait_with_timeout(10.seconds))
    when :calculate then amount_result(row.calculate(:average, field))
    when :typed_sum then number(row.sum(field, as: Float64))
    when :avg       then amount_result(row.avg(field))
    when :average   then amount_result(row.average(field))
    when :min       then amount_result(row.min(field))
    when :max       then amount_result(row.max(field))
    when :group     then grouped_average
    when :pluck     then number(row.pluck(field).first.first)
    else                 compare(road)
    end
  end

  private def grouped_average : String
    groups = RoadProduct.where(id: 2_i64).group(:id).avg(field)
    raise "Expected grouped averages" unless groups.is_a?(Hash)
    number(groups.values.first)
  end

  # Written SQL uses the physical units chosen by the author of the SQL.
  private def sql_read(road : Symbol) : String
    target = @target
    bind = target && (CURRENT_ADAPTER == "sqlite" ? target : digits(target))
    op = target ? "= ?" : "IS NULL"
    if road == :raw_where
      return ids(target ? RoadProduct.where("#{field} = ?", bind) : RoadProduct.where("#{field} IS NULL"))
    end
    groups = RoadProduct.group(:id)
    result = (target ? groups.having("AVG(#{field}) #{op}", bind) : groups.having("AVG(#{field}) IS NULL")).count
    raise "Expected grouped counts" unless result.is_a?(Hash)
    result.keys.join(',')
  end

  private def step(record : RoadProduct, road : Symbol) : Nil
    value = @value
    if value.is_a?(Int32) || value.is_a?(Float64) || value.is_a?(BigDecimal)
      road == :increment ? record.increment(field, value) : record.decrement(field, value)
    else
      raise "Unsupported arithmetic input"
    end
  end

  private def initial_amount(road : Symbol) : Int64?
    return scale == 18 ? @factor // 4 : 5_i64 * @factor if @replace
    return @target if road == :raw_update
    0_i64 if road == :update_counters || RECORD_STEPS.includes?(road) || !@target
  end

  private def seed(road : Symbol) : Nil
    RoadProduct.where(id: 8_i64).delete_all
    return if {:import, :import_ignore, :import_default, :create, :default, :form, :insert, :insert_bang, :insert_all, :insert_all_bang}.includes?(road)
    return if road == :save && !@replace
    RoadProduct.create!(attributes(8_i64, native(initial_amount(road))))
  end

  private def change(road : Symbol, id : Int64) : Nil
    record = RoadProduct.find!(id)
    attrs = {field => @value} of String | Symbol => Value
    row = RoadProduct.where(id: id)
    case road
    when :save
      record.write_attribute(field, @value)
      record.save!
    when :update          then record.update!(attrs)
    when :update_column   then record.update_column(field, @value)
    when :update_columns  then record.update_columns(attrs)
    when :update_all      then row.update_all(attrs)
    when :upsert          then RoadProduct.upsert(attributes(id, @value))
    when :upsert_all      then RoadProduct.upsert_all([attributes(id, @value)])
    when :update_counters then RoadProduct.update_counters(id, attrs)
    when :raw_update      then row.update_all("#{field} = #{field} #{scale == 18 ? "-" : "+"} 1")
    else
      step(record, road)
      record.save!
    end
  end

  private def money_field : Symbol
    {% for column in RoadProduct.instance_vars %}
      {% if (ann = column.annotation(Grant::Column)) && ann[:money] %}
        return :{{ column.name }} if field == {{ column.name.stringify }}
      {% end %}
    {% end %}
    raise "Expected a Money column"
  end

  # Import takes already typed records. Keep the duplicate-key selection
  # explicit so amount and currency must travel through that list together.
  private def model_write(road : Symbol, id : Int64) : Nil
    attrs = attributes(id, @value)
    if road == :upsert_only
      RoadProduct.upsert_all([attrs], update_only: [money_field])
      return
    end
    record = RoadProduct.new(id: id)
    record.write_attribute(field, @value) unless road == :import_default
    # Isolate this column. An unconverted half in another column would
    # prevent even a correct price from being read back on an older version.
    {"money_18", "decimal_18", "fixed_18_18"}.each { |other| record.write_attribute(other, nil) unless other == field }
    case road
    when :import_ignore then RoadProduct.import([record], ignore_on_duplicate: true)
    when :import_update then RoadProduct.import([record], update_on_duplicate: true, columns: [field])
    else                     RoadProduct.import([record])
    end
  end

  private def write(road : Symbol) : Nil
    id = 8_i64
    return model_write(road, id) if MODEL_INPUTS.includes?(road)
    return change(road, id) if @replace
    attrs = attributes(id, @value)
    case road
    when :create          then RoadProduct.create!(attrs)
    when :save            then RoadProduct.new(attrs).save!
    when :insert          then RoadProduct.insert(attrs)
    when :insert_bang     then RoadProduct.insert!(attrs)
    when :insert_all_bang then RoadProduct.insert_all!([attrs])
    when :insert_all      then RoadProduct.insert_all([attrs])
    when :default         then RoadProduct.create!(id: id)
    when :form
      text = written(@target)
      RoadProduct.create!(attributes(id, @target ? text : nil))
    else change(road, id)
    end
  end

  # Read through the driver, independently of Grant's model converters.
  # Each snapshot includes every row, so a wrong target cannot hide a write.
  private def snapshot : Array(Physical)
    cast = CURRENT_ADAPTER == "mysql" ? "CHAR" : "TEXT"
    currency = money? && !@fixed ? "#{field}_currency" : "NULL"
    sql = "SELECT id, CAST(#{field} AS #{cast}), #{currency}, marked FROM road_products ORDER BY id"
    RoadProduct.adapter.open(&.query_all(sql, as: {Int64, String?, String?, String?}))
  end

  private def stored(state : Array(Physical)) : String
    row = state.find { |entry| entry[0] == 8 }
    return "absent" unless row
    text = row[1].try { |amount| stored_amount(amount) } || "NULL"
    return text if @fixed
    return text unless money? && (row[1] || row[2])
    "#{text} #{row[2] || "NULL"}"
  end

  # SQLite can drop trailing zeros when written SQL does arithmetic on TEXT.
  private def stored_amount(text : String) : String
    return text unless @precision > 18 && CURRENT_ADAPTER == "sqlite"
    whole, _, fraction = text.partition('.')
    places = fraction.rstrip('0')
    scale.zero? && places.empty? ? whole : "#{whole}.#{places.ljust(scale.to_i32, '0')}"
  end

  private def mismatch(label : String, expected : String, actual : String, mark : String = "") : Nil
    return if expected == actual && mark.empty?
    start = @replace ? "replace_" : (@absent ? "collision_" : "")
    if supplement?
      @wrong << "WIDE|#{label}|#{start}#{kind}|#{@precision}|#{scale}|#{@fixed ? "fixed" : "separate"}|#{expected}|#{actual.gsub('|', '/')}|#{mark}"
      return
    end
    @wrong << "CELL|#{label}|#{start}#{kind}|#{money? ? "Money" : "Decimal128"}|#{scale}|#{expected}|#{actual.gsub('|', '/')}|#{mark}"
  end

  private def refusal_text(road : Symbol, answer : String) : String
    return answer unless refusal = restriction(road)
    "#{refusal[0]} #{refusal[1]}"
  end

  private def refused(road : Symbol, label : String, ex : Exception, before : Array(Physical), answer : String) : Nil
    after = snapshot
    message = ex.message.to_s
    error = "#{ex.class} #{message.lines.first?}"
    if before == after
      if refusal = restriction(road)
        return if ex.class.to_s == refusal[0] && message.includes?(refusal[1])
      end
      mismatch(label, refusal_text(road, answer), error, "unchanged #{ex.class}")
    else
      got = physical_result(label, after)
      mismatch("sql.#{label}", answer, got, "#{got == answer ? "correct" : "wrong"} after #{ex.class}")
      if WRITES.includes?(road)
        check_model_read(road, written(expected_units(road)), after, ex.class.to_s)
      end
    end
  end

  private def physical_result(label : String, state : Array(Physical)) : String
    return state.map(&.[0]).join(',') if label.starts_with?("delete_all.")
    return state.compact_map { |entry| entry[0] if entry[3] == "yes" }.join(',') if label.starts_with?("update_all.")
    stored(state)
  end

  private def read_cell(road : Symbol) : Nil
    before = snapshot
    answer = expected_read(road)
    begin
      got = read(road)
    rescue ex : Exception
      return refused(road, road.to_s, ex, before, answer)
    end
    mismatch(road.to_s, refusal_text(road, answer), got)
  end

  private def target_cell(road : Symbol, delete : Bool) : Nil
    label = "#{delete ? "delete_all" : "update_all"}.#{road}"
    answer = selected_ids(road, delete)
    before = snapshot
    begin
      query = lookup(road)
      delete ? query.delete_all : query.update_all(marked: "yes")
    rescue ex : Exception
      return refused(road, label, ex, before, answer)
    end
    actual = delete ? ids(RoadProduct.all) : ids(RoadProduct.where(marked: "yes"))
    wanted = refusal_text(road, answer)
    mismatch(label, wanted, actual)
    mismatch("sql.#{label}", wanted, physical_result(label, snapshot))
  end

  private def write_cell(road : Symbol) : Nil
    seed(road)
    before = snapshot
    units = expected_units(road)
    begin
      write(road)
    rescue ex : Exception
      return refused(road, road.to_s, ex, before, written(units, true))
    end
    state = snapshot
    check_write(road, "sql.#{road}", written(units, true), stored(state))
    check_model_read(road, written(units), state)
  end

  private def check_model_read(road : Symbol, answer : String, state : Array(Physical), error : String = "") : Nil
    begin
      result = saved(RoadProduct.find!(8_i64))
    rescue ex : Exception
      raise "read changed storage" unless state == snapshot
      result = "#{ex.class} #{ex.message.to_s.lines.first?}"
    end
    if error.empty?
      check_write(road, road.to_s, answer, result)
    else
      mismatch(road.to_s, answer, result, "model #{result == answer ? "correct" : "wrong"} following #{error}")
    end
  end

  # Score the code independently of the amount. A fixed code exists only
  # on the model. SQL still verifies the amount and the pre-error snapshot.
  private def check_write(road : Symbol, label : String, answer : String, result : String) : Nil
    if restriction(road) || !supplement? || (@fixed && label.starts_with?("sql."))
      return mismatch(label, refusal_text(road, answer), result)
    end
    amount, _, currency = answer.partition(' ')
    actual, _, code = result.partition(' ')
    mismatch("#{label}.amount", amount, actual)
    mismatch("#{label}.currency", currency, code)
  end

  private def supplement? : Bool
    @fixed || @precision > 18
  end

  private def check_reads : Nil
    READS.each do |road|
      next if @absent && !LOOKUPS.includes?(road) && !{:find_by, :exists}.includes?(road)
      read_cell(road)
    end
    LOOKUPS.each do |road|
      target_cell(road, false)
      RoadProduct.all.update_all(marked: nil)
      target_cell(road, true)
      prepare
    end
  end

  private def check_writes : Nil
    WRITES.each do |road|
      next if @replace && !REPLACEMENTS.includes?(road)
      next if {:default, :import_default}.includes?(road) && kind != :own
      next if MODEL_INPUTS.includes?(road) && !{:own, :nil}.includes?(kind)
      next if road == :upsert_only && !money?
      next if RECORD_STEPS.includes?(road) && !{:int, :big, :float}.includes?(kind)
      write_cell(road)
    end
  end

  # Known wide-column issue. SQLite orders TEXT lexically, so "100.00"
  # sorts before "9.50". Pin the three results until that issue is fixed.
  private def check_wide_order : Nil
    low = native(950_i64)
    high = native(10_000_i64)
    RoadProduct.create!(attributes(1_i64, low))
    RoadProduct.create!(attributes(2_i64, high))
    text_order = CURRENT_ADAPTER == "sqlite"
    mismatch("order", text_order ? "2,1" : "1,2", RoadProduct.order(field, :asc).ids.join(','))
    mismatch("gteq", text_order ? "1" : "1,2", ids(RoadProduct.where(field, :gteq, low)))
    mismatch("range", text_order ? "" : "1,2", ids(RoadProduct.where({field => low..high})))
  end

  def check : Array(String)
    if supplement?
      RoadProduct.all.delete_all
      check_wide_order if @precision > 18 && scale == 2 && kind == :own && !@replace
      check_writes
      return @wrong
    end
    prepare
    check_reads unless @replace
    return @wrong if @absent
    check_writes
    @wrong
  end
end

describe "decimal amounts through public reads and writes" do
  before_all { RoadProduct.migrator.drop_and_create }
  after_all { RoadProduct.migrator.drop }

  {false, true}.each do |money|
    {0_u8, 2_u8, 4_u8, 18_u8}.each do |places|
      it "keeps amounts or refuses them for #{money ? "Money" : "Decimal128"} at scale #{places}" do
        wrong = [] of String
        DecimalRoad::INPUTS.each do |kind|
          wrong.concat(DecimalRoad.new(places, money, kind).check)
          if (places == 2 || places == 4) && kind != :nil
            wrong.concat(DecimalRoad.new(places, money, kind, absent: true).check)
          end
        end
        wrong.concat(DecimalRoad.new(places, money, :own, replace: true).check) if money
        fail wrong.join('\n') unless wrong.empty?
        wrong.should be_empty
      end
    end
  end

  {18_u8, 19_u8, 38_u8}.each do |precision|
    {false, true}.each do |fixed|
      next if precision == 18 && !fixed # Already covered above.
      {0_u8, 2_u8, 4_u8, 18_u8}.each do |places|
        it "keeps amount and currency together for every Money column (#{precision}, #{places}, fixed=#{fixed})" do
          wrong = [] of String
          DecimalRoad::INPUTS.each do |kind|
            wrong.concat(DecimalRoad.new(places, true, kind, precision: precision, fixed: fixed).check)
          end
          wrong.concat(DecimalRoad.new(places, true, :own, replace: true, precision: precision, fixed: fixed).check)
          fail wrong.join('\n') unless wrong.empty?
          wrong.should be_empty
        end
      end
    end
  end
end
