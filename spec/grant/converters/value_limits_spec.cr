require "../../spec_helper"

class BoundedAmount < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table bounded_amounts
  column id : Int64, primary: true
  column amount : Grant::Money?, precision: 3, scale: 2
  column small : Grant::Decimal128?, precision: 18, scale: 0
  column wide : Grant::Decimal128?, precision: 19, scale: 0
end

private def amount_error(text : String) : String?
  record = BoundedAmount.new
  record.assign_attributes({"amount" => text})
  record.errors.first.message
end

private def read_small(sql : String) : Int8?
  Review.adapter.open do |database|
    database.query_one(sql) { |row| Grant::Converters::SmallInteger(Int8).from_rs(row) }
  end
end

private def read_decimal(sql : String) : Grant::Decimal128?
  Review.adapter.open do |database|
    database.query_one(sql) { |row| Grant::Converters::Decimal128Column(18, 0).from_rs(row) }
  end
end

describe Grant::Type do
  describe "#convert_type" do
    it "converts exact trimmed decimal text" do
      Grant::Type.convert_type(" 1.25 ", Grant::Decimal128).should eq(Grant::Decimal128.parse("1.25"))
      Grant::Type.convert_type("1.25", BigDecimal).should eq(BigDecimal.new("1.25"))
    end

    context "at the boundary: zero, signed 38-digit coefficients and integer storage" do
      it "preserves each coefficient endpoint" do
        ["0", "9" * 38, "-" + "9" * 38].each do |text|
          Grant::Type.convert_type(text, Grant::Decimal128).should eq(Grant::Decimal128.parse(text))
        end
      end

      it "aggregates a grouped 18-digit column and sums an ungrouped 19-digit column" do
        BoundedAmount.migrator.drop_and_create
        value = Grant::Decimal128.parse("1")
        entry = BoundedAmount.create!(small: value, wide: value)
        BoundedAmount.group(:id).sum(:small).should eq({entry.id! => value})
        BoundedAmount.sum(:wide).should eq(value)
        if CURRENT_ADAPTER == "sqlite"
          expect_raises(ArgumentError, /\Asum of wide on a grouped relation is not exact on SQLite \(a TEXT decimal column\); sum each group's rows\z/) { BoundedAmount.group(:id).sum(:wide) }
        end
      end
    end

    context "just past the boundary: empty, nonfinite, oversized or invalid text" do
      it "rejects 39-digit powers of ten on both sides of zero" do
        expect_raises(ArgumentError, /\AInvalid decimal: "10{38}"\z/) { Grant::Type.convert_type("1" + "0" * 38, Grant::Decimal128) }
        expect_raises(ArgumentError, /\AInvalid decimal: "-10{38}"\z/) { Grant::Type.convert_type("-1" + "0" * 38, Grant::Decimal128) }
      end

      it "names the exact invalid text including all nonfinite floats" do
        expect_raises(ArgumentError, /\AInvalid decimal: ""\z/) { Grant::Type.convert_type("", Grant::Decimal128) }
        expect_raises(ArgumentError, /\AInvalid decimal: "bad"\z/) { Grant::Type.convert_type("bad", BigDecimal) }
        expect_raises(ArgumentError, /\AInvalid decimal: "NaN"\z/) { Grant::Type.convert_type(Float64::NAN, Grant::Decimal128) }
        expect_raises(ArgumentError, /\AInvalid decimal: "Infinity"\z/) { Grant::Type.convert_type(Float64::INFINITY, Grant::Decimal128) }
        expect_raises(ArgumentError, /\AInvalid decimal: "-Infinity"\z/) { Grant::Type.convert_type(-Float64::INFINITY, Grant::Decimal128) }
      end
    end
  end

  describe "#assign_attributes" do
    it "uses the supplied currency then reuses it on a bare amount" do
      record = BoundedAmount.new
      record.assign_attributes({"amount" => "1.00 USD"})
      record.assign_attributes({"amount" => "2.00"})
      record.errors.should be_empty
      record.amount_currency.should eq("USD")
    end

    context "at the boundary: two fractional digits within three total digits" do
      it "accepts both signed money endpoints" do
        ["-9.99 USD", "9.99 USD"].each do |text|
          record = BoundedAmount.new
          record.assign_attributes({"amount" => text})
          record.errors.should be_empty
          record.amount.should_not be_nil
        end
      end
    end

    context "just past the boundary: missing currency, unknown code or invalid amount" do
      it "records conversion errors on the attribute" do
        record = BoundedAmount.new
        record.assign_attributes({"amount" => "bad USD"})
        record.amount.should be_nil
        record.errors.first.should be_a(Grant::ConversionError)
        amount_error("").should eq("\"\" names no currency")
        amount_error("1").should eq("\"1\" names no currency")
        amount_error("bad USD").should eq("Invalid amount: \"bad USD\"")
        amount_error("1 ZZZ").should eq("Unknown currency: \"ZZZ\"")
      end

      it "refuses the next cent on either side of the declared precision" do
        ["-10.00 USD", "10.00 USD"].each do |text|
          record = BoundedAmount.new
          record.assign_attributes({"amount" => text})
          record.amount.should be_nil
          record.errors.first.should be_a(Grant::ConversionError)
          record.errors.first.message.should match(/\ABoundedAmount#amount has precision 3 and scale 2 \(1 digits before the point\), and -?10(?:\.00)? does not fit\z/)
        end
      end
    end
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe Grant::Converters do
    describe "#from_rs" do
      it "reads a single integer from the SQLite result" do
        read_small("SELECT 1").should eq(1_i8)
        read_decimal("SELECT 1").should eq(Grant::Decimal128.parse("1"))
      end

      context "at the boundary: the narrowest signed values and NULL" do
        it "reads both Int8 endpoints and preserves NULL" do
          read_small("SELECT -128").should eq(Int8::MIN)
          read_small("SELECT 127").should eq(Int8::MAX)
          read_small("SELECT NULL").should be_nil
          read_decimal("SELECT NULL").should be_nil
        end
      end

      context "just past the boundary: adjacent integers and incompatible storage classes" do
        it "refuses one beyond each Int8 edge and a string" do
          expect_raises(OverflowError, /\AArithmetic overflow\z/) { read_small("SELECT -129") }
          expect_raises(OverflowError, /\AArithmetic overflow\z/) { read_small("SELECT 128") }
          expect_raises(ArgumentError, /\ACannot read String as Int8\z/) { read_small("SELECT '1'") }
        end

        it "refuses a floating decimal and an integer JSON cell" do
          expect_raises(ArgumentError, /\AA Grant::Decimal128 column read a floating-point value \(1\.5\); its stored form is lost\z/) { read_decimal("SELECT 1.5") }
          Review.adapter.open do |database|
            expect_raises(ArgumentError, /\ACannot read Int64 as a JSON document\z/) do
              database.query_one("SELECT 1") { |row| Grant::Converters::JsonDocument.from_rs(row) }
            end
          end
        end
      end
    end
  end
end
