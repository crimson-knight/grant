require "../../spec_helper"

class AverageProduct < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table average_products
  column id : Int64, primary: true
  column region : String
  column channel : String
  column price : Grant::Decimal128?, precision: 18, scale: 4
  column small : Grant::Decimal128?, precision: 12, scale: 2
  column wide : Grant::Decimal128?, precision: 19, scale: 2
  column cash : Grant::Money?, precision: 18, scale: 2, currency: "USD"
  column ratio : Float64?
  column units : Grant::Decimal128?, precision: 1, scale: 0
  column tenths : Grant::Decimal128?, precision: 1, scale: 1
  column tiny : Grant::Decimal128?, precision: 18, scale: 18
end

class CreateAverageProducts < Grant::Schema::Migration
  migration_version 20261230000707

  def change : Nil
    create_table :average_products, force: true do |table|
      table.string :region, :channel
      table.decimal128 :price, precision: 18, scale: 4
      table.decimal128 :small, precision: 12, scale: 2
      table.decimal128 :wide, precision: 19, scale: 2
      table.money_amount :cash, precision: 18, scale: 2, fixed_currency: true
      table.double :ratio
      table.decimal128 :units, precision: 1, scale: 0
      table.decimal128 :tenths, precision: 1, scale: 1
      table.decimal128 :tiny, precision: 18, scale: 18
    end
  end
end

private def expect_average(value : Grant::Query::Builder::AverageResult, expected : Float64) : Nil
  fail "expected an average of #{expected}, got #{value}" unless value.is_a?(Float64)
  value.should be_close(expected, 1e-12)
end

