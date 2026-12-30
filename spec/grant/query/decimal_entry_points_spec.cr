require "../../spec_helper"

# The calls beside the table in decimal_roads_spec.cr by which an amount reaches
# a column. The rows include 2000.00, the amount that has the digits SQLite
# stores for 20.00, and 0.20, the amount that SQLite stores as 20.
{% begin %}
  {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class RoadShop < Grant::Base
    connection {{ adapter }}
    table road_shops
    column id : Int64, primary: true, auto: false
    column name : String?
    has_many :road_items, class_name: RoadItem, foreign_key: :shop_id
  end

  class RoadItem < Grant::Base
    connection {{ adapter }}
    table road_items
    column id : Int64, primary: true, auto: false
    column shop_id : Int64?
    column label : String?
    column price : Grant::Decimal128?, precision: 12, scale: 2
    column rate : Grant::Decimal128?, precision: 18, scale: 4
    column cost : Grant::Money?, precision: 12, scale: 2, currency: "USD"
    scope :twenty, ->(query : Grant::Query::Builder(RoadItem)) { query.where(price: Grant::Decimal128.parse("20")) }
  end

  {% for field in %w[price rate cost] %}
    class RoadUnique{{ field.id.capitalize }} < Grant::Base
      connection {{ adapter }}
      table road_items
      column id : Int64, primary: true, auto: false
      column label : String?
      column {{ field.id }} : {{ field == "cost" ? "Grant::Money?".id : "Grant::Decimal128?".id }}, precision: {{ field == "rate" ? 18 : 12 }}, scale: {{ field == "rate" ? 4 : 2 }}{% if field == "cost" %}, currency: "USD"{% end %}
      validates_uniqueness_of :label, scope: [:{{ field.id }}]
    end

    class RoadLoose{{ field.id.capitalize }} < Grant::Base
      connection {{ adapter }}
      table road_items
      column id : Int64, primary: true, auto: false
      column {{ field.id }} : {{ field == "cost" ? "Grant::Money?".id : "Grant::Decimal128?".id }}, precision: {{ field == "rate" ? 18 : 12 }}, scale: {{ field == "rate" ? 4 : 2 }}{% if field == "cost" %}, currency: "USD"{% end %}
      validates_uniqueness_of :{{ field.id }}, case_sensitive: false
    end
  {% end %}
{% end %}

private ROAD_AMOUNTS = {"0.20", "1.50", "20.00", "2000.00"}

private def road_shop : RoadShop
  RoadShop.find!(1_i64)
end

private def road_ids(query : Grant::Query::Builder(RoadItem)) : Array(Int64)
  query.to_a.compact_map(&.id).sort!
end

private def new_amount(field : String) : Float64?
  item = RoadItem.find!(9_i64)
  amount = {"price" => item.price, "rate" => item.rate, "cost" => item.cost.try(&.amount)}[field]
  amount.to_s.to_f?
end

# Collects what a batch walk yields, and ends one that repeats its rows.
private def walked(& : Proc(RoadItem, Nil) ->) : Array(Int64)
  seen = [] of Int64
  yield ->(item : RoadItem) do
    seen << item.id!
    raise "the walk repeats its rows: #{seen}" if seen.size > ROAD_AMOUNTS.size
  end
  seen
end

describe "an amount on every road to its column on #{CURRENT_ADAPTER}" do
  before_each do
    RoadShop.migrator.drop_and_create
    RoadItem.migrator.drop_and_create
    RoadShop.create!(id: 1_i64, name: "corner")
    ROAD_AMOUNTS.each_with_index do |text, index|
      amount = Grant::Decimal128.parse(text)
      RoadItem.create!(id: index.to_i64 + 1, shop_id: 1_i64, label: text, price: amount, rate: amount, cost: Grant::Money.new(amount, "USD"))
    end
  end

  after_all do
    RoadItem.migrator.drop
    RoadShop.migrator.drop
  end

  {% for field in %w[price rate cost] %}
    {% own = field == "cost" ? %(Grant::Money.new("20", "USD")) : %(Grant::Decimal128.parse("20")) %}
    {% for form in [{"its own type", own}, {"text", %("20.00")}, {"a float", "20.0"}, {"a whole number", "20_i64"}] %}
      context "{{ field.id }} given as {{ form[0].id }}" do
        it "is found by a filter, a list, a scope, a merge and an alternative" do
          value = {{ form[1].id }}
          road_ids(RoadItem.where({{ field.id }}: value)).should eq([3])
          road_ids(RoadItem.where({{ field.id }}: [value])).should eq([3])
          road_ids(RoadItem.where({"road_items.{{ field.id }}" => value})).should eq([3])
          road_ids(RoadItem.where({{ field.id }}: value).or(RoadItem.where({{ field.id }}: value))).should eq([3])
          road_ids(RoadItem.where(shop_id: 1_i64).merge(RoadItem.where({{ field.id }}: value))).should eq([3])
          road_ids(RoadItem.where(shop_id: 9_i64).rewhere(shop_id: 1_i64, {{ field.id }}: value)).should eq([3])
          RoadItem.where({{ field.id }}: value).count.should eq(1)
          RoadItem.where({{ field.id }}: value).first.try(&.id).should eq(3)
          RoadItem.find_by({{ field.id }}: value).try(&.id).should eq(3)
          RoadItem.exists?({{ field.id }}: value).should be_true
        end

        it "is found through a join and an association" do
          value = {{ form[1].id }}
          RoadShop.joins(:road_items).where(road_items: { {{ field.id }}: value }).to_a.map(&.name).should eq(["corner"])
          RoadShop.joins(:road_items).where({"road_items.{{ field.id }}" => value}).to_a.map(&.name).should eq(["corner"])
          road_ids(road_shop.road_items.where({{ field.id }}: value)).should eq([3])
          road_shop.road_items.find_by({{ field.id }}: value).try(&.id).should eq(3)
        end

        it "finds the stored row before a new one is made" do
          value = {{ form[1].id }}
          RoadItem.find_or_create_by({{ field.id }}: value).id.should eq(3)
          road_shop.road_items.find_or_create_by({{ field.id }}: value).id.should eq(3)
          RoadItem.count.should eq(ROAD_AMOUNTS.size)
        end

        it "deletes and changes the one row" do
          value = {{ form[1].id }}
          RoadItem.where({{ field.id }}: value).update_all(label: "changed").should eq(1)
          road_ids(RoadItem.where(label: "changed")).should eq([3])
          RoadItem.where({{ field.id }}: value).destroy_all
          road_ids(RoadItem.all).should eq([1, 2, 4])
        end

        it "destroys by the amount" do
          RoadItem.destroy_by({{ field.id }}: {{ form[1].id }})
          road_ids(RoadItem.all).should eq([1, 2, 4])
        end

        it "deletes by the amount" do
          RoadItem.delete_by({{ field.id }}: {{ form[1].id }})
          road_ids(RoadItem.all).should eq([1, 2, 4])
        end
      end
    {% end %}

    context "{{ field.id }} of a new record" do
      it "comes from the condition of an association" do
        road_shop.road_items.where({{ field.id }}: {{ own.id }}).create(id: 9_i64)
        new_amount({{ field }}).should eq(20.0)
      end

      it "comes from the later of two conditions" do
        RoadItem.where({{ field.id }}: "7").rewhere({{ field.id }}: {{ own.id }}).create(id: 9_i64)
        new_amount({{ field }}).should eq(20.0)
      end

      it "comes from a merged condition" do
        RoadItem.all.merge(RoadItem.where({{ field.id }}: {{ own.id }})).create(id: 9_i64)
        new_amount({{ field }}).should eq(20.0)
      end
    end

    it "walks batches ordered by {{ field.id }}" do
      walked { |note| RoadItem.all.find_each(batch_size: 1, cursor: [:{{ field.id }}, :id]) { |item| note.call(item) } }.should eq([1, 2, 3, 4])
      walked { |note| RoadItem.all.in_batches(of: 1, cursor: [:{{ field.id }}, :id]) { |batch| batch.select.each { |item| note.call(item) } } }.should eq([1, 2, 3, 4])
    end

    it "checks uniqueness within one {{ field.id }}" do
      taken = RoadUnique{{ field.id.capitalize }}.new(id: 9_i64, label: "20.00", {{ field.id }}: {{ own.id }})
      taken.valid?.should be_false
      taken.errors[:label].should eq(["has already been taken"])
      RoadUnique{{ field.id.capitalize }}.new(id: 9_i64, label: "0.20", {{ field.id }}: {{ own.id }}).valid?.should be_true
    end

    # PostgreSQL has no LOWER for a number and refuses the statement.
    unless CURRENT_ADAPTER == "pg"
      it "checks that {{ field.id }} is unique with case_sensitive: false" do
        RoadLoose{{ field.id.capitalize }}.new(id: 9_i64, {{ field.id }}: {{ own.id }}).valid?.should be_false
        RoadItem.find!(3_i64).destroy
        RoadLoose{{ field.id.capitalize }}.new(id: 9_i64, {{ field.id }}: {{ own.id }}).valid?.should be_true
      end
    end
  {% end %}

  it "names the amount in a scope, for a search and for a new record" do
    road_ids(RoadItem.twenty).should eq([3])
    RoadItem.twenty.create(id: 9_i64)
    new_amount("price").should eq(20.0)
  end

  it "orders by a list of amounts" do
    RoadItem.in_order_of(:price, ["20.00", "0.20"]).to_a.map(&.id).should eq([3, 1])
    RoadItem.in_order_of(:price, [Grant::Decimal128.parse("20"), Grant::Decimal128.parse("0.2")]).to_a.map(&.id).should eq([3, 1])
    RoadItem.in_order_of(:rate, [20.0, 0.2]).to_a.map(&.id).should eq([3, 1])
  end

  it "gives the amounts as the keys of a group" do
    groups = RoadItem.group(:price).count
    fail "expected a count for each price" unless groups.is_a?(Hash)
    groups.keys.map(&.to_s).sort!.should eq(["0.20", "1.50", "20.00", "2000.00"])
  end
end
