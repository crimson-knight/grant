require "../../spec_helper"
require "../../../src/grant/sharding"
require "../../support/m03_fixture"

# Pages merged from two real databases of the adapter under test, compared with
# the same rows on one table. It creates databases on MySQL too, so it lives
# outside spec/grant/sharding: the MySQL user of that folder's workflow
# (.github/workflows/sharding.yml) has one database and may not create more.
class ScatterPageRow < Grant::Base
  connection "scatter_page"
  table scatter_page_rows
  include Grant::Sharding::Model

  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil

  column id : Int64, primary: true
  column tenant_id : Int64
  column score : Int64?
  column price : BigDecimal?
  column rate : BigDecimal?
  column ratio : Float64?
  column share : Grant::Decimal128?, precision: 12, scale: 2
end

{% begin %}
  class SinglePageRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table scatter_page_rows

    column id : Int64, primary: true
    column tenant_id : Int64
    column score : Int64?
    column price : BigDecimal?
    column rate : BigDecimal?
    column ratio : Float64?
    column share : Grant::Decimal128?, precision: 12, scale: 2
  end
{% end %}

private def with_page_shards(&) : Nil
  M03Fixture.with_second_adapter do |one|
    M03Fixture.with_second_adapter do |two|
      Grant::ConnectionRegistry.establish_connection("scatter_page", one.url, :primary, :one)
      Grant::ConnectionRegistry.establish_connection("scatter_page", two.url, :primary, :two)
      {one, two, M03Fixture.adapter}.each do |target|
        target.open(&.exec("CREATE TABLE scatter_page_rows (id BIGINT PRIMARY KEY, tenant_id BIGINT NOT NULL, score BIGINT, price NUMERIC(30,2), rate NUMERIC(20,6), ratio DOUBLE PRECISION, share NUMERIC(12,2))"))
      end
      # The two large prices differ past the digits of a Float64.
      prices = {"9.00", "10.00", "100.00", "NULL", "-5.00", "90071992547409931.01", "90071992547409931.02", "-20.00"}
      # Six decimal places, of which the last ones are zeros.
      rates = {"0.1234", "0.1211", "0.1299", "NULL", "0.125", "12.5678", "12.5611", "-0.0007"}
      # Only PostgreSQL stores NaN, on both shards here.
      nan = M03Fixture.adapter.postgres? ? "'NaN'" : "9"
      ratios = {"1", nan, "3", "-2", nan, "NULL", "2", "3"}
      # Each score occurs on both shards. The id breaks ties across them.
      {"NULL", "1", "2", "NULL", "1", "2", "1", "2"}.each_with_index do |score, index|
        id = index + 1
        target = id.odd? ? one : two
        sql = "INSERT INTO scatter_page_rows VALUES (#{id}, #{id.odd? ? 1 : 2}, #{score}, #{prices[index]}, #{rates[index]}, #{ratios[index]}, #{score})"
        target.open(&.exec(sql))
        M03Fixture.adapter.open(&.exec(sql))
      end
      yield
    ensure
      Grant::ConnectionRegistry.remove_connection("scatter_page", :primary, :one)
      Grant::ConnectionRegistry.remove_connection("scatter_page", :primary, :two)
      M03Fixture.adapter.open(&.exec("DROP TABLE IF EXISTS scatter_page_rows"))
    end
  end
end

