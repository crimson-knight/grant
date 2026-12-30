require "../../spec_helper"
require "../../support/composite_sql_recorder"

class CounterLine < Grant::Base
  include Grant::CompositePrimaryKey

  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table counter_lines

  column shop_id : Int64, primary: true, auto: false
  column code : String, primary: true, auto: false
  column n : Int32
  column price : BigDecimal?, precision: 15, scale: 2
  column fee : Grant::Money?, precision: 18, scale: 2
  column seen_at : Time?
  composite_primary_key shop_id, code
end

private KEY_ERROR = "Expected a complete counter key (shop_id, code) with one non-nil value per column"

describe "Counters on a composite key" do
  before_all { CounterLine.migrator.drop_and_create }

  before_each do
    CounterLine.clear
    [1_i64, 2_i64].each do |shop|
      ["a", "b"].each do |code|
        CounterLine.create!(shop_id: shop, code: code, n: 5, price: BigDecimal.new("10.10"))
      end
    end
  end

  describe "#increment_counter" do
    it "changes just the named row in one statement" do
      capture_statements do
        CounterLine.increment_counter(:n, {1, "a"}).should eq(1)
      end.size.should eq(1)
      CounterLine.find!({1, "a"}).n.should eq(6)
      CounterLine.find!({1, "b"}).n.should eq(5)
      CounterLine.find!({2, "a"}).n.should eq(5)
    end

    context "at the boundary of two keys per statement" do
      it "splits whole keys only after the second pair" do
        previous = Grant.settings.in_clause_limit
        begin
          Grant.settings.in_clause_limit = 2
          keys = [{1, "a"}, {1, "b"}, {2, "a"}]
          [1_u8, 2_u8, 3_u8].each do |length|
            capture_statements do
              CounterLine.increment_counter(:n, keys.first(length)).should eq(length)
            end.size.should eq(length == 3 ? 2 : 1)
          end
          keys.map { |key| CounterLine.find!(key).n }.should eq([8, 7, 6])
          CounterLine.find!({2, "b"}).n.should eq(5)
          CounterLine.increment_counter(:n, keys + [keys.first]).should eq(3)
          CounterLine.find!(keys.first).n.should eq(9)
        ensure
          Grant.settings.in_clause_limit = previous
        end
      end
    end

    context "just past the boundary of the first batch" do
      it "refuses the entire list before SQL when the last key is incomplete" do
        previous = Grant.settings.in_clause_limit
        begin
          Grant.settings.in_clause_limit = 1
          capture_statements do
            expect_raises(ArgumentError, KEY_ERROR) { CounterLine.increment_counter(:n, [{1, "a"}, {2}]) }
            expect_raises(ArgumentError, KEY_ERROR) { CounterLine.increment_counter(:n, [{1, "a"}, {2, nil}]) }
          end.should be_empty
          CounterLine.find!({1, "a"}).n.should eq(5)
        ensure
          Grant.settings.in_clause_limit = previous
        end
      end
    end
  end

  describe "#decrement_counter" do
    it "subtracts by the named key in declaration order" do
      capture_statements do
        CounterLine.decrement_counter(:n, {code: "a", shop_id: 1}, by: 2).should eq(1)
      end.size.should eq(1)
      CounterLine.find!({1, "a"}).n.should eq(3)
      CounterLine.find!({1, "b"}).n.should eq(5)
    end

    context "at the boundary of one row" do
      it "subtracts once by tuple" do
        CounterLine.decrement_counter(:n, {1, "a"}).should eq(1)
        CounterLine.find!({1, "a"}).n.should eq(4)
      end
    end

    context "just past the boundary of a complete key" do
      it "refuses a missing or misnamed column before SQL" do
        capture_statements do
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.decrement_counter(:n, {shop_id: 1}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.decrement_counter(:n, {shop_id: 1, other: "a"}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.decrement_counter(:n, {shop_id: 1, code: nil}) }
        end.should be_empty
      end
    end
  end

  describe "#update_counters" do
    it "adds an exact decimal and touches only the selected row" do
      capture_statements do
        CounterLine.update_counters({1, "a"}, {:price => BigDecimal.new("0.20")}, touch: :seen_at).should eq(1)
      end.size.should eq(1)
      line = CounterLine.find!({1, "a"})
      line.price.should eq(BigDecimal.new("10.30"))
      line.seen_at.should_not be_nil
      sibling = CounterLine.find!({1, "b"})
      sibling.price.should eq(BigDecimal.new("10.10"))
      sibling.seen_at.should be_nil
    end

    it "updates exactly the pairs in the list through all three calls" do
      keys = [{1, "a"}, {2, "b"}]
      capture_statements do
        CounterLine.update_counters(keys, {:n => 3}).should eq(2)
      end.size.should eq(1)
      capture_statements do
        CounterLine.increment_counter(:n, keys, by: 2).should eq(2)
      end.size.should eq(1)
      capture_statements do
        CounterLine.decrement_counter(:n, keys).should eq(2)
      end.size.should eq(1)
      keys.each { |key| CounterLine.find!(key).n.should eq(9) }
      CounterLine.find!({1, "b"}).n.should eq(5)
      CounterLine.find!({2, "a"}).n.should eq(5)
    end

    it "splits whole keys below, at and past the adapter limit" do
      # Two reserved binds (n and seen_at), then two per key.
      capacity = CURRENT_ADAPTER == "mysql" ? 32_766_u16 : 16_382_u16
      previous = Grant.settings.in_clause_limit
      begin
        Grant.settings.in_clause_limit = 40_000
        lengths = [capacity - 1, capacity, capacity + 1]
        lengths += [999_u16, 1000_u16, 1001_u16] if CURRENT_ADAPTER == "pg"
        lengths.each do |length|
          keys = Array.new(length) { |index| {index.to_i64 + 1, "a"} }
          keys[length - 1] = {1_i64, "b"}
          statements = capture_statements do
            CounterLine.update_counters(keys, {:n => 1}, touch: :seen_at).should eq(3)
          end
          expected = CURRENT_ADAPTER == "pg" ? (length + 999) // 1000 : (length > capacity ? 2 : 1)
          statements.size.should eq(expected)
        end
        CounterLine.find!({1, "b"}).n.should eq(5 + lengths.size)
        CounterLine.find!({2, "b"}).n.should eq(5)
      ensure
        Grant.settings.in_clause_limit = previous
      end
    end

    context "with Money in several statements" do
      it "rolls back the first statement when the third key has a different currency" do
        keys = [{1, "a"}, {1, "b"}, {2, "a"}]
        ["USD", "USD", "EUR"].each_with_index do |currency, index|
          line = CounterLine.find!(keys[index])
          line.fee = Grant::Money.new("5", currency)
          line.save!
        end
        previous = Grant.settings.in_clause_limit
        begin
          Grant.settings.in_clause_limit = 2
          delta = {:fee => Grant::Money.new("1", "USD")}
          CounterLine.transaction do
            expect_raises(ArgumentError, "cannot add USD to fee in EUR") { CounterLine.update_counters(keys, delta) }
          end
          keys.map { |key| CounterLine.find!(key).fee }.should eq(["USD", "USD", "EUR"].map { |currency| Grant::Money.new("5", currency) })
          CounterLine.update_counters(keys.first(2), delta).should eq(2)
          CounterLine.find!({1, "b"}).fee.should eq(Grant::Money.new("6", "USD"))
        ensure
          Grant.settings.in_clause_limit = previous
        end
      end

      it "counts the currency code when it fills a statement to the bind limit" do
        # Three reserved binds (fee, its currency and seen_at), then two per key.
        capacity = CURRENT_ADAPTER == "mysql" ? 32_766_u16 : 16_381_u16
        previous = Grant.settings.in_clause_limit
        begin
          Grant.settings.in_clause_limit = 40_000
          [capacity, capacity + 1].each do |length|
            keys = Array.new(length) { |index| {index.to_i64 + 1, "a"} }
            CounterLine.update_counters(keys, {:fee => Grant::Money.new("1", "USD")}, touch: :seen_at).should eq(2)
          end
          CounterLine.find!({2, "a"}).fee.should eq(Grant::Money.new("2", "USD"))
          CounterLine.find!({2, "b"}).fee.should be_nil
          keys = Array.new(capacity) { |index| {index.to_i64 + 1, "a"} }
          CounterLine.update_counters(keys, {:fee => nil}, touch: :seen_at).should eq(2)
          CounterLine.find!({2, "a"}).fee.should be_nil
        ensure
          Grant.settings.in_clause_limit = previous
        end
      end
    end

    context "at the boundary of an empty list" do
      it "returns zero without sending a statement" do
        keys = [] of Tuple(Int32, String)
        capture_statements do
          CounterLine.update_counters(keys, {:n => 1}).should eq(0)
          CounterLine.increment_counter(:n, keys).should eq(0)
          CounterLine.decrement_counter(:n, keys).should eq(0)
        end.should be_empty
      end
    end

    context "just past the boundary of a complete key" do
      it "refuses wrong sizes and nil in either position before SQL" do
        capture_statements do
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters(Tuple.new, {:n => 1}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters({1}, {:n => 1}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters({1, "a", 2}, {:n => 1}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters({nil, "a"}, {:n => 1}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters({1, nil}, {:n => 1}) }
        end.should be_empty
      end

      it "refuses a list of single values, also an empty one" do
        capture_statements do
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters([1_i64], {:n => 1}) }
          expect_raises(ArgumentError, KEY_ERROR) { CounterLine.update_counters([] of Int64, {:n => 1}) }
        end.should be_empty
      end
    end
  end
end

class TenantCounterLine < Grant::Base
  include Grant::CompositePrimaryKey

  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table tenant_counter_lines

  column shop_id : Int64, primary: true, auto: false
  column code : String, primary: true, auto: false
  column tenant_id : Int64?
  column n : Int32
  timestamps
  composite_primary_key shop_id, code
  multitenant :tenant_id
end

describe "Scoped counter updates" do
  it "keeps the tenant predicate and touches only matching keys" do
    TenantCounterLine.migrator.drop_and_create
    Grant::Tenant.with(2_i64) do
      TenantCounterLine.create!(shop_id: 1_i64, code: "b", n: 3)
    end
    Grant::Tenant.with(1_i64) do
      TenantCounterLine.create!(shop_id: 1_i64, code: "a", n: 4)
      TenantCounterLine.create!(shop_id: 1_i64, code: "c", n: 5)
      statements = capture_statements do
        TenantCounterLine.increment_counter(:n, [{1, "a"}, {1, "b"}], touch: true).should eq(1)
      end
      statements.size.should eq(1)
      where_part(statements.first).should contain("tenant_id")
      statements.first.should contain("updated_at")
      TenantCounterLine.find!({1, "a"}).n.should eq(5)
      TenantCounterLine.find!({1, "c"}).n.should eq(5)
    end
    Grant::Tenant.with(2_i64) { TenantCounterLine.find!({1, "b"}).n.should eq(3) }
  end
end
