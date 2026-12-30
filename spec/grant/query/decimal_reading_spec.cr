require "../../spec_helper"
require "../../support/decimal_reading_walk"

private alias Walk = DecimalReadingWalk
private alias Reading = Grant::Query::DecimalReading

private READER = Walk::Reader.new { |found, declaration| Reading.value(found, declaration) }

module DecimalReadingTextConverter
  # collar: none, the converter of a probe column; it is never called
  def self.to_db(value : Grant::Decimal128?) : Grant::Columns::Type
    value.try(&.to_s)
  end

  # collar: none, the converter of a probe column; it is never called
  def self.from_rs(result : DB::ResultSet) : Grant::Decimal128?
    result.read(String?).try { |text| Grant::Decimal128.parse(text) }
  end
end

# A column of every kind that has something to do with a number.
class DecimalReadingProbe < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table decimal_reading_probes

  column id : Int64, primary: true
  column label : String?
  column ratio : Float64?
  column narrow : Grant::Decimal128?, precision: 18, scale: 2
  column wide : Grant::Decimal128?, precision: 19, scale: 2
  column whole : Grant::Decimal128, precision: 38, scale: 0
  column cash : Grant::Money?, precision: 12, scale: 3
  column price : BigDecimal?, precision: 12, scale: 2
  column plain : BigDecimal
  column own : Grant::Decimal128?, converter: DecimalReadingTextConverter, column_type: "TEXT"
end

# One reader for each rule, wrong in that rule alone.
private def broken_readers : Hash(String, Walk::Reader)
  readers = {} of String => Walk::Reader
  readers[Walk::NULL_STAYS] = Walk::Reader.new { |found, declaration| found.nil? ? Grant::Decimal128.parse("0") : READER.call(found, declaration) }
  readers[Walk::AS_GIVEN] = Walk::Reader.new { |found, declaration| found.is_a?(String) && declaration.kind.undeclared? ? found.to_f64? : READER.call(found, declaration) }
  # The rounding of the MySQL driver.
  readers[Walk::EVERY_DIGIT] = Walk::Reader.new do |found, declaration|
    found = Reading::ServerDecimal.new(found.text.to_f64.to_s) if found.is_a?(Reading::ServerDecimal) && found.text == "90071992547409931.02"
    READER.call(found, declaration)
  end
  readers[Walk::BIG_COLUMN] = Walk::Reader.new { |found, declaration| found.is_a?(Int) && declaration.kind.big? ? found : READER.call(found, declaration) }
  readers[Walk::COLUMN_SCALE] = Walk::Reader.new do |found, declaration|
    declaration.kind.fixed? && found.is_a?(String) && found == "7" ? Grant::Decimal128.parse(found) : READER.call(found, declaration)
  end
  # Off by one at each side of 18 digits.
  readers[Walk::COEFFICIENT] = Walk::Reader.new { |found, declaration| READER.call(found, declaration.precision == 18 ? declaration.copy_with(precision: 19_u8) : declaration) }
  readers[Walk::WHOLE_NUMBER] = Walk::Reader.new { |found, declaration| READER.call(found, declaration.precision == 19 ? declaration.copy_with(precision: 18_u8) : declaration) }
  readers[Walk::FLOAT_REFUSED] = Walk::Reader.new { |found, declaration| READER.call(found.is_a?(Float) && declaration.kind.fixed? ? "19.99" : found, declaration) }
  readers[Walk::NO_NUMBER] = Walk::Reader.new { |found, declaration| found.is_a?(Reading::ServerDecimal) && found.text == "NaN" ? nil : READER.call(found, declaration) }
  readers[Walk::TOO_MANY_DIGITS] = Walk::Reader.new do |found, declaration|
    declaration.kind.fixed? && found.is_a?(Reading::ServerDecimal) && found.text.size > 40 ? READER.call(Reading::ServerDecimal.new(found.text[0, 36]), declaration) : READER.call(found, declaration)
  end
  readers[Walk::DIGITS_PAST_SCALE] = Walk::Reader.new do |found, declaration|
    found.is_a?(Reading::ServerDecimal) && found.text == "0.001" && declaration.kind.fixed? ? Grant::Decimal128.parse("0.00") : READER.call(found, declaration)
  end
  readers
end

