require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# An aggregate over the written row whose code C SQLite 3.51.0 never
# generates: in the ON of a LEFT JOIN it leaves out, under a DISTINCT it
# drops, or in a column nothing reads below a query C could move it to
# (#461). Results, errors, change counts and stored rows are compared.
private TABLES = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1), (4, 0, 2), (5, 7, 3)",
  "CREATE TABLE u(x INTEGER PRIMARY KEY, y TEXT)", "INSERT INTO u VALUES (3, '8'), (8, '3'), (9, '8')",
  "CREATE TABLE p(e NOT NULL, f INTEGER NOT NULL, g INTEGER, h TEXT UNIQUE, i, UNIQUE(e, f), UNIQUE(e, g))", "CREATE UNIQUE INDEX pi ON p(i) WHERE i > 0",
  "CREATE TABLE r(e, f INTEGER, g, PRIMARY KEY(e, f)) WITHOUT ROWID", "CREATE VIEW v1 AS SELECT x AS s, y FROM u", "CREATE VIEW v2 AS SELECT y, s AS z FROM v1",
]
# A column k over the written row beside a column s, and the same as q.
private K = "(SELECT count(t.c) AS k, x AS s FROM u) AS q"

private def matches_c(description : String, statements : Array(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-unused-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, TABLES + statements))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

# Each query as the value of a one-row UPDATE, an upsert and an UPDATE of
# every row; none of them may be refused.
private def stores_c_value(queries : Array(String)) : Nil
  queries.each do |query|
    matches_c "stores C's value of #{query}", [
      "UPDATE t SET b = (#{query}) WHERE a = 4", "SELECT * FROM t", "UPDATE t SET b = 0",
      "INSERT INTO t(a, c) VALUES (9, 2) ON CONFLICT(c) DO UPDATE SET b = (#{query})", "SELECT * FROM t",
      "UPDATE t SET b = (#{query})", "SELECT * FROM t",
    ]
    it "runs #{query}" do
      UnusedJoinSession.error_of(TABLES, "UPDATE t SET b = (#{query})").should be_nil
    end
  end
end

# Each query refused as the value of a one-row UPDATE and one of every row.
private def is_refused_as_in_c(queries : Array(String)) : Nil
  queries.each do |query|
    matches_c "refuses #{query}", ["UPDATE t SET b = (#{query}) WHERE a = 4", "UPDATE t SET b = (#{query})", "SELECT * FROM t"]
    it "raises the error of #{query}" do
      UnusedJoinSession.error_of(TABLES, "UPDATE t SET b = (#{query})").to_s.should start_with("misuse of aggregate: ")
    end
  end
end

private module UnusedJoinSession
  # The error of preparing *sql* after *setup*, nil for none.
  def self.error_of(setup : Array(String), sql : String) : String?
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    setup.each { |statement| session.prepare(statement).step }
    session.prepare(sql)
    nil
  rescue error : Grant::SQLiteEngine::SQLError
    error.message
  ensure
    session.try(&.database.close)
  end
end

