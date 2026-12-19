require "../../spec_helper"
require "../../support/real_sqlite_shards"
require "../../support/m03_fixture"
require "../../support/statement_recorder"

class ScatterPageRow < Grant::Base
  connection "scatter_page"
  table scatter_page_rows
  include Grant::Sharding::Model

  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil

  column id : Int64, primary: true
  column tenant_id : Int64
  column score : Int64?
end

{% begin %}
  class SinglePageRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table scatter_page_rows

    column id : Int64, primary: true
    column tenant_id : Int64
    column score : Int64?
  end
{% end %}

private def with_page_shards(&) : Nil
  M03Fixture.with_second_adapter do |one|
    M03Fixture.with_second_adapter do |two|
      Grant::ConnectionRegistry.establish_connection("scatter_page", one.url, :primary, :one)
      Grant::ConnectionRegistry.establish_connection("scatter_page", two.url, :primary, :two)
      {one, two, M03Fixture.adapter}.each do |target|
        target.open(&.exec("CREATE TABLE scatter_page_rows (id BIGINT PRIMARY KEY, tenant_id BIGINT NOT NULL, score BIGINT)"))
      end
      # Each score occurs on both shards. The id breaks ties across them.
      {"NULL", "1", "2", "NULL", "1", "2", "1", "2"}.each_with_index do |score, index|
        id = index + 1
        target = id.odd? ? one : two
        sql = "INSERT INTO scatter_page_rows VALUES (#{id}, #{id.odd? ? 1 : 2}, #{score})"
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

# Rows 1..10 live in two real SQLite files: odd ids (tenant 1) in :one, even
# ids (tenant 2) in :two. The examples prove that count, pluck and exists?
# apply ORDER BY, LIMIT and OFFSET once over the merged shards, the way a
# single database would, rather than once per shard.
class S02PageMergeThing < Grant::Base
  connection "s02_page_merge"
  table s02_page_merge_things
  include Grant::Sharding::Model

  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil

  column id : Int64, primary: true
  column tenant_id : Int64
  column label : String?
end

S02_PAGE_MERGE_FIXTURE = Grant::Testing::RealSqliteShards.new(
  "s02_page_merge", [:one, :two],
  ["CREATE TABLE s02_page_merge_things (id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id INTEGER NOT NULL, label TEXT)"]
)

