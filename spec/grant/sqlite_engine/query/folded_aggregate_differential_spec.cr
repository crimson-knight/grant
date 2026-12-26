require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# An aggregate over the written row in a subquery there: C SQLite 3.51.0
# refuses it, unless folding a FROM subquery or view moves it into an
# aggregate query, which computes it for each written row (#390). Results,
# errors, change counts and stored rows are compared.
private TABLES = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1), (4, 0, 2), (5, 7, 3)",
  "CREATE TABLE u(x INTEGER PRIMARY KEY, y TEXT)", "INSERT INTO u VALUES (3, '8'), (8, '3'), (9, '8')",
  "CREATE VIEW v1 AS SELECT x AS s, y FROM u", "CREATE VIEW v2 AS SELECT s, y FROM v1 WHERE s > 3", "CREATE VIEW va AS SELECT sum(x) AS s, y FROM u GROUP BY y",
]

private def matches_c(description : String, statements : Enumerable(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-folded-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, TABLES + statements.to_a + ["SELECT * FROM t"]))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

# *queries* as the scalar subquery of an UPDATE's SET list, with the rows it leaves.
private def updates_match_c(description : String, *queries : String) : Nil
  matches_c description, queries.to_a.flat_map { |query| ["UPDATE t SET b = (#{query})", "SELECT b FROM t", "UPDATE t SET b = 0"] }
end

# *queries* as the value of a one-row UPDATE, an upsert and an UPDATE of every row.
private def each_write_matches_c(description : String, *queries : String) : Nil
  matches_c description, queries.to_a.flat_map { |query|
    ["UPDATE t SET b = (#{query}) WHERE a = 4", "SELECT * FROM t", "UPDATE t SET b = 0",
     "INSERT INTO t(a, c) VALUES (9, 2) ON CONFLICT(c) DO UPDATE SET b = (#{query})", "SELECT * FROM t",
     "UPDATE t SET b = (#{query})", "SELECT * FROM t", "UPDATE t SET b = 0"]
  }
end

# *queries* refused as the value of a one-row UPDATE and an UPDATE of every row
# (a refused upsert resets changes() here: #452).
private def each_update_matches_c(description : String, *queries : String) : Nil
  matches_c description, queries.to_a.flat_map { |query| ["UPDATE t SET b = (#{query}) WHERE a = 4", "UPDATE t SET b = (#{query})", "SELECT * FROM t"] }
end