describe "SQLite engine: an aggregate over the written row in the ON of a LEFT JOIN" do
  describe "left out as nothing else reads the table and the ON finds one row" do
    stores_c_value [
      "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.rowid", "SELECT s FROM #{K} LEFT JOIN u AS j ON k IS j.x",
      "SELECT s FROM #{K} LEFT JOIN u AS j ON j.x = 3 AND k > j.y", "SELECT s FROM #{K} LEFT JOIN u AS j NOT INDEXED ON k = j.x",
      "SELECT s FROM #{K} LEFT JOIN t AS j ON k = j.c", "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.e AND j.f = s", "SELECT s FROM #{K} LEFT JOIN p AS j ON k IS j.e AND j.f IS s",
      "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.h", "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.i AND j.i > 0", "SELECT s FROM #{K} LEFT JOIN r AS j ON k = j.e AND j.f = s",
      "SELECT s FROM #{K} LEFT JOIN p AS j INDEXED BY sqlite_autoindex_p_1 ON k = j.h",
      "SELECT s FROM (SELECT count(t.c) AS x, x AS s FROM u) LEFT JOIN u USING (x)", "SELECT s FROM (SELECT count(t.c) AS x, x AS s FROM u) NATURAL LEFT JOIN u",
      "SELECT s FROM #{K} LEFT JOIN (SELECT y, x AS n FROM u) AS j ON k = j.n", "SELECT s FROM #{K} LEFT JOIN (SELECT rowid AS n FROM u) AS j ON k = j.n",
      "SELECT q.s FROM #{K} LEFT JOIN v1 AS j ON k = j.s", "SELECT s FROM #{K} LEFT JOIN v2 AS j ON k = j.z", "SELECT s FROM #{K} LEFT JOIN (SELECT * FROM t) AS j ON k = j.c",
      "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x WHERE s > 3 ORDER BY s DESC LIMIT 1", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x LEFT JOIN u AS i ON i.x = s",
      "SELECT EXISTS(SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY j.y)", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x UNION ALL SELECT 1",
      "SELECT s FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k = j.x)", "SELECT s FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY j.y) ORDER BY s",
      "SELECT s FROM (SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x LIMIT 2), v2 AS i",
    ]
  end

  describe "left out of a DISTINCT, whatever the ON finds" do
    stores_c_value [
      "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k < j.x", "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k = j.y ORDER BY s DESC", "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k = j.y ORDER BY s NULLS LAST",
      "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k = j.y ORDER BY s COLLATE BINARY", "SELECT DISTINCT s + 1 FROM #{K} LEFT JOIN u AS j ON k = j.y ORDER BY s",
      "SELECT DISTINCT s FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k < j.x)",
    ]
  end

  describe "at the boundary: coded where the ON may find more rows" do
    is_refused_as_in_c [
      "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.y", "SELECT s FROM #{K} LEFT JOIN u AS j ON k < j.x", "SELECT s FROM #{K} LEFT JOIN u AS j ON j.x IN (k)",
      "SELECT s FROM #{K} LEFT JOIN u AS j ON k = +j.x", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x OR j.x = 3", "SELECT s FROM #{K} LEFT JOIN t AS j ON k IS j.c",
      "SELECT s FROM #{K} LEFT JOIN t AS j NOT INDEXED ON k = j.c", "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.e", "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.e AND j.g = s",
      "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.h COLLATE NOCASE", "SELECT s FROM #{K} LEFT JOIN p AS j ON k = j.i", "SELECT s FROM #{K} LEFT JOIN r AS j ON k = j.e",
      "SELECT s FROM #{K} LEFT JOIN p AS j INDEXED BY sqlite_autoindex_p_2 ON k = j.h AND j.e = s", "SELECT s FROM #{K} LEFT JOIN p AS j ON CAST(k AS INT) = j.h",
      "SELECT s FROM #{K} LEFT JOIN (SELECT x + 0 AS n FROM u) AS j ON k = j.n", "SELECT s FROM #{K} LEFT JOIN (SELECT x AS n FROM u LIMIT 9) AS j ON k = j.n",
      "SELECT s FROM #{K} LEFT JOIN v2 AS j ON k = j.y",
      "SELECT i.x FROM u AS i LEFT JOIN (SELECT count(t.c) AS k, i FROM p) AS j ON i.x = j.k", "SELECT i.x FROM u AS i LEFT JOIN (SELECT count(t.c) AS k, x FROM u) AS j ON i.x = j.k",
      "SELECT EXISTS(SELECT i.x FROM u AS i LEFT JOIN (SELECT count(t.c) AS k, i FROM p) AS j ON i.x = j.k ORDER BY 1)",
    ]
  end

  describe "just past the boundary: coded where something else reads the table" do
    is_refused_as_in_c [
      "SELECT j.y FROM #{K} LEFT JOIN u AS j ON k = j.x", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x WHERE j.y IS NULL", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY j.y",
      "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x LEFT JOIN u AS i ON i.x = j.x", "SELECT EXISTS(SELECT j.y FROM #{K} LEFT JOIN u AS j ON k = j.x)",
      "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x WHERE EXISTS(SELECT 1 FROM u WHERE x = j.x)", "SELECT max(s) FROM #{K} LEFT JOIN u AS j ON k = j.x", "SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x GROUP BY s",
      "SELECT s FROM #{K} JOIN u AS j ON k = j.x", "SELECT DISTINCT j.y FROM #{K} LEFT JOIN u AS j ON k = j.x", "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k < j.x ORDER BY j.y",
      "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k < j.x ORDER BY s", "SELECT DISTINCT s FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY 1", "SELECT DISTINCT s + 1 FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY s + 1",
      "SELECT y FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k = j.x)", "SELECT s FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k = j.x) WHERE y", "SELECT s FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY j.y)",
      "SELECT max(s) FROM (SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x)", "SELECT s FROM (SELECT s, j.y FROM #{K} LEFT JOIN u AS j ON k = j.x LIMIT 2), v2 AS i",
    ]
  end

  it "keeps every join of a query with 64 ORDER BY terms" do
    query = ->(count : Int32) { "UPDATE t SET b = (SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x ORDER BY #{Array.new(count) { |index| "s + #{index}" }.join(", ")})" }
    UnusedJoinSession.error_of(TABLES, query.call(63)).should be_nil
    UnusedJoinSession.error_of(TABLES, query.call(64)).should eq("misuse of aggregate: count()")
  end
end

describe "SQLite engine: a DISTINCT over a FROM subquery with an aggregate over the written row" do
  # Folded, and its column k left out, only without the DISTINCT.
  distinct = "SELECT DISTINCT u.x FROM u LEFT JOIN (SELECT sum(t.b) AS k, x AS n FROM u) AS j ON u.x = j.n"
  describe "dropped where the rows go into a set" do
    stores_c_value ["#{distinct} UNION SELECT 1", "SELECT 1 UNION #{distinct}", "#{distinct} EXCEPT SELECT 3", "SELECT 9 EXCEPT #{distinct}", "#{distinct} INTERSECT SELECT 9", "SELECT 9 INTERSECT #{distinct}",
                    "#{distinct} UNION ALL SELECT 2 UNION SELECT 1", "#{distinct} UNION SELECT 1 ORDER BY 1 COLLATE NOCASE", "SELECT EXISTS(#{distinct} UNION SELECT 1 ORDER BY 1)",
                    "WITH RECURSIVE w(z) AS (#{distinct} UNION SELECT z + 1 FROM w WHERE z < 12) SELECT max(z) FROM w"]
  end

  describe "at the boundary: kept elsewhere" do
    is_refused_as_in_c [distinct, "#{distinct} UNION ALL SELECT 1", "SELECT 1 UNION SELECT 2 UNION ALL #{distinct}", "#{distinct} UNION SELECT 1 ORDER BY 1",
                        "WITH RECURSIVE w(z) AS (#{distinct} UNION ALL SELECT z + 1 FROM w WHERE z < 12) SELECT max(z) FROM w", "SELECT 3 IN (#{distinct})"]
  end
end

describe "SQLite engine: an unread aggregate over the written row below a query folds could move it to" do
  describe "never coded" do
    stores_c_value ["SELECT EXISTS(SELECT i.k + 0 FROM (SELECT count(t.b) AS k FROM u) AS i) FROM u, (SELECT x AS n FROM u) AS j ORDER BY j.n",
                    "SELECT EXISTS(SELECT i.k + 0 FROM (SELECT count(t.b) AS k FROM u) AS i) FROM u, (SELECT x AS n FROM u) AS j", "SELECT (SELECT s FROM #{K}) FROM v1", "SELECT (SELECT s FROM #{K}) FROM v1 GROUP BY y",
                    "SELECT (SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.x) FROM v1"]
  end

  describe "at the boundary: coded once something reads it" do
    is_refused_as_in_c ["SELECT (SELECT k FROM #{K}) FROM v1", "SELECT EXISTS(SELECT s FROM #{K} WHERE k) FROM v1", "SELECT (SELECT s FROM #{K} LEFT JOIN u AS j ON k = j.y) FROM v1"]
  end
end

describe "SQLite engine: the ORDER BY of an aggregate without GROUP BY, whose one row needs no sorting" do
  describe "never coded" do
    stores_c_value ["SELECT total(s) FROM #{K} ORDER BY k", "SELECT total(s) FROM #{K} ORDER BY k + 1, s", "SELECT total(s) FROM #{K} ORDER BY k LIMIT (SELECT max(a) FROM t)", "SELECT total(s) FROM #{K} ORDER BY (SELECT k)",
                    "SELECT DISTINCT total(s) FROM #{K} ORDER BY k", "SELECT total(n) FROM (SELECT total(s) AS n FROM #{K} ORDER BY k)", "SELECT (SELECT 1 FROM t WHERE total(q.s) > t.b GROUP BY t.b HAVING count(*) > q.s - 9) FROM #{K} ORDER BY k LIMIT 1"]
  end

  describe "at the boundary: more rows, or an aggregate that reads the column" do
    is_refused_as_in_c ["SELECT s FROM #{K} ORDER BY k", "SELECT total(s) FROM #{K} GROUP BY s ORDER BY k", "SELECT total(s) FROM #{K} ORDER BY sum(k)", "SELECT total(s) + k FROM #{K} ORDER BY 1", "SELECT total(s) FROM #{K} WHERE k ORDER BY s"]
  end
end
