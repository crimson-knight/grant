require "../../spec_helper"
require "../../../src/grant/sharding"

private def build_resolver
  Grant::Sharding::TimeRangeResolver.new([:created_at], [
    {from: Time.utc(2024, 1, 1), to: Time.utc(2024, 7, 1), shard: :shard_2024_h1},
    {from: Time.utc(2024, 7, 1), to: Time.utc(2025, 1, 1), shard: :shard_2024_h2},
    {from: Time.utc(2025, 1, 1), to: Time.utc(2026, 1, 1), shard: :shard_current},
  ])
end

private class TimeRangeCompositeIdGenerator
  extend Grant::Sharding::CompositeId
end

class TimeRangeShardedEvent < Grant::Base
  connection "test"
  table time_range_sharded_events
  include Grant::Sharding::Model

  shards_by :created_at, strategy: :time_range, ranges: [
    {from: Time.utc(2024, 1, 1), to: Time.utc(2024, 7, 1), shard: :shard_2024_h1},
    {from: Time.utc(2024, 7, 1), to: Time.utc(2025, 1, 1), shard: :shard_2024_h2},
  ]

  column id : Int64, primary: true
  column created_at : Time
end

describe Grant::Sharding::TimeRangeResolver do
  it "resolves Time-typed shard keys" do
    resolver = build_resolver
    resolver.resolve_for_values([Time.utc(2024, 3, 15)]).should eq(:shard_2024_h1)
    resolver.resolve_for_values([Time.utc(2024, 7, 1)]).should eq(:shard_2024_h2)
    resolver.resolve_for_values([Time.utc(2025, 12, 31, 12)]).should eq(:shard_current)
  end

  it "includes from, excludes to, and respects offsets as instants" do
    resolver = build_resolver
    resolver.resolve_for_values([Time.utc(2024, 1, 1)]).should eq(:shard_2024_h1)
    resolver.resolve_for_values([Time.utc(2024, 6, 30, 23, 59, 59, nanosecond: 999_999_999)]).should eq(:shard_2024_h1)
    resolver.resolve_for_values([Time.utc(2024, 7, 1)]).should eq(:shard_2024_h2)
    # 2024-07-01 01:00 +02:00 is 2024-06-30 23:00 UTC
    local = Time.local(2024, 7, 1, 1, 0, 0, location: Time::Location.fixed(2 * 3600))
    resolver.resolve_for_values([local]).should eq(:shard_2024_h1)
  end

  it "raises a Grant error for times outside every range" do
    expect_raises(Grant::Sharding::ShardNotFoundError) { build_resolver.resolve_for_values([Time.utc(2023, 5, 1)]) }
  end

  it "resolves composite-ID string keys by the millisecond they carry" do
    resolver = build_resolver
    boundary = Time.utc(2024, 7, 1).to_unix_ms
    resolver.resolve_for_values(["2024_06_30_#{(boundary - 1).to_s.rjust(13, '0')}_abcd1234"]).should eq(:shard_2024_h1)
    resolver.resolve_for_values(["2024_07_01_#{boundary.to_s.rjust(13, '0')}_abcd1234"]).should eq(:shard_2024_h2)
  end

  it "routes ids from CompositeId#generate_composite_id" do
    now = Time.utc
    resolver = Grant::Sharding::TimeRangeResolver.new([:id], [
      {from: now - 1.hour, to: now + 1.hour, shard: :recent},
      {from: now + 1.hour, to: now + 2.hours, shard: :future},
    ])
    resolver.resolve_for_values([TimeRangeCompositeIdGenerator.generate_composite_id]).should eq(:recent)
  end

  it "does not resolve keys it cannot compare" do
    resolver = build_resolver
    expect_raises(Grant::Sharding::ShardKeyMissingError) { resolver.resolve_for_values([nil]) }
    expect_raises(Grant::Sharding::ShardKeyMissingError) { resolver.resolve_for_values([] of Time) }
    expect_raises(Grant::Sharding::ShardNotFoundError) { resolver.resolve_for_values([42_i64]) }
    expect_raises(Grant::Sharding::ShardNotFoundError) { resolver.resolve_for_values(["2024-03-01"]) }
  end

  it "accepts sub-day ranges" do
    resolver = Grant::Sharding::TimeRangeResolver.new([:created_at], [
      {from: Time.utc(2024, 1, 1), to: Time.utc(2024, 1, 1, 12), shard: :morning},
      {from: Time.utc(2024, 1, 1, 12), to: Time.utc(2024, 1, 2), shard: :afternoon},
    ])
    resolver.resolve_for_values([Time.utc(2024, 1, 1, 11, 59, 59, nanosecond: 500_000_000)]).should eq(:morning)
    resolver.resolve_for_values([Time.utc(2024, 1, 1, 12)]).should eq(:afternoon)
    noon = Time.utc(2024, 1, 1, 12).to_unix_ms
    resolver.resolve_for_values(["2024_01_01_#{(noon - 1).to_s.rjust(13, '0')}_ff"]).should eq(:morning)
    resolver.resolve_for_values(["2024_01_01_#{noon.to_s.rjust(13, '0')}_00"]).should eq(:afternoon)
  end

  it "lists shards once each in range order" do
    build_resolver.all_shards.should eq([:shard_2024_h1, :shard_2024_h2, :shard_current])
  end

  describe "range pruning" do
    it "returns only intersecting shards" do
      resolver = build_resolver
      resolver.shards_for_range(Time.utc(2024, 2, 1), Time.utc(2024, 3, 1)).should eq([:shard_2024_h1])
      resolver.shards_for_range(Time.utc(2024, 6, 1), Time.utc(2024, 8, 1)).should eq([:shard_2024_h1, :shard_2024_h2])
      resolver.shards_for_range(Time.utc(2025, 3, 1), Time.utc(2030, 1, 1)).should eq([:shard_current])
      resolver.shards_for_range(Time.utc(2010, 1, 1), Time.utc(2011, 1, 1)).should be_empty
      resolver.shards_for_range(Time.utc(2024, 7, 1), Time.utc(2024, 7, 1)).should eq([:shard_2024_h2])
    end

    it "declines to prune bounds it cannot compare, so callers scatter-gather" do
      resolver = build_resolver
      resolver.shards_for_range("2024-02-01", "2024-03-01").should be_nil
      resolver.shards_for_range(1_i64, 2_i64).should be_nil
      low = "2024_02_01_#{Time.utc(2024, 2, 1).to_unix_ms.to_s.rjust(13, '0')}"
      high = "2024_03_01_#{Time.utc(2024, 3, 1).to_unix_ms.to_s.rjust(13, '0')}"
      resolver.shards_for_range(low, high).should eq([:shard_2024_h1])
    end

    it "prunes by a Time::Span back from now" do
      resolver = build_resolver
      now = Time.utc(2025, 2, 1)
      resolver.shards_for_last(30.days, now).should eq([:shard_current])
      resolver.shards_for_last(400.days, now).should eq([:shard_2024_h1, :shard_2024_h2, :shard_current])
    end
  end

  it "rejects overlapping, empty, and inverted ranges" do
    expect_raises(ArgumentError, /Overlapping/) do
      Grant::Sharding::TimeRangeResolver.new([:created_at], [
        {from: Time.utc(2024, 1, 1), to: Time.utc(2024, 7, 2), shard: :a},
        {from: Time.utc(2024, 7, 1), to: Time.utc(2024, 12, 1), shard: :b},
      ])
    end
    expect_raises(ArgumentError, /must start before/) do
      Grant::Sharding::TimeRangeResolver.new([:created_at], [
        {from: Time.utc(2024, 7, 1), to: Time.utc(2024, 7, 1), shard: :a},
      ])
    end
    expect_raises(ArgumentError, /must start before/) do
      Grant::Sharding::TimeRangeResolver.new([:created_at], [
        {from: Time.utc(2024, 7, 1), to: Time.utc(2024, 1, 1), shard: :a},
      ])
    end
  end

  it "is configured by shards_by strategy: :time_range" do
    resolver = TimeRangeShardedEvent.sharding_config.not_nil!.resolver
    resolver.resolve(TimeRangeShardedEvent.new(created_at: Time.utc(2024, 9, 9))).should eq(:shard_2024_h2)
  end
