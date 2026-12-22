require "spec"
require "../../../../src/grant/sqlite_engine"

# The row checks of PRAGMA integrity_check on tables the engine built and one
# entry or value changed under it. integrity_check_differential_spec.cr
# compares the same checks with C SQLite.
module IntegrityRowCheckFixture
  alias Engine = Grant::SQLiteEngine

  def self.table(*list_of_statements : String) : {Engine::Query::Session, Engine::Query::WriteTable}
    pager = Engine::Pager.open_read_write(Engine::MemoryFileSystem.new, ":memory:")
    session = Engine::Query::Session.new(Engine::Database.new(pager))
    list_of_statements.each { |sql| execute(session, sql) }
    {session, session.write_table("t") || raise "no table t"}
  end

  def self.execute(session : Engine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # Takes the index entry of *row* out and leaves the row.
  def self.lose_entry(session : Engine::Query::Session, table : Engine::Query::WriteTable, row : Array(Engine::Value), rowid : Int64) : Nil
    execute(session, "BEGIN IMMEDIATE")
    run = Engine::Query::WriteRun.new(session, [] of Engine::Value)
    table.database.remove_index_entries(table.layout, run.index_entries(table, row, rowid))
  end

  def self.problems(session : Engine::Query::Session, table : Engine::Query::WriteTable, quick : Bool = false) : Array(String)
    check = Engine::Query::IntegrityRowCheck.new(session, table, quick, [] of String)
    check.check
    check.list_of_problems
  end

  def self.sound?(session : Engine::Query::Session, table : Engine::Query::WriteTable, quick : Bool = false) : Bool
    problems(session, table, quick).empty?
  end
end

describe Grant::SQLiteEngine::Query::IntegrityRowCheck do
  describe "#compile" do
    checks = ->(condition : String) do
      session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(a CHECK (#{condition}))")
      Grant::SQLiteEngine::Query::IntegrityRowCheck.new(session, table, false, [] of String)
    end

    it "passes a CHECK whose functions exist" do
      checks.call("abs(a) > 0").compile.should be_nil
    end

    context "at the boundary: a table without a CHECK" do
      it "passes" do
        session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(a)")
        Grant::SQLiteEngine::Query::IntegrityRowCheck.new(session, table, false, [] of String).compile.should be_nil
      end
    end

    context "just past the boundary: a function that is not there, in a table without a row" do
      it "raises C's message" do
        expect_raises(Grant::SQLiteEngine::SQLError, "unknown function: nosuch()") { checks.call("nosuch(a)").compile }
      end
    end
  end

  describe "#check" do
    it "finds nothing in a sound table" do
      session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(a UNIQUE, b NOT NULL CHECK (b > 0))", "INSERT INTO t VALUES (1, 1), (NULL, 2), (NULL, 3)")
      IntegrityRowCheckFixture.problems(session, table).should be_empty
    end

    context "at the boundary: a table without a row, and one whose index lost no entry" do
      it "finds nothing" do
        session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(a UNIQUE)")
        IntegrityRowCheckFixture.sound?(session, table).should be_true
        IntegrityRowCheckFixture.execute(session, "INSERT INTO t VALUES (1)")
        IntegrityRowCheckFixture.sound?(session, table).should be_true
      end
    end

    context "just past the boundary: the index lost the entry of the only row" do
      it "names the row and the count, and quick_check only the count" do
        session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(a UNIQUE)", "INSERT INTO t VALUES (1)")
        IntegrityRowCheckFixture.lose_entry(session, table, [1_i64] of Grant::SQLiteEngine::Value, 1_i64)
        IntegrityRowCheckFixture.sound?(session, table).should be_false
        IntegrityRowCheckFixture.problems(session, table).should eq(["row 1 missing from index sqlite_autoindex_t_1", "wrong # of entries in index sqlite_autoindex_t_1"])
        IntegrityRowCheckFixture.problems(session, table, quick: true).should eq(["wrong # of entries in index sqlite_autoindex_t_1"])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#compile_checks" do
    compile = ->(columns : String) do
      session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(#{columns})")
      Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value).compile_checks(table)
    end

    it "passes CHECKs that compile" do
      compile.call("a CHECK (a > 0), b CHECK (length(b) < 4)").should be_nil
    end

    context "at the boundary: a table without a CHECK" do
      it "passes" do
        compile.call("a").should be_nil
      end
    end

    context "just past the boundary: the last of two CHECKs calls a function that is not there" do
      it "raises" do
        expect_raises(Grant::SQLiteEngine::SQLError, "nosuch") { compile.call("a CHECK (a > 0), b CHECK (nosuch(b))") }
      end
    end
  end

  describe "#refused_by_a_check?" do
    session, table = IntegrityRowCheckFixture.table("CREATE TABLE t(a CHECK (a > 0), b CHECK (b < 10))")
    refused = ->(a : Grant::SQLiteEngine::Value, b : Grant::SQLiteEngine::Value) do
      run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
      run.refused_by_a_check?(table, [a, b] of Grant::SQLiteEngine::Value, 1_i64)
    end

    it "passes a row every CHECK holds for" do
      refused.call(5_i64, 5_i64).should be_false
    end

    context "at the boundary: the smallest and largest values the CHECKs hold for, and NULL" do
      it "passes" do
        refused.call(1_i64, 9_i64).should be_false
        refused.call(nil, nil).should be_false
      end
    end

    context "just past the boundary: the next value of either column" do
      it "refuses the row, so the expectation that it passes fails" do
        expect_raises(Spec::AssertionFailed) { refused.call(0_i64, 9_i64).should be_false }
        refused.call(1_i64, 10_i64).should be_true
      end
    end
  end
end
