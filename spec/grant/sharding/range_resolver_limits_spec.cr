require "../../spec_helper"
require "../../../src/grant/sharding"

private def numeric_resolver : Grant::Sharding::RangeResolver
  Grant::Sharding::RangeResolver.new([:id], [
    {min: Int64::MIN, max: 999_i64, shard: :shard_low},
    {min: 1000_i64, max: 9999_i64, shard: :shard_mid},
    {min: 20000_i64, max: Int64::MAX, shard: :shard_high},
  ])
end

private def text_resolver : Grant::Sharding::RangeResolver
  Grant::Sharding::RangeResolver.new([:id], [
    {min: "2024_01", max: "2024_06_99", shard: :shard_2024_h1},
    {min: "2024_07", max: "2024_12_99", shard: :shard_2024_h2},
  ])
end

private alias RangeBounds = NamedTuple(min: String | Int64, max: String | Int64, shard: Symbol)

describe Grant::Sharding::RangeResolver do
  describe "#resolve_for_values" do
    it "routes a key inside a range to its shard" do
      numeric_resolver.resolve_for_values([5000_i64]).should eq(:shard_mid)
      text_resolver.resolve_for_values(["2024_03"]).should eq(:shard_2024_h1)
    end

    context "at the boundary: both ends of each range, Int64::MIN and Int64::MAX" do
      it "includes both ends of an Int64 range" do
        numeric_resolver.resolve_for_values([1000_i64]).should eq(:shard_mid)
        numeric_resolver.resolve_for_values([9999_i64]).should eq(:shard_mid)
      end

      it "routes Int64::MIN and Int64::MAX to the ranges that end there" do
        numeric_resolver.resolve_for_values([Int64::MIN]).should eq(:shard_low)
        numeric_resolver.resolve_for_values([Int64::MAX]).should eq(:shard_high)
      end

      it "includes both ends of a String range and compares text byte by byte" do
        text_resolver.resolve_for_values(["2024_01"]).should eq(:shard_2024_h1)
        text_resolver.resolve_for_values(["2024_06_99"]).should eq(:shard_2024_h1)
        text_resolver.resolve_for_values(["2024_07"]).should eq(:shard_2024_h2)
      end
    end

    context "just past the boundary: one key past a range end, keys of another type, no key" do
      it "refuses an Int64 key one past the end of a range that the next range does not cover" do
        {10000_i64, 19999_i64}.each do |key|
          expect_raises(Grant::Sharding::ShardNotFoundError, /\AValue #{key} not in any defined range\z/) do
            numeric_resolver.resolve_for_values([key])
          end
        end
      end

      it "refuses text just below the first range and just past the end of a range" do
        {"2024_00", "2024_06_990", ""}.each do |key|
          expect_raises(Grant::Sharding::ShardNotFoundError, /\AValue #{key} not in any defined range\z/) do
            text_resolver.resolve_for_values([key])
          end
        end
      end

      it "refuses keys other than String and Int64" do
        expect_raises(Grant::Sharding::ShardNotFoundError, /\ARange sharding requires String or Int64 shard key, got Int32\z/) do
          numeric_resolver.resolve_for_values([1000])
        end
        expect_raises(Grant::Sharding::ShardNotFoundError, /\ARange sharding requires String or Int64 shard key, got Nil\z/) do
          numeric_resolver.resolve_for_values([nil])
        end
      end

      it "refuses an empty key list" do
        expect_raises(Grant::Sharding::ShardKeyMissingError, /\ARange sharding needs a shard key value, got none\z/) do
          numeric_resolver.resolve_for_values([] of Int64)
        end
      end
    end
  end

  describe ".new" do
    it "builds a resolver with two ranges" do
      Grant::Sharding::RangeResolver.new([:id], [
        {min: 1_i64, max: 100_i64, shard: :a},
        {min: 200_i64, max: 300_i64, shard: :b},
      ]).all_shards.should eq([:a, :b])
    end

    context "at the boundary: one range, a range of one key, and ranges that meet one key apart" do
      it "accepts a single range of one key" do
        Grant::Sharding::RangeResolver.new([:id], [{min: 5_i64, max: 5_i64, shard: :only}])
          .resolve_for_values([5_i64]).should eq(:only)
      end

      it "accepts ranges that meet one key apart" do
        resolver = Grant::Sharding::RangeResolver.new([:id], [
          {min: 1_i64, max: 10_i64, shard: :a},
          {min: 11_i64, max: 20_i64, shard: :b},
        ])
        resolver.resolve_for_values([10_i64]).should eq(:a)
        resolver.resolve_for_values([11_i64]).should eq(:b)
      end

      it "accepts one range from Int64::MIN to Int64::MAX" do
        Grant::Sharding::RangeResolver.new([:id], [{min: Int64::MIN, max: Int64::MAX, shard: :all}])
          .resolve_for_values([0_i64]).should eq(:all)
      end
    end

    context "just past the boundary: no ranges, min one above max, ranges that share a key, mixed bound types" do
      it "refuses an empty range list" do
        expect_raises(ArgumentError, /\ARangeResolver needs at least one range\z/) do
          Grant::Sharding::RangeResolver.new([:id], [] of RangeBounds)
        end
      end

      it "refuses a range whose min is one above its max" do
        expect_raises(ArgumentError, /\ARange for a must not start after it ends: 100 > 99\z/) do
          Grant::Sharding::RangeResolver.new([:id], [{min: 100_i64, max: 99_i64, shard: :a}])
        end
        expect_raises(ArgumentError, /\ARange for b must not start after it ends: 2024_07 > 2024_06\z/) do
          Grant::Sharding::RangeResolver.new([:id], [{min: "2024_07", max: "2024_06", shard: :b}])
        end
        expect_raises(ArgumentError, /\ARange for c must not start after it ends: #{Int64::MAX} > #{Int64::MIN}\z/) do
          Grant::Sharding::RangeResolver.new([:id], [{min: Int64::MAX, max: Int64::MIN, shard: :c}])
        end
      end

      it "refuses two ranges that share a key" do
        expect_raises(ArgumentError, /\AOverlapping ranges: 1-10 and 10-20\z/) do
          Grant::Sharding::RangeResolver.new([:id], [
            {min: 1_i64, max: 10_i64, shard: :a},
            {min: 10_i64, max: 20_i64, shard: :b},
          ])
        end
      end

      it "refuses two ranges whose bounds have different types" do
        expect_raises(ArgumentError, /\ARange bounds must use the same type\z/) do
          Grant::Sharding::RangeResolver.new([:id], [
            {min: 1_i64, max: 10_i64, shard: :a},
            {min: "m", max: "z", shard: :b},
          ])
        end
      end
    end
  end
end
