require "../../spec_helper"

# Every caller that runs an oversized IN list through the shared chunking
# path, at the adapter's bind ceiling (`bulk_bind_limit`) and one value past
# it (#212). A text key list, or an integer list under GROUP BY or ordered by a
# time, stays in one statement. SQLite and MySQL bind each value, so one value
# past the ceiling raises `ArgumentError` before any statement runs. PostgreSQL
# gets the list as one array and answers at any length (#552). A DELETE runs one
# statement per partition, so it keeps working past the ceiling.
class InChunkCeilingParent < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table in_chunk_ceiling_parents
  column id : Int64, primary: true
  column code : String
  column score : Int64?
  column label : String?
  column seen_at : Time?
  has_many :in_chunk_ceiling_items, class_name: InChunkCeilingItem, foreign_key: :parent_code, primary_key: :code
end

class InChunkCeilingItem < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table in_chunk_ceiling_items
  column id : Int64, primary: true
  column parent_code : String?
  column title : String?
end

private CEILING_ERROR = "This chunked IN statement needs one database statement and exceeds the adapter limit of #{InChunkCeilingParent.adapter.bulk_bind_limit} binds"

# The bind ceiling of the adapter the specs run on.
private def bind_ceiling : UInt32
  InChunkCeilingParent.adapter.bulk_bind_limit.to_u32
end

# One value past the ceiling, PostgreSQL answers from one array bind and the other
# databases refuse the statement.
private def on_postgresql? : Bool
  InChunkCeilingParent.where(id: 1_i64).db_type.pg?
end

# Seeds the ids 1, 2 and *count*, where 1 was seen last and the other two at the
# same moment, and returns the query for *count* integer keys in the order of
# time.
private def seen_in_order(count : UInt32) : Grant::Query::Builder(InChunkCeilingParent)
  moment = Time.utc(2026, 12, 22, 19, 30, 0)
  {1_i64 => moment + 1.hour, 2_i64 => moment, count.to_i64 => moment}.each do |id, seen_at|
    InChunkCeilingParent.create!(id: id, code: "k#{id}", seen_at: seen_at)
  end
  InChunkCeilingParent.where(id: integer_keys(count)).order(seen_at: :asc).order(id: :asc)
end

# *count* distinct text keys; the first three name the seeded rows.
private def text_keys(count : UInt32) : Array(String)
  Array(String).new(count) { |position| "k#{position}" }
end

# *count* distinct integer keys; 1 to 3 name the seeded rows.
private def integer_keys(count : UInt32) : Array(Int64)
  Array(Int64).new(count) { |position| position.to_i64 + 1 }
end

# Inserts parents k0 to k(count - 1) with ids 1 to count, scores 10, 20, 30
# for the first three and labels "odd" and "even" by id.
private def seed_parents(count : UInt32) : Nil
  rows = Array(Hash(String, Grant::Columns::Type)).new(count) do |position|
    id = position.to_i64 + 1
    {"id" => id, "code" => "k#{position}", "score" => id * 10, "label" => id.odd? ? "odd" : "even"} of String => Grant::Columns::Type
  end
  InChunkCeilingParent.insert_all(rows, returning: [] of Symbol)
end

