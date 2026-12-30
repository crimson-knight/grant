require "../../spec_helper"

# `increment` and `decrement` on a number column that is empty.
#
# The rules, in the words an app can rely on:
RULE_FROM_ZERO = "an empty column counts from 0, in its own type"
RULE_NO_ROOM   = "an amount that the column cannot hold raises \"Arithmetic overflow\", and the column stays empty"
RULE_AS_ZERO   = "an empty column and one that holds 0 give the same answer"

{% begin %}
  class EmptyNumberRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table empty_number_rows

    column id : Int64, primary: true
    column tiny : Int8?
    column small : Int16?
    column whole : Int32?
    column large : Int64?
    column single : Float32?
    column ratio : Float64?
    column label : String?
  end
{% end %}

# The facts of the walk: each number column with the range that its type holds,
# and each amount as the type that an app passes. What must come out is worked
# out in `Int128`, apart from Grant's code.
module EmptyNumberWalk
  RANGES = {
    "tiny"  => {-128_i128, 127_i128},
    "small" => {-32_768_i128, 32_767_i128},
    "whole" => {-2_147_483_648_i128, 2_147_483_647_i128},
    "large" => {-9_223_372_036_854_775_808_i128, 9_223_372_036_854_775_807_i128},
  }
  FLOATS = {"single", "ratio"}
  CALLS  = {"increment", "decrement"}

  # What a call leaves: the class and the number of the column, or the error.
  def self.answer(row : EmptyNumberRow, column : String, & : -> _) : String
    yield
    value = row.read_attribute(column)
    "#{value.class} #{value}"
  rescue error : OverflowError
    "OverflowError (#{error.message}), the column holds #{row.read_attribute(column).inspect}"
  rescue error
    "#{error.class} (#{error.message}), the column holds #{row.read_attribute(column).inspect}"
  end

  # The answer for an empty column and a whole *amount* whose type starts at *lowest*.
  def self.expected(column : String, call : String, amount : Int128, lowest : Int128) : String
    sum = call == "increment" ? amount : -amount
    refused = "OverflowError (Arithmetic overflow), the column holds nil"
    return refused if call == "decrement" && amount == lowest
    case column
    when "single" then "Float32 #{sum.to_f32}"
    when "ratio"  then "Float64 #{sum.to_f64}"
    else
      low, high = RANGES[column]
      return refused unless low <= sum <= high
      "#{{"tiny" => "Int8", "small" => "Int16", "whole" => "Int32", "large" => "Int64"}[column]} #{sum}"
    end
  end
end

describe "Adding to a number column that is empty" do
  before_all { EmptyNumberRow.migrator.drop_and_create }

  it "keeps the rules for every column type, amount and call" do
    broken = [] of String
    cases = 0_u32
    # Every amount type with its ends, and with the ends of the next smaller type
    # and one step outside them, for both calls.
    {% for fact in [
                     {Int8, "[] of Int8"},
                     {Int16, "[-129_i16, -128_i16, 128_i16, 129_i16]"},
                     {Int32, "[-32_769, -32_768, 32_768, 32_769]"},
                     {Int64, "[-2_147_483_649_i64, -2_147_483_648_i64, 2_147_483_648_i64, 2_147_483_649_i64]"},
                   ] %}
      {% amount_type = fact[0] %}
      amounts = [{{amount_type}}::MIN, {{amount_type}}::MIN + 1, {{amount_type}}.new(-1), {{amount_type}}.new(0), {{amount_type}}.new(1), {{amount_type}}::MAX]
      (amounts + {{fact[1].id}}).each do |amount|
        (EmptyNumberWalk::RANGES.keys + EmptyNumberWalk::FLOATS.to_a).each do |column|
          EmptyNumberWalk::CALLS.each do |call|
            cases += 1
            expected = EmptyNumberWalk.expected(column, call, amount.to_i128, {{amount_type}}::MIN.to_i128)
            row = EmptyNumberRow.new
            given = EmptyNumberWalk.answer(row, column) { call == "increment" ? row.increment(column, amount) : row.decrement(column, amount) }
            rule = expected.starts_with?("OverflowError") ? RULE_NO_ROOM : RULE_FROM_ZERO
            broken << "#{rule}: #{call} of #{amount} (#{amount.class}) on #{column} gives #{given}, not #{expected}" unless given == expected

            zero = EmptyNumberRow.new(tiny: 0_i8, small: 0_i16, whole: 0, large: 0_i64, single: 0.0_f32, ratio: 0.0)
            from_zero = EmptyNumberWalk.answer(zero, column) { call == "increment" ? zero.increment(column, amount) : zero.decrement(column, amount) }
            same = from_zero == given.sub("the column holds nil", "the column holds #{zero.read_attribute(column).inspect}")
            broken << "#{RULE_AS_ZERO}: #{call} of #{amount} (#{amount.class}) on #{column} gives #{given}, and #{from_zero} from 0" unless same
          end
        end
      end
    {% end %}
    broken.should be_empty
    cases.should eq(432)
  end

  it "adds a float to a float column, and refuses it in a whole-number column" do
    row = EmptyNumberRow.new
    row.increment(:single, 0.25).single.should eq(0.25_f32)
    row.decrement(:ratio, 0.25_f32).ratio.should eq(-0.25)
    expect_raises(Exception, "Type mismatch for large: expected (Int64 | Nil) but got Float64") { row.increment(:large, 0.25) }
    row.large.should be_nil
  end

  it "stores the count of a new record through increment! and decrement!" do
    row = EmptyNumberRow.new
    row.increment!(:large, 5_000_000_000_i64)
    row.decrement!(:ratio, 2)
    row.increment!(:tiny)
    found = EmptyNumberRow.find!(row.id!)
    {found.large, found.ratio, found.tiny}.should eq({5_000_000_000_i64, -2.0, 1_i8})
  end

  it "stores the count of a stored record through increment! and decrement!" do
    row = EmptyNumberRow.create!
    row.increment!(:small).increment!(:large, 5_000_000_000_i64).decrement!(:single, 2).increment!(:whole)
    found = EmptyNumberRow.find!(row.id!)
    [row, found].each { |record| {record.small, record.large, record.single, record.whole}.should eq({1_i16, 5_000_000_000_i64, -2.0_f32, 1}) }
    row.changed?.should be_false
  end

  it "writes nothing when the amount does not fit" do
    row = EmptyNumberRow.create!
    expect_raises(OverflowError, "Arithmetic overflow") { row.increment!(:tiny, 128) }
    row.tiny.should be_nil
    EmptyNumberRow.find!(row.id!).tiny.should be_nil
  end

  it "still names a column that holds no number" do
    row = EmptyNumberRow.new(label: "a")
    expect_raises(ArgumentError, "Cannot increment non-numeric attribute label") { row.increment(:label) }
  end
end
