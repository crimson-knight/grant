require "spec"
require "../../../../src/grant/sqlite_engine"

# What the constraint checks of REPLACE and upsert ask before they run (#352),
# on the engine alone; replace_recheck_differential_spec.cr compares their
# results with C.
private alias Query = Grant::SQLiteEngine::Query

private def session_with(table : String) : Query::Session
  pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
  session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
  query = session.prepare(table)
  while query.step
  end
  session
end

private def table_of(session : Query::Session) : Query::WriteTable
  session.write_table("t") || raise "no table t"
end

# Whether, for the ON CONFLICT clauses *upserts*, the rowid is checked after
# the index of each clause.
private def rowid_follows(upserts : String) : Array(Bool)
  session = session_with("CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)")
  table = table_of(session)
  statement = Grant::SQLiteEngine::SQL::Parser.parse("INSERT INTO t VALUES (1, 2, 3) #{upserts}").as?(Grant::SQLiteEngine::SQL::Insert)
  plan = Query::UpsertPlan.compile(session, table, statement.try(&.upserts) || raise("no INSERT"), "t") || raise "no upsert"
  plan.list_of_clauses.map { |clause| plan.rowid_follows?(clause) }
end

describe Grant::SQLiteEngine::Query::UpsertPlan do
  describe "#rowid_follows?" do
    it "is true for the last clause" do
      rowid_follows("ON CONFLICT(a) DO NOTHING").should eq([true])
    end

    context "at the boundary: the clause that comes next" do
      it "is true when it takes the rowid" do
        rowid_follows("ON CONFLICT(a) DO NOTHING ON CONFLICT(id) DO NOTHING ON CONFLICT(b) DO NOTHING").should eq([true, false, true])
      end

      it "is true when it has no target" do
        rowid_follows("ON CONFLICT(a) DO NOTHING ON CONFLICT DO NOTHING").should eq([true, true])
      end

      it "is passed over when it repeats a target" do
        rowid_follows("ON CONFLICT(a) DO NOTHING ON CONFLICT(a) DO NOTHING").should eq([true, true])
        rowid_follows("ON CONFLICT(a) DO NOTHING ON CONFLICT(a) DO NOTHING ON CONFLICT(b) DO NOTHING").should eq([false, false, true])
      end
    end

    context "just past the boundary: a clause for another index comes next" do
      it "is false" do
        rowid_follows("ON CONFLICT(a) DO NOTHING ON CONFLICT(b) DO NOTHING").first.should be_false
      end
    end
  end
end

# Whether each CHECK of the table reads a column an UPDATE of the columns
# *list_of_assigned* (-1: the rowid) changes.
private def checks_that_read(list_of_assigned : Array(Int32)) : Array(Bool)
  session = session_with("CREATE TABLE t(id INTEGER PRIMARY KEY, a CHECK (a > 0), b CHECK (id > 0), g AS (a + 1) CHECK (g > 0), h CHECK (1 = 1))")
  table = table_of(session)
  changes = Query::UpdateChanges.new(session, table, list_of_assigned)
  table.list_of_checks.map { |check| table.reads_a_changed_column?(session, check.expression, changes) }
end

describe Grant::SQLiteEngine::Query::WriteTable do
  describe "#reads_a_changed_column?" do
    it "is true for a changed column, and for a generated column that reads it" do
      checks_that_read([1]).should eq([true, false, true, false])
      checks_that_read([0, 1]).should eq([true, true, true, false])
    end

    context "at the boundary: the rowid" do
      it "is true by its alias and by its own name" do
        checks_that_read([0]).should eq([false, true, false, false])
        checks_that_read([-1]).should eq([false, true, false, false])
      end
    end

    context "just past the boundary: a column no CHECK reads" do
      it "is false for every CHECK" do
        checks_that_read([2]).any?.should be_false
      end
    end
  end
end

# The clause that ran for a row that conflicts with keys two clauses take:
# upsert5-1.1.203, 204 and 212 and upsert5-1.4.203, 204 and 212 of SQLite's
# own tests (test/upsert5.test of 3.51.0, SHA3-256
# 9953b180d02d1369cdbb6c73c900834e5fef8cb78e98e07511c8762ec21cc176; the archive
# is named in replace_sqlite_suite_spec.cr), with the results the file gives.
module UpsertClauseOrder
  TABLES = {
    "1" => "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE, d UNIQUE, e UNIQUE)",
    "4" => "CREATE TABLE t(e UNIQUE, d UNIQUE, c UNIQUE, a INTEGER PRIMARY KEY, b)",
  }

  # The case, its new row and the order of its clauses.
  CASES = [
    {"203", "1, NULL, 93, 94, 5", "cade"},
    {"204", "1, NULL, 93, 4, 95", "cade"},
    {"212", "1, NULL, 93, 94, 5", "cdae"},
  ]

  def self.row_after(table : String, row : String, order : String) : Array(Grant::SQLiteEngine::Value)
    session = session_with(table)
    clauses = order.chars.map { |key| "ON CONFLICT(#{key}) DO UPDATE SET b = '#{key}'" }.join(' ')
    session.prepare("INSERT INTO t(a, b, c, d, e) VALUES (1, 2, 3, 4, 5)").step
    session.prepare("INSERT INTO t(a, b, c, d, e) VALUES (#{row}) #{clauses}").step
    query = session.prepare("SELECT a, b, c, d, e FROM t")
    query.step
    query.row.dup
  end
end

describe "An upsert whose row conflicts with keys of two clauses" do
  UpsertClauseOrder::TABLES.each do |number, table|
    UpsertClauseOrder::CASES.each do |name, row, order|
      it "runs the clause C runs, the rowid's (upsert5-1.#{number}.#{name})" do
        UpsertClauseOrder.row_after(table, row, order).should eq([1, "a", 3, 4, 5])
      end
    end
  end
end
