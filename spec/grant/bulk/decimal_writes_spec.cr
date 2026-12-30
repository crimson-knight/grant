require "../../spec_helper"

class BulkPrice < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table bulk_prices
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 18, scale: 4
end

describe "decimal writes on #{CURRENT_ADAPTER}" do
  before_each { BulkPrice.migrator.drop_and_create }
  after_all { BulkPrice.migrator.drop }

  describe "#insert_all" do
    it "stores the amount represented by text" do
      BulkPrice.insert_all([{"price" => "19.99"}])
      BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("19.9900")])
    end

    context "at the boundary of one stored unit" do
      it "keeps the fourth decimal place" do
        BulkPrice.insert_all([{"price" => "-0.0001"}])
        BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("-0.0001")])
      end
    end

    context "just past the boundary of numeric text" do
      it "refuses a trailing letter before writing" do
        expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { BulkPrice.insert_all([{"price" => "1x"}]) }
        BulkPrice.count.should eq(0)
      end
    end
  end

  describe "#insert_all!" do
    it "stores the amount represented by text" do
      BulkPrice.insert_all!([{"price" => "19.99"}])
      BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("19.9900")])
    end

    context "at the boundary of one stored unit" do
      it "keeps the fourth decimal place" do
        BulkPrice.insert_all!([{"price" => "-0.0001"}])
        BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("-0.0001")])
      end
    end

    context "just past the boundary of numeric text" do
      it "refuses a trailing letter before writing" do
        expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { BulkPrice.insert_all!([{"price" => "1x"}]) }
        BulkPrice.count.should eq(0)
      end
    end
  end

  describe "#upsert_all" do
    it "stores the amount represented by text" do
      BulkPrice.upsert_all([{"price" => "19.99"}])
      BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("19.9900")])
    end

    context "at the boundary of one stored unit" do
      it "keeps the fourth decimal place" do
        BulkPrice.upsert_all([{"price" => "-0.0001"}])
        BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("-0.0001")])
      end
    end

    context "just past the boundary of numeric text" do
      it "refuses a trailing letter before writing" do
        expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { BulkPrice.upsert_all([{"price" => "1x"}]) }
        BulkPrice.count.should eq(0)
      end
    end
  end

  describe "#insert" do
    it "stores the amount represented by text" do
      BulkPrice.insert({"price" => "19.99"})
      BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("19.9900")])
    end

    context "at the boundary of one stored unit" do
      it "keeps the fourth decimal place" do
        BulkPrice.insert({"price" => "-0.0001"})
        BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("-0.0001")])
      end
    end

    context "just past the boundary of numeric text" do
      it "refuses a trailing letter before writing" do
        expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { BulkPrice.insert({"price" => "1x"}) }
        BulkPrice.count.should eq(0)
      end
    end
  end

  describe "#insert!" do
    it "stores the amount represented by text" do
      BulkPrice.insert!({"price" => "19.99"})
      BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("19.9900")])
    end

    context "at the boundary of one stored unit" do
      it "keeps the fourth decimal place" do
        BulkPrice.insert!({"price" => "-0.0001"})
        BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("-0.0001")])
      end
    end

    context "just past the boundary of numeric text" do
      it "refuses a trailing letter before writing" do
        expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { BulkPrice.insert!({"price" => "1x"}) }
        BulkPrice.count.should eq(0)
      end
    end
  end

  describe "#upsert" do
    it "stores the amount represented by text" do
      BulkPrice.upsert({"price" => "19.99"})
      BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("19.9900")])
    end

    context "at the boundary of one stored unit" do
      it "keeps the fourth decimal place" do
        BulkPrice.upsert({"price" => "-0.0001"})
        BulkPrice.pluck(:price).should eq([Grant::Decimal128.parse("-0.0001")])
      end
    end

    context "just past the boundary of numeric text" do
      it "refuses a trailing letter before writing" do
        expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { BulkPrice.upsert({"price" => "1x"}) }
        BulkPrice.count.should eq(0)
      end
    end
  end
end