describe "SQLite engine: an aggregate over the written row under a FROM subquery" do
  {"count(t.a) FROM v1 GROUP BY s", "count(t.a) FROM (SELECT x FROM u) GROUP BY x", "sum(t.a) FROM v1 GROUP BY y ORDER BY y"}.each do |query|
    value = "(SELECT #{query})"
    matches_c "stores each row's own value of #{query} in every write", [
      "UPDATE t SET b = #{value} WHERE a = 4", "SELECT * FROM t", "UPDATE t SET b = #{value}", "SELECT * FROM t", "UPDATE t SET (b, c) = (#{value} + 1, a + 10)", "SELECT * FROM t",
      "UPDATE OR REPLACE t SET b = #{value}", "INSERT INTO t(a, c) VALUES (8, 13), (9, 14), (10, 15) ON CONFLICT(c) DO UPDATE SET b = #{value} * 2", "SELECT * FROM t",
      "CREATE TABLE log(a, b)", "CREATE TRIGGER g AFTER UPDATE ON t BEGIN INSERT INTO log VALUES (new.a, new.b); END", "UPDATE t SET b = #{value}",
      "INSERT INTO t(a, c) VALUES (8, 13), (9, 14) ON CONFLICT(c) DO UPDATE SET b = #{value} * 3", "SELECT * FROM log", "SELECT a FROM t WHERE #{value} = a", "SELECT a, #{value} FROM t",
    ]
    matches_c "stores each row's own value of #{query} with a foreign key", ["PRAGMA foreign_keys = ON", "CREATE TABLE ch(p REFERENCES t(a) ON UPDATE CASCADE)", "INSERT INTO ch VALUES (3), (4)",
                                                                             "UPDATE t SET b = #{value}", "SELECT * FROM t", "UPDATE t SET b = #{value} + 1 WHERE a = 4", "UPDATE t SET a = a + #{value} * 100", "SELECT * FROM ch"]
  end
  updates_match_c "is computed through nested folds, joins, a CTE and the query's own aggregates", "SELECT sum(t.a) FROM v2 GROUP BY y", "SELECT sum(t.a) FROM v1, u GROUP BY u.y",
    "SELECT sum(t.a) FROM u LEFT JOIN v1 ON s = x GROUP BY u.y", "WITH w AS (SELECT x FROM u) SELECT sum(t.a) FROM w", "WITH w AS (SELECT x FROM u) SELECT sum(t.a) FROM w GROUP BY x",
    "SELECT sum(t.a) + count(*) FROM v1", "SELECT sum(t.a + 1) || max(s) FROM v1 WHERE s > 3", "SELECT count(*) FROM v1 GROUP BY y HAVING sum(t.a) > 6",
    "SELECT y FROM v1 GROUP BY y ORDER BY sum(t.a), y", "SELECT sum(t.a) FROM (SELECT x FROM u ORDER BY y) GROUP BY x ORDER BY x", "SELECT sum(DISTINCT t.a) FROM v1 GROUP BY y",
    "SELECT (SELECT sum(t.a) FROM v1 GROUP BY y) FROM u", "SELECT group_concat(t.a) FROM v1 GROUP BY y",
    "SELECT n FROM v1 JOIN (SELECT count(t.a) AS n FROM v1 GROUP BY s)", "SELECT n FROM (SELECT sum(t.a) AS n FROM v1 GROUP BY s), v2",
    "SELECT EXISTS(SELECT count(t.a) FROM u UNION ALL SELECT 1) FROM v1", "SELECT EXISTS(SELECT count(t.a) FROM u) FROM v1 GROUP BY s"

  updates_match_c "at the boundary: stays refused where nothing is folded", "SELECT count(t.a) FROM u GROUP BY x", "SELECT count(t.a) FROM u", "SELECT count(t.a) FROM v1",
    "SELECT count(t.a) FROM va GROUP BY s", "SELECT count(t.a) FROM (SELECT DISTINCT y FROM u) GROUP BY y", "SELECT count(t.a) FROM (SELECT x FROM u LIMIT 2) GROUP BY x",
    "SELECT count(t.a) FROM (SELECT x FROM u ORDER BY y) GROUP BY x", "SELECT count(t.a) FROM (SELECT 1 AS x) GROUP BY x", "SELECT count(t.a) FROM (SELECT x FROM u UNION ALL SELECT 1) GROUP BY x",
    "WITH w AS MATERIALIZED (SELECT x FROM u) SELECT count(t.a) FROM w GROUP BY x", "WITH RECURSIVE w(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM w LIMIT 3) SELECT count(t.a) FROM w GROUP BY x",
    "SELECT count(t.a) FROM u LEFT JOIN (SELECT a.x FROM u AS a, u AS b) AS j ON j.x = u.x GROUP BY u.x", "SELECT 1 FROM v1 WHERE count(t.a) GROUP BY s",
    "SELECT count(count(t.a)) FROM v1 GROUP BY s", "SELECT n FROM (SELECT count(t.a) AS n FROM v1 GROUP BY s) GROUP BY n", "SELECT 1 FROM v1 GROUP BY EXISTS(SELECT count(s) FROM u)", "SELECT n FROM u JOIN (SELECT count(t.a) AS n FROM v1 GROUP BY s)", "SELECT total(s) + count(t.a) FROM (SELECT x AS s FROM u ORDER BY x) GROUP BY s ORDER BY s",
    "SELECT sum(s) + count(t.a) FROM (SELECT x AS s FROM u ORDER BY x), u"
  updates_match_c "keeps a subquery's ORDER BY only for its reader's own order-sensitive aggregate", "SELECT max(s) + count(t.a) FROM (SELECT x AS s FROM u ORDER BY x), u",
    "SELECT sum(t.a) FROM (SELECT x AS s FROM u ORDER BY x), u GROUP BY s"
