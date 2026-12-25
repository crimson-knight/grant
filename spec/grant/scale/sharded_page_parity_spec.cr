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
end

{% begin %}
  class SinglePageRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table scatter_page_rows

    column id : Int64, primary: true
    column tenant_id : Int64
    column score : Int64?
    column price : BigDecimal?
  end
{% end %}

private def with_page_shards(&) : Nil
  M03Fixture.with_second_adapter do |one|
    M03Fixture.with_second_adapter do |two|
      Grant::ConnectionRegistry.establish_connection("scatter_page", one.url, :primary, :one)
      Grant::ConnectionRegistry.establish_connection("scatter_page", two.url, :primary, :two)
      {one, two, M03Fixture.adapter}.each do |target|
        target.open(&.exec("CREATE TABLE scatter_page_rows (id BIGINT PRIMARY KEY, tenant_id BIGINT NOT NULL, score BIGINT, price NUMERIC(30,2))"))
      end
      # The two large prices differ past the digits of a Float64.
      prices = {"9.00", "10.00", "100.00", "NULL", "-5.00", "90071992547409931.01", "90071992547409931.02", "-20.00"}
      # Each score occurs on both shards. The id breaks ties across them.
      {"NULL", "1", "2", "NULL", "1", "2", "1", "2"}.each_with_index do |score, index|
        id = index + 1
        target = id.odd? ? one : two
        sql = "INSERT INTO scatter_page_rows VALUES (#{id}, #{id.odd? ? 1 : 2}, #{score}, #{prices[index]})"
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
