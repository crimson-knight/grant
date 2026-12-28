require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# Only LIMIT and OFFSET hide outer names in resolveSelectStep.
# Results, errors and stored rows are
# compared. upsert_excluded_differential_spec.cr has the upserts.
private TABLES = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1), (4, 0, 2)",
  "CREATE TABLE u(x INTEGER PRIMARY KEY)", "INSERT INTO u VALUES (3), (8), (9)",
]

private def matches_c(description : String, *statements : String) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-outer-names-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, TABLES + statements.to_a + ["SELECT * FROM t"]))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

describe "SQLite engine: an outer row's name in a subquery" do
  {"ORDER BY" => "ORDER BY %s * x DESC LIMIT 1", "a later ORDER BY term" => "ORDER BY x, %s LIMIT 1", "GROUP BY" => "GROUP BY %s",
   "LIMIT" => "LIMIT %s", "OFFSET" => "LIMIT 1 OFFSET %s - 3", "a subquery inside ORDER BY" => "ORDER BY (SELECT %s) LIMIT 1",
  }.each do |place, clause|
    result = place.in?("LIMIT", "OFFSET") ? "is refused" : "resolves"
    matches_c "#{result} in #{place}", "SELECT (SELECT x FROM u #{clause % "t.a"}) FROM t", "SELECT (SELECT x FROM u #{clause % "c"}) FROM t",
      "UPDATE t SET b = (SELECT x FROM u #{clause % "t.a"})"
  end
  matches_c "is refused in a compound's LIMIT and a recursive CTE's", "SELECT (SELECT x FROM u UNION ALL SELECT 1 LIMIT t.a) FROM t",
    "SELECT (WITH RECURSIVE q(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM q LIMIT t.a) SELECT max(v) FROM q) FROM t"

  describe "at the boundary: the same clauses" do
    matches_c "read the subquery's own names, positions and aliases", "SELECT (SELECT t.a * x AS k FROM u ORDER BY k DESC LIMIT 1) FROM t",
      "SELECT (SELECT t.a * x AS k FROM u ORDER BY k + 0 DESC LIMIT 1) FROM t", "SELECT (SELECT t.a * x FROM u ORDER BY 1 DESC LIMIT 1) FROM t",
      "SELECT (SELECT sum(x) + t.a AS k FROM u GROUP BY x > 3) FROM t", "SELECT (SELECT sum(x) FROM u GROUP BY x > 3 ORDER BY sum(x) DESC LIMIT 1 + 1) FROM t",
      "SELECT (SELECT t.a AS k FROM u GROUP BY k) FROM t", "SELECT (SELECT t.a FROM u GROUP BY 1) FROM t"
    matches_c "leave the outer row to WHERE, HAVING and the list", "SELECT (SELECT max(x) + t.a FROM u WHERE x > t.a GROUP BY x > 8 HAVING max(x) > t.a ORDER BY 1 LIMIT 1) FROM t",
      "SELECT (SELECT x FROM (SELECT x FROM u WHERE x > t.a ORDER BY x DESC LIMIT 1)) FROM t"
    matches_c "read NEW and OLD in a trigger", "CREATE TRIGGER t_update AFTER UPDATE OF c ON t BEGIN UPDATE t SET b = (SELECT x FROM u ORDER BY x = new.a, x LIMIT 1 OFFSET old.a - 3) WHERE a = new.a; END",
      "UPDATE t SET c = c + 10"
  end
end
