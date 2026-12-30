require "../../support/m03_fixture"
require "../../../src/grant/sharding"

class ShardedPrice < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_key_shards"
  table sharded_prices
  column id : Int64, primary: true
  column label : String?
  column price : Grant::Decimal128?, precision: 12, scale: 2
  shards_by :price, shards: [:one, :two]
end

class ShardedWholePrice < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_key_shards"
  table sharded_whole_prices
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 12, scale: 0
  shards_by :price, shards: [:one, :two]
end

class ShardedWidePrice < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_key_shards"
  table sharded_wide_prices
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 30, scale: 2
  shards_by :price, shards: [:one, :two]
end

class ShardedFee < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_key_shards"
  table sharded_fees
  column id : Int64, primary: true
  column price : Grant::Money?, precision: 12, scale: 2, currency: "USD"
  shards_by :price, shards: [:one, :two]
end

class ShardedListPrice < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_key_shards"
  table sharded_list_prices
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 12, scale: 2
  shards_by :price, strategy: :lookup, lookup: {"1.50" => :two, "2.25" => :two}, default_shard: :one
end

class ShardedRangePrice < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_key_shards"
  table sharded_range_prices
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 12, scale: 2
  shards_by :price, strategy: :range, ranges: [
    {min: 0_i64, max: 100_i64, shard: :one},
    {min: 101_i64, max: 1000_i64, shard: :two},
  ]
end

private AMOUNTS = %w[-3.75 0.00 0.05 1.50 2.25 9.99 10.00 100.50 19.99 150.00]

private def with_decimal_shards(precision : UInt8, scale : UInt8, & : Nil -> Nil) : Nil
  M03Fixture.with_second_adapter do |first|
    M03Fixture.with_second_adapter do |second|
      Grant::ConnectionRegistry.establish_connection("decimal_key_shards", first.url, :primary, :one)
      Grant::ConnectionRegistry.establish_connection("decimal_key_shards", second.url, :primary, :two)
      {first, second}.each do |adapter|
        schema = Grant::Schema::AdapterStatements.new(adapter)
        {:sharded_prices, :sharded_whole_prices, :sharded_wide_prices, :sharded_fees, :sharded_list_prices}.each do |name|
          schema.create_table(name) do |table|
            table.string(:label)
            table.decimal128(:price, precision: precision.to_i32, scale: scale.to_i32)
          end
        end
      end
      yield nil
    ensure
      Grant::ConnectionRegistry.remove_connection("decimal_key_shards", :primary, :one)
      Grant::ConnectionRegistry.remove_connection("decimal_key_shards", :primary, :two)
    end
  end
end

# The shards a query on *condition* visits.
private macro shards_visited(model, condition)
  shards_for({{ model }}, {{ model }}.where(price: {{ condition }})).sort
end

# The shards that the router of *model* names for *relation*.
private macro shards_for(model, relation)
  Grant::Sharding::QueryRouter({{ model }}).new({{ model }}, {{ model }}.sharding_config || fail("{{ model }} has no sharding config")).shards_for({{ relation }})
end

# Asks both shards, and finds the one record.
private macro expect_found(model, record, condition)
  shards_visited({{ model }}, {{ condition }}).should eq([:one, :two])
  {{ model }}.where(price: {{ condition }}).pluck(:id).size.should eq(1)
  {{ model }}.find_by(price: {{ condition }}).try(&.price.to_s).should eq({{ record }}.price.to_s)
end