describe Grant::Query::Builder do
  before_all do
    InChunkCeilingParent.migrator.drop_and_create
    InChunkCeilingItem.migrator.drop_and_create
  end

  before_each do
    InChunkCeilingItem.clear
    InChunkCeilingParent.clear
  end

  describe "#select" do
    it "reads the matching rows of a text key list that needs partitions" do
      seed_parents(3_u32)
      InChunkCeilingParent.where(code: ["k2", "k0", "none"]).in_chunks(of: 1_u32).order(:id).map(&.code).should eq(["k0", "k2"])
    end

    context "at the boundary of the bind ceiling" do
      it "reads every matching row of a text key list" do
        seed_parents(3_u32)
        InChunkCeilingParent.where(code: text_keys(bind_ceiling)).order(:id).map(&.code).should eq(["k0", "k1", "k2"])
      end
    end

    context "just past the boundary of the bind ceiling, by one text key" do
      it "reads every matching row on PostgreSQL and raises ArgumentError before reading elsewhere" do
        seed_parents(3_u32)
        query = InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1)).order(:id)
        if on_postgresql?
          query.map(&.code).should eq(["k0", "k1", "k2"])
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.map(&.code) }
        end
      end
    end

    context "at the boundary of integer keys in the order of time: the chunk size, one more, and the ceiling" do
      it "keeps the order of time, and the order of ids where two times are equal" do
        chunk_size = Grant.settings.in_clause_limit.to_u32
        {chunk_size, chunk_size + 1, bind_ceiling}.each do |count|
          InChunkCeilingParent.clear
          query = seen_in_order(count)
          query.map(&.id).should eq([2_i64, count.to_i64, 1_i64])
          query.offset(1).limit(1).map(&.id).should eq([count.to_i64])
          query.pluck(:id).should eq([[2_i64], [count.to_i64], [1_i64]])
        end
      end
    end

    context "just past the boundary of integer keys in the order of time, by one key" do
      it "keeps the order and the page on PostgreSQL and raises ArgumentError elsewhere" do
        last = bind_ceiling.to_i64 + 1
        query = seen_in_order(bind_ceiling + 1)
        if on_postgresql?
          query.map(&.id).should eq([2_i64, last, 1_i64])
          query.offset(1).limit(1).map(&.id).should eq([last])
          query.distinct.count.should eq(3_i64)
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.map(&.id) }
          expect_raises(ArgumentError, CEILING_ERROR) { query.offset(1).limit(1).map(&.id) }
          expect_raises(ArgumentError, CEILING_ERROR) { query.distinct.count }
        end
      end
    end

    it "matches texts that mean something inside an array literal" do
      codes = ["a,b", "{x}", "say \"hi\"", "back\\slash", "", "NULL", " padded ", "é ✓", "it's"]
      codes.each_with_index { |code, position| InChunkCeilingParent.create!(id: position.to_i64 + 1, code: code) }
      InChunkCeilingParent.create!(id: 99_i64, code: "somebody else's")
      InChunkCeilingParent.where(code: codes).in_chunks(of: 1_u32).order(:id).map(&.code).should eq(codes)
    end

    it "refuses a list of times past the ceiling on every database, because an array would cut them to seconds" do
      moment = Time.utc(2026, 12, 22)
      times = Array(Time).new(bind_ceiling + 1) { |position| moment + position.microseconds }
      expect_raises(ArgumentError, CEILING_ERROR) { InChunkCeilingParent.where(seen_at: times).to_a }
    end
  end

  describe "#sum" do
    it "sums the matching rows of a text key list that needs partitions" do
      seed_parents(3_u32)
      InChunkCeilingParent.where(code: ["k2", "k0", "none"]).in_chunks(of: 1_u32).sum(:score).should eq(40_i64)
    end

    context "at the boundary of the bind ceiling" do
      it "sums the matching rows of a text key list" do
        seed_parents(3_u32)
        InChunkCeilingParent.where(code: text_keys(bind_ceiling)).sum(:score).should eq(60_i64)
      end
    end

    context "just past the boundary of the bind ceiling, by one text key" do
      it "sums on PostgreSQL and raises ArgumentError elsewhere" do
        seed_parents(3_u32)
        query = InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1))
        if on_postgresql?
          query.sum(:score).should eq(60_i64)
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.sum(:score) }
        end
      end
    end
  end

  describe "#avg" do
    it "averages the matching rows of a text key list that needs partitions" do
      seed_parents(3_u32)
      InChunkCeilingParent.where(code: ["k2", "k0", "none"]).in_chunks(of: 1_u32).avg(:score).should eq(20.0)
    end

    context "at the boundary of the bind ceiling" do
      it "averages the matching rows of a text key list" do
        seed_parents(3_u32)
        InChunkCeilingParent.where(code: text_keys(bind_ceiling)).avg(:score).should eq(20.0)
      end
    end

    context "just past the boundary of the bind ceiling, by one text key" do
      it "averages on PostgreSQL and raises ArgumentError elsewhere" do
        seed_parents(3_u32)
        query = InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1))
        if on_postgresql?
          query.avg(:score).should eq(20.0)
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.avg(:score) }
        end
      end
    end
  end

  describe "#count" do
    it "counts each group of an integer key list that needs partitions" do
      seed_parents(3_u32)
      InChunkCeilingParent.where(id: [3_i64, 1_i64, 2_i64]).in_chunks(of: 1_u32).group(:label).count.should eq({"even" => 1_i64, "odd" => 2_i64})
    end

    context "at the boundary of the bind ceiling, grouped" do
      it "counts each group of an integer key list in one statement" do
        seed_parents(3_u32)
        InChunkCeilingParent.where(id: integer_keys(bind_ceiling)).group(:label).count.should eq({"even" => 1_i64, "odd" => 2_i64})
      end
    end

    context "just past the boundary of the bind ceiling, grouped, by one integer key" do
      it "counts each group on PostgreSQL and raises ArgumentError elsewhere" do
        seed_parents(3_u32)
        query = InChunkCeilingParent.where(id: integer_keys(bind_ceiling + 1)).group(:label)
        if on_postgresql?
          query.count.should eq({"even" => 1_i64, "odd" => 2_i64})
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.count }
        end
      end
    end
  end

  describe "#update_all" do
    it "updates the matching rows of a text key list that needs partitions" do
      seed_parents(3_u32)
      InChunkCeilingParent.where(code: ["k2", "k0", "none"]).in_chunks(of: 1_u32).update_all(score: 7_i64).should eq(2_i64)
      InChunkCeilingParent.order(:id).map(&.score).should eq([7_i64, 20_i64, 7_i64])
    end

    context "at the boundary of the bind ceiling: a text key list one short of it, and the SET value" do
      it "updates every matching row in one statement" do
        seed_parents(3_u32)
        InChunkCeilingParent.where(code: text_keys(bind_ceiling - 1)).update_all(score: 7_i64).should eq(3_i64)
        InChunkCeilingParent.order(:id).map(&.score).should eq([7_i64, 7_i64, 7_i64])
      end
    end

    context "just past the boundary of the bind ceiling: a text key list at it, and the SET value" do
      it "updates every matching row on PostgreSQL; elsewhere it raises ArgumentError and changes no row" do
        seed_parents(3_u32)
        query = InChunkCeilingParent.where(code: text_keys(bind_ceiling))
        if on_postgresql?
          query.update_all(score: 7_i64).should eq(3_i64)
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.update_all(score: 7_i64) }
        end
        InChunkCeilingParent.order(:id).map(&.score).should eq(on_postgresql? ? [7_i64, 7_i64, 7_i64] : [10_i64, 20_i64, 30_i64])
      end
    end
  end

  describe "#delete_all" do
    it "deletes every matching row of a text key list at the bind ceiling" do
      seed_parents(3_u32)
      InChunkCeilingParent.create!(id: 4_i64, code: "kept", score: 40_i64, label: "even")
      InChunkCeilingParent.where(code: text_keys(bind_ceiling)).delete_all.should eq(3_i64)
      InChunkCeilingParent.all.map(&.code).should eq(["kept"])
    end

    it "deletes every matching row of a text key list one past the bind ceiling, one statement per partition" do
      seed_parents(3_u32)
      InChunkCeilingParent.create!(id: 4_i64, code: "kept", score: 40_i64, label: "even")
      InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1)).delete_all.should eq(3_i64)
      InChunkCeilingParent.all.map(&.code).should eq(["kept"])
    end

    it "deletes and counts once a row two partitions match" do
      seed_parents(2_u32)
      # MySQL's default collation matches "K0" to the row "k0" as well;
      # the other adapters match only "k0". Either way one row goes.
      InChunkCeilingParent.where(code: ["k0", "K0"]).in_chunks(of: 1_u32).delete_all.should eq(1_i64)
      InChunkCeilingParent.all.map(&.code).should eq(["k1"])
    end

    it "deletes the rows an OR branch matches once, beside the partitions" do
      seed_parents(4_u32)
      query = InChunkCeilingParent.where(code: ["k0", "k1", "none"]).in_chunks(of: 1_u32).or!(:score, :eq, 40_i64)
      query.delete_all.should eq(3_i64)
      InChunkCeilingParent.all.map(&.code).should eq(["k2"])
    end

    # A partitioned DELETE has no bind ceiling; its limit is the window: a
    # chunked delete cannot keep a LIMIT or OFFSET.
    context "at the boundary of a chunked delete's window: neither LIMIT nor OFFSET" do
      it "deletes every matching row, with the limit and offset cleared" do
        seed_parents(3_u32)
        InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1)).limit(1).offset(1).limit(nil).offset(nil).delete_all.should eq(3_i64)
      end
    end

    context "just past the boundary of a chunked delete's window: a limit" do
      it "raises ArgumentError and deletes no row" do
        seed_parents(3_u32)
        expect_raises(ArgumentError, "Bulk writes with a chunked IN list cannot preserve limit or offset") do
          InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1)).limit(1).delete_all
        end
        InChunkCeilingParent.count.should eq(3_i64)
      end
    end

    context "just past the boundary of a chunked delete's window: an offset" do
      it "raises ArgumentError and deletes no row" do
        seed_parents(3_u32)
        expect_raises(ArgumentError, "Bulk writes with a chunked IN list cannot preserve limit or offset") do
          InChunkCeilingParent.where(code: text_keys(bind_ceiling + 1)).offset(1).delete_all
        end
        InChunkCeilingParent.count.should eq(3_i64)
      end
    end
  end

  describe "#includes" do
    it "preloads a has_many over a few text keys" do
      seed_parents(3_u32)
      InChunkCeilingItem.create!(id: 1_i64, parent_code: "k2", title: "third")
      parents = InChunkCeilingParent.order(:id).in_chunks(of: 1_u32).includes(:in_chunk_ceiling_items).to_a
      parents.map(&.in_chunk_ceiling_items.map(&.title)).should eq([[] of String?, [] of String?, ["third"]])
    end

    context "at the boundary of the bind ceiling" do
      it "preloads a has_many over text keys in one statement" do
        seed_parents(bind_ceiling)
        InChunkCeilingItem.create!(id: 1_i64, parent_code: "k0", title: "first")
        InChunkCeilingItem.create!(id: 2_i64, parent_code: "k#{bind_ceiling - 1}", title: "last")
        parents = InChunkCeilingParent.order(:id).includes(:in_chunk_ceiling_items).to_a
        parents.size.should eq(bind_ceiling)
        parents.first.in_chunk_ceiling_items.map(&.title).should eq(["first"])
        parents.last.in_chunk_ceiling_items.map(&.title).should eq(["last"])
      end
    end

    context "just past the boundary of the bind ceiling, by one parent" do
      it "preloads on PostgreSQL and raises ArgumentError elsewhere" do
        seed_parents(bind_ceiling + 1)
        InChunkCeilingItem.create!(id: 1_i64, parent_code: "k#{bind_ceiling}", title: "last")
        query = InChunkCeilingParent.order(:id).includes(:in_chunk_ceiling_items)
        if on_postgresql?
          query.to_a.last.in_chunk_ceiling_items.map(&.title).should eq(["last"])
        else
          expect_raises(ArgumentError, CEILING_ERROR) { query.to_a }
        end
      end
    end
  end
end
