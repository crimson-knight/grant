require "spec"
require "../../../../src/grant/sqlite_engine"

# Whether an UPDATE's rows are surely written in C's order.
# update_current_row_differential_spec.cr compares the values with C.
private module VisitingOrderFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  ROWID_TABLE   = "CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x)"
  WITHOUT_ROWID = "CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x) WITHOUT ROWID"

  # The answer for `UPDATE t SET v = 1` *rest*, with an index on *index*.
  def self.certain?(index : String?, rest : String = "", *, table_sql : String = ROWID_TABLE, set : String = "v = id + 1") : Bool
    list = [table_sql]
    list << "CREATE INDEX ti ON t(#{index}" if index
    order("UPDATE t SET #{set} #{rest}", list) do |session, table, statement|
      Query::UpdateVisitingOrder.certain?(session, table, statement, Query::ConflictAction::Default, changed(table, statement))
    end
  end

  # Only the scan's part of the answer.
  def self.scan_certain?(sql : String, index : String) : Bool
    order(sql, [ROWID_TABLE, "CREATE INDEX ti ON t(#{index}"]) do |_, table, statement|
      Query::UpdateVisitingOrder.new(table, statement, changed(table, statement)).scan_certain?
    end
  end

  private def self.changed(table : Query::WriteTable, statement : SQL::Update) : Array(Int32)
    statement.assignments.flat_map(&.columns).compact_map { |name| table.table_info.column_index(name.value) }
  end

  private def self.order(sql : String, list_of_schema : Array(String), & : Query::Session, Query::WriteTable, SQL::Update -> Bool) : Bool
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_schema.each { |statement| session.prepare(statement).step }
    statement = SQL::Parser.parse(sql)
    table = session.write_table("t")
    raise "expected UPDATE: #{sql}" unless statement.is_a?(SQL::Update) && table
    yield session, table, statement
  ensure
    session.database.close if session
  end
end

private alias Fixture = VisitingOrderFixture

describe Grant::SQLiteEngine::Query::UpdateVisitingOrder do
  describe ".certain?" do
    it "is certain where no index is of use, or C sorts the keys first" do
      Fixture.certain?(nil).should be_true
      Fixture.certain?("w)", "WHERE id > 2").should be_true
      Fixture.certain?("w DESC)", "WHERE w > 0 AND id IN (SELECT 1)").should be_true
      Fixture.certain?("v DESC)", "WHERE v > 0").should be_true
    end

    context "at the boundary: one index answers the whole WHERE" do
      it "is certain for one ascending range" do
        ["w = 1", "w > 0", "2 >= w", "w BETWEEN 1 AND 3", "w > 1 AND w < ?", "w > -1", "w > 0 AND x = 1", "w > abs(1)"].each do |where|
          Fixture.certain?("w)", "WHERE #{where}").should be_true, where
        end
      end
    end

    context "at the boundary: an index C cannot search or use" do
      it "is certain, because C reads the table" do
        Fixture.certain?("x, w)", "WHERE w > 0").should be_true
        Fixture.certain?("w) WHERE x > 2").should be_true
        Fixture.certain?("w) WHERE x > 2", "WHERE w > 0").should be_true
        Fixture.certain?("w) WHERE x > 2", table_sql: Fixture::WITHOUT_ROWID).should be_true
        Fixture.certain?("w)", "WHERE id > 2 AND x = 1", table_sql: Fixture::WITHOUT_ROWID).should be_true
      end
    end

    context "just past the boundary: C's planner may visit the rows another way" do
      it "is not certain" do
        ["w IN (5, 1)", "w = 3 OR w = 1", "w IS NOT NULL", "w > 0 AND id > 1", "w > 0 AND rowid > 1", "w > x", "w > NULL"].each do |where|
          Fixture.certain?("w)", "WHERE #{where}").should be_false, where
        end
        Fixture.certain?("w DESC)", "WHERE w > 0").should be_false
        Fixture.certain?("w COLLATE NOCASE)", "WHERE w > 0").should be_false
        Fixture.certain?("w) WHERE x > 2", "WHERE w > 0 AND x > 2").should be_false
        Fixture.certain?("w)", table_sql: Fixture::WITHOUT_ROWID).should be_false
      end
    end
  end

  describe ".new" do
    it "knows the table by its own name" do
      Fixture.scan_certain?("UPDATE t SET v = 1 WHERE t.w > 0", "w)").should be_true
    end

    context "at the boundary: an alias" do
      it "takes the alias for the table" do
        Fixture.scan_certain?("UPDATE t AS a SET v = 1 WHERE a.w > 0", "w)").should be_true
      end
    end

    context "just past the boundary: the name an alias hides" do
      it "does not take it for the table's column" do
        Fixture.scan_certain?("UPDATE t AS a SET v = 1 WHERE t.w > 0", "w)").should be_false
      end
    end
  end

  describe "#scan_certain?" do
    it "is certain with NOT INDEXED, which leaves the table alone to scan" do
      Fixture.scan_certain?("UPDATE t NOT INDEXED SET v = 1 WHERE w IN (5, 1)", "w)").should be_true
    end

    context "at the boundary: an index that holds every column read" do
      it "is certain, because C reads the table for an UPDATE without WHERE" do
        Fixture.scan_certain?("UPDATE t SET v = id + 1", "w, x)").should be_true
        Fixture.scan_certain?("UPDATE t SET v = w + 1", "w, x)").should be_true
      end
    end

    context "at the boundary: a unique index declared ON CONFLICT REPLACE" do
      it "makes C sort the keys only when the UPDATE changes it" do
        table = "CREATE TABLE t (id INTEGER PRIMARY KEY, v, w UNIQUE ON CONFLICT REPLACE, x)"
        Fixture.certain?(nil, "WHERE w IN (5, 1)", table_sql: table, set: "w = v").should be_true
        Fixture.certain?(nil, "WHERE w IN (5, 1)", table_sql: table).should be_false
      end
    end

    context "just past the boundary: a partial index, or a named one" do
      it "is not certain" do
        Fixture.scan_certain?("UPDATE t SET v = id + 1 WHERE x > 2", "w) WHERE x > 2").should be_false
        Fixture.scan_certain?("UPDATE t INDEXED BY ti SET v = 1 WHERE w > 0", "w)").should be_false
      end
    end
  end
end