describe "a decimal shard key on #{CURRENT_ADAPTER}" do
  it "finds each record by its amount, however the amount is written" do
    with_decimal_shards(12_u8, 2_u8) do
      records = AMOUNTS.map { |amount| ShardedPrice.new(price: Grant::Decimal128.parse(amount)).tap(&.save!) }
      records.map(&.determine_shard).uniq!.size.should eq(2)
      records.zip(AMOUNTS) do |record, amount|
        expect_found(ShardedPrice, record, Grant::Decimal128.parse(amount))
        expect_found(ShardedPrice, record, amount)
        expect_found(ShardedPrice, record, amount.to_f64)
        expect_found(ShardedPrice, record, amount.to_f64.to_s)
      end
      expect_found(ShardedPrice, records[6], 10)
      ShardedPrice.where(price: %w[1.50 2.25 9.99]).count.should eq(3)
      ShardedPrice.where(price: "1.50".."10").count.should eq(4)
      ShardedPrice.where(:price, :gt, 2.25).count.should eq(5)
    end
  end

  it "changes and deletes each record exactly once" do
    with_decimal_shards(12_u8, 2_u8) do
      AMOUNTS.each { |amount| ShardedPrice.new(price: Grant::Decimal128.parse(amount.to_f64.to_s)).save! }
      AMOUNTS.each_with_index do |amount, index|
        found = ShardedPrice.where(price: amount).to_a
        found.size.should eq(1)
        found.first.update!(label: "changed")
        ShardedPrice.where(label: "changed").to_a.map(&.price.to_s).should eq([amount])
        ShardedPrice.where(price: Grant::Decimal128.parse(amount)).to_a.map(&.label).should eq(["changed"])

        found.first.destroy.should be_true
        ShardedPrice.where(price: amount).count.should eq(0)
        ShardedPrice.count.should eq(AMOUNTS.size - index - 1)
      end
    end
  end

  it "finds each record whose amount was given with fewer digits" do
    with_decimal_shards(12_u8, 2_u8) do
      %w[1.5 7 10 100.5 0.1].each do |amount|
        ShardedPrice.new(price: Grant::Decimal128.parse(amount)).save!
        {Grant::Decimal128.parse(amount), amount, amount.to_f64}.each do |condition|
          ShardedPrice.where(price: condition).pluck(:id).size.should eq(1)
        end
      end
    end
  end

  it "finds each record of a whole-number column" do
    with_decimal_shards(12_u8, 0_u8) do
      {0_i64, 1_i64, 7_i64, 42_i64, 150_i64}.each do |amount|
        record = ShardedWholePrice.new(price: Grant::Decimal128.new(amount.to_i128, 0)).tap(&.save!)
        expect_found(ShardedWholePrice, record, Grant::Decimal128.new(amount.to_i128, 0))
        expect_found(ShardedWholePrice, record, amount)
        expect_found(ShardedWholePrice, record, amount.to_s)
      end
    end
  end

  it "finds each record of a 30-digit column by its text" do
    with_decimal_shards(30_u8, 2_u8) do
      AMOUNTS.each do |amount|
        record = ShardedWidePrice.new(price: Grant::Decimal128.parse(amount)).tap(&.save!)
        expect_found(ShardedWidePrice, record, amount)
      end
    end
  end

  it "finds each record of a Money column" do
    with_decimal_shards(12_u8, 2_u8) do
      AMOUNTS.each do |amount|
        money = Grant::Money.new(Grant::Decimal128.parse(amount), "USD")
        record = ShardedFee.new(price: money).tap(&.save!)
        expect_found(ShardedFee, record, money)
        expect_found(ShardedFee, record, amount)
      end
    end
  end

  it "finds each record that a lookup table places" do
    with_decimal_shards(12_u8, 2_u8) do
      records = AMOUNTS.map { |amount| ShardedListPrice.new(price: Grant::Decimal128.parse(amount)).tap(&.save!) }
      records.select(&.determine_shard.==(:two)).map(&.price.to_s).should eq(["1.50", "2.25"])
      records.zip(AMOUNTS) do |record, amount|
        expect_found(ShardedListPrice, record, Grant::Decimal128.parse(amount))
        expect_found(ShardedListPrice, record, amount.to_f64)
      end
    end
  end

  it "asks every shard of a range over a decimal" do
    with_decimal_shards(12_u8, 2_u8) do
      shards_visited(ShardedRangePrice, "1.50").should eq([:one, :two])
      shards_for(ShardedRangePrice, ShardedRangePrice.where(:price, :gt, "1.50")).should eq([:one, :two])
    end
  end
end