end

private alias TimeRangeBounds = NamedTuple(from: Time, to: Time, shard: Symbol)

# The composite-ID key of the millisecond *milliseconds* since the epoch.
private def composite_key(milliseconds : Int64) : String
  "#{Time.unix_ms(milliseconds).to_s("%Y_%m_%d")}_#{milliseconds.to_s.rjust(13, '0')}_ab"
end

private def not_found(value : Time | String) : Regex
  /\A#{Regex.escape("Value #{value} not in any defined range")}\z/
end

describe "TimeRangeResolver boundaries" do
  describe "#resolve_for_values" do
    it "routes a time inside a range to its shard" do
      build_resolver.resolve_for_values([Time.utc(2024, 3, 15)]).should eq(:shard_2024_h1)
    end

    context "at the boundary: from, 1 ns before to, the millisecond of from and the one before to" do
      it "includes from and the last nanosecond before to, on the first and the last range" do
        resolver = build_resolver
        resolver.resolve_for_values([Time.utc(2024, 1, 1)]).should eq(:shard_2024_h1)
        resolver.resolve_for_values([Time.utc(2025, 12, 31, 23, 59, 59, nanosecond: 999_999_999)]).should eq(:shard_current)
      end

      it "routes composite IDs of the first millisecond of the first range and the last before the last range's to" do
        resolver = build_resolver
        resolver.resolve_for_values([composite_key(Time.utc(2024, 1, 1).to_unix_ms)]).should eq(:shard_2024_h1)
        resolver.resolve_for_values([composite_key(Time.utc(2026, 1, 1).to_unix_ms - 1)]).should eq(:shard_current)
      end

      it "rounds bounds inside a millisecond: an ID counts once its millisecond starts at or after from and before to" do
        from = Time.unix_ms(1_704_067_200_000) + 500.microseconds
        to = Time.unix_ms(1_704_067_200_010) + 500.microseconds
        resolver = Grant::Sharding::TimeRangeResolver.new([:created_at], [{from: from, to: to, shard: :inside}])
        resolver.resolve_for_values([composite_key(1_704_067_200_001)]).should eq(:inside)
        resolver.resolve_for_values([composite_key(1_704_067_200_010)]).should eq(:inside)
        expect_raises(Grant::Sharding::ShardNotFoundError) { resolver.resolve_for_values([composite_key(1_704_067_200_000)]) }
        expect_raises(Grant::Sharding::ShardNotFoundError) { resolver.resolve_for_values([composite_key(1_704_067_200_011)]) }
      end
    end

    context "just past the boundary: 1 ns before the first from, the last to, keys of other types" do
      it "refuses the nanosecond before the first range and the last range's to, naming the time" do
        resolver = build_resolver
        {Time.utc(2023, 12, 31, 23, 59, 59, nanosecond: 999_999_999), Time.utc(2026, 1, 1)}.each do |time|
          expect_raises(Grant::Sharding::ShardNotFoundError, not_found(time)) { resolver.resolve_for_values([time]) }
        end
      end

      it "refuses composite IDs 1 ms before the first range and at the last range's to" do
        resolver = build_resolver
        {composite_key(Time.utc(2024, 1, 1).to_unix_ms - 1), composite_key(Time.utc(2026, 1, 1).to_unix_ms)}.each do |key|
          expect_raises(Grant::Sharding::ShardNotFoundError, not_found(key)) { resolver.resolve_for_values([key]) }
        end
      end

      it "refuses a missing key, an Int64, a date string and empty text, each with its message" do
        resolver = build_resolver
        expect_raises(Grant::Sharding::ShardKeyMissingError, /\AMissing shard key: created_at\z/) { resolver.resolve_for_values([nil]) }
        expect_raises(Grant::Sharding::ShardKeyMissingError, /\AMissing shard key: created_at\z/) { resolver.resolve_for_values([] of Time) }
        expect_raises(Grant::Sharding::ShardNotFoundError, /\ATime range sharding needs a Time or composite-ID String key, got Int64: 42\z/) do
          resolver.resolve_for_values([42_i64])
        end
        {"2024-03-01", ""}.each do |key|
          expect_raises(Grant::Sharding::ShardNotFoundError, /\ATime range sharding needs a Time or composite-ID String key, got String: #{key}\z/) do
            resolver.resolve_for_values([key])
          end
        end
      end
    end
  end

  describe ".new" do
    it "builds a resolver with three ranges" do
      build_resolver.all_shards.size.should eq(3)
    end

    context "at the boundary: one range, a range 1 ns wide, and ranges that meet" do
      it "accepts one range 1 ns wide, holding only its from" do
        from = Time.utc(2024, 1, 1)
        resolver = Grant::Sharding::TimeRangeResolver.new([:created_at], [{from: from, to: from + 1.nanosecond, shard: :instant}])
        resolver.all_shards.should eq([:instant])
        resolver.resolve_for_values([from]).should eq(:instant)
        expect_raises(Grant::Sharding::ShardNotFoundError, not_found(from + 1.nanosecond)) do
          resolver.resolve_for_values([from + 1.nanosecond])
        end
      end
    end

    context "just past the boundary: no ranges, from equal to or 1 ns after to, ranges sharing 1 ns" do
      it "refuses an empty range list (#329)" do
        expect_raises(ArgumentError, /\ATimeRangeResolver needs at least one range\z/) do
          Grant::Sharding::TimeRangeResolver.new([:created_at], [] of TimeRangeBounds)
        end
      end

      it "refuses a range whose from equals its to or follows it by 1 ns, naming both" do
        from = Time.utc(2024, 7, 1)
        {from, from - 1.nanosecond}.each do |to|
          message = /\A#{Regex.escape("Time range for a must start before it ends: #{from} >= #{to}")}\z/
          expect_raises(ArgumentError, message) do
            Grant::Sharding::TimeRangeResolver.new([:created_at], [{from: from, to: to, shard: :a}])
          end
        end
      end

      it "refuses ranges that share 1 ns, naming both" do
        first_to = Time.utc(2024, 7, 1, nanosecond: 1)
        second_from = Time.utc(2024, 7, 1)
        message = /\A#{Regex.escape("Overlapping ranges: #{Time.utc(2024, 1, 1)}...#{first_to} and #{second_from}...#{Time.utc(2025, 1, 1)}")}\z/
        expect_raises(ArgumentError, message) do
          Grant::Sharding::TimeRangeResolver.new([:created_at], [
            {from: Time.utc(2024, 1, 1), to: first_to, shard: :a},
            {from: second_from, to: Time.utc(2025, 1, 1), shard: :b},
          ])
        end
      end
    end
  end
end
