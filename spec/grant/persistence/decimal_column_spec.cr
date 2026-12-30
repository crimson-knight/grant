require "../../spec_helper"
require "../../support/write_sql_capture"
require "../../support/test_connection"

{% begin %}
  # These declarations exercise metadata only. They are outside every
  # supported scale and must fall back before narrowing to UInt16.
  class DecimalScaleProbe < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_walk_rows
    column id : Int64, primary: true
    column smallest : BigDecimal?, scale: -2147483648
    column last : BigDecimal?, scale: 65535
    column past : BigDecimal?, scale: 65536
    column largest : BigDecimal?, scale: 2147483647
  end

  # Reads two columns of DecimalWalkRow's table with the scales next to the
  # limits of this database, which some databases refuse in a table definition.
  class DecimalPastLimitRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_walk_rows
    column id : Int64, primary: true
    column whole : BigDecimal?, scale: -1
    {% if env("CURRENT_ADAPTER") == "pg" %}
      column price : BigDecimal?, scale: 1001
    {% elsif env("CURRENT_ADAPTER") == "mysql" %}
      column price : BigDecimal?, scale: 31
    {% else %}
      column price : BigDecimal?, scale: 16
    {% end %}
  end

  class DecimalWalkRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_walk_rows

    column id : Int64, primary: true
    column whole : BigDecimal?, precision: 24, scale: 0
    column price : BigDecimal?, precision: 24, scale: 2
    column rate : BigDecimal?, precision: 24, scale: 4
    column unscaled : BigDecimal?
    column note : String?
    {% if env("CURRENT_ADAPTER") == "pg" %}
      column edge : BigDecimal?, precision: 1000, scale: 1000
      column below : BigDecimal?, precision: 24, scale: -1
    {% elsif env("CURRENT_ADAPTER") == "mysql" %}
      column edge : BigDecimal?, precision: 65, scale: 30
    {% else %}
      column edge : BigDecimal?, precision: 30, scale: 15
      column below : BigDecimal?, precision: 24, scale: -1
      column above : BigDecimal?, precision: 32, scale: 16
    {% end %}
  end
{% end %}

# All inputs and expected answers count hundredths of the last declared place.
# Only the calls under test use decimal arithmetic.
module DecimalWalk
  EDGE        = CURRENT_ADAPTER == "pg" ? 1000_u16 : (CURRENT_ADAPTER == "mysql" ? 30_u16 : 15_u16)
  COLUMNS     = {:whole => 0_u16, :price => 2_u16, :rate => 4_u16, :edge => EDGE}
  STORED      = [nil, 0_i128, 100_i128, -100_i128, 101000_i128, -101000_i128, 33333333333333300_i128, -33333333333333300_i128]
  OFF_SCALE   = [10040_i128, -10040_i128, 10049_i128, -10049_i128]
  AMOUNTS     = [100_i128, -100_i128, 2000_i128, -2000_i128, 49_i128, -49_i128, 50_i128, -50_i128, 51_i128, -51_i128, 10_i128, -10_i128, 1_i128, -1_i128]
  RULE_SUM    = "round the exact sum once, half away from zero"
  RULE_NULL   = "null counts as zero"
  RULE_SAME   = "the record and the row agree after save"
  RULE_WHOLE  = "SQLite keeps signed whole sums in all 64 bits"
  RULE_DIGITS = "SQLite keeps fifteen significant digits"
  LIMITS      = {"-9223372036854775808", "9223372036854775807", "1234567890123.45", "-1234567890123.45"}
  OUTSIDE     = {"-9223372036854775809", "9223372036854775808", "12345678901234.56", "-12345678901234.56"}

  def self.decimal(parts : Int128, scale : UInt16) : BigDecimal
    BigDecimal.new(parts, scale + 2)
  end

  def self.expected(parts : Int128) : Int128
    units, rest = parts.abs.divmod(100)
    units += 1 if rest >= 50
    (parts < 0 ? -units : units) * 100
  end

  def self.walk(column : Symbol, scale : UInt16) : UInt16
    count = 0_u16
    values = STORED.dup
    values.concat(OFF_SCALE) if CURRENT_ADAPTER == "sqlite"
    DecimalWalkRow.transaction do
      values.each do |start|
        AMOUNTS.each do |amount|
          row = DecimalWalkRow.create!(note: "old")
          if start
            DecimalWalkRow.where(id: row.id!).update_all("#{column} = #{decimal(start, scale)}")
          end
          row = DecimalWalkRow.find!(row.id!)
          field = column.to_s
          row.read_attribute(field).should eq(start.try { |parts| decimal(parts, scale) })
          parts = start || 0_i128
          {amount, amount, -amount}.each do |move|
            delta = decimal(move, scale)
            DecimalWalkRow.update_counters(row.id!, {column => delta})
            row.increment(column, delta)
            parts = expected(parts + move)
            target = decimal(parts, scale)
            rule = start.nil? ? RULE_NULL : (start.abs >= 10000000000000000_i128 ? RULE_DIGITS : RULE_SUM)
            row.read_attribute(field).should eq(target), "#{rule}: memory #{column} #{start} + #{move}"
            DecimalWalkRow.find!(row.id!).read_attribute(field).should eq(target), "#{rule}: row #{column} #{start} + #{move}"
            count += 1
          end

          {500_i128, nil}.each do |edit|
            row = DecimalWalkRow.find!(row.id!)
            row.write_attribute(field, edit.try { |value| decimal(value, scale) })
            row.note = "pending #{edit}"
            parts = edit || 0_i128
            2.times do
              row.increment!(column, decimal(amount, scale))
              parts = expected(parts + amount)
              target = decimal(parts, scale)
              row.read_attribute(field).should eq(target), RULE_SAME
              row.changed.should eq(["note"]), RULE_SAME
              fresh = DecimalWalkRow.find!(row.id!)
              fresh.read_attribute(field).should eq(target), RULE_SAME
              fresh.note.should_not eq(row.note)
              count += 1
            end
            row.save!
            fresh = DecimalWalkRow.find!(row.id!)
            fresh.read_attribute(field).should eq(decimal(parts, scale)), RULE_SAME
            fresh.note.should eq(row.note)
          end
        end
      end
    end
    count
  end
