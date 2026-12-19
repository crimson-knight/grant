require "../../spec_helper"
require "../../../src/grant/sharding"

describe Grant::Sharding::HashResolver do
  it "accepts any count from 1 through the table size" do
    [1, 2, 3, 5, 6, 7, 9, 10, 12, 100, 255, 256].each do |count|
      resolver = Grant::Sharding::HashResolver.new([:id], count)
      resolver.all_shards.size.should eq(count)
      resolver.all_shards.first.should eq(:shard_0)
      resolver.all_shards.last.should eq(Grant::Sharding::HashResolver::SHARD_NAMES[count - 1])
    end
  end

  it "only routes to declared shards and spreads keys across them" do
    resolver = Grant::Sharding::HashResolver.new([:id], 10)
    seen = Set(Symbol).new
    (1_i64..2000_i64).each do |id|
      shard = resolver.resolve_for_values([id])
      resolver.all_shards.should contain(shard)
      seen << shard
    end
    seen.size.should eq(10)
  end

  it "rejects zero, negative, and oversized counts with a Grant error" do
    [0, -1, 257].each do |count|
      expect_raises(Grant::Sharding::UnsupportedShardCountError, /Unsupported shard count/) do
        Grant::Sharding::HashResolver.new([:id], count)
      end
    end
  end

  it "accepts explicitly named shards" do
    resolver = Grant::Sharding::HashResolver.new([:id], [:alpha, :beta])
    resolver.shard_count.should eq(2)
    resolver.all_shards.should eq([:alpha, :beta])
    resolver.resolve_for_values([1_i64]).should eq(:alpha)
    resolver.resolve_for_values([42_i64]).should eq(:beta)
  end

  it "rejects empty and duplicate explicit shard lists" do
    expect_raises(Grant::Sharding::UnsupportedShardCountError) { Grant::Sharding::HashResolver.new([:id], [] of Symbol) }
    expect_raises(Grant::Sharding::UnsupportedShardCountError) { Grant::Sharding::HashResolver.new([:id], [:a, :a]) }
  end
end

# 257 distinct shard names, one more than MAX_SHARD_COUNT.
private TWO_HUNDRED_FIFTY_SEVEN_NAMES = {% begin %}
  [
    {% for index in 0...257 %}
      {{ ("named_" + index.stringify).id.symbolize }},
    {% end %}
  ] of Symbol
{% end %}

describe "HashResolver.new boundaries" do
  describe "shard_count" do
    it "builds ten shards for 10" do
      Grant::Sharding::HashResolver.new([:id], 10).all_shards.size.should eq(10)
    end

    context "at the boundary: 1 and MAX_SHARD_COUNT (256)" do
      it "builds one shard for 1 and 256 for 256" do
        Grant::Sharding::HashResolver::MAX_SHARD_COUNT.should eq(256)
        Grant::Sharding::HashResolver.new([:id], 1).all_shards.should eq([:shard_0])
        Grant::Sharding::HashResolver.new([:id], 256).all_shards.last.should eq(:shard_255)
      end
    end

    context "just past the boundary: 0, -1, 257, Int32::MIN and Int32::MAX" do
      it "refuses each, naming the count and the supported range" do
        {0, -1, 257, Int32::MIN, Int32::MAX}.each do |count|
          expect_raises(Grant::Sharding::UnsupportedShardCountError,
            /\AUnsupported shard count: #{count}\. Supported counts are 1 through 256, or pass explicit shards\z/) do
            Grant::Sharding::HashResolver.new([:id], count)
          end
        end
      end
    end
  end

  describe "explicit shards" do
    it "hashes across two named shards" do
      Grant::Sharding::HashResolver.new([:id], [:alpha, :beta]).shard_count.should eq(2)
    end

    context "at the boundary: one name" do
      it "routes every key to the only shard" do
        resolver = Grant::Sharding::HashResolver.new([:id], [:alpha])
        resolver.shard_count.should eq(1)
        {1_i64, 42_i64, Int64::MAX}.each { |key| resolver.resolve_for_values([key]).should eq(:alpha) }
      end
    end

    context "no upper bound: more names than MAX_SHARD_COUNT" do
      it "accepts 257 distinct names" do
        names = TWO_HUNDRED_FIFTY_SEVEN_NAMES
        resolver = Grant::Sharding::HashResolver.new([:id], names)
        resolver.shard_count.should eq(257)
        resolver.all_shards.should eq(names)
      end
    end

    context "just past the boundary: no names, and a repeated name" do
      it "refuses each with its message" do
        expect_raises(Grant::Sharding::UnsupportedShardCountError, /\AAt least one shard is required\z/) do
          Grant::Sharding::HashResolver.new([:id], [] of Symbol)
        end
        expect_raises(Grant::Sharding::UnsupportedShardCountError, /\ADuplicate shard names: \[:a, :a\]\z/) do
          Grant::Sharding::HashResolver.new([:id], [:a, :a])
        end
      end
    end
  end
end

class ShardCountModel < Grant::Base
  connection "test"
  table shard_count_models
  include Grant::Sharding::Model

  shards_by :id, strategy: :hash, count: 12
  column id : Int64, primary: true
end

class ShardNamesModel < Grant::Base
  connection "test"
  table shard_names_models
  include Grant::Sharding::Model

  shards_by :id, strategy: :hash, shards: [:east, :west]
  column id : Int64, primary: true
end

describe "shards_by hash options" do
  it "builds any count from count:" do
    ShardCountModel.sharding_config.not_nil!.resolver.all_shards.size.should eq(12)
  end

  it "builds named shards from shards:" do
    ShardNamesModel.sharding_config.not_nil!.resolver.all_shards.should eq([:east, :west])
  end
end
