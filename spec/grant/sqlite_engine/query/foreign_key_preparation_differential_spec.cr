require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# When "foreign key mismatch" and a missing parent table are reported, on
# Grant's engine against C SQLite 3.55.0 (#255). C locates a foreign key's
# parent key while it prepares a statement, for the keys the statement's
# program looks up (sqlite3FkCheck, sqlite3FkOldmask, sqlite3FkActions),
# so a statement that writes no row can fail, a single-row INSERT into the
# parent can run, and a refused statement leaves changes() as it was.
# Every statement's rows, error, changes() and total_changes() are
# compared, then both files.
module ForeignKeyPreparationFixture
  FINISH = ["SELECT changes(), total_changes()", "PRAGMA foreign_key_check"]

  # p's column b has no UNIQUE index, so a key naming it has no parent key.
  MISMATCH = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a INTEGER PRIMARY KEY, b, d)",
    "CREATE TABLE c(x REFERENCES p(b))",
  ]

  def self.list_of_scenarios : Array(TriggerScenario)
    list = [] of TriggerScenario
    list << TriggerScenario.new("at the boundary: a single-row INSERT into the parent runs, and an UPDATE of a column no key names",
      MISMATCH + [
        "INSERT INTO p VALUES (1, 2, 3)",
        "UPDATE p SET a = 30 WHERE a = 1",
        "UPDATE p SET d = 4 WHERE a = 30",
        "SELECT * FROM p",
      ] + FINISH)
    list << TriggerScenario.new("just past the boundary: a two-row INSERT into the parent is refused while it is prepared",
      MISMATCH + [
        # changes() is 2 before the refused INSERTs: C refuses each while
        # preparing it, so the count stays.
        "CREATE TABLE q(a)",
        "INSERT INTO q VALUES (1), (2)",
        "INSERT INTO p VALUES (1, 2, 3), (2, 3, 4)",
        "SELECT changes()",
        "INSERT INTO p SELECT 5, 6, 7",
        "SELECT * FROM p",
      ] + FINISH)
    list << TriggerScenario.new("statements that write no row are refused while they are prepared",
      MISMATCH + [
        "DELETE FROM p WHERE 0",
        "UPDATE p SET b = 9 WHERE 0",
        "INSERT INTO c SELECT 1 WHERE 0",
        "DELETE FROM c WHERE 0",
        "UPDATE c SET x = 1 WHERE 0",
      ] + FINISH)
    list << TriggerScenario.new("only children in the parent's own schema count: temp and attached children of main's table do not",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a, b)",
        "CREATE TEMP TABLE c(x REFERENCES p(a))",
        "DELETE FROM p WHERE 0",
        "ATTACH ':memory:' AS aux",
        "CREATE TABLE aux.d(y REFERENCES p(a))",
        "DELETE FROM main.p WHERE 0",
        # Each child does reference the table of its own schema.
        "CREATE TEMP TABLE p(a, b)",
        "DELETE FROM temp.p WHERE 0",
        "CREATE TABLE aux.p(a, b)",
        "DELETE FROM aux.p WHERE 0",
        "CREATE TABLE e(z REFERENCES p(a))",
        "DELETE FROM main.p WHERE 0",
      ] + FINISH)
    list << TriggerScenario.new("a refused statement leaves changes() at the count of the statement before it",
      MISMATCH + [
        "CREATE TABLE q(a)",
        "INSERT INTO q VALUES (1), (2)",
        "INSERT INTO c VALUES (1)",
      ] + FINISH)
    list << TriggerScenario.new("the last failed lookup is the one reported: keys, actions, REPLACE and upsert",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a INTEGER PRIMARY KEY, b, d)",
        "CREATE TABLE c1(x REFERENCES p(b) ON DELETE CASCADE)",
        "CREATE TABLE c2(y REFERENCES p(d) ON DELETE SET NULL)",
        "CREATE TABLE c3(z REFERENCES p(b))",
        "DELETE FROM p WHERE 0",
        "UPDATE p SET b = 1, d = 2 WHERE 0",
        "UPDATE p SET d = 2 WHERE 0",
        "INSERT INTO p VALUES (1, 2, 3)",
        "INSERT OR REPLACE INTO p VALUES (2, 2, 3)",
        "INSERT INTO p VALUES (3, 2, 3) ON CONFLICT(a) DO UPDATE SET b = 5",
        "INSERT INTO p VALUES (4, 2, 3) ON CONFLICT(a) DO UPDATE SET a = 5",
        "REPLACE INTO p(b) VALUES (9)",
        "SELECT * FROM p",
      ] + FINISH)
    list << TriggerScenario.new("an upsert DO UPDATE's program is prepared: its ON UPDATE CASCADE codes the child's UPDATE, which locates the grandchild's key",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a INTEGER PRIMARY KEY, b UNIQUE)",
        "CREATE TABLE c(x REFERENCES p(b) ON UPDATE CASCADE)",
        "CREATE TABLE gc(w REFERENCES c(x))",
        "INSERT INTO p VALUES (1, 1)",
        "INSERT INTO p VALUES (2, 2) ON CONFLICT(a) DO UPDATE SET b = 5",
        "INSERT INTO p VALUES (3, 3) ON CONFLICT(a) DO NOTHING",
        "SELECT * FROM p ORDER BY a",
      ] + FINISH)
    list << TriggerScenario.new("a trigger body's single-row INSERT into the parent is refused with the statement that fires it",
      MISMATCH + [
        "CREATE TABLE t(v)",
        "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO p VALUES (NEW.v, 0, 0); END",
        "INSERT INTO t VALUES (10)",
        "SELECT * FROM t",
      ] + FINISH)
    list << TriggerScenario.new("a missing parent table is reported while the child's statement is prepared",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE c0(x REFERENCES nosuch(a))",
        "INSERT INTO c0 VALUES (NULL)",
        "DELETE FROM c0 WHERE 0",
        "UPDATE c0 SET x = 1 WHERE 0",
      ] + FINISH)
    list << TriggerScenario.new("the newest of two keys without a parent key is located first, and its mismatch is reported",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a, b)",
        "CREATE TABLE q(a, b)",
        "CREATE TABLE c(x REFERENCES p(a), y REFERENCES q(b))",
        "INSERT INTO c VALUES (1, 1)",
        "DELETE FROM c WHERE 0",
        "CREATE TABLE p2(k, l, PRIMARY KEY(k))",
        "CREATE TABLE c5(w, FOREIGN KEY(w) REFERENCES p2(l), FOREIGN KEY(w) REFERENCES p2(k))",
        "INSERT INTO c5 VALUES (1)",
      ] + FINISH)
    list << TriggerScenario.new("a deferred key, or PRAGMA defer_foreign_keys, makes a single-row INSERT into the parent locate it",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a INTEGER PRIMARY KEY, b)",
        "CREATE TABLE c(x REFERENCES p(b) DEFERRABLE INITIALLY DEFERRED)",
        "INSERT INTO p VALUES (1, 2)",
        "CREATE TABLE p2(a INTEGER PRIMARY KEY, b)",
        "CREATE TABLE cc(x REFERENCES p2(b))",
        "PRAGMA defer_foreign_keys = ON",
        "INSERT INTO p2 VALUES (1, 2)",
        "PRAGMA defer_foreign_keys = OFF",
        "INSERT INTO p2 VALUES (1, 2)",
        "SELECT * FROM p2",
      ] + FINISH)
    list << TriggerScenario.new("an action's own UPDATE or DELETE of the child locates the keys naming the child",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE g(a INTEGER PRIMARY KEY, b UNIQUE, d)",
        "CREATE TABLE g1(x REFERENCES g(a) ON DELETE CASCADE ON UPDATE SET NULL, y)",
        "CREATE TABLE g2(z REFERENCES g1(y))",
        "DELETE FROM g WHERE 0",
        "UPDATE g SET a = 2 WHERE 0",
        "UPDATE g SET d = 2 WHERE 0",
        "UPDATE g1 SET x = 2 WHERE 0",
        "CREATE TABLE h(a INTEGER PRIMARY KEY)",
        "CREATE TABLE h1(x REFERENCES h(a) ON DELETE SET NULL, y REFERENCES h1(nope))",
        "DELETE FROM h WHERE 0",
      ] + FINISH)
    list << TriggerScenario.new("ON DELETE RESTRICT locates its key unless foreign keys are deferred, and the check locates it anyway",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE k(a INTEGER PRIMARY KEY, b)",
        "CREATE TABLE k1(x REFERENCES k(b) ON DELETE RESTRICT)",
        "PRAGMA defer_foreign_keys = ON",
        "DELETE FROM k WHERE 0",
        "PRAGMA defer_foreign_keys = OFF",
        "DELETE FROM k WHERE 0",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE that needs no foreign key locates no key; one that needs any locates every key naming the table (sqlite3FkOldmask)",
      [
        "CREATE TABLE o(x INTEGER PRIMARY KEY)",
        "INSERT INTO o VALUES (1), (2)",
        "CREATE TABLE p(a INTEGER PRIMARY KEY, b, v)",
        "CREATE TABLE c(x REFERENCES p(b))",
        "INSERT INTO p VALUES (1, 10, 0)",
        "CREATE TABLE p2(a INTEGER PRIMARY KEY, b, fk REFERENCES o(x))",
        "CREATE TABLE c2(x REFERENCES p2(b))",
        "INSERT INTO p2 VALUES (1, 10, 1)",
        "PRAGMA foreign_keys = ON",
        "UPDATE p SET v = 1 WHERE 0",
        "UPDATE p SET v = 1 WHERE a = 1",
        "UPDATE p SET b = 20 WHERE 0",
        "UPDATE p2 SET fk = 2 WHERE a = 1",
        "SELECT * FROM p",
        "SELECT * FROM p2",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE of parent columns that are not a key is refused while it is prepared; another column's UPDATE runs",
      [
        "CREATE TABLE k(a, v)",
        "CREATE TABLE kc(x REFERENCES k(a))",
        "INSERT INTO k VALUES (1, 0)",
        "CREATE TABLE m(a, b REFERENCES m(a), v)",
        "INSERT INTO m(a, v) VALUES (1, 0)",
        "PRAGMA foreign_keys = ON",
        "UPDATE k SET v = 1",
        "UPDATE k SET a = 2",
        "UPDATE m SET a = 2",
        "UPDATE m SET v = 3",
        "SELECT * FROM k",
        "SELECT * FROM m",
      ] + FINISH)
    list
  end
end

describe "Grant::SQLiteEngine::Query::ForeignKeyPreparation against C SQLite 3.55.0" do
  if SQLiteEngineReferenceLibrary.linked?
    ForeignKeyPreparationFixture.list_of_scenarios.each do |scenario|
      it "matches C: #{scenario.name}" do
        report = TriggerReport.new
        work = File.join(Dir.tempdir, "grant-fk-preparation-#{Random::Secure.hex(6)}")
        begin
          TriggerDifferential.new(report, work).run(scenario)
        ensure
          FileUtils.rm_rf(work)
        end
        report.list_of_differences.should eq([] of String)
        report.list_of_unexpressed.should eq([] of String)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("matches C for foreign key preparation")
  end
end
