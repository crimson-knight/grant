require "../../spec_helper"
require "../../support/crystal_compiler"
require "../../support/write_sql_capture"

# One table: every type of amount through every call that adds to a column.
#
# A row names a type, an amount of it, and what the calls leave in the column,
# written by hand. A refused amount has its error and whole message instead. The
# last examples check that every type which a column can hold and every number
# type has a row, so a new type without one fails by name, and that the calls a
# row leaves out do not compile.
#
# - `increment` and `decrement` change the record only.
# - `update_counters` changes the row only.
# - `increment!` and `decrement!` change both.
# - `increment_counter` and `decrement_counter` take an `Int32`, change the row only.

{% begin %}
  class DecimalAmountItem < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_amount_items

    column id : Int64, primary: true
    column price : BigDecimal?, precision: 15, scale: 2
    {% if env("CURRENT_ADAPTER") == "mysql" %}
      column ratio : BigDecimal?, column_type: "DECIMAL(65,30)"
    {% else %}
      column ratio : BigDecimal?
    {% end %}
    column views : Int64?
    column score : Float64?
  end
{% end %}

module DecimalAmounts
  # The types that have a row; the macros below fill it in.
  TYPES = [] of Nil

  ON_THE_RECORD_ONLY = {"increment", "decrement"}
  ON_THE_ROW_ONLY    = {"update_counters", "increment_counter", "decrement_counter"}

  # A saved record: `price` 10.10, `views` 1, `score` 1.5 and `ratio` null.
  def self.item : DecimalAmountItem
    DecimalAmountItem.create!(price: BigDecimal.new("10.10"), views: 1_i64, score: 1.5)
  end

  # What *column* holds in the record, and in its row. By the name as a string,
  # since `read_attribute` with a symbol gives the text of a decimal.
  def self.values(item : DecimalAmountItem, column : Symbol) : {Grant::Columns::Type, Grant::Columns::Type}
    {item.read_attribute(column.to_s), DecimalAmountItem.find!(item.id!).read_attribute(column.to_s)}
  end

  # Expects *sum* where *call* writes, and the old value everywhere else.
  def self.expect_sum(call : String, column : Symbol, sum : BigDecimal | Int64 | Float64, & : DecimalAmountItem -> _) : Nil
    item = self.item
    old, _ = values(item, column)
    yield item
    record = ON_THE_ROW_ONLY.includes?(call) ? old : sum
    row = ON_THE_RECORD_ONLY.includes?(call) ? old : sum
    values(item, column).should eq({record, row})
  end

  # Expects *error* with the whole *message*, no write, and both values as they were.
  def self.expect_refusal(column : Symbol, error : T.class, message : String, & : DecimalAmountItem -> _) : Nil forall T
    item = self.item
    before = values(item, column)
    WriteSqlCapture.statements do
      expect_raises(error, /\A#{Regex.escape(message)}\z/) { yield item }
    end.should be_empty
    values(item, column).should eq(before)
  end

  ROOT = File.expand_path("../../..", __DIR__)

  # What the compiler says about a program that makes *call*: "compiles", or its errors.
  def self.compiler_answer(call : String) : String
    source = File.tempfile("decimal_amounts", ".cr", dir: ROOT) do |file|
      file.puts <<-CRYSTAL
        require "./src/grant/big_decimal"
        require "./src/grant"
        require "./src/adapter/sqlite"

        class Item < Grant::Base
          connection sqlite
          table items
          column id : Int64, primary: true
          column price : BigDecimal?, precision: 15, scale: 2
        end

        item = Item.new
        #{call}
        CRYSTAL
    end
    errors = IO::Memory.new
    status = Process.run(spec_crystal_compiler, ["build", "--no-codegen", "--no-color", source.path], error: errors, chdir: ROOT)
    status.success? ? "compiles" : errors.to_s
  ensure
    source.try(&.delete)
  end
end

# Calls *call* on *item*, as an app writes it.
private macro call_with(call, item, column, amount)
  {% if call == "update_counters" %}
    DecimalAmountItem.update_counters({{item}}.id!, { {{column}} => {{amount}} })
  {% elsif call.ends_with?("_counter") %}
    DecimalAmountItem.{{call.id}}({{column}}, {{item}}.id!, by: {{amount}})
  {% else %}
    {{item}}.{{call.id}}({{column}}, {{amount}})
  {% end %}
end

# A row of the table: the calls that add *amount* leave *sum*, the ones that take
# it away leave *difference*. *through* lists the calls that take the type.
private macro adds(type, amount, column, sum, difference, through)
  {% DecimalAmounts::TYPES << type.resolve %}
  {% for call in through %}
    it {{"#{type}: #{call.id} of #{amount} on #{column.id}"}} do
      DecimalAmounts.expect_sum({{call}}, {{column}}, {{call.starts_with?("decrement") ? difference : sum}}) do |item|
        call_with({{call}}, item, {{column}}, {{amount}})
      end
    end
  {% end %}
end

# A row of the table whose amount is refused with *error* and *message*.
private macro refuses(type, amount, column, error, message, through)
  {% DecimalAmounts::TYPES << type.resolve %}
  {% for call in through %}
    it {{"#{type}: #{call.id} of #{amount} on #{column.id} is refused"}} do
      DecimalAmounts.expect_refusal({{column}}, {{error}}, {{message}}) do |item|
        call_with({{call}}, item, {{column}}, {{amount}})
      end
    end
  {% end %}
end

# A row of the table: *call* is refused by the compiler, whose answer holds *answer*.
private macro does_not_compile(call, answer)
  it {{"does not compile: #{call.id}"}} do
    DecimalAmounts.compiler_answer({{call}}).should contain({{answer}})
  end
end

# A row of the table: no call compiles with an amount of *types*.
private macro takes_none_of(*types)
  {% for type in types %}
    {% DecimalAmounts::TYPES << type.resolve %}
  {% end %}
end

private def dec(text : String) : BigDecimal
  BigDecimal.new(text)
end

private def exact(text : String) : Grant::Decimal128
  Grant::Decimal128.parse(text)
end

describe "Amounts added to a column" do
  before_all { DecimalAmountItem.migrator.drop_and_create }

  describe "a decimal column: price holds 10.10" do
    adds Int8, 2_i8, :price, dec("12.10"), dec("8.10"), %w[increment decrement increment! decrement! update_counters]
    adds Int16, 2_i16, :price, dec("12.10"), dec("8.10"), %w[increment decrement increment! decrement! update_counters]
    adds Int32, 2, :price, dec("12.10"), dec("8.10"), %w[increment decrement increment! decrement! update_counters increment_counter decrement_counter]
    adds Int64, 2_i64, :price, dec("12.10"), dec("8.10"), %w[increment decrement increment! decrement! update_counters]
    adds Int128, 2_i128, :price, dec("12.10"), dec("8.10"), %w[increment decrement]
    adds UInt8, 2_u8, :price, dec("12.10"), nil, %w[increment]
    adds UInt16, 2_u16, :price, dec("12.10"), nil, %w[increment]
    adds UInt32, 2_u32, :price, dec("12.10"), nil, %w[increment]
    adds UInt64, 2_u64, :price, dec("12.10"), nil, %w[increment]
    adds UInt128, 2_u128, :price, dec("12.10"), nil, %w[increment]
    adds Float32, 0.2_f32, :price, dec("10.30"), dec("9.90"), %w[increment decrement increment! decrement! update_counters]
    adds Float64, 0.2, :price, dec("10.30"), dec("9.90"), %w[increment decrement increment! decrement! update_counters]
    adds BigDecimal, dec("0.20"), :price, dec("10.30"), dec("9.90"), %w[increment decrement increment! decrement! update_counters]
    adds Grant::Decimal128, exact("0.20"), :price, dec("10.30"), dec("9.90"), %w[increment decrement increment! decrement! update_counters]
    adds String, "0.20", :price, dec("10.30"), nil, %w[update_counters]
    adds String, " -0.20 ", :price, dec("9.90"), nil, %w[update_counters]

    refuses Float32, Float32::NAN, :price, ArgumentError, "Cannot add NaN to the decimal column price", %w[increment decrement increment! decrement! update_counters]
    refuses Float32, Float32::INFINITY, :price, ArgumentError, "Cannot add Infinity to the decimal column price", %w[increment increment! update_counters]
    refuses Float32, Float32::INFINITY, :price, ArgumentError, "Cannot add -Infinity to the decimal column price", %w[decrement decrement!]
    refuses Float64, Float64::NAN, :price, ArgumentError, "Cannot add NaN to the decimal column price", %w[increment decrement increment! decrement! update_counters]
    refuses Float64, Float64::INFINITY, :price, ArgumentError, "Cannot add Infinity to the decimal column price", %w[increment increment! update_counters]
    refuses Float64, Float64::INFINITY, :price, ArgumentError, "Cannot add -Infinity to the decimal column price", %w[decrement decrement!]
    refuses Float64, -Float64::INFINITY, :price, ArgumentError, "Cannot add -Infinity to the decimal column price", %w[increment increment! update_counters]
    refuses Float64, -Float64::INFINITY, :price, ArgumentError, "Cannot add Infinity to the decimal column price", %w[decrement decrement!]

    refuses String, "ten", :price, ArgumentError, "Invalid decimal: \"ten\"", %w[update_counters]
    refuses String, "", :price, ArgumentError, "Invalid decimal: \"\"", %w[update_counters]
    refuses Nil, nil, :price, ArgumentError, "Cannot add nil to the decimal column price", %w[update_counters]
    refuses Bool, true, :price, ArgumentError, "Cannot add true to the decimal column price", %w[update_counters]
    refuses Time, Time.utc(2020, 1, 2, 3, 4, 5), :price, ArgumentError, "Cannot add #{Time.utc(2020, 1, 2, 3, 4, 5).inspect} to the decimal column price", %w[update_counters]
    refuses UUID, UUID.empty, :price, ArgumentError, "Cannot add #{UUID.empty.inspect} to the decimal column price", %w[update_counters]
    refuses Bytes, Bytes[1, 2], :price, ArgumentError, "Cannot add Bytes[1, 2] to the decimal column price", %w[update_counters]
    refuses Grant::Money, Grant::Money.new(exact("0.20"), "USD"), :price, ArgumentError, "Cannot add #{Grant::Money.new(exact("0.20"), "USD").inspect} to the decimal column price", %w[update_counters]
    refuses Grant::StoredDecimal, Grant::StoredDecimal.new(exact("0.20"), true), :price, ArgumentError, "Cannot add #{Grant::StoredDecimal.new(exact("0.20"), true).inspect} to the decimal column price", %w[update_counters]
    refuses Array(String), ["1"], :price, ArgumentError, "Cannot add [\"1\"] to the decimal column price", %w[update_counters]
    refuses Array(Int16), [1_i16], :price, ArgumentError, "Cannot add [1] to the decimal column price", %w[update_counters]
    refuses Array(Int32), [1], :price, ArgumentError, "Cannot add [1] to the decimal column price", %w[update_counters]
    refuses Array(Int64), [1_i64], :price, ArgumentError, "Cannot add [1] to the decimal column price", %w[update_counters]
    refuses Array(Float32), [1.5_f32], :price, ArgumentError, "Cannot add [1.5] to the decimal column price", %w[update_counters]
    refuses Array(Float64), [1.5], :price, ArgumentError, "Cannot add [1.5] to the decimal column price", %w[update_counters]
    refuses Array(Bool), [true], :price, ArgumentError, "Cannot add [true] to the decimal column price", %w[update_counters]
    refuses Array(UUID), [UUID.empty], :price, ArgumentError, "Cannot add #{[UUID.empty]} to the decimal column price", %w[update_counters]
    refuses Array(Time), [Time.utc(2020, 1, 2)], :price, ArgumentError, "Cannot add #{[Time.utc(2020, 1, 2)]} to the decimal column price", %w[update_counters]
    refuses Array(BigDecimal), [dec("0.5")], :price, ArgumentError, "Cannot add #{[dec("0.5")]} to the decimal column price", %w[update_counters]
    refuses Array(Grant::Decimal128), [exact("0.5")], :price, ArgumentError, "Cannot add #{[exact("0.5")]} to the decimal column price", %w[update_counters]
  end

  describe "at the boundary: the smallest and the largest amount of a type, on null" do
    adds Int8, Int8::MIN, :ratio, dec("-128"), nil, %w[increment increment! update_counters]
    adds Int8, Int8::MAX, :ratio, dec("127"), dec("-127"), %w[increment decrement increment! decrement! update_counters]
    adds Int16, Int16::MIN, :ratio, dec("-32768"), nil, %w[increment increment! update_counters]
    adds Int16, Int16::MAX, :ratio, dec("32767"), dec("-32767"), %w[increment decrement increment! decrement! update_counters]
    adds Int32, Int32::MIN, :ratio, dec("-2147483648"), dec("2147483648"), %w[increment increment! update_counters increment_counter decrement_counter]
    adds Int32, Int32::MAX, :ratio, dec("2147483647"), dec("-2147483647"), %w[increment decrement increment! decrement! update_counters increment_counter decrement_counter]
    adds Int64, Int64::MIN, :ratio, dec("-9223372036854775808"), nil, %w[increment increment! update_counters]
    adds Int64, Int64::MAX, :ratio, dec("9223372036854775807"), dec("-9223372036854775807"), %w[increment decrement increment! decrement! update_counters]
    adds Int128, Int128::MIN, :ratio, dec("-170141183460469231731687303715884105728"), nil, %w[increment]
    adds Int128, Int128::MAX, :ratio, dec("170141183460469231731687303715884105727"), dec("-170141183460469231731687303715884105727"), %w[increment decrement]
    adds UInt8, UInt8::MIN, :ratio, dec("0"), nil, %w[increment]
    adds UInt8, UInt8::MAX, :ratio, dec("255"), nil, %w[increment]
    adds UInt16, UInt16::MAX, :ratio, dec("65535"), nil, %w[increment]
    adds UInt32, UInt32::MAX, :ratio, dec("4294967295"), nil, %w[increment]
    adds UInt64, UInt64::MAX, :ratio, dec("18446744073709551615"), nil, %w[increment]
    adds UInt128, UInt128::MAX, :ratio, dec("340282366920938463463374607431768211455"), nil, %w[increment]
    adds Float32, Float32::MAX, :ratio, dec("3.4028235e38"), dec("-3.4028235e38"), %w[increment decrement]
    adds Float32, Float32::MIN_SUBNORMAL, :ratio, dec("1.0e-45"), dec("-1.0e-45"), %w[increment decrement]
    adds Float64, Float64::MAX, :ratio, dec("1.7976931348623157e308"), dec("-1.7976931348623157e308"), %w[increment decrement]
    adds Float64, Float64::MIN_SUBNORMAL, :ratio, dec("5.0e-324"), dec("-5.0e-324"), %w[increment decrement]
    adds Grant::Decimal128, exact("99999999999999999999999999999999999999"), :ratio, dec("99999999999999999999999999999999999999"), dec("-99999999999999999999999999999999999999"), %w[increment decrement]
    adds Grant::Decimal128, exact("0.00000000000000000000000000000000000001"), :ratio, dec("1e-38"), dec("-1e-38"), %w[increment decrement]
    adds Int8, Int8::MIN + 1, :ratio, dec("-127"), dec("127"), %w[decrement decrement!]
    adds Int16, Int16::MIN + 1, :ratio, dec("-32767"), dec("32767"), %w[decrement decrement!]
    adds Int32, Int32::MIN + 1, :ratio, dec("-2147483647"), dec("2147483647"), %w[decrement decrement!]
    adds Int64, Int64::MIN + 1, :ratio, dec("-9223372036854775807"), dec("9223372036854775807"), %w[decrement decrement!]
    adds Int128, Int128::MIN + 1, :ratio, dec("-170141183460469231731687303715884105727"), dec("170141183460469231731687303715884105727"), %w[decrement]
    adds UInt16, UInt16::MIN, :ratio, dec("0"), nil, %w[increment]
    adds UInt32, UInt32::MIN, :ratio, dec("0"), nil, %w[increment]
    adds UInt64, UInt64::MIN, :ratio, dec("0"), nil, %w[increment]
    adds UInt128, UInt128::MIN, :ratio, dec("0"), nil, %w[increment]
    adds Float32, Float32::MIN, :ratio, dec("-3.4028235e38"), dec("3.4028235e38"), %w[increment decrement]
    adds Float64, Float64::MIN, :ratio, dec("-1.7976931348623157e308"), dec("1.7976931348623157e308"), %w[increment decrement]
    adds Grant::Decimal128, exact("-99999999999999999999999999999999999999"), :ratio, dec("-99999999999999999999999999999999999999"), dec("99999999999999999999999999999999999999"), %w[increment decrement]
  end

  describe "just past the boundary: the smallest integer has no opposite to add" do
    refuses Int8, Int8::MIN, :ratio, OverflowError, "Arithmetic overflow", %w[decrement decrement!]
    refuses Int16, Int16::MIN, :ratio, OverflowError, "Arithmetic overflow", %w[decrement decrement!]
    refuses Int32, Int32::MIN, :ratio, OverflowError, "Arithmetic overflow", %w[decrement decrement!]
    refuses Int64, Int64::MIN, :ratio, OverflowError, "Arithmetic overflow", %w[decrement decrement!]
    refuses Int128, Int128::MIN, :ratio, OverflowError, "Arithmetic overflow", %w[decrement]
  end

  # The addition itself is the one of the column's own type, and `update_counters`
  # hands the amount to the database, which adds it by its own rules. The calls
  # on a record refuse an exact amount, whose digits the column could not keep.
  describe "a column of another type: views holds 1 and score 1.5" do
    adds Int8, 2_i8, :views, 3_i64, -1_i64, %w[increment decrement increment! decrement! update_counters]
    adds Int16, 2_i16, :views, 3_i64, -1_i64, %w[increment decrement increment! decrement! update_counters]
    adds Int32, 2, :views, 3_i64, -1_i64, %w[increment decrement increment! decrement! update_counters increment_counter decrement_counter]
    adds Int64, 5_000_000_000_i64, :views, 5_000_000_001_i64, -4_999_999_999_i64, %w[increment decrement increment! decrement! update_counters]
    adds Int32, 2, :score, 3.5, -0.5, %w[increment decrement increment! decrement! update_counters increment_counter decrement_counter]
    adds Float32, 0.25_f32, :score, 1.75, 1.25, %w[increment decrement increment! decrement! update_counters]
    adds Float64, 0.25, :score, 1.75, 1.25, %w[increment decrement increment! decrement! update_counters]

    refuses Int64, Int64::MAX, :views, OverflowError, "Arithmetic overflow", %w[increment increment!]
    refuses Float64, 0.25, :views, Exception, "Type mismatch for views: expected (Int64 | Nil) but got Float64", %w[increment decrement increment! decrement!]
    refuses BigDecimal, dec("2"), :views, ArgumentError, "Cannot add the BigDecimal 2.0 to views, which is not a BigDecimal column", %w[increment increment!]
    refuses BigDecimal, dec("2"), :views, ArgumentError, "Cannot add the BigDecimal -2.0 to views, which is not a BigDecimal column", %w[decrement decrement!]
    refuses BigDecimal, dec("0.25"), :score, ArgumentError, "Cannot add the BigDecimal 0.25 to score, which is not a BigDecimal column", %w[increment increment!]
    refuses BigDecimal, dec("0.25"), :score, ArgumentError, "Cannot add the BigDecimal -0.25 to score, which is not a BigDecimal column", %w[decrement decrement!]
    refuses Grant::Decimal128, exact("2"), :views, ArgumentError, "Cannot add the Grant::Decimal128 2 to views, which is not a BigDecimal column", %w[increment increment!]
    refuses Grant::Decimal128, exact("2"), :views, ArgumentError, "Cannot add the Grant::Decimal128 -2 to views, which is not a BigDecimal column", %w[decrement decrement!]
    refuses Grant::Decimal128, exact("0.25"), :score, ArgumentError, "Cannot add the Grant::Decimal128 0.25 to score, which is not a BigDecimal column", %w[increment increment!]
    refuses Grant::Decimal128, exact("0.25"), :score, ArgumentError, "Cannot add the Grant::Decimal128 -0.25 to score, which is not a BigDecimal column", %w[decrement decrement!]
  end

  # The compiler answers here, so each row is a small program of its own.
  describe "an amount that a call does not take" do
    takes_none_of BigInt, BigFloat, BigRational

    it "compiles with an amount from the table, which is the control for the rows below" do
      DecimalAmounts.compiler_answer("item.increment!(:price, 1_i8)").should eq("compiles")
      DecimalAmounts.compiler_answer("Item.update_counters(1_i64, {:price => 1_i8})").should eq("compiles")
    end

    does_not_compile "item.decrement(:price, 1_u8)", "wrong number of arguments for 'UInt8#-'"
    does_not_compile "item.decrement!(:price, 1_u8)", "wrong number of arguments for 'UInt8#-'"
    does_not_compile "item.increment!(:price, 1_u8)", "implicit cast of UInt8"
    does_not_compile "item.increment!(:price, 1_u64)", "not UInt64"
    does_not_compile "item.increment!(:price, 1_i128)", "not Int128"
    does_not_compile "Item.update_counters(1_i64, {:price => 1_u8})", "implicit cast of UInt8"
    does_not_compile "Item.update_counters(1_i64, {:price => 1_i128})", "not Int128"
    does_not_compile "amount = 1_i64; Item.increment_counter(:price, 1_i64, by: amount)", "not Int64"
    does_not_compile "Item.decrement_counter(:price, 1_i64, by: 0.5)", "not Float64"
    does_not_compile %(item.increment(:price, "0.2")), "not String"
    does_not_compile "item.increment(:price, nil)", "not Nil"
    does_not_compile "item.increment(:price, BigInt.new(1))", "not BigInt"
    does_not_compile "item.increment(:price, BigFloat.new(1))", "not (BigDecimal | BigFloat)"
    does_not_compile "item.increment(:price, BigRational.new(1))", "not BigRational"
    does_not_compile "Item.update_counters(1_i64, {:price => BigInt.new(1)})", "not BigInt"
  end

  describe "the table" do
    it "has a row for every type a column can hold and every number type" do
      missing = [] of String
      {% begin %}
        {% numbers = Number.all_subclasses.reject { |type| type.abstract? || !type.type_vars.empty? } %}
        {% for type in Grant::Columns::Type.resolve.union_types + numbers %}
          {% unless DecimalAmounts::TYPES.includes?(type) %}
            missing << {{type.stringify}}
          {% end %}
        {% end %}
      {% end %}
      missing.should be_empty
    end
  end
end