describe Grant::Query::DecimalReading do
  describe ".value" do
    it "keeps every rule for every driver value and every declaration" do
      Walk.broken_rules(READER).should be_empty
    end

    it "is asked about every class a driver can hand over" do
      Walk.driver_classes.sort.should eq(Walk.table.map(&.first.class.to_s).uniq!.sort!)
      Walk.cases.map(&.rule).uniq!.sort!.should eq(Walk::LIST_OF_RULES.sort)
    end

    it "breaks the one rule that a wrong reader is wrong about, by its name" do
      broken_readers.keys.should eq(Walk::LIST_OF_RULES)
      broken_readers.each { |rule, reader| Walk.broken_rules(reader).keys.should eq([rule]) }
    end

    context "at the boundary: the largest and the smallest amount of each declaration" do
      it "reads them exactly in every form" do
        count, wrong = Walk.every_declaration(READER)
        wrong.should be_empty
        # 779 declarations of 5 amounts in 3 forms, and 189 of them as an integer too.
        count.should eq(779 * 5 * 3 + 189 * 5)
      end
    end

    context "just past the boundary: a digit more than the declaration holds" do
      it "refuses it, and says how to read it" do
        advice = ". To get it as text, cast it: pluck(\"CAST(price AS TEXT)\"), on MySQL CHAR instead of TEXT"
        expect_raises(Grant::DecimalReadError, "Cannot read the decimal 0.001: the column declares scale 2, and the number has more digits after the point#{advice}") do
          Reading.value(Walk.server("0.001"), Walk::NARROW)
        end
        expect_raises(Grant::DecimalReadError, "Cannot read the decimal 1#{"0" * 36}: a Grant::Decimal128 of scale 2 holds up to 36 digits before the point#{advice}") do
          Reading.value(Walk.server("1" + "0" * 36), Walk::WIDE)
        end
        # An integer that SQLite holds in a column whose scale leaves it no room.
        expect_raises(Grant::DecimalReadError, "Cannot read the decimal 1: a Grant::Decimal128 of scale 38 holds up to 0 digits before the point#{advice}") do
          Reading.value(1_i64, Reading::Declaration.new(:fixed, 38_u8, 38_u8))
        end
      end
    end
  end

  describe "what a model declares about a column" do
    it "reads what the model says about a column of every kind" do
      declared = DecimalReadingProbe.fields.map { |name| {name, Reading.declaration(DecimalReadingProbe, name)} }.to_h
      declared.reject { |_name, declaration| declaration == Walk::UNDECLARED }.should eq({
        "narrow" => Walk::NARROW,
        "wide"   => Walk::WIDE,
        "whole"  => Reading::Declaration.new(:fixed, 38_u8, 0_u8),
        "cash"   => Reading::Declaration.new(:fixed, 12_u8, 3_u8),
        "price"  => Walk::BIG,
        "plain"  => Walk::BIG,
      })
    end

    it "knows the column by table.column, and nothing about an expression or another table" do
      Reading.declaration(DecimalReadingProbe, "decimal_reading_probes.narrow").should eq(Walk::NARROW)
      ["narrow * 2", "", "nobody", "others.narrow", "CAST(narrow AS TEXT)", "narrow."].each do |field|
        Reading.declaration(DecimalReadingProbe, field).should eq(Walk::UNDECLARED), field
      end
      Reading.declarations(DecimalReadingProbe, ["price", "label", "wide"]).should eq([Walk::BIG, Walk::UNDECLARED, Walk::WIDE])
    end
  end

  describe ".exact" do
    it "keeps every digit" do
      Reading.exact("90071992547409931.02").should eq(BigDecimal.new("90071992547409931.02"))
      Reading.exact(" 1.50 ").should eq(BigDecimal.new("1.5"))
    end

    context "at the boundary: one digit" do
      it "is a number" do
        Reading.exact("0").should eq(BigDecimal.new("0"))
      end
    end

    context "just past the boundary: no digit" do
      it "is refused" do
        ["", " ", "-", "NaN"].each do |text|
          expect_raises(Grant::DecimalReadError, "Cannot read the decimal #{text}: it is not a number") { Reading.exact(text) }
        end
      end
    end
  end
end

describe Grant::Query::DecimalReading::Declaration do
  describe "a column that SQLite keeps as text" do
    it "is true for a Decimal128 of many digits only" do
      Reading::Declaration.new(:fixed, 38_u8, 2_u8).text_on_sqlite?.should be_true
      Reading::Declaration.new(:big).text_on_sqlite?.should be_false
      Reading::Declaration.new.text_on_sqlite?.should be_false
    end

    context "at the boundary: 18 digits" do
      it "is false" do
        Walk::NARROW.text_on_sqlite?.should be_false
      end
    end

    context "just past the boundary: 19 digits" do
      it "is true" do
        Walk::WIDE.text_on_sqlite?.should be_true
      end
    end
  end
end
