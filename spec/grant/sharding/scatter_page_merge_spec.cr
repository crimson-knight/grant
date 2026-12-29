require "../../spec_helper"
require "../../support/real_sqlite_shards"
require "../../support/statement_recorder"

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

  describe "an ORDER BY expression" do
    it "is refused for records, projections and last over several shards" do
      ["abs(id) DESC", "abs(id)", "lower(label) DESC"].each do |expression|
        relation = S02PageMergeThing.order(expression).order(:id)
        [relation, relation.limit(3), relation.offset(2)].each do |page|
          StatementRecorder.statements do
            expect_raises(Grant::Sharding::ScatterAggregateError, /ORDER BY .* across 2 shards cannot be merged/) { page.select }
            expect_raises(Grant::Sharding::ScatterAggregateError, /ORDER BY/) { page.pluck(:id) }
            expect_raises(Grant::Sharding::ScatterAggregateError, /ORDER BY/) { page.pluck(:id, :label) }
            expect_raises(Grant::Sharding::ScatterAggregateError, /ORDER BY/) { page.last }
          end.should be_empty
        end
      end
    end

    it "is accepted where no order is merged" do
      S02PageMergeThing.on_shard(:one).all.order("abs(id) DESC").limit(2).select.map(&.id!).should eq([9_i64, 7_i64])
      S02PageMergeThing.order("abs(id) DESC").limit(3).count.should eq(3_i64)
      S02PageMergeThing.order("abs(id) DESC").offset(10).exists?.should be_false
      S02PageMergeThing.order("abs(id) DESC").limit(0).select.should be_empty
    end
  end

  describe "a DISTINCT read" do
    it "refuses an order column outside the projection" do
      page = S02PageMergeThing.select(:tenant_id).distinct
      [page.order(:id), page.order(:tenant_id).order(:id).limit(2)].each do |refused|
        expect_raises(Grant::Sharding::ScatterAggregateError, /DISTINCT rows ordered by id across 2 shards/) { refused.select }
      end
    end

    it "keeps an order column of the projection" do
      S02PageMergeThing.select(:tenant_id).distinct.order(:tenant_id).select.map(&.tenant_id).should eq([1_i64, 2_i64])
      S02PageMergeThing.select(:tenant_id).distinct.order("s02_page_merge_things.tenant_id", :desc).limit(1).select.map(&.tenant_id).should eq([2_i64])
      S02PageMergeThing.all.distinct.order(:id).limit(3).select.map(&.id!).should eq([1_i64, 2_i64, 3_i64])
    end

    it "keeps an order column outside the projection on one shard" do
      rows = S02PageMergeThing.on_shard(:one).all.select(:tenant_id).distinct.order(:id).select
      rows.map(&.tenant_id).should eq([1_i64])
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

    context "at the boundary: a limit of 0 and Int64::MAX, an offset of the last row and one past it" do
      it "cuts the page of one table" do
        rows = S02PageMergeThing.order(id: :asc)
        rows.limit(0).pluck(:id).should be_empty
        rows.limit(Int64::MAX).pluck(:id).size.should eq(10)
        rows.offset(9).pluck(:id).should eq [10_i64.as(Grant::Columns::Type)]
        rows.offset(10).pluck(:id).should be_empty
      end
    end

    context "just past the boundary: a limit and an offset of -1" do
      it "raises" do
        expect_raises(ArgumentError, "limit must be") { S02PageMergeThing.order(id: :asc).limit(-1).pluck(:id) }
        expect_raises(ArgumentError, "offset must be") { S02PageMergeThing.order(id: :asc).offset(-1).pluck(:id) }
      end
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