describe "Scatter-gather pages for count, pluck and exists?" do
  before_all do
    S02_PAGE_MERGE_FIXTURE.set_up
    (1_i64..10_i64).each do |id|
      shard = id.odd? ? :one : :two
      label = id == 4_i64 ? nil : "row #{id}"
      S02_PAGE_MERGE_FIXTURE.exec(shard, "INSERT INTO s02_page_merge_things (id, tenant_id, label) VALUES (?, ?, ?)", id, id.odd? ? 1_i64 : 2_i64, label)
    end
  end

  after_all do
    S02_PAGE_MERGE_FIXTURE.tear_down
  end

  describe "#execute" do
    it "orders projected models by a hidden key" do
      page = S02PageMergeThing.order(:label, :asc, nulls: :last).select(:id)
      page.select.map(&.id!).last.should eq(4_i64)
    end

    context "at the boundary of a zero limit" do
      it "skips the entire shard fetch even for the maximum offset" do
        page = S02PageMergeThing.order(:id).limit(0).offset(Int64::MAX)
        StatementRecorder.statements do
          page.select.should be_empty
          page.count.should eq(0_i64)
          page.pluck(:id).should be_empty
          page.exists?.should be_false
          page.last.should be_nil
        end.should be_empty
      end
    end

    context "just past the boundary of the merged rows" do
      it "returns an empty page before narrowing a large index" do
        S02PageMergeThing.order(:id).offset(2147483648_i64).select.should be_empty
      end
    end
  end

  describe "#select_without_routing" do
    it "keeps the shard of each projected record" do
      page = S02PageMergeThing.order(:id).select(:id).limit(2)
      page.select.map(&.current_shard).should eq([:one, :two])
    end

    context "at the boundary of a pinned shard" do
      it "keeps the last matching record" do
        page = S02PageMergeThing.on_shard(:one).all.order(:id).offset(4)
        page.last.try(&.id).should eq(9_i64)
      end
    end

    context "just past the boundary of a pinned shard" do
      it "keeps the request on its own shard" do
        S02PageMergeThing.on_shard(:one).all.order(:id).offset(5).last.should be_nil
      end
    end
  end

  describe "#count" do
    it "counts a limited relation once, not once per shard" do
      S02PageMergeThing.order(id: :asc).limit(3).count.should eq 3_i64
    end

    context "at the boundary of the final row" do
      it "counts a page with an oversized limit" do
        S02PageMergeThing.order(:id).offset(9).limit(Int64::MAX).count.should eq(1_i64)
      end
    end

    it "counts what is left after a global offset" do
      S02PageMergeThing.order(id: :asc).offset(8).count.should eq 2_i64
      S02PageMergeThing.order(id: :asc).limit(5).offset(8).count.should eq 2_i64
      S02PageMergeThing.order(id: :asc).limit(5).offset(20).count.should eq 0_i64
    end

    context "just past the boundary of a mergeable count" do
      it "refuses a grouped count with LIMIT that spans shards" do
        expect_raises(Grant::Sharding::ScatterAggregateError) do
          S02PageMergeThing.group(:tenant_id).limit(1).count
        end
      end
    end
  end

  describe "#pluck" do
    it "returns plucked values in the merged ORDER BY" do
      S02PageMergeThing.order(id: :desc).pluck(:id).should eq (1_i64..10_i64).to_a.reverse.map(&.as(Grant::Columns::Type))
    end

    it "applies LIMIT and OFFSET once over the merged rows" do
      S02PageMergeThing.order(id: :asc).limit(3).offset(2).pluck(:id).should eq [3_i64, 4_i64, 5_i64].map(&.as(Grant::Columns::Type))
    end

    it "orders by a column it does not pluck" do
      S02PageMergeThing.order(id: :asc).limit(3).offset(4).pluck(:label).should eq ["row 5", "row 6", "row 7"].map(&.as(Grant::Columns::Type))
    end

    it "skips NULL values after the page is cut, as a single database does" do
      S02PageMergeThing.order(id: :asc).limit(3).offset(2).pluck(:label).should eq ["row 3", "row 5"].map(&.as(Grant::Columns::Type))
    end
  end

  describe "#pluck_rows" do
    it "merges, orders and pages the rows across shards" do
      S02PageMergeThing.order(id: :desc).limit(3).offset(1).pluck(:id, :tenant_id).should eq [
        [9_i64, 1_i64].map(&.as(Grant::Columns::Type)),
        [8_i64, 2_i64].map(&.as(Grant::Columns::Type)),
        [7_i64, 1_i64].map(&.as(Grant::Columns::Type)),
      ]
    end

    it "picks the first row of the merged order" do
      S02PageMergeThing.order(id: :asc).pick(:id, :label).should eq [1_i64, "row 1"].map(&.as(Grant::Columns::Type))
      S02PageMergeThing.order(id: :asc).offset(1).pick(:id, :label).should eq [2_i64, "row 2"].map(&.as(Grant::Columns::Type))
    end

    context "just past the boundary of the last projected row" do
      it "returns no tuples for a maximum offset" do
        S02PageMergeThing.order(:id).offset(Int64::MAX).pluck(:id, :label).should be_empty
      end
    end

    context "at the boundary of a NULL order key" do
      it "keeps NULL values in multi-column rows" do
        S02PageMergeThing.order(id: :asc).limit(1).offset(3).pluck(:id, :label).should eq [[4_i64, nil].map(&.as(Grant::Columns::Type))]
      end
    end
  end

  describe "#exists?" do
    it "finds a page on a single shard with two groups" do
      page = S02PageMergeThing.on_shard(:two).all.group(:label).offset(1)
      page.exists?.should be_true
    end

    context "at the boundary of the final row" do
      it "finds the row on its own shard" do
        S02PageMergeThing.on_shard(:one).all.offset(4).exists?.should be_true
      end
    end

    context "just past the boundary of the pinned rows" do
      it "refuses to count rows on another shard" do
        S02PageMergeThing.on_shard(:one).all.offset(5).exists?.should be_false
      end
    end

    it "honors a global offset" do
      S02PageMergeThing.order(id: :asc).offset(9).exists?.should be_true
      S02PageMergeThing.order(id: :asc).offset(10).exists?.should be_false
    end
  end
end
