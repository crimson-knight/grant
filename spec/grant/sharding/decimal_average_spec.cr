require "../../support/m03_fixture"
require "../../../src/grant/sharding"

class ShardPrice < Grant::Base
  include Grant::Sharding::Model
  connection "decimal_shards"
  table shard_prices
  column id : Int64, primary: true
  column tenant_id : Int64
  column price : Grant::Decimal128?, precision: 18, scale: 4
  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil
end

describe "decimal aggregates across two #{CURRENT_ADAPTER} shards" do
  it "combines amounts before dividing or testing whether the total is whole" do
    M03Fixture.with_second_adapter do |first|
      M03Fixture.with_second_adapter do |second|
        Grant::ConnectionRegistry.establish_connection("decimal_shards", first.url, :primary, :one)
        Grant::ConnectionRegistry.establish_connection("decimal_shards", second.url, :primary, :two)
        {first, second}.each do |adapter|
          Grant::Schema::AdapterStatements.new(adapter).create_table(:shard_prices) do |table|
            table.bigint :tenant_id
            table.decimal128 :price, precision: 18, scale: 4
          end
        end
        ShardPrice.new(tenant_id: 1_i64, price: Grant::Decimal128.parse("9.50")).save!
        ShardPrice.new(tenant_id: 2_i64, price: Grant::Decimal128.parse("100.50")).save!
        ShardPrice.new(tenant_id: 2_i64).save!
        ShardPrice.avg(:price).should eq(55.0)
        ShardPrice.where(price: "9.50").count.should eq(1)
        ShardPrice.where(price: "9.50".."100.50").count.should eq(2)
        ShardPrice.where(price: [9.5, 100.5]).count.should eq(2)
        ShardPrice.all.sum(:price, as: Int64).should eq(110_i64)
        ShardPrice.new(tenant_id: 1_i64, price: Grant::Decimal128.parse("19.99")).save!
        ShardPrice.average(:price).try(&.round(4)).should eq(43.33)
        ShardPrice.all.sum(:price, as: BigDecimal).should eq(BigDecimal.new("129.99"))
        ShardPrice.where(price: nil).avg(:price).should be_nil
        ShardPrice.where(id: -1_i64).avg(:price).should be_nil
        expect_raises(ArgumentError, "129.9900 does not fit Int64 exactly") { ShardPrice.all.sum(:price, as: Int64) }
      ensure
        Grant::ConnectionRegistry.remove_connection("decimal_shards", :primary, :one)
        Grant::ConnectionRegistry.remove_connection("decimal_shards", :primary, :two)
      end
    end
  end
end
