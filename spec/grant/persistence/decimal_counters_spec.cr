require "../../spec_helper"
require "../../support/write_sql_capture"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class DecimalCounterItem < Grant::Base
    connection {{ adapter_literal }}
    table decimal_counter_items

    column id : Int64, primary: true
    column price : BigDecimal?, precision: 15, scale: 2
    column whole : BigDecimal?, precision: 15, scale: 0
    column rate : BigDecimal?, precision: 15, scale: 4
    {% if env("CURRENT_ADAPTER") == "mysql" %}
      column ratio : BigDecimal?, column_type: "DECIMAL(65,30)"
    {% else %}
      column ratio : BigDecimal?
    {% end %}
    column note : String?
    column views : Int64?
    column score : Float64?
    column counted_at : Time?
    timestamps
  end

  class DecimalCounterTenantItem < Grant::Base
    connection {{ adapter_literal }}
    table decimal_counter_tenant_items

    column id : Int64, primary: true
    column tenant_id : Int64?
    column price : BigDecimal?, precision: 15, scale: 2
    multitenant :tenant_id
  end

  # One key column, and every statement about a record names both columns.
  class DecimalCounterPart < Grant::Base
    connection {{ adapter_literal }}
    table decimal_counter_parts

    column id : Int64, primary: true
    column shop_id : Int64
    column price : BigDecimal?, precision: 15, scale: 2
    query_constraints :shop_id, :id
  end

  class DecimalCounterLine < Grant::Base
    include Grant::CompositePrimaryKey

    connection {{ adapter_literal }}
    table decimal_counter_lines

    column shop_id : Int64, primary: true, auto: false
    column line_id : Int64, primary: true, auto: false
    column price : BigDecimal?, precision: 15, scale: 2
    {% if env("CURRENT_ADAPTER") == "mysql" %}
      column ratio : BigDecimal?, column_type: "DECIMAL(65,30)"
    {% else %}
      column ratio : BigDecimal?
    {% end %}
    column note : String?
    composite_primary_key shop_id, line_id
  end
{% end %}

# The five calls that add to a column in SQL.
module DecimalCounterCalls
  alias Amount = BigDecimal | Float64 | Int32
  alias Item = DecimalCounterItem | DecimalCounterTenantItem | DecimalCounterPart

  ADDING_ANY_AMOUNT = {"update_counters", "increment!", "decrement!"}
  ADDING_INTEGERS   = {"increment_counter", "decrement_counter"}
  ALL               = ADDING_ANY_AMOUNT + ADDING_INTEGERS

  # Adds *amount* to *column* of *item* through one of the five calls.
  def self.add(call : String, item : Item, column : Symbol, amount : Amount) : Nil
    if call == "update_counters"
      # MySQL counts no row whose sum rounds to the value it had.
      expected_rows = CURRENT_ADAPTER == "mysql" ? 0_i64..1_i64 : 1_i64..1_i64
      expected_rows.should contain(item.class.update_counters(item.id!, {column => amount}))
    elsif call == "increment!"
      item.increment!(column, amount)
    elsif call == "decrement!"
      item.decrement!(column, -amount)
    elsif amount.is_a?(Int32)
      added = call == "increment_counter" ? item.class.increment_counter(column, item.id!, by: amount) : item.class.decrement_counter(column, item.id!, by: -amount)
      added.should eq(1_i64)
    else
      raise "#{call} takes integers only"
    end
  end

  # Expects *sum* in the row, which is found by it, and in the record's memory
  # when the call changed the record.
  def self.expect_sum(call : String, item : Item, column : Symbol, sum : BigDecimal | Int64 | Float64) : Nil
    item.class.where(id: item.id!).first!.read_attribute(column.to_s).should eq(sum)
    item.class.where(column, :eq, sum).select.map(&.id!).should eq([item.id!])
    return unless call.ends_with?('!')
    item.read_attribute(column.to_s).should eq(sum)
    item.changed?.should be_false
  end

  # Stores *stored*, adds *amount* through *call* and expects *sum*.
  def self.expect_sum_of(call : String, column : Symbol, stored : String?, amount : Amount, sum : String) : Nil
    DecimalCounterItem.clear
    item = DecimalCounterItem.new
    item.write_attribute(column, stored.try { |text| BigDecimal.new(text) })
    item.save!
    add(call, item, column, amount)
    expect_sum(call, item, column, BigDecimal.new(sum))
  end