end

describe "SQLite engine: an aggregate over the written row read over a subquery with another" do
  each_write_matches_c "is computed when the subquery's aggregate is over the written row too",
    "SELECT count(t.a) FROM (SELECT count(t.b) AS k, x FROM u) GROUP BY x", "SELECT count(t.a) FROM (SELECT sum(b) AS k, x FROM u) GROUP BY x",
    "SELECT sum(t.a) FROM (SELECT count((SELECT t.b)) AS k, x FROM u) GROUP BY x", "SELECT sum(t.a) FROM (SELECT count(b) AS k, s FROM v1) GROUP BY s",
    "SELECT count(t.a) FROM (SELECT sum(t.b) AS k, x FROM (SELECT count(t.c) AS j, x FROM u)) GROUP BY x", "SELECT sum(t.a) FROM (SELECT max(t.c) AS k, * FROM (SELECT * FROM u)) GROUP BY x",
    "SELECT sum(t.a) FROM (WITH w(z) AS (SELECT x FROM u) SELECT count(t.b) AS k, z FROM w) GROUP BY z"
  each_write_matches_c "is computed when a later aggregate makes the query between an aggregate one",
    "SELECT (SELECT sum(t.a) + max(v1.s) FROM u) FROM v1", "SELECT (SELECT sum(t.a) FROM u) + max(v1.s) FROM v1", "SELECT (SELECT 1 FROM u GROUP BY y HAVING sum(t.a) < max(v1.s)) FROM v1",
    "SELECT EXISTS(SELECT count(u.x) FROM u WHERE sum(t.a) < max(v1.s) GROUP BY u.y) FROM v1", "SELECT (SELECT sum(t.a) FROM u) || EXISTS(SELECT max(v1.s) FROM u) FROM v1"
  each_update_matches_c "at the boundary: stays refused when the aggregate is the subquery's own",
    "SELECT count(t.a) FROM (SELECT count(x) AS k, x FROM u) GROUP BY x", "SELECT count(t.a) FROM (SELECT count(*) AS k, x FROM u) GROUP BY x",
    "SELECT count(t.a) FROM (SELECT count(rowid) AS k, x FROM u) GROUP BY x", "SELECT count(t.a) FROM (SELECT count(oid) AS k, x FROM u) GROUP BY x", "SELECT count(t.a) FROM (SELECT sum(t.b + x) AS k, x FROM u) GROUP BY x",
    "SELECT count(t.a) FROM (SELECT count((SELECT u.x)) AS k, x FROM u) GROUP BY x", "SELECT count(t.a) FROM (SELECT sum(s) AS k, s FROM v1) GROUP BY s",
    "SELECT count(t.a) FROM (SELECT count(z) AS k, z FROM (SELECT x AS z FROM u)) GROUP BY z", "SELECT count(t.a) FROM (WITH w(z) AS (SELECT x FROM u) SELECT count(z) AS k, z FROM w) GROUP BY z",
    "SELECT count(t.a) FROM (SELECT count(j.x) AS k, x FROM (SELECT * FROM u) AS j) GROUP BY x", "SELECT count(t.a) + k FROM (SELECT count(t.b) AS k, x FROM u) GROUP BY x"
  each_update_matches_c "just past the boundary: stays refused when no query between aggregates",
    "SELECT (SELECT sum(t.a) FROM u) FROM v1", "SELECT (SELECT sum(t.a) FROM u) + s FROM v1 ORDER BY s"
end

