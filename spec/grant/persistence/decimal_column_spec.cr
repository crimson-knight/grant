require "../../spec_helper"
require "../../support/test_connection"

{% begin %}
  class DecimalWalkRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_walk_rows

    column id : Int64, primary: true
    column whole : BigDecimal?, precision: 24, scale: 0
    column price : BigDecimal?, precision: 24, scale: 2
    column rate : BigDecimal?, precision: 24, scale: 4
    {% if env("CURRENT_ADAPTER") == "mysql" %}
      column ratio : BigDecimal?, column_type: "DECIMAL(65,30)"
    {% else %}
      column ratio : BigDecimal?
    {% end %}
  end
{% end %}

# The proof of `Grant::Counters::DecimalColumn`: one declaration of the facts, the
# allowed moves and the expected answers.
#
# Facts: the kind of column (scale 0, 2, 4, none), the stored value and the amount.
# Rules: `RULE_SUM` to `RULE_DIGITS`. A wrong answer names the rule it breaks.
# Moves: add the amount, add it again, subtract it.
#
# Every number is a whole count of hundredths of the column's smallest unit, so
# the expected answers need integers only. The unit of the column without a scale
# is a millionth.
module DecimalWalk
  record Kind, column : Symbol, decimals : UInt8, scale : Int16?

  KINDS = [
    Kind.new(:whole, 0_u8, 0_i16),
    Kind.new(:price, 2_u8, 2_i16),
    Kind.new(:rate, 4_u8, 4_i16),
    Kind.new(:ratio, 6_u8, nil),
  ]

  RULE_SUM    = "the new value is the exact sum, rounded half away from zero at the declared scale"
  RULE_NULL   = "a null column counts as 0"
  RULE_SAME   = "the record in memory and the row hold the same decimal"
  RULE_WHOLE  = "a whole sum stays exact in all 64 bits"
  RULE_DIGITS = "on SQLite the sum is exact while neither number has a digit past the 15th of the larger one"

  # In units: null, zero, small ones, one that a subtraction nearly cancels, 15
  # digits, 15 digits with whole + declared digits past the 15th, and one past 2^53.
  STORED = [nil, 0_i128, 1_i128, -1_i128, 10_i128, 1010_i128, -1010_i128, 1_000_000_100_000_i128, 333_333_333_333_333_i128,
            -999_999_999_999_999_i128, 123_456_789_012_341_000_i128, 9_007_199_254_740_993_i128]

  # In hundredths of a unit: whole units, halves, and parts just beside a half.
  AMOUNTS = [100_i128, -100_i128, 2000_i128, -2000_i128, 101_000_i128, -101_000_i128, 200_000_i128, -100_000_000_000_000_i128,
             33_333_333_333_333_300_i128, 50_i128, -50_i128, 49_i128, -51_i128, 150_i128, 1_i128]

  # How one amount is added to a column of the rows with these ids.
  alias Change = Kind, BigDecimal, Array(Int64) ->

  def self.decimal(hundredths : Int128, kind : Kind) : BigDecimal
    BigDecimal.new(BigInt.new(hundredths), kind.decimals + 2)
  end

  def self.amounts(kind : Kind) : Array(Int128)
    kind.scale ? AMOUNTS : AMOUNTS.select(&.divisible_by?(100))
  end

  # `RULE_SUM` in whole numbers.
  def self.expected(stored : Int128, amount : Int128, kind : Kind) : Int128
    sum = stored + amount
    return sum unless kind.scale
    units, rest = sum.abs.divmod(100)
    units += 1 if rest >= 50
    (sum < 0 ? -units : units) * 100
  end

  # `RULE_WHOLE` and `RULE_DIGITS`: whether this database promises the exact decimal.
  def self.promised?(stored : Int128, amount : Int128, kind : Kind) : Bool
    return true if CURRENT_ADAPTER != "sqlite" || kind.scale == 0
    past_the_fifteenth = {stored.abs // 100, amount.abs // 100}.max.to_s.size - 15
    return true if past_the_fifteenth <= 0
    step = 100_i128 * 10_i128 ** past_the_fifteenth
    stored.divisible_by?(step) && amount.divisible_by?(step)
  end

  # The rule that a wrong sum breaks, in memory or in the *row*.
  def self.broken_rule(stored : Int128?, amount : Int128, kind : Kind, row : Bool) : String
    return RULE_NULL if stored.nil?
    return RULE_SUM unless row
    return RULE_WHOLE if kind.scale == 0 && amount.divisible_by?(100)
    on_sqlite = CURRENT_ADAPTER == "sqlite"
    on_sqlite && (kind.scale.nil? || stored.abs.to_s.size > 15) ? RULE_DIGITS : RULE_SUM
  end

  # Walks every stored value with every amount of one kind of column through the
  # moves. Returns the wrong answers and how many answers were compared.
  def self.wrong_answers(kind : Kind, change : Change) : {Array(String), UInt16}
    list_of_wrong_answers = [] of String
    count = 0_u16
    DecimalWalkRow.clear
    DecimalWalkRow.transaction do
      amounts(kind).each do |amount|
        list_of_rows = STORED.map do |units|
          row = DecimalWalkRow.new
          row.write_attribute(kind.column, units.try { |number| decimal(number * 100, kind) })
          row.save!
          # SQLite reads the text that a save binds past 2^53 as a REAL.
          DecimalWalkRow.where(id: row.id!).update_all("whole = #{units}") if units && kind.scale == 0
          row
        end
        states = STORED.map { |units| {(units || 0_i128) * 100, true} }
        {amount, amount, -amount}.each do |move|
          change.call(kind, decimal(move, kind), list_of_rows.map(&.id!))
          states = states.map { |stored, promised| {expected(stored, move, kind), promised && promised?(stored, move, kind)} }
          list_of_rows.each_with_index do |row, index|
            sum, promised = states[index]
            row.increment(kind.column, decimal(move, kind))
            answers = {"memory" => row.read_attribute(kind.column.to_s)}
            answers["row"] = DecimalWalkRow.find!(row.id!).read_attribute(kind.column.to_s) if promised
            answers.each do |place, answer|
              count += 1
              next if answer == decimal(sum, kind)
              rule = broken_rule(STORED[index], move, kind, row: place == "row")
              list_of_wrong_answers << "#{rule}: #{place} of #{kind.column}: #{STORED[index]} units, amount #{decimal(move, kind)}: #{answer}"
            end
            if promised && answers["memory"] != answers["row"]
              list_of_wrong_answers << "#{RULE_SAME}: #{kind.column}: #{answers}"
            end
          end
        end
      end
    end
    {list_of_wrong_answers, count}
  end

  UPDATE_COUNTERS = Change.new do |kind, amount, list_of_ids|
    DecimalWalkRow.update_counters(list_of_ids, {kind.column => amount})
    nil
  end

  # The same statement with its new value, or the texts it binds, changed.
  def self.broken(&edit : String, Array(String), String -> {String, Array(String)}) : Change
    Change.new do |kind, amount, list_of_ids|
      adapter = DecimalWalkRow.adapter
      quoted = DecimalWalkRow.quote(kind.column.to_s)
      new_value, list_of_amounts = Grant::Counters::DecimalColumn.new(kind.column.to_s, kind.scale).assignment(adapter, quoted, amount, 1)
      new_value, list_of_amounts = edit.call(new_value, list_of_amounts, quoted)
      sql = "UPDATE decimal_walk_rows SET #{quoted} = #{new_value} WHERE id IN (#{list_of_ids.join(", ")})"
      adapter.open(sql, list_of_amounts) { |db| db.exec(sql, args: list_of_amounts) }
      nil
    end
  end

  # The columns that *change* leaves wrong, and the rules that the walk names.
  def self.faults(change : Change) : {Array(Symbol), Array(String)}
    list_of_answers = KINDS.map { |kind| {kind.column, wrong_answers(kind, change).first} }.reject(&.last.empty?)
    list_of_rules = {RULE_SUM, RULE_NULL, RULE_SAME, RULE_WHOLE, RULE_DIGITS}.select do |rule|
      list_of_answers.any? { |_, answers| answers.any?(&.starts_with?("#{rule}: ")) }
    end
    {list_of_answers.map(&.first), list_of_rules.to_a}
  end
end

describe Grant::Counters::DecimalColumn do
  price = Grant::Counters::DecimalColumn.new("price", 2_i16)
  sqlite = Grant::Adapter::Sqlite.new("decimal_column_spec", "sqlite3::memory:")

  before_all do
    TestConnection.ensure_registered
    DecimalWalkRow.migrator.drop_and_create
  end

  after_all { DecimalWalkRow.clear }

  describe "the walk through every stored value, amount and move" do
    # Per kind: 12 stored values, 3 moves and 15 amounts (9 without a scale) in
    # memory, and the same number of rows where the database promises the sum.
    {% for kind, index in %w[whole price rate ratio] %}
      it "gives the exact sum in memory and in the row for {{kind.id}}" do
        list_of_wrong_answers, count = DecimalWalk.wrong_answers(DecimalWalk::KINDS[{{index}}], DecimalWalk::UPDATE_COUNTERS)
        list_of_wrong_answers.should be_empty
        expected_count = CURRENT_ADAPTER == "sqlite" ? {1080, 984, 984, 592} : {1080, 1080, 1080, 648}
        count.should eq(expected_count[{{index}}])
      end
    {% end %}

    it "finds wrong rows when null is not read as 0" do
      change = DecimalWalk.broken { |new_value, amounts, quoted| {new_value.gsub("COALESCE(#{quoted}, 0)", quoted), amounts} }
      columns, rules = DecimalWalk.faults(change)
      columns.should eq([:whole, :price, :rate, :ratio])
      rules.should contain(DecimalWalk::RULE_NULL)
    end

    it "finds a row that differs from the record when another amount is added to it" do
      change = DecimalWalk::Change.new { |kind, amount, list_of_ids| DecimalWalk::UPDATE_COUNTERS.call(kind, amount * 2, list_of_ids) }
      columns, rules = DecimalWalk.faults(change)
      columns.should eq([:whole, :price, :rate, :ratio])
      rules.should contain(DecimalWalk::RULE_SAME)
    end

    it "keeps the 16th digit of a price, one past those that are promised" do
      row = DecimalWalkRow.create!(price: BigDecimal.new("12345678901234.56"))
      DecimalWalkRow.update_counters(row.id!, {:price => BigDecimal.new("0.01")})
      DecimalWalkRow.find!(row.id!).price.should eq(BigDecimal.new("12345678901234.57"))
    end

    if CURRENT_ADAPTER == "sqlite"
      it "adds a fraction to the smallest 64-bit integer, as a REAL" do
        row = DecimalWalkRow.create!(price: BigDecimal.new(0))
        DecimalWalkRow.where(id: row.id!).update_all("price = -9223372036854775807 - 1")
        DecimalWalkRow.update_counters(row.id!, {:price => BigDecimal.new("0.5")})
        DecimalWalkRow.where(id: row.id!).where("price = -9223372036854775808").count.should eq(1)
      end

      it "keeps a whole sum exact up to the largest 64-bit integer, and makes a REAL past it" do
        row = DecimalWalkRow.create!(price: BigDecimal.new(0))
        DecimalWalkRow.where(id: row.id!).update_all("price = 9223372036854775806")
        DecimalWalkRow.update_counters(row.id!, {:price => 1})
        DecimalWalkRow.find!(row.id!).price.should eq(BigDecimal.new("9223372036854775807"))
        DecimalWalkRow.update_counters(row.id!, {:price => 1})
        DecimalWalkRow.where(id: row.id!).where("TYPEOF(price) = 'real'").count.should eq(1)
      end

      it "finds wrong rows when the sum is not rounded" do
        change = DecimalWalk.broken { |new_value, amounts, _| {new_value[/TYPEOF\((.*?)\) = 'integer'/, 1], amounts} }
        columns, rules = DecimalWalk.faults(change)
        columns.should eq([:price, :rate, :ratio])
        rules.should contain(DecimalWalk::RULE_SUM)
      end

      it "finds wrong rows when a half is rounded before it is added" do
        change = DecimalWalk.broken { |new_value, amounts, _| {new_value.gsub("?2", "?1"), amounts.first(1)} }
        columns, rules = DecimalWalk.faults(change)
        columns.should eq([:whole, :price, :rate])
        rules.should contain(DecimalWalk::RULE_SUM)
      end

      it "finds wrong rows when a whole sum is rounded as a REAL" do
        change = DecimalWalk.broken { |new_value, amounts, _| {new_value.sub("= 'integer'", "= 'none'"), amounts} }
        columns, rules = DecimalWalk.faults(change)
        columns.should contain(:whole)
        rules.should contain(DecimalWalk::RULE_WHOLE)
      end

      it "finds wrong rows when 15 digits are counted from the sum's first digit" do
        change = DecimalWalk.broken { |new_value, amounts, _| {new_value.gsub(/MAX\(ABS\((.+?)\), ABS\((.+?)\)\)\), 18\)/, "ABS(\\1 + \\2)), 18)"), amounts} }
        columns, rules = DecimalWalk.faults(change)
        columns.should contain(:ratio)
        rules.should contain(DecimalWalk::RULE_DIGITS)
      end

      it "loses the 16th digit when 15 digits are cut without asking for them" do
        row = DecimalWalkRow.create!(price: BigDecimal.new("12345678901234.56"))
        change = DecimalWalk.broken { |new_value, amounts, _| {new_value.gsub(/WHEN ROUND\(.+? THEN/, "WHEN 1 THEN"), amounts} }
        change.call(DecimalWalk::KINDS[1], BigDecimal.new("0.01"), [row.id!])
        DecimalWalkRow.find!(row.id!).price.should eq(BigDecimal.new("12345678901234.6"))
      end

      it "finds wrong rows when only the declared scale rounds" do
        change = DecimalWalk.broken { |new_value, amounts, _| {new_value.gsub(/MIN\((\d+), .+?AS INTEGER\)\)\)/, "\\1)"), amounts} }
        columns, rules = DecimalWalk.faults(change)
        columns.should eq([:rate])
        rules.should contain(DecimalWalk::RULE_DIGITS)
      end
    end
  end

  describe "the declaration of a column" do
    it "is the BigDecimal column with its scale, and nil for any other column" do
      {:whole, :price, :rate, :ratio}.each do |column|
        DecimalWalkRow.__decimal_column(column.to_s).should be_a(Grant::Counters::DecimalColumn)
      end
      DecimalWalkRow.__decimal_column("price").should eq(Grant::Counters::DecimalColumn.new("price", 2_i16))
      DecimalWalkRow.__decimal_column("ratio").should eq(Grant::Counters::DecimalColumn.new("ratio", nil))
      {"id", "Price", "missing", ""}.each { |column| DecimalWalkRow.__decimal_column(column).should be_nil }
    end
  end

  describe "#sum" do
    it "adds an amount of any kind to the stored decimal" do
      stored = BigDecimal.new("10.1")
      {2 => "12.1", 0.2 => "10.3", 0.2_f32 => "10.3", BigDecimal.new("-0.2") => "9.9", "0.2" => "10.3",
       Grant::Decimal128.parse("0.20") => "10.3"}.each do |amount, sum|
        price.sum(stored, amount).should eq(BigDecimal.new(sum))
      end
    end

    it "counts null as 0" do
      price.sum(nil, 0.2).should eq(BigDecimal.new("0.2"))
    end

    context "at the boundary: the widest whole amounts and the largest finite float" do
      it "adds them exactly" do
        price.sum(nil, Int64::MIN).should eq(BigDecimal.new("-9223372036854775808"))
        price.sum(nil, UInt64::MAX).should eq(BigDecimal.new("18446744073709551615"))
        price.sum(nil, Float64::MAX).should eq(BigDecimal.new("1.7976931348623157e308"))
      end
    end

    context "just past the boundary: an amount that is no decimal" do
      it "raises and names the column" do
        {Float64::INFINITY => "Infinity", -Float64::INFINITY => "-Infinity", Float64::NAN => "NaN", nil => "nil", true => "true"}.each do |amount, text|
          expect_raises(ArgumentError, /\ACannot add #{text} to the decimal column price\z/) { price.sum(nil, amount) }
        end
        {"", "ten", "0.2.1"}.each do |text|
          expect_raises(ArgumentError, /\AInvalid decimal: #{Regex.escape(text.inspect)}\z/) { price.sum(nil, text) }
        end
      end
    end
  end

  describe "#assignment" do
    it "binds the amount once, as the same decimal text for each kind of amount" do
      expected = price.assignment(sqlite, "price", BigDecimal.new("0.2"), 1)
      expected.last.should eq(["0.2"])
      [0.2, "0.20", Grant::Decimal128.parse("0.20"), 0.2_f32].each do |amount|
        price.assignment(sqlite, "price", amount, 1).should eq(expected)
      end
    end

    it "binds a whole amount without a decimal point" do
      price.assignment(sqlite, "price", BigDecimal.new("3.00"), 1).last.should eq(["3"])
      price.assignment(sqlite, "price", BigDecimal.new("1e20"), 1).last.should eq(["100000000000000000000"])
    end

    it "numbers its placeholders from the index" do
      new_value, _ = price.assignment(sqlite, "price", BigDecimal.new("0.005"), 7)
      new_value.scan(/\?\d+/).map(&.[0]).uniq!.sort!.should eq(["?7", "?8"])
    end

    context "at the boundary: the first and the last placeholder" do
      it "numbers them 1 and 65535" do
        placeholders = ->(index : UInt32, amount : String) { price.assignment(sqlite, "price", amount, index).first.scan(/\?\d+/).map(&.[0]).uniq!.sort! }
        placeholders.call(1_u32, "0.2").should eq(["?1"])
        placeholders.call(65_534_u32, "0.005").should eq(["?65534", "?65535"])
        placeholders.call(65_535_u32, "0.2").should eq(["?65535"])
      end
    end

    context "just past the boundary: no placeholder 0, and none after the last" do
      it "raises and names the numbers" do
        expect_raises(ArgumentError, /\AA placeholder has a number from 1 to 65535, not 0\z/) { price.assignment(sqlite, "price", "0.2", 0) }
        expect_raises(ArgumentError, /\AA placeholder has a number from 1 to 65535, not 65536\z/) { price.assignment(sqlite, "price", "0.005", 65_535) }
        expect_raises(ArgumentError, /\AA placeholder has a number from 1 to 65535, not 65536\z/) { price.assignment(sqlite, "price", "0.2", 65_536) }
      end
    end

    context "at the boundary: a half" do
      it "binds both neighbors, the lower one first" do
        price.assignment(sqlite, "price", BigDecimal.new("0.005"), 1).last.should eq(["0", "0.01"])
        price.assignment(sqlite, "price", BigDecimal.new("-0.005"), 1).last.should eq(["-0.01", "0"])
      end
    end

    it "binds the nearest amount beside a half" do
      price.assignment(sqlite, "price", BigDecimal.new("0.0049"), 1).last.should eq(["0"])
      price.assignment(sqlite, "price", BigDecimal.new("0.0051"), 1).last.should eq(["0.01"])
    end

    it "binds hundreds at scale -2, which PostgreSQL allows" do
      hundreds = Grant::Counters::DecimalColumn.new("price", -2_i16)
      hundreds.assignment(sqlite, "price", 160, 1).last.should eq(["200"])
      hundreds.assignment(sqlite, "price", 150, 1).last.should eq(["100", "200"])
    end

    it "rounds at scale 30, the last one of SQLite's ROUND, and past it at the 15th digit" do
      without_a_scale = Grant::Counters::DecimalColumn.new("price", nil).assignment(sqlite, "price", 1, 1).first
      Grant::Counters::DecimalColumn.new("price", 30_i16).assignment(sqlite, "price", 1, 1).first.should contain("MIN(30, ")
      Grant::Counters::DecimalColumn.new("price", 31_i16).assignment(sqlite, "price", 1, 1).first.should eq(without_a_scale)
    end

    context "just past the boundary: an amount that is no decimal" do
      it "raises and names the column" do
        expect_raises(ArgumentError, /\ACannot add NaN to the decimal column price\z/) { price.assignment(sqlite, "price", Float64::NAN, 1) }
        expect_raises(ArgumentError, /\AInvalid decimal: "ten"\z/) { price.assignment(sqlite, "price", "ten", 1) }
      end
    end
  end
end