describe "Sharded pages against the same rows on one table" do
  it "orders records and hidden projection keys with explicit and default NULL placement" do
    with_page_shards do
      split = ScatterPageRow.where(:id, :gt, 0_i64)
      plain = SinglePageRow.where(:id, :gt, 0_i64)
      [:asc, :desc].each do |direction|
        [nil, :first, :last].each do |placement|
          page = split.order(:score, direction, nulls: placement).order(:id).limit(6).offset(1)
          control = plain.order(:score, direction, nulls: placement).order(:id).limit(6).offset(1)
          actual = page.assembler
          expected = control.assembler
          actual.select.raw_sql.should eq(expected.select.raw_sql)
          actual.numbered_parameters.should eq([0_i64])
          actual.numbered_parameters.should eq(expected.numbered_parameters)
          ids = control.select.map(&.id!)
          page.select.map(&.id!).should eq(ids)
          page.pluck(:id).should eq(ids)
          page.pluck(:id, :tenant_id).should eq(control.pluck(:id, :tenant_id))
          page.select(:id).select.map(&.id!).should eq(ids)
          page.select(:id).select.map(&.score).should eq([nil] * ids.size)
          page.last.try(&.id).should eq(ids.last)
        end
      end
      split.order(:score, :asc, nulls: :first).limit(2).pluck(:id).should eq([1_i64, 4_i64])
      qualified = split.order("scatter_page_rows.score", :asc, nulls: :last).order(:id)
      qualified.select.map(&.id!).should eq([2_i64, 5_i64, 7_i64, 3_i64, 6_i64, 8_i64, 1_i64, 4_i64])
    end
  end

  it "orders records and hidden projection keys by an exact decimal" do
    with_page_shards do
      split = ScatterPageRow.where(:id, :gt, 0_i64)
      plain = SinglePageRow.where(:id, :gt, 0_i64)
      split.order(:price, :asc, nulls: :last).order(:id).select.map(&.id!).should eq([8_i64, 5_i64, 1_i64, 2_i64, 3_i64, 6_i64, 7_i64, 4_i64])
      [:asc, :desc].each do |direction|
        [nil, :first, :last].each do |placement|
          [{nil, nil}, {3_i64, nil}, {3_i64, 4_i64}].each do |limit, offset|
            page = split.order(:price, direction, nulls: placement).order(:id).limit(limit).offset(offset)
            ids = plain.order(:price, direction, nulls: placement).order(:id).limit(limit).offset(offset).select.map(&.id!)
            page.select.map(&.id!).should eq(ids)
            page.pluck(:id).should eq(ids)
            page.pluck(:id, :score).map(&.first).should eq(ids)
            page.select(:id).select.map(&.id!).should eq(ids)
            page.last.try(&.id).should eq(ids.last)
          end
        end
      end
    end
  end

  it "orders by decimals with six places, and puts NaN above every number" do
    with_page_shards do
      split = ScatterPageRow.where(:id, :gt, 0_i64)
      plain = SinglePageRow.where(:id, :gt, 0_i64)
      split.order(:rate, :asc, nulls: :last).order(:id).limit(4).select.map(&.id!).should eq([8_i64, 2_i64, 1_i64, 5_i64])
      split.order(:ratio, :desc, nulls: :last).order(:id).limit(4).select.map(&.id!).should eq([2_i64, 5_i64, 3_i64, 8_i64])
      [:rate, :ratio].each do |column|
        [:asc, :desc].each do |direction|
          [{nil, nil}, {3_i64, nil}, {3_i64, 2_i64}].each do |limit, offset|
            page = split.order(column, direction).order(:id).limit(limit).offset(offset)
            ids = plain.order(column, direction).order(:id).limit(limit).offset(offset).select.map(&.id!)
            page.select.map(&.id!).should eq(ids)
            page.pluck(:id).should eq(ids)
          end
        end
      end
    end
  end

  it "takes the largest and smallest of a column with NaN as one table does" do
    with_page_shards do
      ScatterPageRow.max(:ratio).to_s.should eq(SinglePageRow.max(:ratio).to_s)
      ScatterPageRow.min(:ratio).to_s.should eq(SinglePageRow.min(:ratio).to_s)
    end
  end

  it "gives the decimals of every shard in the type of the column" do
    with_page_shards do
      rows = ScatterPageRow.order(:id)
      plain = SinglePageRow.order(:id)
      amounts = rows.pluck(:price, :share)
      amounts.map(&.first).should eq(plain.select.map(&.price))
      amounts.compact_map(&.first).each(&.should(be_a(BigDecimal)))
      amounts.map(&.last).should eq(plain.select.map(&.share))
      amounts.compact_map(&.last).each(&.should(be_a(Grant::Decimal128)))
      # The ordered pluck of one column across shards is a flat list without NULL.
      rows.pluck(:share).should eq(plain.select.compact_map(&.share))
      rows.async_pluck(:share).wait.should eq(rows.pluck(:share))
      rows.offset(1).pick(:share).should eq(plain.offset(1).pick(:share))
      rows.offset(1).pick(:share).try(&.first).should be_a(Grant::Decimal128)
      rows.offset(1).async_pick(:price).wait.should eq(BigDecimal.new("10"))
      rows.where(id: 99_i64).pick(:share).should be_nil
      ScatterPageRow.max(:price).should eq(plain.select.compact_map(&.price).max)
      ScatterPageRow.min(:price).should eq(BigDecimal.new("-20"))
      ScatterPageRow.max(:share).should eq(plain.select.compact_map(&.share).max)
      ScatterPageRow.min(:share).should be_a(Grant::Decimal128)
      # Each share occurs on both shards, and is one key.
      counts = ScatterPageRow.group(:share).count
      counts.should eq(SinglePageRow.group(:share).count)
      raise "expected one count per share" unless counts.is_a?(Hash)
      counts.size.should eq(3)
      counts.each_key { |key| key.should be_a(Grant::Decimal128) unless key.nil? }
      ScatterPageRow.group(:share).max(:price).should eq(SinglePageRow.group(:share).max(:price))
    end
  end

  context "a DISTINCT page whose values occur on both shards" do
    it "gives the rows of one table when the shard key is selected, or for the first row" do
      with_page_shards do
        split = ScatterPageRow.where(:id, :gt, 0_i64).distinct
        plain = SinglePageRow.where(:id, :gt, 0_i64).distinct
        [{3_i64, nil}, {3_i64, 1_i64}, {nil, 2_i64}].each do |limit, offset|
          rows = split.select(:score, :tenant_id).order(:score).order(:tenant_id).limit(limit).offset(offset).select
          control = plain.select(:score, :tenant_id).order(:score).order(:tenant_id).limit(limit).offset(offset).select
          rows.map { |row| {row.score, row.tenant_id} }.should eq(control.map { |row| {row.score, row.tenant_id} })
        end
        split.select(:score).order(:score, :desc).limit(1).select.map(&.score).should eq(plain.select(:score).order(:score, :desc).limit(1).select.map(&.score))
        split.select(:score).order(:score).last.try(&.score).should eq(plain.select(:score).order(:score).last.try(&.score))
        # An offset of 0 skips nothing, so this is the first row as well.
        split.select(:score).order(:score).limit(1).offset(0).select.map(&.score).should eq(plain.select(:score).order(:score).limit(1).select.map(&.score))
      end
    end

    it "refuses the page of values without the shard key" do
      with_page_shards do
        values = ScatterPageRow.where(:id, :gt, 0_i64).select(:score).distinct.order(:score)
        [values.limit(2), values.limit(1).offset(1), values.offset(1)].each do |refused|
          expect_raises(Grant::Sharding::ScatterAggregateError, /select the shard key \(tenant_id\) too/) { refused.select }
        end
      end
    end

    # Batches and `sole` set the limit themselves.
    it "asks batches and sole for the shard key as well" do
      with_page_shards do
        rows = ScatterPageRow.where(:id, :gt, 0_i64)
        ids = [] of Int64
        rows.select(:id, :tenant_id).distinct.find_each(batch_size: 2) { |row| ids << row.id! }
        ids.should eq(SinglePageRow.where(:id, :gt, 0_i64).order(:id).select.map(&.id!))
        only = rows.where(id: ids.first).select(:id, :tenant_id).distinct.sole
        only.id.should eq(ids.first)

        without_the_key = rows.select(:id).distinct
        [
          -> { without_the_key.find_each(batch_size: 2) { |_row| }; nil },
          -> { without_the_key.find_in_batches(batch_size: 2) { |_page| }; nil },
          -> { without_the_key.sole; nil },
        ].each do |read|
          expect_raises(Grant::Sharding::ScatterAggregateError, /select the shard key \(tenant_id\) too/) { read.call }
        end
      end
    end
  end

  it "cuts the page once for records, projections, count, exists? and last" do
    with_page_shards do
      split = ScatterPageRow.order(:id)
      before = split.to_sql
      plain = SinglePageRow.order(:id)
      split.offset(1).to_sql.should eq(plain.offset(1).to_sql)
      [{2_i64, 3_i64}, {0_i64, 0_i64}, {7_i64, nil}, {8_i64, nil},
       {Int32::MAX.to_i64, 1_i64}, {2147483648_i64, 1_i64},
       {Int64::MAX, 1_i64}, {1_i64, Int64::MAX}].each do |offset, limit|
        page = split.limit(limit).offset(offset)
        control = plain.limit(limit || Int64::MAX).offset(offset)
        ids = control.select.map(&.id!)
        page.select.map(&.id!).should eq(ids)
        page.pluck(:id).should eq(ids)
        page.count.should eq(ids.size.to_i64)
        page.exists?.should eq(!ids.empty?)
        page.first.try(&.id).should eq(ids.first?)
        page.last.try(&.id).should eq(ids.last?)
        split.to_sql.should eq(before)
      end
    end
  end
end
