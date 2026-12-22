require "spec"
require "../../../../src/grant/sqlite_engine"

# How an upsert's `excluded` row is named and read, on the engine alone;
# upsert_excluded_differential_spec.cr compares the stored rows with C.
private alias Query = Grant::SQLiteEngine::Query
private alias Value = Grant::SQLiteEngine::Value

private def session_with(*list_of_statements : String) : Query::Session
  pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
  session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
  list_of_statements.each { |sql| rows(session, sql) }
  session
end

private def rows(session : Query::Session, sql : String) : Array(Array(Value))
  list_of_rows = [] of Array(Value)
  query = session.prepare(sql)
  while query.step
    list_of_rows << query.row.dup
  end
  list_of_rows
end

# The names of the columns *table* reads as reals through `excluded`.
private def list_of_reals(table : String) : Array(String)
  info = session_with(table).table("t") || raise "no table t"
  info.list_of_column_names.each_with_index.select { |_, index| info.excluded_reads_as_real?(index) }.map(&.first).to_a
end

describe Grant::SQLiteEngine::Query::TableInfo do
  describe "#excluded_reads_as_real?" do
    it "is true for a REAL column" do
      list_of_reals("CREATE TABLE t(id INTEGER PRIMARY KEY, r REAL, i INTEGER)").should eq(["r"])
    end

    context "at the boundary: a VIRTUAL column before or after the REAL one" do
      it "adds the column in the register C counts to" do
        list_of_reals("CREATE TABLE t(id INTEGER PRIMARY KEY, v AS (1), r REAL, i)").should eq(["r", "i"])
        list_of_reals("CREATE TABLE t(id INTEGER PRIMARY KEY, v AS (1), r REAL)").should eq(["v", "r"])
        list_of_reals("CREATE TABLE t(id INTEGER PRIMARY KEY, r REAL, v AS (1), i)").should eq(["r"])
      end

      it "adds none for a STORED column" do
        list_of_reals("CREATE TABLE t(id INTEGER PRIMARY KEY, v AS (1) STORED, r REAL, i)").should eq(["r"])
      end
    end

    context "just past the boundary: a position after the last column" do
      it "raises" do
        info = session_with("CREATE TABLE t(a REAL)").table("t") || raise "no table t"
        info.excluded_reads_as_real?(0).should be_true
        expect_raises(IndexError) { info.excluded_reads_as_real?(1) }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ExcludedColumnExpr do
  describe "#evaluate" do
    it "reads the refused row's column and rowid" do
      session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)",
        "INSERT INTO t VALUES (8, 'new', 1) ON CONFLICT(c) DO UPDATE SET b = excluded.b || excluded.a")
      rows(session, "SELECT * FROM t").should eq([[3_i64, "new8", 1_i64]])
    end

    context "at the boundary: rows refused one after another" do
      it "reads each row's own rowid, given or assigned" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, '', 1)",
          "INSERT INTO t(a, c) VALUES (8, 1), (NULL, 1), (9, 1) ON CONFLICT(c) DO UPDATE SET b = b || excluded.a")
        rows(session, "SELECT b FROM t").should eq([["849"]])
      end
    end

    context "just past the boundary: a WITHOUT ROWID table" do
      it "has no rowid to read" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b) WITHOUT ROWID", "INSERT INTO t VALUES (3, 0)")
        expect_raises(Grant::SQLiteEngine::SQLError, "no such column: excluded.rowid") do
          rows(session, "INSERT INTO t VALUES (3, 1) ON CONFLICT(a) DO UPDATE SET b = excluded.rowid")
        end
        rows(session, "SELECT * FROM t").should eq([[3_i64, 0_i64]])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpsertClause do
  describe "#program" do
    it "names the refused row only as excluded" do
      session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)",
        "INSERT INTO t VALUES (8, 9, 1) ON CONFLICT(c) DO UPDATE SET b = rowid || a || oid || b || excluded.b")
      rows(session, "SELECT b FROM t").should eq([["33309"]])
    end

    context "at the boundary: a target that is itself named excluded" do
      it "reads the existing row" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)",
          "INSERT INTO t AS Excluded(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a || a")
        rows(session, "SELECT b FROM t").should eq([["33"]])
      end
    end

    context "just past the boundary: a schema before excluded" do
      it "raises" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)")
        expect_raises(Grant::SQLiteEngine::SQLError, "no such column: main.excluded.a") do
          rows(session, "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = main.excluded.a")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Compiler::CorePlan do
  describe "#list_of_subquery_names" do
    it "names a subquery's excluded column after the column" do
      session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)",
        "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT s.a FROM (SELECT excluded.a) AS s)")
      rows(session, "SELECT b FROM t").should eq([[8_i64]])
    end

    context "at the boundary: an alias" do
      it "takes the alias instead" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)",
          "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT s.z FROM (SELECT excluded.a AS z) AS s)")
        rows(session, "SELECT b FROM t").should eq([[8_i64]])
      end
    end

    context "just past the boundary: the column's name once an alias hides it" do
      it "raises" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)")
        expect_raises(Grant::SQLiteEngine::SQLError, "no such column: s.a") do
          rows(session, "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT s.a FROM (SELECT excluded.a AS z) AS s)")
        end
      end
    end
  end
end

describe "SQLite engine: a REPLACE of the rowid" do
  it "computes index keys from converted values before it deletes the row" do
    session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b INTEGER)", "CREATE INDEX t_abs ON t(abs(b))",
      "INSERT INTO t VALUES (1, 5)", "BEGIN")
    expect_raises(Grant::SQLiteEngine::SQLError, "integer overflow") do
      rows(session, "INSERT OR REPLACE INTO t VALUES (1, '-9223372036854775808')")
    end
    rows(session, "COMMIT")
    rows(session, "SELECT * FROM t").should eq([[1_i64, 5_i64]])
  end
end

describe Grant::SQLiteEngine::Query::RowProgram do
  describe ".new" do
    it "takes an aggregate over the refused row as its subquery's own" do
      session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)", "CREATE TABLE u(x)", "INSERT INTO u VALUES (1), (2)",
        "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(excluded.a) FROM u)")
      rows(session, "SELECT b FROM t").should eq([[16]])
    end

    context "at the boundary: a subquery without a FROM" do
      it "aggregates its one row" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)",
          "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(excluded.a))")
        rows(session, "SELECT b FROM t").should eq([[8]])
      end
    end

    context "just past the boundary: an aggregate of the DO UPDATE itself" do
      it "raises" do
        session = session_with("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)")
        expect_raises(Grant::SQLiteEngine::SQLError, "misuse of aggregate function sum()") do
          rows(session, "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = sum(excluded.a)")
        end
      end
    end
  end
end