describe "SQLite engine: an aggregate over the written row in a FROM subquery's result columns" do
  # A column k no one may read, beside a column s.
  k = "SELECT count(t.a) AS k, x AS s FROM u"
  updates_match_c "is left out with the column nothing reads", "SELECT s FROM (#{k})", "SELECT s FROM (#{k}) LIMIT 1", "SELECT s FROM (#{k}) UNION SELECT 1", "SELECT s FROM (#{k} ORDER BY x)",
    "SELECT s FROM (#{k} ORDER BY k) ORDER BY s", "SELECT s FROM (#{k} ORDER BY k + 1), v1", "SELECT u.x FROM u LEFT JOIN (#{k}) ON s = u.x", "SELECT sum(s) FROM (#{k})",
    "SELECT max(s) FROM (#{k} ORDER BY x), v1", "SELECT s FROM (SELECT k, s FROM (#{k}))", "WITH w AS (#{k}) SELECT s FROM w", "SELECT 3 IN (SELECT s FROM (#{k} LIMIT 1))",
    "SELECT s FROM (#{k} UNION ALL SELECT count(t.b), x FROM u)", "SELECT s FROM (#{k} UNION ALL SELECT 1, x FROM u) ORDER BY s"
  updates_match_c "is left out where an EXISTS selects or orders by it", "SELECT EXISTS(SELECT k FROM (#{k}))", "SELECT EXISTS(SELECT * FROM (#{k}))", "SELECT EXISTS(SELECT s FROM (#{k} ORDER BY k))",
    "SELECT NOT EXISTS(SELECT DISTINCT s FROM (#{k}) WHERE s > t.a + 4 ORDER BY k)", "SELECT EXISTS(SELECT k FROM (SELECT k FROM (#{k})))"
  updates_match_c "at the boundary: is refused once something reads the column", "SELECT k FROM (#{k})", "SELECT * FROM (SELECT count(t.a) AS k FROM u)", "SELECT s FROM (#{k}) WHERE k", "SELECT s FROM (#{k}) ORDER BY k",
    "SELECT s FROM (#{k} ORDER BY k)", "SELECT s FROM (#{k} ORDER BY k + 1)", "SELECT max(s) FROM (#{k}) GROUP BY k", "SELECT s FROM (#{k}) WHERE EXISTS(SELECT 1 FROM u WHERE k)",
    "SELECT EXISTS(SELECT 1 FROM (#{k}) WHERE k)", "SELECT k FROM (SELECT k, s FROM (#{k}))", "SELECT u.x FROM u LEFT JOIN (#{k}) ON k = u.x"
  updates_match_c "just past the boundary: is refused where the subquery is not folded", "SELECT s FROM (SELECT DISTINCT count(t.a) AS k, x AS s FROM u)", "SELECT s FROM (#{k} LIMIT 1)",
    "SELECT 3 IN (SELECT s FROM (#{k} LIMIT 1 OFFSET 0))", "SELECT 3 IN (SELECT s FROM (#{k} LIMIT 1) WHERE s)", "SELECT 3 IN (SELECT s FROM (#{k} LIMIT 1) UNION ALL SELECT 1)",
    "SELECT s FROM (SELECT count(t.a) AS k, 5 AS s)", "SELECT s FROM (SELECT count(t.a) AS k, max(x) AS s FROM u)", "SELECT sum(s) FROM (#{k} ORDER BY x)", "SELECT sum(s) FROM (#{k} ORDER BY x), v1",
    "SELECT abs(s) FROM (#{k} ORDER BY x)", "SELECT (SELECT s) FROM (#{k} ORDER BY x)", "SELECT EXISTS(SELECT abs(s) FROM (#{k} ORDER BY x))", "SELECT DISTINCT s FROM u LEFT JOIN (#{k})",
    "SELECT s FROM u LEFT JOIN (SELECT count(t.a) AS k, x AS s FROM u, v1)", "WITH w AS MATERIALIZED (#{k}) SELECT s FROM w", "SELECT s FROM (#{k} UNION ALL SELECT 1, 2)",
    "SELECT s FROM (#{k} UNION SELECT 1, x FROM u)", "SELECT s FROM (#{k} UNION ALL SELECT 1, y FROM u)", "SELECT s FROM (#{k} UNION ALL SELECT 1, x FROM u) ORDER BY s + 1",
    "SELECT max(s) FROM (#{k} UNION ALL SELECT 1, x FROM u)"
end
