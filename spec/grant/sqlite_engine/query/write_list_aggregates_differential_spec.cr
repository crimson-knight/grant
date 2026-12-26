require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# An aggregate of a SET or RETURNING list belongs to a subquery there, as in C
# SQLite 3.51.0, never to the write itself. Results, errors, change counters
# and stored rows are compared. upsert_excluded_differential_spec.cr has the
# upserts.
private TABLES = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1), (4, 0, 2)",
  "CREATE TABLE u(x INTEGER PRIMARY KEY)", "INSERT INTO u VALUES (3), (8), (9)",
]
private AGGREGATES_OF_THE_WRITE = {"count(*)", "sum(t.a)", "(SELECT sum(t.a) FROM u)", "(SELECT sum(t.a + x) FROM u) + max(t.a)"}

private def matches_c(description : String, *statements : String, setup : Array(String) = TABLES) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-write-aggregates-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, setup + statements.to_a + ["SELECT * FROM t"]))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

describe "SQLite engine: an aggregate in the list of a write" do
  describe "that belongs to the write" do
    AGGREGATES_OF_THE_WRITE.each do |expression|
      matches_c "UPDATE refuses #{expression} and changes nothing", "UPDATE t SET b = #{expression}"
      matches_c "UPDATE ... FROM takes #{expression} as its SELECT's",
        "UPDATE t SET b = #{expression} FROM u AS w WHERE w.x = t.a"
      matches_c "an UPDATE whose trigger runs refuses #{expression} and changes nothing",
        "CREATE TRIGGER t_update AFTER UPDATE ON t BEGIN SELECT 1; END", "UPDATE t SET b = #{expression}"
    end
    matches_c "RETURNING refuses it", "UPDATE t SET b = 1 RETURNING sum(a)", "DELETE FROM t RETURNING count(*)",
      "INSERT INTO t VALUES (7, 1, 7) RETURNING max(a)"
    matches_c "a write through a view refuses it", "CREATE VIEW v AS SELECT a, b FROM t",
      "CREATE TRIGGER v_update INSTEAD OF UPDATE ON v BEGIN UPDATE t SET b = new.b WHERE a = new.a; END",
      "UPDATE v SET b = count(*)", "UPDATE v SET b = (SELECT sum(v.a) FROM u)"
  end

  describe "at the boundary: that belongs to its subquery" do
    matches_c "UPDATE stores each row's own value", "UPDATE t SET b = (SELECT sum(x) FROM u WHERE x >= t.a)",
      "UPDATE t SET b = (SELECT sum(x + t.a) FROM u)", "UPDATE t SET b = max(t.a, 4)"
    matches_c "UPDATE ... FROM stores each row's own value", "UPDATE t SET b = (SELECT sum(x + w.x) FROM u) FROM u AS w WHERE w.x = t.a"
    matches_c "an upsert reads every excluded column", "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(excluded.c) FROM u)"
    matches_c "RETURNING counts the subquery's rows", "UPDATE t SET b = 1 RETURNING (SELECT sum(t.a) FROM u), (SELECT count(a) FROM u WHERE x > 3)",
      "INSERT INTO t VALUES (7, 1, 7) RETURNING (SELECT count(t.a) FROM u)", "DELETE FROM t WHERE a = 7 RETURNING (SELECT total(a) FROM u)"
  end
end
