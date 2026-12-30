require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# C SQLite 3.55.0 resolves the result columns, DISTINCT and ORDER BY of an
# EXISTS, but computes the columns only for a DISTINCT with an OFFSET, which
# needs them to tell the rows apart (SRT_Exists). Otherwise a wrong name there
# is refused, and an aggregate that belongs to an outer row, an overflow or an
# unknown collation is not (#390, #425). Results, errors, change counts and
# stored rows are compared.
private TABLES = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1), (4, 0, 2)",
  "CREATE TABLE u(x INTEGER PRIMARY KEY)", "INSERT INTO u VALUES (3), (8), (9)", "CREATE TABLE d(y)", "INSERT INTO d VALUES (5), (5)",
]

private def matches_c(description : String, statements : Enumerable(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-exists-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, TABLES + statements.to_a + ["SELECT * FROM t"]))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

# *queries* as the EXISTS of an UPDATE's SET list, with the rows it leaves.
private def updates_match_c(description : String, *queries : String) : Nil
  matches_c description, queries.to_a.flat_map { |query| ["UPDATE t SET b = EXISTS(#{query})", "SELECT b FROM t", "UPDATE t SET b = 0"] }
end

private OUTER    = "EXISTS(SELECT count(t.a) FROM u)"
private OVERFLOW = "abs(-9223372036854775808)"

