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
  table = table_of(session_with("CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)"))
  statement = Grant::SQLiteEngine::SQL::Parser.parse("INSERT INTO t VALUES (1, 2, 3) #{upserts}").as?(Grant::SQLiteEngine::SQL::Insert)
  plan = Query::UpsertPlan.compile(table, statement.try(&.upserts) || raise("no INSERT"), "t") || raise "no upsert"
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