end

# The stored value, the pending edit, the sum with 0.20, and that sum in the
# floating-point arithmetic SQLite uses for a column without a scale.
private PENDING_EDITS = {
  {"10.10", "20.10", "20.30", "20.299999999999997"},
  {"10.10", nil, "0.20", "0.1999999999999993"},
  {nil, "20.10", "20.30", "20.3"},
}

private def dec(text : String) : BigDecimal
  BigDecimal.new(text)
end

describe "Adding to a decimal column" do
  before_all do
    DecimalCounterItem.migrator.drop_and_create
    DecimalCounterTenantItem.migrator.drop_and_create
    DecimalCounterPart.migrator.drop_and_create
    DecimalCounterLine.migrator.drop_and_create
  end

  before_each do
    DecimalCounterItem.clear
    DecimalCounterTenantItem.unscoped.delete_all
    DecimalCounterPart.clear
    DecimalCounterLine.clear
  end

  DecimalCounterCalls::ADDING_ANY_AMOUNT.each do |call|
    describe "through #{call}" do
      it "adds a fraction: 10.10 + 0.20" do
        DecimalCounterCalls.expect_sum_of(call, :price, "10.10", dec("0.20"), "10.30")
        DecimalCounterCalls.expect_sum_of(call, :price, "10.10", 0.2, "10.30")
        DecimalCounterCalls.expect_sum_of(call, :price, "10.10", 2, "12.10")
      end

      it "adds a negative amount, to a negative result as well" do
        DecimalCounterCalls.expect_sum_of(call, :price, "10.30", dec("-0.20"), "10.10")
        DecimalCounterCalls.expect_sum_of(call, :price, "0.10", -0.3, "-0.20")
        DecimalCounterCalls.expect_sum_of(call, :price, "-1.10", dec("-2.20"), "-3.30")
        DecimalCounterCalls.expect_sum_of(call, :price, "10.30", dec("-10.30"), "0")
      end

      it "adds 0.01 a thousand times to exactly 10.00" do
        item = DecimalCounterItem.create!(price: dec("0"))
        DecimalCounterItem.transaction do
          1000.times { DecimalCounterCalls.add(call, item, :price, dec("0.01")) }
        end
        DecimalCounterCalls.expect_sum(call, item, :price, dec("10.00"))
      end

      it "counts a null column as 0" do
        DecimalCounterCalls.expect_sum_of(call, :price, nil, dec("0.20"), "0.20")
        DecimalCounterCalls.expect_sum_of(call, :ratio, nil, -0.3, "-0.3")
      end

      it "adds to a decimal column without a declared scale" do
        item = DecimalCounterItem.create!(ratio: dec("10.1"))
        DecimalCounterCalls.add(call, item, :ratio, dec("0.2"))
        expected = CURRENT_ADAPTER == "sqlite" ? "10.299999999999999" : "10.3"
        DecimalCounterItem.find!(item.id!).ratio.should eq(dec(expected))
        item.ratio.should eq(dec("10.3")) if call.ends_with?('!')
      end

      it "adds at scale 0 and 4, and to a total of 15 digits" do
        DecimalCounterCalls.expect_sum_of(call, :whole, "10", dec("2.5"), "13")
        DecimalCounterCalls.expect_sum_of(call, :whole, "-10", dec("-2.5"), "-13")
        DecimalCounterCalls.expect_sum_of(call, :whole, "999999999999998", 1, "999999999999999")
        DecimalCounterCalls.expect_sum_of(call, :rate, "10.1001", dec("0.2"), "10.3001")
        DecimalCounterCalls.expect_sum_of(call, :rate, "99999999999.9997", dec("0.0002"), "99999999999.9999")
        DecimalCounterCalls.expect_sum_of(call, :price, "9999999999999.70", dec("0.29"), "9999999999999.99")
      end

      it "rounds an amount past the scale as an assignment does" do
        DecimalCounterCalls.expect_sum_of(call, :price, "1.01", dec("0.005"), "1.02")
        DecimalCounterCalls.expect_sum_of(call, :price, "1.01", dec("-0.005"), "1.01")
        DecimalCounterCalls.expect_sum_of(call, :price, "-1.01", dec("-0.005"), "-1.02")
        DecimalCounterCalls.expect_sum_of(call, :price, "1.01", dec("0.0049"), "1.01")
      end

      it "leaves integer and float columns as they were" do
        item = DecimalCounterItem.create!(views: 9_007_199_254_740_993, score: 1.5)
        DecimalCounterCalls.add(call, item, :views, 2)
        DecimalCounterCalls.expect_sum(call, item, :views, 9_007_199_254_740_995)
        DecimalCounterCalls.add(call, item, :score, 0.25)
        DecimalCounterCalls.expect_sum(call, item, :score, 1.75)
      end

      it "refuses an amount that is no number, before any change" do
        item = DecimalCounterItem.create!(price: dec("10.10"))
        # `decrement!` gets the amount with its sign changed, and adds the opposite of that.
        {Float64::NAN => "NaN", Float64::INFINITY => "Infinity", -Float64::INFINITY => "-Infinity"}.each do |amount, text|
          expect_raises(ArgumentError, /\ACannot add #{text} to the decimal column price\z/) { DecimalCounterCalls.add(call, item, :price, amount) }
        end
        DecimalCounterCalls.expect_sum("increment!", item, :price, dec("10.10"))
      end
    end
  end

  # These two take an `Int32`.
  DecimalCounterCalls::ADDING_INTEGERS.each do |call|
    describe "through #{call}" do
      it "adds a whole amount to a fraction: 10.10 + 2" do
        DecimalCounterCalls.expect_sum_of(call, :price, "10.10", 2, "12.10")
      end

      it "adds a negative amount, to a negative result as well" do
        DecimalCounterCalls.expect_sum_of(call, :price, "10.30", -2, "8.30")
        DecimalCounterCalls.expect_sum_of(call, :price, "0.70", -1, "-0.30")
      end

      it "adds 1 a thousand times to 0.01" do
        item = DecimalCounterItem.create!(price: dec("0.01"))
        DecimalCounterItem.transaction do
          1000.times { DecimalCounterCalls.add(call, item, :price, 1) }
        end
        DecimalCounterCalls.expect_sum(call, item, :price, dec("1000.01"))
      end

      it "counts a null column as 0" do
        DecimalCounterCalls.expect_sum_of(call, :price, nil, 2, "2")
      end

      it "adds to a decimal column without a declared scale" do
        DecimalCounterCalls.expect_sum_of(call, :ratio, "10.1", 2, "12.1")
      end

      it "adds at scale 0 and 4, and to a total of 15 digits" do
        DecimalCounterCalls.expect_sum_of(call, :whole, "999999999999998", 1, "999999999999999")
        DecimalCounterCalls.expect_sum_of(call, :rate, "0.7001", -1, "-0.2999")
        DecimalCounterCalls.expect_sum_of(call, :price, "9999999999998.99", 1, "9999999999999.99")
      end

      it "leaves integer and float columns as they were" do
        item = DecimalCounterItem.create!(views: 9_007_199_254_740_993, score: 1.5)
        DecimalCounterCalls.add(call, item, :views, 2)
        DecimalCounterCalls.expect_sum(call, item, :views, 9_007_199_254_740_995)
        DecimalCounterCalls.add(call, item, :score, 2)
        DecimalCounterCalls.expect_sum(call, item, :score, 3.5)
      end
    end
  end

  DecimalCounterCalls::ALL.each do |call|
    describe "through #{call}" do
      it "changes only its own row of a model with query constraints" do
        other = DecimalCounterPart.create!(shop_id: 2_i64, price: dec("0.70"))
        part = DecimalCounterPart.create!(shop_id: 1_i64, price: dec("0.70"))
        DecimalCounterCalls.add(call, part, :price, -1)
        DecimalCounterCalls.expect_sum(call, part, :price, dec("-0.30"))
        DecimalCounterPart.where(id: other.id!).first!.price.should eq(dec("0.70"))
      end

      it "changes only the row of the current tenant" do
        other = Grant::Tenant.with(2_i64) { DecimalCounterTenantItem.create!(price: dec("0.70")) }
        Grant::Tenant.with(1_i64) do
          item = DecimalCounterTenantItem.create!(price: dec("0.70"))
          DecimalCounterCalls.add(call, item, :price, -1)
          DecimalCounterCalls.expect_sum(call, item, :price, dec("-0.30"))
        end
        Grant::Tenant.with(2_i64) { DecimalCounterTenantItem.find!(other.id!).price.should eq(dec("0.70")) }
      end

      it "keeps the exact decimal in a row that the guide's repair changed" do
        item = DecimalCounterItem.create!(price: dec("0.70"))
        DecimalCounterItem.where(id: item.id!).update_all("price = price + 0.1")
        DecimalCounterItem.where("price <> ROUND(price, 2)").update_all("price = ROUND(price, 2)")
        item.reload
        DecimalCounterCalls.add(call, item, :price, -1)
        DecimalCounterCalls.expect_sum(call, item, :price, dec("-0.20"))
      end
    end
  end

  it "keeps the record as it was when its row moved to another tenant" do
    Grant::Tenant.with(1_i64) do
      item = DecimalCounterTenantItem.create!(price: dec("0.70"))
      DecimalCounterTenantItem.unscoped { DecimalCounterTenantItem.exec("UPDATE decimal_counter_tenant_items SET tenant_id = 2") }
      expect_raises(Grant::TenantMismatchError, "DecimalCounterTenantItem row #{item.id!} is outside the current tenant.") do
        item.increment!(:price, dec("0.50"))
      end
      {item.price, item.changed?}.should eq({dec("0.70"), false})
    end
  end

  describe "with a composite primary key" do
    it "adds through increment! and decrement! to the row of the whole key" do
      DecimalCounterLine.create!(shop_id: 1_i64, line_id: 2_i64, price: dec("10.10"))
      line = DecimalCounterLine.create!(shop_id: 1_i64, line_id: 1_i64, price: dec("10.10"))
      line.increment!(:price, dec("0.20")).price.should eq(dec("10.30"))
      DecimalCounterLine.find!({1_i64, 1_i64}).price.should eq(dec("10.30"))
      line.decrement!(:price, 0.3).price.should eq(dec("10"))
      DecimalCounterLine.find!({1_i64, 1_i64}).price.should eq(dec("10"))
      DecimalCounterLine.find!({1_i64, 2_i64}).price.should eq(dec("10.10"))
    end

    it "refuses a partial key before any statement" do
      [1_i64, 2_i64].each { |id| DecimalCounterLine.create!(shop_id: 1_i64, line_id: id, price: dec("10.10")) }
      message = "DecimalCounterLine has a composite key. One value does not name one row. Use increment! or decrement! on the record."
      WriteSqlCapture.statements do
        expect_raises(ArgumentError, message) { DecimalCounterLine.update_counters(1_i64, {:price => 1}) }
        expect_raises(ArgumentError, message) { DecimalCounterLine.update_counters([1_i64], {:price => 1}) }
        expect_raises(ArgumentError, message) { DecimalCounterLine.increment_counter(:price, 1_i64) }
        expect_raises(ArgumentError, message) { DecimalCounterLine.decrement_counter(:price, 1_i64) }
      end.should be_empty
      [1_i64, 2_i64].each { |id| DecimalCounterLine.find!({1_i64, id}).price.should eq(dec("10.10")) }
    end
  end

  it "refuses case variants of decimal and ordinary fields before writing" do
    item = DecimalCounterItem.create!(price: dec("10.10"), views: 1_i64, score: 1.5)
    WriteSqlCapture.statements do
      {"Price", "VIEWS", "Score", "Ratio"}.each do |field|
        message = "DecimalCounterItem has no column named #{field}"
        expect_raises(ArgumentError, message) { DecimalCounterItem.update_counters(item.id!, {field => 1}) }
        expect_raises(ArgumentError, message) { DecimalCounterItem.update_counters([item.id!], {field => nil}) }
        expect_raises(ArgumentError, message) { DecimalCounterItem.increment_counter(field, item.id!) }
        expect_raises(ArgumentError, message) { DecimalCounterItem.decrement_counter(field, item.id!) }
        {% for call in %w[increment decrement increment! decrement!] %}
          expect_raises(ArgumentError, message) { item.{{ call.id }}(field) }
        {% end %}
      end
    end.should be_empty
    item.changed?.should be_false
    DecimalCounterItem.find!(item.id!).price.should eq(dec("10.10"))
  end

  it "sends an unknown column to the database" do
    item = DecimalCounterItem.create!(price: dec("10.10"))
    error = expect_raises(Grant::StatementInvalid, /missing_counter/) { DecimalCounterItem.update_counters(item.id!, {:missing_counter => 1}) }
    error.sql.should_not be_nil
    DecimalCounterItem.find!(item.id!).price.should eq(dec("10.10"))
  end

  {% for model in [DecimalCounterItem, DecimalCounterLine] %}
    it "includes a pending price and leaves another edit pending on {{ model }}" do
      {% if model == DecimalCounterLine %}
        item = DecimalCounterLine.create!(shop_id: 1_i64, line_id: 1_i64, price: dec("10.10"))
        fresh = ->{ DecimalCounterLine.find!({1_i64, 1_i64}) }
      {% else %}
        item = DecimalCounterItem.create!(price: dec("10.10"))
        fresh = ->{ DecimalCounterItem.find!(item.id!) }
      {% end %}
      item.price = dec("20.10")
      item.price_change.should eq({dec("10.10"), dec("20.10")})
      item.increment!(:price, 0.20)
      item.price.should eq(dec("20.30"))
      item.changed?.should be_false
      fresh.call.price.should eq(item.price)
      WriteSqlCapture.statements { item.save.should be_true }.should be_empty
      fresh.call.price.should eq(dec("20.30"))
      item.note = "pending"
      item.price = dec("2.50")
      item.decrement!(:price, dec("0.01"))
      item.changed.should eq(["note"])
      item.price.should eq(dec("2.49"))
      fresh.call.price.should eq(item.price)
      fresh.call.note.should be_nil
      item.save!
      fresh.call.note.should eq("pending")
      fresh.call.price.should eq(dec("2.49"))
    end

    {% for column in %w[price ratio] %}
      PENDING_EDITS.each do |(stored, edited, sum, sqlite_sum)|
        it "stores the pending edit of {{ column.id }} from #{stored || "null"} to #{edited || "null"} on {{ model }}" do
          {0.20, dec("0.20")}.each_with_index do |amount, index|
            {{ model }}.clear
            item = {{ model }}.new(note: "old", {{ column.id }}: stored.try { |text| dec(text) })
            {% if model == DecimalCounterLine %}
              item.shop_id, item.line_id = 1_i64, 1_i64
            {% end %}
            item.save!
            item.note = "pending"
            item.{{ column.id }} = edited.try { |text| dec(text) }
            index.zero? ? item.increment!(:{{ column.id }}, amount) : item.decrement!(:{{ column.id }}, -amount)
            item.{{ column.id }}.should eq(dec(sum))
            item.changed.should eq(["note"])
            in_row = {{ column == "ratio" }} && CURRENT_ADAPTER == "sqlite" ? sqlite_sum : sum
            {{ model }}.first!.{{ column.id }}.should eq(dec(in_row))
            item.save!
            {{ model }}.first!.{{ column.id }}.should eq(dec(in_row))
            {{ model }}.first!.note.should eq("pending")
          end
        end
      end

      it "adds the amount alone after the stored {{ column.id }} is assigned back on {{ model }}" do
        item = {{ model }}.new({{ column.id }}: dec("10"))
        {% if model == DecimalCounterLine %}
          item.shop_id, item.line_id = 1_i64, 1_i64
        {% end %}
        item.save!
        item.{{ column.id }} = dec("12")
        item.{{ column.id }} = dec("10")
        item.decrement!(:{{ column.id }}, 2)
        item.{{ column.id }}.should eq(dec("8"))
        {{ model }}.first!.{{ column.id }}.should eq(dec("8"))
      end

      {nil, "20.10"}.each do |edited|
        it "adds to {{ column.id }} once when a failed call is repeated on {{ model }}, pending edit #{edited || "none"}" do
          item = {{ model }}.new({{ column.id }}: dec("10"), note: "old")
          {% if model == DecimalCounterLine %}
            item.shop_id, item.line_id = 1_i64, 1_i64
          {% end %}
          item.save!
          {{ model }}.exec("UPDATE {{ model.name.underscore.id }}s SET {{ column.id }} = 10.25")
          item = {{ model }}.first!
          item.note = "pending"
          item.{{ column.id }} = dec(edited) if edited
          before = {item.{{ column.id }}, item.changes}
          {{ model }}.exec("ALTER TABLE {{ model.name.underscore.id }}s RENAME TO decimal_counter_away")
          begin
            expect_raises(Grant::StatementInvalid, /{{ model.name.underscore.id }}s/) { item.increment!(:{{ column.id }}, dec("0.50")) }
          ensure
            {{ model }}.exec("ALTER TABLE decimal_counter_away RENAME TO {{ model.name.underscore.id }}s")
          end
          {item.{{ column.id }}, item.changes}.should eq(before)
          expect_raises(ArgumentError, "{{ model }} has no column named missing") { item.increment!(:{{ column.id }}, dec("0.50"), touch: :missing) }
          {item.{{ column.id }}, item.changes}.should eq(before)
          item.increment!(:{{ column.id }}, dec("0.50"))
          sum = dec(edited || "10.25") + dec("0.50")
          item.{{ column.id }}.should eq(sum)
          item.changed.should eq(["note"])
          {{ model }}.first!.{{ column.id }}.should eq(sum)
        end
      end

      it "keeps what another writer added to {{ column.id }} during a pending edit on {{ model }}" do
        item = {{ model }}.new({{ column.id }}: dec("10"))
        {% if model == DecimalCounterLine %}
          item.shop_id, item.line_id = 1_i64, 1_i64
        {% end %}
        item.save!
        item.{{ column.id }} = dec("20")
        {{ model }}.first!.increment!(:{{ column.id }}, 1)
        item.increment!(:{{ column.id }}, 2)
        item.{{ column.id }}.should eq(dec("22"))
        {{ model }}.first!.{{ column.id }}.should eq(dec("23"))
      end
    {% end %}
  {% end %}

  if CURRENT_ADAPTER == "sqlite"
    DecimalCounterCalls::ADDING_ANY_AMOUNT.each do |call|
      it "rounds an off-scale row and its neighbor through #{call}" do
        {"1.004" => "1.01", "-1.004" => "-1.01", "1" => "1", "-1" => "-1"}.each do |stored, expected|
          {"0.001", "0.004"}.each do |text|
            DecimalCounterItem.clear
            item = DecimalCounterItem.create!(price: dec("0"))
            DecimalCounterItem.where(id: item.id!).update_all("price = #{stored}")
            item = DecimalCounterItem.find!(item.id!)
            item.price.should eq(dec(stored))
            DecimalCounterCalls.add(call, item, :price, stored.starts_with?('-') ? -dec(text) : dec(text))
            DecimalCounterCalls.expect_sum(call, item, :price, dec(expected))
          end
        end
      end
    end
  end

  describe "with touch:" do
    old = Time.utc(2020, 1, 2, 3, 4, 5)

    it "binds every value of the statement in its place" do
      items = [dec("10.10"), dec("0.70")].map { |price| DecimalCounterItem.create!(price: price, rate: dec("1.5"), views: 1_i64) }
      bystander = DecimalCounterItem.create!(price: dec("10.10"))
      DecimalCounterItem.where(id: (items + [bystander]).map(&.id!)).update_all(updated_at: old, counted_at: old)
      counters = {:price => dec("0.005"), :views => 4, :rate => dec("-0.00005"), :ratio => 0.2}
      statements = WriteSqlCapture.statements do
        DecimalCounterItem.update_counters(items.map(&.id!), counters, touch: :counted_at).should eq(2_i64)
      end
      statements.size.should eq(1)

      items.map { |item| DecimalCounterItem.find!(item.id!).price }.should eq([dec("10.11"), dec("0.71")])
      items.each do |item|
        row = DecimalCounterItem.find!(item.id!)
        row.rate.should eq(dec("1.5"))
        row.ratio.should eq(dec("0.2"))
        row.views.should eq(5)
        row.updated_at.should_not eq(old)
        row.counted_at.should_not eq(old)
      end
      untouched = DecimalCounterItem.find!(bystander.id!)
      untouched.price.should eq(dec("10.10"))
      untouched.updated_at.should eq(old)
    end

    {% for call in %w[increment! decrement!] %}
      it "adds and refreshes updated_at through {{ call.id }}" do
        item = DecimalCounterItem.create!(price: dec("0.70"))
        DecimalCounterItem.where(id: item.id!).update_all(updated_at: old)
        item.{{ call.id }}(:price, {{ call == "increment!" ? "dec(\"0.1\")".id : "dec(\"-0.1\")".id }}, touch: true)
        DecimalCounterCalls.expect_sum("increment!", item, :price, dec("0.80"))
        DecimalCounterItem.find!(item.id!).updated_at.should_not eq(old)
      end
    {% end %}

    it "adds and refreshes updated_at through increment_counter and decrement_counter" do
      item = DecimalCounterItem.create!(price: dec("0.70"))
      DecimalCounterItem.where(id: item.id!).update_all(updated_at: old)
      DecimalCounterItem.decrement_counter(:price, item.id!, by: 2, touch: true)
      DecimalCounterCalls.expect_sum("decrement_counter", item, :price, dec("-1.30"))
      DecimalCounterItem.find!(item.id!).updated_at.should_not eq(old)
      DecimalCounterItem.where(id: item.id!).update_all(updated_at: old)
      DecimalCounterItem.increment_counter(:price, item.id!, touch: true)
      DecimalCounterCalls.expect_sum("increment_counter", item, :price, dec("-0.30"))
      DecimalCounterItem.find!(item.id!).updated_at.should_not eq(old)
    end
  end

  describe "#increment" do
    it "gives the value that is stored, and #decrement takes it back" do
      {dec("0.20"), 0.2}.each do |amount|
        item = DecimalCounterItem.new(price: dec("10.10"))
        item.increment(:price, amount).price.should eq(dec("10.30"))
        item.decrement(:price, amount).price.should eq(dec("10.10"))
        item.increment(:price).price.should eq(dec("11.10"))
        item.decrement("price", 2).price.should eq(dec("9.10"))
        item.increment(:ratio, amount).ratio.should eq(dec("0.2"))
      end
    end

    context "at the boundary: a half at the scale" do
      it "rounds the sum away from zero" do
        DecimalCounterItem.new(price: dec("1.01")).increment(:price, dec("0.005")).price.should eq(dec("1.02"))
        DecimalCounterItem.new(price: dec("1.01")).increment(:price, dec("0.0049")).price.should eq(dec("1.01"))
        DecimalCounterItem.new(price: dec("-1.01")).decrement(:price, dec("0.005")).price.should eq(dec("-1.02"))
      end
    end

    context "just past the boundary: a BigDecimal amount for another kind of column" do
      it "raises and keeps the value" do
        item = DecimalCounterItem.new(views: 1_i64, score: 1.5)
        {:views, :score}.each do |column|
          expect_raises(ArgumentError, /\ACannot add the BigDecimal 0.2 to #{column}, which is not a BigDecimal column\z/) { item.increment(column, dec("0.2")) }
        end
        {item.views, item.score}.should eq({1, 1.5})
      end
    end

    it "refuses a column that holds no number" do
      expect_raises(ArgumentError, /\ACannot increment non-numeric attribute counted_at\z/) { DecimalCounterItem.new(counted_at: Time.utc).increment(:counted_at) }
    end
  end

  describe "#increment!" do
    it "saves a new record with the sum" do
      item = DecimalCounterItem.new(price: dec("10.10"))
      item.increment!(:price, dec("0.20")).persisted?.should be_true
      DecimalCounterCalls.expect_sum("increment!", item, :price, dec("10.30"))
    end

    it "takes the sum as the value that later changes start from" do
      item = DecimalCounterItem.create!(price: dec("10.10"))
      item.increment!(:price, dec("0.20"))
      item.price = dec("10.50")
      item.price_change.should eq({dec("10.30"), dec("10.50")})
      item.price = dec("10.30")
      item.changed?.should be_false
    end

    context "at the boundary: a total of 15 digits" do
      it "stores it exactly" do
        DecimalCounterCalls.expect_sum_of("increment!", :price, "9999999999999.98", dec("0.01"), "9999999999999.99")
      end
    end

    context "just past the boundary: a BigDecimal amount for another kind of column" do
      it "raises and changes neither the record nor the row" do
        item = DecimalCounterItem.create!(views: 1_i64)
        expect_raises(ArgumentError, /\ACannot add the BigDecimal 0.2 to views, which is not a BigDecimal column\z/) { item.increment!(:views, dec("0.2")) }
        DecimalCounterCalls.expect_sum("increment!", item, :views, 1_i64)
      end
    end
  end

  describe "the guide's SQL for update_all" do
    it "adds the exact decimal in its safe form" do
      item = DecimalCounterItem.create!(price: dec("10.10"))
      DecimalCounterItem.where(id: item.id!).update_all("price = ROUND(price + 0.2, 2)")
      DecimalCounterItem.where(price: dec("10.30")).select.map(&.id!).should eq([item.id!])
    end

    it "lists exactly the affected rows, and each is found by its decimal after the repair" do
      right = [dec("10.30"), dec("-0.20"), dec("9999999999999.99"), nil].map { |price| DecimalCounterItem.create!(price: price) }
      changed = {"10.10" => "0.2", "0.10" => "0.7", "-0.70" => "-0.1"}.map do |price, amount|
        item = DecimalCounterItem.create!(price: dec(price))
        DecimalCounterItem.where(id: item.id!).update_all("price = price + #{amount}")
        item
      end
      affected = CURRENT_ADAPTER == "sqlite" ? changed.map(&.id!) : [] of Int64

      DecimalCounterItem.where("price <> ROUND(price, 2)").select.map(&.id!).sort!.should eq(affected)
      DecimalCounterItem.where("price <> ROUND(price, 2)").update_all("price = ROUND(price, 2)")

      DecimalCounterItem.where("price <> ROUND(price, 2)").select.should be_empty
      DecimalCounterItem.where(price: dec("10.30")).select.map(&.id!).sort!.should eq([right[0].id!, changed[0].id!])
      DecimalCounterItem.where(price: dec("0.80")).select.map(&.id!).should eq([changed[1].id!])
      DecimalCounterItem.where(price: dec("-0.80")).select.map(&.id!).should eq([changed[2].id!])
      DecimalCounterItem.where(price: dec("9999999999999.99")).select.map(&.id!).should eq([right[2].id!])
    end
  end
end