describe "SQLite engine: what an EXISTS selects" do
  describe "an aggregate of the outer row there" do
    matches_c "runs in a SELECT's list, WHERE, HAVING and ORDER BY", ["SELECT #{OUTER} FROM t", "SELECT a, #{OUTER} FROM t GROUP BY a", "SELECT sum(a), #{OUTER} FROM t",
                                                                      "SELECT a FROM t WHERE #{OUTER}", "SELECT a FROM t WHERE NOT #{OUTER}", "SELECT a FROM t WHERE a > 3 AND #{OUTER}",
                                                                      "SELECT a FROM t ORDER BY #{OUTER}, a", "SELECT a FROM t GROUP BY a HAVING #{OUTER} ORDER BY a"]
    matches_c "runs in an UPDATE of one row and of several", ["UPDATE t SET b = #{OUTER} WHERE a = 3", "SELECT * FROM t", "UPDATE t SET b = NOT #{OUTER}", "SELECT * FROM t",
                                                              "UPDATE t SET b = #{OUTER}", "SELECT * FROM t", "UPDATE t SET b = 5 WHERE NOT #{OUTER}", "UPDATE t SET b = 6 WHERE #{OUTER}"]
    matches_c "runs in UPDATE ... FROM, a DELETE and RETURNING", ["UPDATE t SET b = #{OUTER} FROM u WHERE t.a = u.x", "UPDATE t SET b = b + 5 RETURNING #{OUTER}, b",
                                                                  "DELETE FROM t WHERE NOT #{OUTER}", "SELECT * FROM t", "DELETE FROM t WHERE #{OUTER} AND a = 4"]
    matches_c "runs in an UPDATE with a trigger", ["CREATE TABLE log(o, n)", "CREATE TRIGGER r AFTER UPDATE ON t BEGIN INSERT INTO log VALUES (old.b, new.b); END",
                                                   "UPDATE t SET b = #{OUTER}", "UPDATE t SET b = NOT #{OUTER} WHERE a = 4", "SELECT * FROM log"]
    matches_c "runs in an UPDATE with a foreign key", ["PRAGMA foreign_keys = ON", "CREATE TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO p VALUES (1)",
                                                       "CREATE TABLE k(a, b REFERENCES p(id))", "INSERT INTO k VALUES (1, NULL), (2, 1)",
                                                       "UPDATE k SET b = EXISTS(SELECT count(k.a) FROM u)", "SELECT * FROM k",
                                                       "UPDATE k SET b = NOT EXISTS(SELECT count(k.a) FROM u)", "SELECT * FROM k"]
    matches_c "runs in an upsert's SET list and WHERE", ["INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = #{OUTER}", "SELECT * FROM t",
                                                         "INSERT INTO t(a, c) VALUES (8, 1), (9, 2) ON CONFLICT(c) DO UPDATE SET b = 5 + NOT EXISTS(SELECT count(excluded.a) FROM u)", "SELECT * FROM t",
                                                         "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = 7 WHERE #{OUTER}"]
    updates_match_c "follows WHERE, LIMIT and OFFSET", "SELECT count(t.a) FROM u WHERE 0", "SELECT count(t.a) FROM u WHERE x = t.a", "SELECT count(t.a) FROM u LIMIT 0",
      "SELECT count(t.a) FROM u LIMIT 1 OFFSET 2", "SELECT count(t.a) FROM u LIMIT 1 OFFSET 3", "SELECT DISTINCT count(t.a) FROM u"
    updates_match_c "follows GROUP BY and HAVING", "SELECT count(t.a) FROM u GROUP BY x", "SELECT count(t.a) FROM u GROUP BY x HAVING count(*) > 1",
      "SELECT count(t.a), count(*) FROM u WHERE 0", "SELECT count(t.a) FROM u GROUP BY x LIMIT 1 OFFSET 3"
    updates_match_c "runs inside other expressions and subqueries", "SELECT max(x, count(t.a)) FROM u", "SELECT (SELECT count(t.a)) FROM u", "SELECT (SELECT count(t.a) FROM u) FROM u",
      "SELECT sum((SELECT count(t.a))) FROM u", "SELECT EXISTS(SELECT count(t.a) FROM u) FROM u"
    updates_match_c "runs in each SELECT of a UNION ALL and in VALUES", "SELECT count(t.a) FROM u UNION ALL SELECT 2", "SELECT 2 WHERE 0 UNION ALL SELECT count(t.a) FROM u",
      "SELECT count(t.a) FROM u UNION ALL SELECT 2 ORDER BY 1", "SELECT 2 UNION SELECT 3 UNION ALL SELECT count(t.a) FROM u", "VALUES (count(t.a))"
  end

  describe "at the boundary: what C still refuses" do
    updates_match_c "a wrong name, argument count or column count", "SELECT count(t.a), nosuch FROM u", "SELECT nosuch(t.a) FROM u", "SELECT abs(1, 2) FROM u", "SELECT count(1, 2) FROM u",
      "SELECT count(count(t.a)) FROM u", "SELECT 1, 2 UNION ALL SELECT 2", "SELECT 1, 2 UNION SELECT 2", "SELECT u.* , v.* FROM u", "SELECT 1 FROM nosuch",
      "SELECT 1 FROM u ORDER BY nosuch", "SELECT 1 FROM u ORDER BY 2", "SELECT 1 FROM u ORDER BY count(t.a)"
    updates_match_c "the aggregate in WHERE, HAVING and LIMIT", "SELECT 1 FROM u WHERE count(t.a)", "SELECT 1 FROM u WHERE (SELECT count(t.a) FROM u)",
      "SELECT 1 FROM u GROUP BY x HAVING count(t.a) > 0", "SELECT count(t.a) FROM u HAVING 1", "SELECT 1 FROM u LIMIT count(t.a)",
      "SELECT EXISTS(SELECT max(u.x) FROM d) FROM u GROUP BY 1", "SELECT 1 FROM u GROUP BY EXISTS(SELECT count(u.x) FROM d)"
    updates_match_c "the aggregate under UNION, EXCEPT and INTERSECT", "SELECT count(t.a) FROM u UNION SELECT 2", "SELECT 2 UNION SELECT count(t.a) FROM u",
      "SELECT count(t.a) FROM u EXCEPT SELECT 2", "SELECT count(t.a) FROM u INTERSECT SELECT 2", "SELECT count(t.a) FROM u UNION ALL SELECT 3 UNION SELECT 4",
      "SELECT count(t.a) FROM u UNION SELECT 3 UNION ALL SELECT 4"
    updates_match_c "the aggregate inside one the EXISTS query computes", "SELECT sum(x + (SELECT count(t.a))) FROM u"
    matches_c "the same aggregate in a scalar subquery and IN", ["UPDATE t SET b = (SELECT count(t.a) FROM u)", "UPDATE t SET b = 1 IN (SELECT count(t.a) FROM u)"]
  end

  describe "is never computed" do
    matches_c "so its errors do not happen", ["SELECT EXISTS(SELECT #{OVERFLOW} FROM u)", "SELECT EXISTS(SELECT #{OVERFLOW}, sum(x) FROM u)", "SELECT EXISTS(SELECT DISTINCT #{OVERFLOW} FROM u)",
                                              "SELECT EXISTS(SELECT 1 FROM u ORDER BY #{OVERFLOW})", "SELECT EXISTS(SELECT count(*) FROM u ORDER BY sum(#{OVERFLOW}))",
                                              "SELECT EXISTS(SELECT #{OVERFLOW} UNION ALL SELECT 1)", "SELECT EXISTS(VALUES (#{OVERFLOW}), (1))",
                                              "SELECT EXISTS(SELECT RAISE(ABORT, 'x') FROM u)", "SELECT EXISTS(SELECT DISTINCT x COLLATE nosuch FROM u)", "SELECT EXISTS(SELECT (SELECT 1, 2) FROM u)",
                                              "SELECT EXISTS(SELECT sum(#{OVERFLOW}) FROM u)", "SELECT EXISTS(SELECT #{OVERFLOW} FROM u UNION SELECT 1)", "SELECT EXISTS(SELECT 1 FROM u WHERE #{OVERFLOW})"]
    matches_c "so DISTINCT leaves every row to OFFSET", ["SELECT EXISTS(SELECT DISTINCT y FROM d LIMIT 1 OFFSET 1)", "SELECT EXISTS(SELECT DISTINCT y FROM d LIMIT 1 OFFSET 2)",
                                                         "SELECT EXISTS(SELECT y FROM d GROUP BY y LIMIT 1 OFFSET 1)", "SELECT EXISTS(SELECT DISTINCT y FROM d UNION ALL SELECT 1 WHERE 0 LIMIT 1 OFFSET 1)",
                                                         "SELECT EXISTS(SELECT y FROM d UNION SELECT y FROM d LIMIT 1 OFFSET 1)"]
    # The table of #425.
    ["ORDER BY count(*)", "ORDER BY max(x)", "ORDER BY count(*) LIMIT 1", "WHERE 0 ORDER BY count(*)", "GROUP BY x ORDER BY count(*)"].each do |tail|
      matches_c "so #{tail} runs", ["SELECT EXISTS(SELECT 1 FROM u #{tail})", "SELECT NOT EXISTS(SELECT 1 FROM u #{tail})", "SELECT (SELECT 1 FROM u #{tail})",
                                    "SELECT 1 IN (SELECT 1 FROM u #{tail})", "SELECT * FROM (SELECT 1 FROM u #{tail})", "SELECT 1 FROM u #{tail}"]
    end
  end
end
