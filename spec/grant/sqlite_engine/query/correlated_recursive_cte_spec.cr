require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# A recursive CTE that reads a row of the query around it runs again for
# each such row. Statements run on C SQLite 3.51.0 and on Grant's engine,
# whose results, change counters and stored rows are compared.
private THREE_ROWS = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)",
  "INSERT INTO t VALUES (3, 0, 1), (4, 0, 2), (5, 7, 3)",
]

private def matches_c(description : String, *statements : String) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-correlated-cte-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, THREE_ROWS + statements.to_a + ["SELECT * FROM t"]))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

describe "SQLite engine: a recursive CTE that reads an outer row" do
  describe "in a SELECT" do
    matches_c "reads it in the initial SELECT",
      "SELECT a, (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 7) SELECT group_concat(v) FROM q) FROM t"
    matches_c "reads it in the recursive SELECT",
      "SELECT a, (WITH RECURSIVE q(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM q WHERE v < t.a) SELECT max(v) FROM q) FROM t"
    matches_c "in IN and EXISTS",
      "SELECT a FROM t WHERE 4 IN (WITH RECURSIVE q(v) AS (SELECT t.a UNION SELECT v - 1 FROM q WHERE v > 4) SELECT v FROM q)",
      "SELECT a FROM t WHERE EXISTS (WITH RECURSIVE q(v) AS (SELECT t.a UNION SELECT v - 1 FROM q WHERE v > 4) SELECT v FROM q WHERE v = 3)"
    matches_c "inside a FROM subquery, another CTE and a second subquery",
      "SELECT a, (SELECT group_concat(w) FROM (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 6) SELECT v AS w FROM q)) FROM t",
      "SELECT a, (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 6), r(w) AS (SELECT v * 10 FROM q) SELECT group_concat(w) FROM r) FROM t",
      "SELECT a, (SELECT (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 6) SELECT count(*) FROM q)) FROM t"
    matches_c "at the boundary: rows of two queries around it",
      "SELECT a, (SELECT sum(x.c + (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < x.a) SELECT count(*) FROM q)) FROM t x) FROM t"
    matches_c "at the boundary: no outer row, computed once",
      "SELECT a, (WITH RECURSIVE q(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM q WHERE v < 3) SELECT group_concat(v) FROM q) FROM t"
    matches_c "just past the boundary: a name no query around it has",
      "SELECT a, (WITH RECURSIVE q(v) AS (SELECT t.missing UNION ALL SELECT v + 1 FROM q WHERE v < 3) SELECT group_concat(v) FROM q) FROM t"
  end

  describe "in a statement that writes" do
    matches_c "UPDATE stores each row's own result",
      "UPDATE t SET b = (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 7) SELECT group_concat(v) FROM q)"
    matches_c "DELETE removes the rows it matches",
      "DELETE FROM t WHERE (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 5) SELECT count(*) FROM q) = 2"
    matches_c "an upsert reads the existing and the refused row",
      "INSERT INTO t(b, c) VALUES (9, 2), (8, 1) ON CONFLICT(c) DO UPDATE SET b = (WITH RECURSIVE q(v) AS (SELECT excluded.b UNION ALL SELECT v + 1 FROM q WHERE v < 12) SELECT group_concat(v) FROM q)",
      "INSERT INTO t(b, c) VALUES (9, 2), (8, 1) ON CONFLICT(c) DO UPDATE SET b = (WITH RECURSIVE q(v) AS (SELECT t.a UNION ALL SELECT v + 1 FROM q WHERE v < 7) SELECT group_concat(v) FROM q)"
  end
end