describe "the average of a decimal amount on #{CURRENT_ADAPTER}" do
  before_all do
    adapter = AverageProduct.adapter
    CreateAverageProducts.new.attach(Grant::Schema::AdapterStatements.new(adapter), adapter, verbose: false).up
  end
  after_all { AverageProduct.migrator.drop }

  before_each do
    AverageProduct.clear
    {"9.50", "19.99", "100.50"}.each_with_index do |text, index|
      price = Grant::Decimal128.parse(text)
      AverageProduct.create!(id: index.to_i64 + 1, region: index == 1 ? "east" : "west", channel: "shop",
        price: price, small: price, wide: price, cash: Grant::Money.new(price, "USD"), ratio: text.to_f64)
    end
  end

  describe "#avg" do
    it "averages the three scaffold prices in amount units" do
      AverageProduct.avg(:price).try(&.round(2)).should eq(43.33)
      expect_average(AverageProduct.average(:small), 43.33)
      expect_average(AverageProduct.avg(:cash), 43.33)
      expect_average(AverageProduct.avg(:wide), 43.33)
      expect_average(AverageProduct.avg(:ratio), 43.33)
      AverageProduct.avg(:id).should eq(2.0)
    end

    it "uses the same scale through filters, qualified names, calculations and async calls" do
      expect_average(AverageProduct.where(region: "west").average(:price), 55.0)
      expect_average(AverageProduct.avg("average_products.price"), 43.33)
      AverageProduct.calculate(:average, :price).should eq(AverageProduct.avg(:price))
      expect_average(AverageProduct.async_avg(:price).wait_with_timeout(10.seconds), 43.33)
      expect_average(AverageProduct.all.async_average(:cash).wait_with_timeout(10.seconds), 43.33)
      expect_raises(ArgumentError, "calculate(average) needs a column") { AverageProduct.calculate(:average) }
    end

    it "leaves NULL out and applies DISTINCT before averaging" do
      AverageProduct.create!(id: 4_i64, region: "west", channel: "web")
      expect_average(AverageProduct.avg(:price), 43.33)
      AverageProduct.create!(id: 5_i64, region: "west", channel: "web", price: Grant::Decimal128.parse("9.50"))
      expect_average(AverageProduct.distinct.avg(:price), 43.33)
      expect_average(AverageProduct.avg(:price), 34.8725)
    end

    it "keeps one key per group including an all-NULL group" do
      AverageProduct.create!(id: 4_i64, region: "north", channel: "web")
      AverageProduct.group(:region).avg(:price).should eq({"west" => 55.0, "east" => 19.99, "north" => nil})
      AverageProduct.group(:region, :channel).average(:cash).should eq({
        ["west", "shop"] => 55.0, ["east", "shop"] => 19.99, ["north", "web"] => nil,
      })
    end

    it "weights chunks by the non-NULL count even when one chunk is empty" do
      AverageProduct.create!(id: 4_i64, region: "north", channel: "web")
      query = AverageProduct.where(id: [1_i64, 2_i64, 3_i64, 4_i64, 5_i64]).in_chunks(of: 2_u32)
      query.should_chunk_in?.should be_true
      expect_average(query.avg(:price), 43.33)
      expect_average(query.average(:cash), 43.33)
      AverageProduct.where(id: [4_i64, 5_i64]).in_chunks(of: 1_u32).avg(:price).should be_nil
      {query.distinct, query.limit(1), query.offset(1), query.group(:region)}.each do |invalid|
        expect_raises(ArgumentError, "avg with a chunked IN list cannot preserve group, limit, offset or distinct") { invalid.avg(:price) }
      end
    end

    context "at the boundary of a single signed amount" do
      it "reads scales zero, one, two, four and eighteen without rounding the average" do
        AverageProduct.create!(id: 4_i64, region: "south", channel: "web", units: Grant::Decimal128.parse("-9"),
          tenths: Grant::Decimal128.parse("-0.9"), tiny: Grant::Decimal128.parse("-0.000000000000000001"),
          price: Grant::Decimal128.parse("-0.0001"), small: Grant::Decimal128.parse("-0.01"))
        row = AverageProduct.where(id: 4_i64)
        row.avg(:units).should eq(-9.0)
        row.avg(:tenths).should eq(-0.9)
        row.avg(:tiny).should eq(-1e-18)
        row.avg(:price).should eq(-0.0001)
        row.avg(:small).should eq(-0.01)
        expect_average(AverageProduct.where(id: [1_i64, 2_i64]).avg(:small), 14.745)
      end
    end

    context "just past the boundary of the last amount" do
      it "returns nil for no rows or only NULL and no keys for an absent group" do
        AverageProduct.none.avg(:price).should be_nil
        AverageProduct.where(id: -1_i64).average(:price).should be_nil
        AverageProduct.avg(:units).should be_nil
        AverageProduct.none.group(:region).avg(:price).should eq({} of Grant::Columns::Type => Float64?)
      end
    end
  end

  describe "#sum" do
    it "converts typed totals after restoring the scale across chunks" do
      {AverageProduct.all, AverageProduct.where(id: [1_i64, 2_i64, 3_i64]).in_chunks(of: 2_u32)}.each do |query|
        query.sum(:price, as: Float64).should eq(129.99)
        query.sum(:cash, as: BigDecimal).should eq(BigDecimal.new("129.99"))
        query.sum(:price, as: Grant::Decimal128).to_s.should eq("129.9900")
        text = query.should_chunk_in? && CURRENT_ADAPTER != "sqlite" ? "129.99" : "129.9900"
        expect_raises(ArgumentError, "#{text} does not fit Int64 exactly") { query.sum(:price, as: Int64) }
      end
    end

    context "at the boundary of a whole total" do
      it "accepts fractional amounts whose sum is whole" do
        AverageProduct.where(id: [1_i64, 3_i64]).in_chunks(of: 1_u32).sum(:price, as: Int64).should eq(110_i64)
        AverageProduct.none.sum(:price, as: Int64).should eq(0_i64)
      end
    end

    context "just past the boundary of a whole total" do
      it "refuses one fractional unit" do
        expect_raises(ArgumentError, "19.99 does not fit Int64 exactly") { AverageProduct.where(id: 2_i64).sum(:small, as: Int64) }
      end
    end
  end
end
