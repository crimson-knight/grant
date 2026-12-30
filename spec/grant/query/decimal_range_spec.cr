require "../../spec_helper"

class RangeProduct < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table range_products
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 18, scale: 4
  column cents : Grant::Decimal128?, precision: 12, scale: 2
  column units : Grant::Decimal128?, precision: 8, scale: 0
  column label : String?
end

class RangeLine < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table range_lines
  column id : Int64, primary: true
  belongs_to product : RangeProduct, foreign_key: product_id : Int64
end

private alias Amount = Grant::Decimal128

describe "decimal comparison bounds on #{CURRENT_ADAPTER}" do
  low = Amount.parse("9.50")
  high = Amount.parse("19.99")
  before_each do
    RangeProduct.migrator.drop_and_create
    # The first two coefficients, 10 and 15, are inside the unscaled span.
    {"0.0010", "0.0015", "9.50", "19.99", "100.50", "-1", "0", "20"}.each_with_index do |text, index|
      price = Amount.parse(text)
      RangeProduct.create!(id: index.to_i64 + 1, price: price, cents: index >= 2 ? price : nil,
        units: index >= 5 ? price : nil, label: text)
    end
  end
  after_all { RangeProduct.migrator.drop }

  it "selects the amount endpoints and excludes neighboring coefficients" do
    RangeProduct.where(price: low..high).order(:id).ids.should eq([3, 4])
    RangeProduct.where(price: low...high).ids.should eq([3])
    RangeProduct.where(price: ..low).order(:id).ids.should eq([1, 2, 3, 6, 7])
    RangeProduct.where(price: ...low).order(:id).ids.should eq([1, 2, 6, 7])
    RangeProduct.where(price: high..).order(:id).ids.should eq([4, 5, 8])
    RangeProduct.where(price: nil..nil).count.should eq(8)
    RangeProduct.where.between(:price, low..high).order(:id).ids.should eq([3, 4])
  end

  it "deletes only the selected prices" do
    RangeProduct.where(price: low..high).delete_all.should eq(2)
    RangeProduct.order(:id).ids.should eq([1, 2, 5, 6, 7, 8])
  end

  it "updates only the selected prices" do
    RangeProduct.where(price: low..high).update_all(label: "sale").should eq(2)
    RangeProduct.order(:id).pluck_one(:label).should eq(%w[0.0010 0.0015 sale sale 100.50 -1 0 20])
  end

  it "keeps the span together under NOT, OR and neighboring conditions" do
    RangeProduct.where.not(price: low..high).order(:id).ids.should eq([1, 2, 5, 6, 7, 8])
    RangeProduct.where(id: 6_i64).or(price: low...high).order(:id).ids.should eq([3, 6])
    RangeProduct.where(price: [low..high, Amount.parse("-1")]).order(:id).ids.should eq([3, 4, 6])
    RangeProduct.where(label: "19.99").and(price: low..high).ids.should eq([4])
    RangeProduct.where("range_products.price": low..high).order(:id).ids.should eq([3, 4])
  end

  it "uses the joined model's scale for the bounds" do
    RangeLine.migrator.drop_and_create
    begin
      [1_i64, 2_i64, 3_i64, 4_i64].each { |id| RangeLine.create!(product_id: id) }
      lines = RangeLine.joins(:product).order(:product_id)
      lines.where(range_products: {price: low..high}).pluck_one(:product_id).should eq([3, 4])
      lines.where("range_products.price": low...high).pluck_one(:product_id).should eq([3])
      lines.where("range_products.price": ["9.50", "19.99"]).pluck_one(:product_id).should eq([3, 4])
      lines.where("range_products.price", :gt, 9.50_f32).pluck_one(:product_id).should eq([4])
      lines.avg("range_products.price").should eq(7.373125) if CURRENT_ADAPTER == "sqlite"
    ensure
      RangeLine.migrator.drop
    end
  end

  it "binds decimal, big decimal, float and integer endpoints at zero, two and four places" do
    {Amount.parse("-1")..Amount.parse("0"), BigDecimal.new("-1")..BigDecimal.new("0"), -1.0..0.0, -1..0}.each do |span|
      RangeProduct.where(units: span).order(:id).ids.should eq([6, 7])
      RangeProduct.where(cents: span).order(:id).ids.should eq([6, 7])
      RangeProduct.where(price: span).order(:id).ids.should eq([6, 7])
    end
    {low..high, BigDecimal.new("9.50")..BigDecimal.new("19.99"), 9.50..19.99, 9..19}.each do |span|
      expected = span.begin.is_a?(Int32) ? [3] : [3, 4]
      RangeProduct.where(cents: span).order(:id).ids.should eq(expected)
      RangeProduct.where(price: span).order(:id).ids.should eq(expected)
    end
    RangeProduct.where(price: 20).ids.should eq([8])
    RangeProduct.where(:price, :gteq, 19.99).order(:id).ids.should eq([4, 5, 8])
    RangeProduct.where(:cents, :gt, BigDecimal.new("19.99")).order(:id).ids.should eq([5, 8])
  end

  it "refuses an inexact Decimal128 bound before a comparison or a write" do
    extra = Amount.parse("19.995")
    {:gt, :gteq, :lt, :lteq, :eq}.each do |op|
      expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(:cents, op, extra) }
    end
    expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(cents: low..extra).delete_all }
    expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(cents: low...extra).update_all(label: "sale") }
    expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(cents: extra..) }
    RangeProduct.count.should eq(8)
    RangeProduct.where(label: "sale").count.should eq(0)
  end

  it "compares extra numeric places on servers and refuses lossy SQLite bounds" do
    {19.995, BigDecimal.new("19.995")}.each do |extra|
      if CURRENT_ADAPTER == "sqlite"
        {:gt, :gteq, :lt, :lteq, :eq}.each do |op|
          expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(:cents, op, extra) }
        end
        expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(cents: low..extra) }
        expect_raises(Amount::InexactError, "rounding would drop a nonzero digit") { RangeProduct.where(cents: low...extra) }
      else
        RangeProduct.where(cents: low..extra).order(:id).ids.should eq([3, 4])
        RangeProduct.where(cents: low...extra).order(:id).ids.should eq([3, 4])
        {:gt, :gteq}.each { |op| RangeProduct.where(:cents, op, extra).order(:id).ids.should eq([5, 8]) }
        {:lt, :lteq}.each { |op| RangeProduct.where(:cents, op, extra).order(:id).ids.should eq([3, 4, 6, 7]) }
        RangeProduct.where(:cents, :eq, extra).count.should eq(0)
      end
    end
  end
end