end

describe Grant::Counters::DecimalColumn do
  before_all do
    TestConnection.ensure_registered
    DecimalWalkRow.migrator.drop_and_create
  end
  after_all { DecimalWalkRow.clear }

  DecimalWalk::COLUMNS.each do |column, scale|
    it "walks every sum and pending edit at #{column} scale #{scale}" do
      DecimalWalkRow.__decimal_column(column.to_s).should_not be_nil
      DecimalWalk.walk(column, scale).should eq(CURRENT_ADAPTER == "sqlite" ? 1176 : 784)
    end
  end

  it "checks scale before narrowing at both Int32 limits and across UInt16 maximum" do
    {"smallest", "last", "past", "largest"}.each do |field|
      DecimalScaleProbe.__decimal_column(field).should be_nil
    end
  end

  it "has no rule at scale -1 and one past the last scale of this database" do
    {"whole" => -1, "price" => DecimalWalk::EDGE.to_i32 + 1}.each do |field, scale|
      DecimalPastLimitRow.__decimal_scale(field).should eq(scale)
      DecimalPastLimitRow.__decimal_column(field).should be_nil
    end
    DecimalWalkRow.__decimal_scale("edge").should eq(DecimalWalk::EDGE)
    DecimalWalkRow.__decimal_scale("unscaled").should be_nil
    DecimalWalkRow.__decimal_scale("note").should be_nil
  end

  it "stores a pending edit past both scale limits, and an edit taken back leaves no change" do
    {
      "whole" => {"10", "20", "4", "20", "30"},
      "price" => {"10.5", "20.25", "0.5", "20.75", "30"},
    }.each do |field, texts|
      stored, edit, amount, sum, later = texts.map { |text| BigDecimal.new(text) }
      id = DecimalWalkRow.create!(note: "past").id!
      DecimalWalkRow.where(id: id).update_all("#{field} = #{stored}")
      row = DecimalPastLimitRow.find!(id)
      row.write_attribute(field, edit)
      row.increment!(field, amount)
      row.read_attribute(field).should eq(sum)
      row.changed?.should be_false
      DecimalPastLimitRow.find!(id).read_attribute(field).should eq(sum)
      row.write_attribute(field, later)
      row.write_attribute(field, sum)
      row.changed?.should be_false
    end
  end

  it "keeps the main statement for a missing scale" do
    DecimalWalkRow.__decimal_column("unscaled").should be_nil
    row = DecimalWalkRow.create!(unscaled: BigDecimal.new(10))
    DecimalWalkRow.update_counters(row.id!, {:unscaled => nil})
    DecimalWalkRow.find!(row.id!).unscaled.should be_nil
  end

  describe ".sqlite_sum" do
    it "adds the unrounded operands" do
      Grant::Counters::DecimalColumn.sqlite_sum(1.004, "0.001", 2_i64).should eq(1.01)
    end

    context "at the boundary" do
      it "keeps the first and last SQLite scale" do
        Grant::Counters::DecimalColumn.sqlite_sum(0_i64, "-0.5", 0_i64).should eq(-1_i64)
        Grant::Counters::DecimalColumn.sqlite_sum(0_i64, "5e-16", 15_i64).should eq(1e-15)
      end
    end

    context "just past the boundary" do
      it "rejects missing or invalid function arguments" do
        {-1_i64, 16_i64, nil}.each do |scale|
          expect_raises(ArgumentError, "grant_decimal_add expects decimal text and a scale from 0 to 15") do
            Grant::Counters::DecimalColumn.sqlite_sum(0_i64, "1", scale)
          end
        end
        expect_raises(ArgumentError, "grant_decimal_add expects decimal text and a scale from 0 to 15") { Grant::Counters::DecimalColumn.sqlite_sum(0_i64, nil, 1_i64) }
        expect_raises(ArgumentError, "grant_decimal_add expects a stored decimal") { Grant::Counters::DecimalColumn.sqlite_sum(nil, "1", 1_i64) }
      end
    end
  end

  if CURRENT_ADAPTER == "sqlite"
    it "keeps the main statement at scales -1 and 16" do
      row = DecimalWalkRow.create!(note: "outside")
      {:below, :above}.each do |column|
        DecimalWalkRow.__decimal_column(column.to_s).should be_nil
        DecimalWalkRow.where(id: row.id!).update_all("#{column} = 10.1")
        DecimalWalkRow.update_counters(row.id!, {column => BigDecimal.new("0.2")})
        DecimalWalkRow.find!(row.id!).read_attribute(column.to_s).should eq(BigDecimal.new("10.299999999999999"))
      end
    end

    it "stores the cent added to an edit of a very large value at scale 2, and loses it without a scale" do
      cent = BigDecimal.new("0.01")
      {"price" => cent, "unscaled" => BigDecimal.new(0)}.each do |field, stored|
        id = DecimalWalkRow.create!(note: "large").id!
        DecimalWalkRow.where(id: id).update_all("#{field} = 1000000000000000")
        row = DecimalWalkRow.find!(id)
        row.write_attribute(field, nil)
        row.increment!(field, cent)
        row.read_attribute(field).should eq(cent)
        DecimalWalkRow.find!(id).read_attribute(field).should eq(stored)
      end
    end

    it "keeps both signed endpoints and fifteen digits" do
      DecimalWalk::LIMITS.each do |text|
        amount = BigDecimal.new(text)
        row = DecimalWalkRow.create!(price: BigDecimal.new(0))
        DecimalWalkRow.update_counters(row.id!, {:price => amount})
        row = DecimalWalkRow.find!(row.id!)
        row.price.should eq(amount), DecimalWalk::RULE_WHOLE
        row.increment!(:price, 0)
        DecimalWalkRow.find!(row.id!).price.should eq(amount), DecimalWalk::RULE_DIGITS
        row.save!
        DecimalWalkRow.find!(row.id!).price.should eq(amount), DecimalWalk::RULE_SAME
      end
    end

    it "applies SQLite numeric affinity after a whole sum overflows Int64" do
      # MIN - 1 rounds to MIN as a Float64. SQLite before 3.55.0 keeps it
      # real, and 3.55.0 stores it as an integer. The next lower Float64 and
      # MAX + 1 stay real on both.
      minimum_type = "CASE WHEN sqlite_version() < '3.55' THEN 'real' ELSE 'integer' END"
      [
        {Int64::MIN, -1_i16, minimum_type, "-9223372036854775808"},
        {Int64::MIN, -2048_i16, "'real'", "-9223372036854777856.0"},
        {Int64::MAX, 1_i16, "'real'", "9223372036854775808.0"},
      ].each do |endpoint, step, storage, value|
        row = DecimalWalkRow.create!(price: BigDecimal.new(0))
        DecimalWalkRow.update_counters(row.id!, {:price => endpoint})
        DecimalWalkRow.find!(row.id!).price.should eq(BigDecimal.new(endpoint))
        DecimalWalkRow.update_counters(row.id!, {:price => step})
        # In a combined WHERE, SQLite can substitute the comparison literal
        # for the column inside TYPEOF and hide the actual storage class.
        stored = DecimalWalkRow.where(id: row.id!)
        stored.where("TYPEOF(price) = #{storage}").count.should eq(1), storage
        stored.where("price = #{value}").count.should eq(1), value
      end
    end

    it "checks the supplied amount even when a pending difference spans both endpoints" do
      row = DecimalWalkRow.create!(price: BigDecimal.new(0))
      DecimalWalkRow.where(id: row.id!).update_all("price = 9223372036854775807")
      row = DecimalWalkRow.find!(row.id!)
      row.price = BigDecimal.new(Int64::MIN + 1)
      row.decrement!(:price, 1)
      row.price.should eq(BigDecimal.new(Int64::MIN))
      row.changed?.should be_false
      DecimalWalkRow.find!(row.id!).price.should eq(row.price)
    end

    it "refuses both oversized endpoints and sixteen digits before cancellation" do
      row = DecimalWalkRow.create!(price: BigDecimal.new(0))
      DecimalWalkRow.where(id: row.id!).update_all("price = 9223372036854775807")
      row = DecimalWalkRow.find!(row.id!)
      DecimalWalk::OUTSIDE.each do |text|
        amount = BigDecimal.new(text)
        message = "SQLite amount #{text} must fit Int64 or have at most 15 significant digits with a fraction"
        WriteSqlCapture.statements do
          expect_raises(ArgumentError, message) { DecimalWalkRow.update_counters(row.id!, {:price => amount}) }
          expect_raises(ArgumentError, message) { row.increment!(:price, amount) }
          expect_raises(ArgumentError, message) { row.decrement(:price, -amount) }
        end.should be_empty
        row.price.should eq(BigDecimal.new(Int64::MAX))
        DecimalWalkRow.find!(row.id!).price.should eq(row.price)
      end
    end

    it "checks the rounded amount and preserves the original digits in the sum" do
      row = DecimalWalkRow.create!(price: BigDecimal.new(0))
      row.increment!(:price, BigDecimal.new("1234567890123.454"))
      DecimalWalkRow.find!(row.id!).price.should eq(BigDecimal.new("1234567890123.45"))
    end
  end

  if CURRENT_ADAPTER != "sqlite"
    it "adds a pending edit of 24 digits exactly" do
      row = DecimalWalkRow.create!(price: BigDecimal.new("1234567890123456789012.34"))
      row = DecimalWalkRow.find!(row.id!)
      row.price = BigDecimal.new("9876543210987654321098.76")
      row.increment!(:price, BigDecimal.new("0.01"))
      row.price.should eq(BigDecimal.new("9876543210987654321098.77"))
      DecimalWalkRow.find!(row.id!).price.should eq(row.price)
    end
  end

  {% if env("CURRENT_ADAPTER") == "pg" %}
    it "leaves scale -1 to PostgreSQL and rejects scale 1001" do
      DecimalWalkRow.__decimal_column("below").should be_nil
      row = DecimalWalkRow.create!(below: BigDecimal.new(10))
      DecimalWalkRow.update_counters(row.id!, {:below => 5})
      DecimalWalkRow.find!(row.id!).below.should eq(BigDecimal.new(20))
      expect_raises(Grant::StatementInvalid, "NUMERIC scale 1001 must be between -1000 and 1000") do
        DecimalWalkRow.exec("CREATE TABLE decimal_bad_scale (price NUMERIC(1000,1001))")
      end
    end
  {% elsif env("CURRENT_ADAPTER") == "mysql" %}
    it "rejects MySQL scales -1 and 31" do
      expect_raises(Grant::StatementInvalid, "You have an error in your SQL syntax") do
        DecimalWalkRow.exec("CREATE TABLE decimal_bad_scale (price DECIMAL(65,-1))")
      end
      expect_raises(Grant::StatementInvalid, "Too big scale 31 specified for column 'price'. Maximum is 30") do
        DecimalWalkRow.exec("CREATE TABLE decimal_bad_scale (price DECIMAL(65,31))")
      end
    end
  {% end %}
end
