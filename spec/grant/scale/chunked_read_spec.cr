require "../../spec_helper"
require "../../support/relation_sql_capture"
require "../../support/statement_recorder"
require "../sti/sti_models"

class ChunkedReadItem < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table chunked_read_items
  column id : Int64, primary: true
  column score : Int64?
  column label : String?
  column recorded_at : Time?

  after_find do
    if label == "flip" && (value = score)
      self.score = -value
    end
  end
end

class ChunkedTextKey < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table chunked_text_keys
  column code : String, primary: true, auto: false
  column sequence_number : Int64
end

# Keep the actual builders alive across callbacks to expose slice reuse.
private class ChunkProbe < Grant::Query::Builder(ChunkedReadItem)
  def partition_binds : Array(Grant::Columns::Type)
    statement = database_chunk_query.assembler
    statement.select
    statement.numbered_parameters
  end

  def visit(& : Grant::Query::Builder(ChunkedReadItem) ->) : Nil
    each_in_chunk { |chunk| yield chunk }
  end
end

private def ordered_items : Grant::Query::Builder(ChunkedReadItem)
  ChunkedReadItem.where(id: [4_i64, 1_i64, 5_i64, 2_i64, 3_i64]).order(score: :desc).order(:id)
end

describe Grant::Query::Builder do
  before_all do
    ChunkedReadItem.adapter.name.split(':').first.should eq(CURRENT_ADAPTER)
    {% if env("CURRENT_ADAPTER") == "pg" %}
      ChunkedReadItem.adapter.should be_a(Grant::Adapter::Pg)
    {% elsif env("CURRENT_ADAPTER") == "mysql" %}
      ChunkedReadItem.adapter.should be_a(Grant::Adapter::Mysql)
    {% else %}
      ChunkedReadItem.adapter.should be_a(Grant::Adapter::Sqlite)
    {% end %}
    ChunkedReadItem.migrator.drop_and_create
  end

  before_each do
    ChunkedReadItem.clear
    ChunkedReadItem.create!(id: 1_i64, score: 10_i64, label: "low")
    ChunkedReadItem.create!(id: 2_i64, score: 20_i64, label: "middle")
    ChunkedReadItem.create!(id: 3_i64, score: 30_i64, label: "middle")
    ChunkedReadItem.create!(id: 4_i64, score: 40_i64, label: "high")
    ChunkedReadItem.create!(id: 5_i64, score: 50_i64, label: "top")
  end

  describe "#in_chunks" do
    it "keeps the original SQL and gives each partition the full page prefix" do
      plain = ordered_items.offset(1).limit(2)
      query = plain.in_chunks(of: 2)
      query.raw_sql.should eq(plain.raw_sql)
      reference = plain.select.map(&.id!)
      reference.should eq([4_i64, 3_i64])
      statements = capture_sql { query.load }
      statements.should eq([[4_i64, 1_i64], [5_i64, 2_i64], [3_i64]].map do |keys|
        # The final two columns retain the database order before after_find.
        ChunkedReadItem.where(id: keys).select(:id, :score, :label, :recorded_at, :score, :id).order(score: :desc).order(:id).limit(3).raw_sql
      end)
      query.records.map(&.id!).should eq(reference)
      plain.loaded?.should be_false
    end

    it "logs at debug level which way an oversized list goes: in chunks, or on PostgreSQL as one array" do
      backend = Log::MemoryBackend.new
      Log.builder.bind("grant.query", Log::Severity::Debug, backend)
      begin
        ChunkedReadItem.where(id: [1_i64, 2_i64, 9_i64]).in_chunks(of: 2).count.should eq(2_i64)
        ChunkedReadItem.where(label: ["low", "top", "none"]).in_chunks(of: 2).count.should eq(2_i64)
        ChunkedReadItem.where(label: ["low", "top"]).in_chunks(of: 2).count.should eq(2_i64)
      ensure
        Log.builder.unbind("grant.query", Log::Severity::Debug, backend)
      end
      by_label = if ordered_items.db_type.pg?
                   "IN list taken as one array for ChunkedReadItem.label: 3 values in one bind"
                 else
                   "IN-list chunking engaged for ChunkedReadItem.label: 3 values in chunks of 2"
                 end
      backend.entries.map(&.message).should eq(["IN-list chunking engaged for ChunkedReadItem.id: 3 values in chunks of 2", by_label])
    end

    it "returns the issue's exact score projection without loading IDs" do
      plain = ordered_items.offset(1).limit(2)
      query = plain.in_chunks(of: 2)
      rows = query.select(:score).select
      rows.map(&.score).should eq(plain.select(:score).select.map(&.score))
      rows.map(&.score).should eq([40_i64, 30_i64])
      rows.each(&.id.should(be_nil))
      query.pluck(:score).should eq(plain.pluck(:score))
      query.pluck(:score).should eq([[40_i64], [30_i64]])
    end

    it "keeps projected duplicates while hiding the primary key and order columns" do
      plain = ordered_items.select(:label).offset(1).limit(3)
      rows = plain.in_chunks(of: 2).select
      rows.map(&.label).should eq(plain.select.map(&.label))
      rows.map(&.label).should eq(["high", "middle", "middle"])
      rows.each do |row|
        row.id.should be_nil
        row.score.should be_nil
        row.extra_attributes.should be_empty
      end
    end

    it "orders a projected id by an omitted column" do
      plain = ordered_items.select(:id).offset(2).limit(2)
      rows = plain.in_chunks(of: 2).select
      rows.map(&.id!).should eq(plain.select.map(&.id!))
      rows.map(&.id!).should eq([3_i64, 2_i64])
      rows.each(&.score.should(be_nil))
    end

    it "uses the same offset for ids, pluck, pick and their typed forms" do
      plain = ordered_items.offset(1).limit(2)
      query = plain.in_chunks(of: 2)
      query.ids.should eq(plain.ids)
      query.pluck(:label, :id).should eq(plain.pluck(:label, :id))
      query.pick(:label).should eq(plain.pick(:label))
      query.pluck_as(label: String).should eq(plain.pluck_as(label: String))
      query.pick_as(label: String).should eq(plain.pick_as(label: String))
    end

    it "keeps one matching row per key across overlapping input slices" do
      plain = ChunkedReadItem.where(id: [4_i64, 1_i64, 4_i64, 2_i64, 1_i64]).order(:id)
      query = plain.in_chunks(of: 2)
      query.count.should eq(plain.count)
      query.ids.should eq(plain.ids)
      query.pluck(:label).should eq(plain.pluck(:label))
      query.pluck_as(label: String).should eq(plain.pluck_as(label: String))
    end

    it "answers the same cardinality questions before and after loading" do
      query = ordered_items.offset(2).limit(1).in_chunks(of: 2)
      query.loaded?.should be_false
      query.one?.should be_true
      query.size.should eq(1_i64)
      query.loaded?.should be_false
      query.count.should eq(1_i64)
      retained = query.records
      retained.map(&.id!).should eq([3_i64])
      query.loaded?.should be_true
      capture_sql do
        query.one?.should be_true
        query.size.should eq(1_i64)
        query.records.should be(retained)
      end.should be_empty
      query.limit(0).empty?.should be_true
      query.records.should be(retained)
    end

    it "handles zero, missing and extreme windows before narrowing array indices" do
      query = ordered_items.in_chunks(of: 2)
      query.limit(0).select.should be_empty
      query.limit(0).ids.should be_empty
      query.offset(3).select.map(&.id!).should eq(ordered_items.limit(Int64::MAX).offset(3).select.map(&.id!))
      query.offset(4).limit(Int64::MAX).ids.should eq([1_i64])
      query.offset(5).limit(1).select.should be_empty
      query.offset(Int64::MAX).limit(1).select.should be_empty
      query.offset(Int64::MAX).limit(Int64::MAX).count.should eq(0_i64)
    end

    it "orders nullable keys across slices using each adapter default and explicit placement" do
      ChunkedReadItem.create!(id: 6_i64, label: "absent")
      plain = ChunkedReadItem.where(id: [2_i64, 6_i64, 1_i64, 3_i64])
      [:asc, :desc].each do |direction|
        [nil, :first, :last].each do |placement|
          page = plain.order(:score, direction, nulls: placement).order(:id).offset(1).limit(2)
          query = page.in_chunks(of: 2)
          query.select.map(&.id!).should eq(page.select.map(&.id!))
          query.ids.should eq(page.ids)
          query.pluck(:label).should eq(page.pluck(:label))
        end
      end
    end

    it "distinguishes adjacent integers above the Float64 precision boundary" do
      ChunkedReadItem.create!(id: 6_i64, score: 9_007_199_254_740_992_i64)
      ChunkedReadItem.create!(id: 7_i64, score: 9_007_199_254_740_993_i64)
      high_first = ChunkedReadItem.where(id: [7_i64, 6_i64]).in_chunks(of: 1)
      low_first = ChunkedReadItem.where(id: [6_i64, 7_i64]).in_chunks(of: 1)
      high_first.order(:score).select.map(&.id!).should eq([6_i64, 7_i64])
      high_first.min(:score).should eq(9_007_199_254_740_992_i64)
      low_first.max(:score).should eq(9_007_199_254_740_993_i64)
    end

    it "retains both neighboring predicates and earlier binds through two full slices and the tail" do
      probe = ChunkProbe.new(ordered_items.db_type)
      probe.where!(:id, :gt, 0_i64)
      probe.where!(id: [4_i64, 1_i64, 5_i64, 2_i64, 3_i64])
      probe.where!(:score, :lt, 60_i64)
      query = probe.in_chunks(of: 2)
      original = query.raw_sql
      retained = [] of Grant::Query::Builder(ChunkedReadItem)
      expected = [[4_i64, 1_i64], [5_i64, 2_i64], [3_i64]]
      query.visit do |chunk|
        keys = expected[retained.size]
        reference = ChunkedReadItem.where(:id, :gt, 0_i64).where(id: keys).where(:score, :lt, 60_i64)
        chunk.raw_sql.should eq(reference.raw_sql)
        assembler = chunk.assembler
        assembler.select
        assembler.numbered_parameters.should eq([0_i64] + keys + [60_i64])
        retained << chunk
        retained.first.order(:id).ids.should eq([1_i64, 4_i64])
        query.raw_sql.should eq(original)
      end
      retained.size.should eq(3)
      retained.map(&.order(:id).ids).should eq([[1_i64, 4_i64], [2_i64, 5_i64], [3_i64]])
      query.raw_sql.should eq(original)
    end

    context "at the boundary of each slice" do
      it "stops after the first full unordered page and checks both sides of the threshold" do
        ChunkedReadItem.where(id: [1_i64, 2_i64]).in_chunks(of: 2).should_chunk_in?.should be_false
        query = ChunkedReadItem.where(id: [1_i64, 2_i64, 3_i64]).in_chunks(of: 2)
        query.should_chunk_in?.should be_true
        capture_sql { query.limit(2).select }.size.should eq(1)
        capture_sql { query.limit(3).select }.size.should eq(2)
      end

      it "reads every row at the smallest and largest slice of both overloads" do
        expected = ordered_items.ids
        expected.size.should eq(5)
        ordered_items.in_chunks(of: 1).should_chunk_in?.should be_true
        ordered_items.in_chunks(of: 1_u32).should_chunk_in?.should be_true
        ordered_items.in_chunks(of: Int32::MAX).should_chunk_in?.should be_false
        ordered_items.in_chunks(of: 2_147_483_647_u32).should_chunk_in?.should be_false
        ordered_items.in_chunks(of: 1).ids.should eq(expected)
        ordered_items.in_chunks(of: 1_u32).ids.should eq(expected)
        ordered_items.in_chunks(of: Int32::MAX).ids.should eq(expected)
        ordered_items.in_chunks(of: 2_147_483_647_u32).ids.should eq(expected)
      end
    end

    context "just past the boundary of a legal slice" do
      it "rejects zero, negative and oversized inputs before copying a loaded page or running SQL" do
        query = ordered_items.load
        retained = query.records
        capture_sql do
          {0_u32}.each do |size|
            expect_raises(ArgumentError, /\Ain_chunks size must be positive\z/) { query.in_chunks(of: size) }
          end
          {2_147_483_648_u32, UInt32::MAX}.each do |size|
            expect_raises(ArgumentError, /\Ain_chunks size exceeds 2147483647\z/) { query.in_chunks(of: size) }
          end
          {0, -1, Int32::MIN}.each do |size|
            expect_raises(ArgumentError, /\Ain_chunks size must be positive\z/) { query.in_chunks(of: size) }
          end
        end.should be_empty
        query.records.should be(retained)
      end
    end
  end

  describe "#select" do
    it "keeps cached projection keys paired with rows" do
      query = ordered_items.in_chunks(of: 2).select(:label).offset(1).limit(2)
      Grant.cache do
        state = Grant::QueryCache.current? || raise "expected active cache"
        state.hits.should eq(0)
        state.misses.should eq(0)
        first = query.select
        first.map(&.label).should eq(["high", "middle"])
        state.hits.should eq(0)
        state.misses.should eq(3)
        first.first.label = "mutated"
        query.select.map(&.label).should eq(["high", "middle"])
        state.hits.should eq(3)
        state.misses.should eq(3)
        first.first.label.should eq("mutated")
        first.each(&.score.should(be_nil))
        ChunkedReadItem.where(id: 1_i64).update_all(score: 60_i64)
        query.select.map(&.label).should eq(["top", "high"])
        state.hits.should eq(3)
        state.misses.should eq(6)
        first.first.label.should eq("mutated")
      end
    end

    context "at the boundary of the last page" do
      it "returns the last remaining distinct value" do
        plain = ordered_items.reorder(:label).select(:label).distinct.offset(3).limit(1)
        query = plain.in_chunks(of: 2)
        query.select.map(&.label).should eq(plain.select.map(&.label))
        query.select.map(&.label).should eq(["top"])
      end
    end

    context "just past the boundary of structured ordering" do
      it "refuses a raw expression before reading a slice" do
        query = ordered_items.reorder(nil).order("lower(label)").in_chunks(of: 2)
        capture_sql do
          expect_raises(ArgumentError, /Raw ORDER BY/) { query.select }
        end.should be_empty
      end
    end
  end

  describe "#count" do
    it "counts distinct projected values across partitions" do
      plain = ordered_items.reorder(:label).select(:label).distinct
      plain.in_chunks(of: 2).count.should eq(plain.count)
    end

    context "at the boundary of the page" do
      it "counts the remaining row once" do
        ordered_items.in_chunks(of: 1).offset(4).limit(2).count.should eq(1_i64)
      end
    end

    context "just past the boundary of the last row" do
      it "returns an empty page before loading" do
        query = ordered_items.in_chunks(of: 1).offset(5).limit(2)
        query.count.should eq(0_i64)
        query.loaded?.should be_false
      end
    end
  end

  describe "#ids" do
    it "uses the implicit primary key order when enabled" do
      previous = Grant.settings.implicit_order
      begin
        Grant.settings.implicit_order = true
        plain = ordered_items.reorder(nil).offset(1).limit(2)
        plain.in_chunks(of: 2).ids.should eq(plain.ids)
        plain.in_chunks(of: 2).ids.should eq([4_i64, 3_i64])
      ensure
        Grant.settings.implicit_order = previous
      end
    end

    context "at the boundary of one remaining key" do
      it "keeps the final key" do
        ordered_items.in_chunks(of: 2).limit(1).offset(4).ids.should eq([1_i64])
      end
    end

    context "just past the boundary of the final key" do
      it "returns no keys" do
        ordered_items.in_chunks(of: 2).limit(1).offset(5).ids.should be_empty
      end
    end
  end

  describe "overlapping and computed projections" do
    it "keeps one copy of each matching source record across OR branches" do
      plain = ChunkedReadItem.where(id: [1_i64, 4_i64, 5_i64]).or(:label, :eq, "middle").order(:id)
      query = plain.in_chunks(of: 1)
      query.select.map(&.id!).should eq(plain.select.map(&.id!))
      query.count.should eq(plain.count)
      query.ids.should eq(plain.ids)
      query.pluck(:label).should eq(plain.pluck(:label))
      query.pluck_as(label: String).should eq(plain.pluck_as(label: String))
      query.offset(1).limit(3).select(:label).select.map(&.label).should eq(["middle", "middle", "high"])
      query.offset(1).limit(3).count.should eq(3_i64)
    end

    it "preserves computed aliases in an ordered projection" do
      plain = ordered_items.reorder(nil).select(:id, "score + 1 AS next_score").order("next_score DESC")
      rows = plain.in_chunks(of: 2).select
      rows.map(&.id!).should eq(plain.select.map(&.id!))
      rows.map(&.extra_attribute("next_score")).should eq([51, 41, 31, 21, 11])
    end

    {% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
      # PostgreSQL and MySQL require DISTINCT ordering terms in the projection.
      it "keeps the next distinct value when a hidden key varies in a slice" do
        plain = ChunkedReadItem.where(id: [3_i64, 2_i64, 1_i64, 99_i64]).order(score: :desc).select(:label).distinct.limit(2)
        query = plain.in_chunks(of: 3)
        query.select.map(&.label).should eq(plain.select.map(&.label))
        query.select.map(&.label).should eq(["middle", "low"])
        query.pluck(:label).should eq(plain.pluck(:label))
        query.pluck_as(label: String).should eq(plain.pluck_as(label: String))
      end
    {% end %}
  end

  describe "single-table inheritance" do
    it "keeps subclass resolution and trailing keys separate in the root reader" do
      setup_sti_tables
      first = AdminPersona.create!(name: "Zebra", role: "ops")
      second = MemberPersona.create!(name: "Ant", role: "team")
      plain = Persona.where(id: [first.id!, second.id!]).order(:name).select(:id, :type)
      rows = plain.in_chunks(of: 1).select
      rows.map(&.id!).should eq(plain.select.map(&.id!))
      rows.first.should be_a(MemberPersona)
      rows.first.read_attribute("name").should be_nil
      by_key = Persona.where(id: [first.id!, second.id!]).order(id: :desc).select(:name, :type).in_chunks(of: 1)
      projected = by_key.select
      projected.map(&.name).should eq(["Ant", "Zebra"])
      projected.first.should be_a(MemberPersona)
      projected.each(&.id.should(be_nil))
      rows.last.should be_a(AdminPersona)
      rows.last.read_attribute("name").should be_nil
    end

    it "keeps an unselected ordering field out of a subclass" do
      setup_sti_tables
      first = AdminPersona.create!(name: "Zebra", role: "ops")
      second = AdminPersona.create!(name: "Ant", role: "team")
      plain = AdminPersona.where(id: [first.id!, second.id!]).order(:name).select(:id, :type)
      rows = plain.in_chunks(of: 1).select
      rows.map(&.id!).should eq(plain.select.map(&.id!))
      rows.first.read_attribute("name").should be_nil
      projected = AdminPersona.where(id: [first.id!, second.id!]).order(id: :desc).select(:name, :type).in_chunks(of: 1).select
      projected.map(&.name).should eq(["Ant", "Zebra"])
      projected.each(&.id.should(be_nil))
    end
  end

  describe "global IN limits" do
    it "chunks a list one value longer than the limit, with a local override taking precedence" do
      original = Grant.settings.in_clause_limit
      begin
        Grant.settings.in_clause_limit = 2
        ordered_items.should_chunk_in?.should be_true
        ordered_items.in_chunks(of: 5).should_chunk_in?.should be_false
      ensure
        Grant.settings.in_clause_limit = original
      end
    end

    context "at the boundary: 1, a limit equal to the list size, and Int32::MAX" do
      it "reads every row, chunking only below the list size" do
        original = Grant.settings.in_clause_limit
        begin
          expected = ordered_items.ids
          {1 => true, 5 => false, Int32::MAX => false}.each do |limit, chunked|
            Grant.settings.in_clause_limit = limit
            ordered_items.should_chunk_in?.should eq(chunked)
            ordered_items.ids.should eq(expected)
          end
        ensure
          Grant.settings.in_clause_limit = original
        end
      end
    end

    context "just past the boundary: one value past the limit, 0, -1 and Int32::MIN" do
      it "chunks a list of 5 under a limit of 4" do
        original = Grant.settings.in_clause_limit
        begin
          Grant.settings.in_clause_limit = 4
          ordered_items.should_chunk_in?.should be_true
          ordered_items.ids.should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
        ensure
          Grant.settings.in_clause_limit = original
        end
      end

      it "refuses an IN list before any SQL runs, while a single value and a local override still read" do
        original = Grant.settings.in_clause_limit
        begin
          plain = ChunkedReadItem.where(id: 1_i64)
          [0, -1, Int32::MIN].each do |invalid|
            Grant.settings.in_clause_limit = invalid
            plain.should_chunk_in?.should be_false
            plain.ids.should eq([1_i64])
            capture_sql do
              expect_raises(ArgumentError, /\Ain_clause_limit must be positive\z/) { ordered_items.ids }
            end.should be_empty
            ordered_items.in_chunks(of: 2).ids.should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
          end
        ensure
          Grant.settings.in_clause_limit = original
        end
      end
    end
  end

  describe "invalid page bounds" do
    it "rejects negative limits and offsets before executing any statement" do
      base = ordered_items.in_chunks(of: 2)
      StatementRecorder.statements do
        [base.offset(-1), base.limit(-1)].each do |query|
          expect_raises(ArgumentError, /chunked IN .* must be nonnegative/) { query.select }
          expect_raises(ArgumentError, /chunked IN .* must be nonnegative/) { query.count }
          expect_raises(ArgumentError, /chunked IN .* must be nonnegative/) { query.ids }
          expect_raises(ArgumentError, /chunked IN .* must be nonnegative/) { query.pluck(:label) }
          expect_raises(ArgumentError, /chunked IN .* must be nonnegative/) { query.pluck_as(label: String) }
        end
      end.should be_empty
    end
  end

  describe "chunked IN page bounds (limit and offset)" do
    it "reads the window offset(1).limit(2) as the plain query does" do
      ordered_items.offset(1).limit(2).in_chunks(of: 2).ids.should eq([4_i64, 3_i64])
    end

    context "at the boundary: 0 and Int64::MAX for each, and nil" do
      it "reads limit(0) as no rows and offset(0) as no rows skipped" do
        query = ordered_items.in_chunks(of: 2)
        query.limit(0).select.should be_empty
        query.limit(0).ids.should be_empty
        query.offset(0).limit(Int64::MAX).ids.should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
        query.offset(0).ids.should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
      end

      it "reads limit(Int64::MAX) as every row and offset(Int64::MAX) as none, with or without a limit" do
        query = ordered_items.in_chunks(of: 2)
        query.limit(Int64::MAX).ids.should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
        query.offset(Int64::MAX).limit(Int64::MAX).select.should be_empty
        query.offset(Int64::MAX).limit(Int64::MAX).count.should eq(0_i64)
        query.offset(Int64::MAX).select.should be_empty
      end

      it "reads every row once nil clears a limit and an offset" do
        query = ordered_items.in_chunks(of: 2)
        query.limit(2).offset(3).limit(nil).offset(nil).ids.should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
      end
    end

    context "just past the boundary: -1 and Int64::MIN for each, and one past Int64::MAX" do
      it "refuses a negative limit with its own message, before executing any statement" do
        base = ordered_items.in_chunks(of: 2)
        StatementRecorder.statements do
          [base.limit(-1), base.limit(Int64::MIN)].each do |query|
            expect_raises(ArgumentError, /\Achunked IN limit must be nonnegative\z/) { query.select }
            expect_raises(ArgumentError, /\Achunked IN limit must be nonnegative\z/) { query.count }
            expect_raises(ArgumentError, /\Achunked IN limit must be nonnegative\z/) { query.ids }
            expect_raises(ArgumentError, /\Achunked IN limit must be nonnegative\z/) { query.pluck(:label) }
            expect_raises(ArgumentError, /\Achunked IN limit must be nonnegative\z/) { query.pluck_as(label: String) }
          end
        end.should be_empty
      end

      it "refuses a negative offset with its own message, before executing any statement" do
        base = ordered_items.in_chunks(of: 2)
        StatementRecorder.statements do
          [base.offset(-1), base.offset(Int64::MIN)].each do |query|
            expect_raises(ArgumentError, /\Achunked IN offset must be nonnegative\z/) { query.select }
            expect_raises(ArgumentError, /\Achunked IN offset must be nonnegative\z/) { query.count }
            expect_raises(ArgumentError, /\Achunked IN offset must be nonnegative\z/) { query.ids }
            expect_raises(ArgumentError, /\Achunked IN offset must be nonnegative\z/) { query.pluck(:label) }
            expect_raises(ArgumentError, /\Achunked IN offset must be nonnegative\z/) { query.pluck_as(label: String) }
          end
        end.should be_empty
      end

      it "raises OverflowError for one past Int64::MAX, as the plain builder does" do
        base = ordered_items.in_chunks(of: 2)
        one_past = Int64::MAX.to_u64 + 1_u64
        expect_raises(OverflowError, /\AArithmetic overflow\z/) { base.limit(one_past) }
        expect_raises(OverflowError, /\AArithmetic overflow\z/) { base.offset(one_past) }
      end
    end
  end

  describe "database comparison and grouping" do
    it "accepts the adapter bind ceiling and rejects one extra surrounding predicate" do
      limit = ChunkedReadItem.adapter.bulk_bind_limit
      # Every database binds each time of a list on its own.
      moment = Time.utc(2026, 12, 22)
      times = Array(Time).new(limit) { |position| moment + position.seconds }
      probe = ChunkProbe.new(ordered_items.db_type)
      probe.where!(recorded_at: times)
      query = probe.in_chunks(of: 1000)
      query.partition_binds.should eq(times)
      query.where!(:score, :gt, 0_i64)
      expect_raises(ArgumentError, /exceeds the adapter limit/) { query.partition_binds }
      times << moment + limit.seconds
      overflow = ChunkProbe.new(ordered_items.db_type)
      overflow.where!(recorded_at: times)
      expect_raises(ArgumentError, /exceeds the adapter limit/) { overflow.in_chunks(of: 1000).partition_binds }
    end

    it "binds integer keys one by one up to that ceiling, and on PostgreSQL once, beside as many other binds" do
      limit = ChunkedReadItem.adapter.bulk_bind_limit
      keys = Array(Int64).new(limit, &.to_i64)
      probe = ChunkProbe.new(ordered_items.db_type)
      probe.where!(id: keys)
      query = probe.in_chunks(of: 1000)
      if ordered_items.db_type.pg?
        query.partition_binds.should eq([keys])
        others = Array(Int64).new(limit - 1) { |position| -1_i64 - position }
        query.where!(:score, :nin, others)
        query.partition_binds.should eq([keys] + others)
      else
        query.partition_binds.should eq(keys)
      end
      query.where!(:score, :gt, 0_i64)
      expect_raises(ArgumentError, /exceeds the adapter limit/) { query.partition_binds }
    end

    it "keeps binds in order across an odd number of levels" do
      probe = ChunkProbe.new(ordered_items.db_type)
      probe.where!(:id, :gt, 0_i64)
      probe.where!(id: [5_i64, 1_i64, 4_i64, 2_i64, 3_i64])
      probe.where!(:score, :lt, 60_i64)
      query = probe.in_chunks(of: 1)
      one_array = [0_i64, [5_i64, 1_i64, 4_i64, 2_i64, 3_i64], 60_i64]
      query.partition_binds.should eq(ordered_items.db_type.pg? ? one_array : one_array.flatten)
      query.order(:label).order(:id).ids.should eq(probe.order(:label).order(:id).ids)
    end

    it "counts the distinct projection in SQL without instantiating records" do
      plain = ordered_items.reorder(:label).select(:label).distinct.offset(1).limit(2)
      expected = plain.count
      instances = [] of String
      subscription = Grant::Notifications.subscribe(Grant::Events::Instantiation) do |event|
        instances << event.class_name
        nil
      end
      begin
        statements = capture_sql { plain.in_chunks(of: 2).count.should eq(expected) }
        instances.should be_empty
        statements.size.should eq(1)
        statements.first.should contain("COUNT(*)")
        statements.first.should contain("SELECT DISTINCT")
        # One array on PostgreSQL, partitions joined by OR elsewhere.
        statements.first.should contain(ordered_items.db_type.pg? ? %("id" = ANY($1)) : " OR ")
      ensure
        subscription.unsubscribe
      end
    end

    it "groups a shared key once before taking a page of typed tuples" do
      plain = ordered_items.reorder(:label).group(:label).offset(2).limit(1)
      reference = plain.pluck_as(label: String, "COUNT(*)": Int64)
      reference.should eq([{"middle", 2_i64}])
      plain.in_chunks(of: 2).pluck_as(label: String, "COUNT(*)": Int64).should eq(reference)
    end

    it "lets the database decide letter case across partitions" do
      ChunkedReadItem.where(id: 1_i64).update_all(label: "Z")
      ChunkedReadItem.where(id: 2_i64).update_all(label: "a")
      plain = ChunkedReadItem.where(id: [1_i64, 2_i64]).order(:label).limit(1)
      query = plain.in_chunks(of: 1)
      query.ids.should eq(plain.ids)
      query.select.map(&.id!).should eq(plain.select.map(&.id!))
      query.pluck(:id).should eq(plain.pluck(:id))
      query.pluck_as(id: Int64).should eq(plain.pluck_as(id: Int64))
    end

    {% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
      it "preserves the column NOCASE collation when each slice contains one value" do
        ChunkedReadItem.adapter.open do |database|
          database.exec("DROP TABLE chunked_read_items")
          database.exec("CREATE TABLE chunked_read_items (id INTEGER PRIMARY KEY, score INTEGER, label TEXT COLLATE NOCASE, recorded_at TEXT)")
        end
        begin
          ChunkedReadItem.create!(id: 1_i64, label: "Z")
          ChunkedReadItem.create!(id: 2_i64, label: "a")
          plain = ChunkedReadItem.where(id: [1_i64, 2_i64]).order(:label).limit(1)
          plain.ids.should eq([2_i64])
          plain.in_chunks(of: 1).ids.should eq(plain.ids)
        ensure
          ChunkedReadItem.migrator.drop_and_create
        end
      end
    {% end %}
  end

  describe "repeated inputs at neighboring terminals" do
    it "aggregates and modifies a repeated key once" do
      query = ChunkedReadItem.where(id: [1_i64, 2_i64, 1_i64, 3_i64]).in_chunks(of: 2)
      query.sum(:score).should eq(60_i64)
      query.avg(:score).should eq(20.0)
      query.update_all(score: 0_i64).should eq(3_i64)
      query.delete_all.should eq(3_i64)
      ordered_items.ids.should eq([5_i64, 4_i64])
    end
  end

  describe "grouped and aliased partitions" do
    it "counts and sums overlapping predicate matches only once" do
      plain = ChunkedReadItem.where(id: [1_i64, 4_i64]).or(:label, :eq, "middle")
      query = plain.in_chunks(of: 1)
      query.group(:label).count.should eq(plain.group(:label).count)
      query.sum(:score).should eq(plain.sum(:score))
      query.avg(:score).should eq(plain.avg(:score))
      query.sum(:score).should eq(100_i64)
    end

    it "keeps the visible source name and prior binds on a derived table" do
      base = ChunkedReadItem.where(:score, :gt, 0_i64)
      plain = ChunkedReadItem.all.from(base, as: "entries").where(id: [1_i64, 4_i64, 2_i64]).order(:label)
      expected = plain.ids
      expected.should eq([4_i64, 1_i64, 2_i64])
      query = plain.in_chunks(of: 2)
      query.ids.should eq(expected)
      query.select.map(&.id!).should eq(expected)
      query.pluck_as(id: Int64).map(&.first).should eq(expected)
    end

    it "groups timestamps according to the precision the adapter actually binds" do
      timestamp = Time.utc(2025, 1, 2)
      adjacent = Time.utc(2025, 1, 2, nanosecond: 1)
      ChunkedReadItem.create!(id: 6_i64, score: 60_i64, recorded_at: timestamp)
      plain = ChunkedReadItem.where(recorded_at: [timestamp, adjacent]).order(:id)
      expected = plain.ids
      expected.should eq([6_i64])
      query = plain.in_chunks(of: 1)
      query.ids.should eq(expected)
      query.select.map(&.id!).should eq(expected)
      query.count.should eq(1_i64)
      query.sum(:score).should eq(60_i64)
      query.pluck(:id).should eq(plain.pluck(:id))
      query.pluck_as(id: Int64).should eq(plain.pluck_as(id: Int64))
    end
  end

  describe "partition strategy" do
    it "orders by the stored score before after_find changes the model" do
      ChunkedReadItem.where(id: [1_i64, 2_i64, 3_i64]).update_all(label: "flip")
      plain = ChunkedReadItem.where(id: [3_i64, 1_i64, 2_i64]).order(:score).limit(2)
      query = plain.in_chunks(of: 1)
      rows = query.select
      rows.map(&.score).should eq([-10_i64, -20_i64])
      rows.map(&.id!).should eq(plain.select.map(&.id!))
      query.select(:id).select.map(&.id!).should eq(plain.ids)
      query.ids.should eq(plain.ids)
    end

    it "splits a numeric key list beyond the driver ceiling with a small string filter" do
      limit = ChunkedReadItem.adapter.bulk_bind_limit
      keys = Array(Int64).new(limit + 1, &.to_i64)
      query = ChunkedReadItem.where(id: keys).where(label: ["middle"]).order(:id)
      query.in_chunks(of: 1000).ids.should eq([2_i64, 3_i64])
    end

    it "applies grouped counts, HAVING and pagination once" do
      plain = ordered_items.reorder(:label).group(:label)
      window = plain.limit(1).offset(2)
      window.in_chunks(of: 2).count.should eq(window.count)
      window.in_chunks(of: 2).count.should eq({"middle" => 2_i64})
      filtered = plain.having("COUNT(*) > ?", 1_i64)
      filtered.in_chunks(of: 1).count.should eq(filtered.count)
      filtered.in_chunks(of: 1).count.should eq({"middle" => 2_i64})
    end

    it "keeps CTE binds before and outer filter binds after the partitions" do
      source = ChunkedReadItem.where(:score, :gt, 10_i64)
      plain = ChunkedReadItem.with(:ranked_rows, source).from(:ranked_rows)
        .where(id: [1_i64, 4_i64, 2_i64, 5_i64]).where(:score, :lt, 50_i64).order(:label)
      plain.ids.should eq([4_i64, 2_i64])
      query = plain.in_chunks(of: 2)
      query.ids.should eq(plain.ids)
      query.count.should eq(plain.count)
      query.select.map(&.id!).should eq(plain.ids)
    end

    {% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
      it "keeps a collated string primary key under implicit database ordering" do
        previous = Grant.settings.implicit_order
        ChunkedTextKey.adapter.open do |database|
          database.exec("CREATE TABLE chunked_text_keys (code TEXT COLLATE NOCASE PRIMARY KEY, sequence_number INTEGER)")
        end
        begin
          ChunkedTextKey.create!(code: "Z", sequence_number: 1_i64)
          ChunkedTextKey.create!(code: "a", sequence_number: 2_i64)
          Grant.settings.implicit_order = true
          plain = ChunkedTextKey.where(sequence_number: [1_i64, 2_i64]).limit(1)
          plain.ids.should eq(["Z"])
          plain.in_chunks(of: 1).ids.should eq(plain.ids)
        ensure
          Grant.settings.implicit_order = previous
          ChunkedTextKey.adapter.open { |database| database.exec("DROP TABLE chunked_text_keys") }
        end
      end

      it "preserves odd tails and surrounding binds across the SQLite expression depth boundary" do
        [999_u16, 1000_u16, 1001_u16].each do |size|
          keys = Array(Int64).new(size, &.to_i64)
          plain = ChunkedReadItem.where(:id, :gt, 1_i64).where(id: keys).where(:score, :lt, 50_i64).order(:label).order(:id)
          expected = plain.ids
          expected.should eq([4_i64, 2_i64, 3_i64])
          plain.in_chunks(of: 1).ids.should eq(expected)
        end
      end
    {% end %}
  end

  describe "#cache_version" do
    it "returns the cardinality of the requested page" do
      ordered_items.in_chunks(of: 2).limit(2).cache_version.should eq("2")
    end

    context "at the boundary of one remaining row" do
      it "counts the last row" do
        ordered_items.in_chunks(of: 2).offset(4).limit(2).cache_version.should eq("1")
      end
    end

    context "just past the boundary of the relation" do
      it "changes the memoized version when a new window is set" do
        query = ordered_items.in_chunks(of: 2).limit(1)
        query.cache_version.should eq("1")
        query.offset!(5)
        query.cache_version.should_not eq("1")
        query.cache_version.should eq("0")
      end
    end
  end

  describe "#unscope!" do
    it "removes the offset while retaining the original page on a sibling" do
      sibling = ordered_items.in_chunks(of: 2).limit(1).offset(1)
      sibling.dup.unscope!(:offset).ids.should eq([5_i64])
      sibling.ids.should eq([4_i64])
    end

    context "at the boundary of a read-only projection" do
      it "clears the restriction on just the requested relation" do
        query = ordered_items.in_chunks(of: 2).readonly
        query.dup.unscope!(:readonly).readonly?.should be_false
        query.readonly?.should be_true
      end
    end

    context "just past the boundary of supported options" do
      it "rejects unknown options" do
        expect_raises(ArgumentError, /unknown component/) { ordered_items.unscope!(:unknown) }
      end
    end
  end

  describe "#merge!" do
    it "adds a filter to each partition" do
      query = ordered_items.in_chunks(of: 2)
      query.merge!(ChunkedReadItem.where(label: "middle")).ids.should eq([3_i64, 2_i64])
    end

    context "at the boundary of a one-row page" do
      it "retains the merged limit" do
        query = ordered_items.in_chunks(of: 2)
        query.merge!(ChunkedReadItem.where(label: "middle").limit(1)).ids.should eq([3_i64])
      end
    end

    context "just past the boundary of the filtered rows" do
      it "keeps the merged offset" do
        query = ordered_items.in_chunks(of: 2)
        query.merge!(ChunkedReadItem.where(label: "middle").offset(2)).ids.should be_empty
      end
    end
  end

  describe "#or!" do
    it "applies the grouped alternative to the combined page" do
      query = ChunkedReadItem.where(id: [1_i64, 3_i64]).in_chunks(of: 1).order(:id)
      query.or!(&.where(label: "middle")).ids.should eq([1_i64, 2_i64, 3_i64])
    end

    context "at the boundary of an inclusive alternative" do
      it "matches the exact operand" do
        query = ChunkedReadItem.where(id: [1_i64, 2_i64]).in_chunks(of: 1).order(:id)
        query.or!(&.where(:score, :gteq, 50_i64)).ids.should eq([1_i64, 2_i64, 5_i64])
      end
    end

    context "just past the boundary of supported operators" do
      it "refuses an unknown operator" do
        expect_raises(ArgumentError, /Unsupported operator in OR clause/) do
          ordered_items.or!(&.where(:score, :unknown, 1_i64))
        end
      end
    end
  end

  describe "#not!" do
    it "applies a negated comparison in every partition" do
      query = ordered_items.in_chunks(of: 2)
      query.not!(&.where(label: "middle")).ids.should eq([5_i64, 4_i64, 1_i64])
    end

    context "at the boundary of an inclusive predicate" do
      it "excludes its exact operand" do
        query = ordered_items.in_chunks(of: 2)
        query.not!(&.where(:score, :lteq, 40_i64)).ids.should eq([5_i64])
      end
    end

    context "just past the boundary of supported operators" do
      it "refuses an unknown operator" do
        expect_raises(ArgumentError, /Unsupported operator in NOT clause/) do
          ordered_items.not!(&.where(:score, :unknown, 1_i64))
        end
      end
    end
  end
end

# Class-level callers share the same planned record reader.
describe Grant::Querying::ClassMethods do
  before_all { ChunkedReadItem.migrator.drop_and_create }

  before_each do
    ChunkedReadItem.clear
    ChunkedReadItem.create!(id: 1_i64, score: 10_i64, label: "single")
    ChunkedReadItem.create!(id: 2_i64, score: 20_i64, label: "last")
  end

  describe "#first!" do
    it "hydrates the first matching record" do
      ChunkedReadItem.first!("WHERE id = 1").score.should eq(10_i64)
    end

    context "at the boundary of the final key" do
      it "returns the stored value" do
        ChunkedReadItem.first!("WHERE id = 2").score.should eq(20_i64)
      end
    end

    context "just past the boundary of the stored keys" do
      it "reports a missing record" do
        expect_raises(Grant::RecordNotFound) { ChunkedReadItem.first!("WHERE id = 3") }
      end
    end
  end

  describe "#find!" do
    it "hydrates the first matching record" do
      ChunkedReadItem.find!(1_i64).score.should eq(10_i64)
    end

    context "at the boundary of the final key" do
      it "returns the stored value" do
        ChunkedReadItem.find!(2_i64).score.should eq(20_i64)
      end
    end

    context "just past the boundary of the stored keys" do
      it "reports a missing record" do
        expect_raises(Grant::RecordNotFound) { ChunkedReadItem.find!(3_i64) }
      end
    end
  end

  describe "#find_by!" do
    it "hydrates the first matching record" do
      ChunkedReadItem.find_by!(label: "single").score.should eq(10_i64)
    end

    context "at the boundary of the final key" do
      it "returns the stored value" do
        ChunkedReadItem.find_by!(label: "last").score.should eq(20_i64)
      end
    end

    context "just past the boundary of the stored keys" do
      it "reports a missing record" do
        expect_raises(Grant::RecordNotFound) { ChunkedReadItem.find_by!(label: "absent") }
      end
    end
  end

  describe "#sole" do
    it "hydrates the first matching record" do
      ChunkedReadItem.sole("WHERE id = 1").score.should eq(10_i64)
    end

    context "at the boundary of the final key" do
      it "returns the stored value" do
        ChunkedReadItem.sole("WHERE id = 2").score.should eq(20_i64)
      end
    end

    context "just past the boundary of the stored keys" do
      it "reports a missing record" do
        expect_raises(Grant::RecordNotFound) { ChunkedReadItem.sole("WHERE id = 3") }
      end
    end
  end
end
