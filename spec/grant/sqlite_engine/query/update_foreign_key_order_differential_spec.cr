require "spec"
require "../../../support/sqlite_engine/trigger_differential"

# The foreign key work of an UPDATE in C SQLite 3.51.0's order, on Grant's
# engine against C (#259, #260, #265 to #268). sqlite3Update checks the old
# row (regOld, read before the BEFORE UPDATE triggers), deletes the index
# entries it moves, or the whole old row when sqlite3FkRequired returns 2
# or the key changes, checks the new row against the b-trees as they are
# then, writes the new row, and runs the ON UPDATE actions only when the
# key changes under the parent column's collation. sqlite3FkLocateIndex
# takes a rowid table's PRIMARY KEY as it is for a key that names no
# columns, and fkLookupParent compares a row with itself by its stored
# values. The rows of the design note that already matched C are covered
# by without_rowid_foreign_key_differential_spec.cr. Every statement's
# rows, error, changes() and total_changes() are compared, then both files.
module UpdateForeignKeyOrderFixture
  FINISH = ["SELECT changes(), total_changes()", "PRAGMA foreign_key_check"]

  def self.list_of_scenarios : Array(TriggerScenario)
    list = [] of TriggerScenario
    list << TriggerScenario.new("a key that names no columns takes a rowid table's PRIMARY KEY with another collation, as C does (#259, row 2)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT NOT NULL, PRIMARY KEY(k COLLATE NOCASE))",
        "CREATE TABLE c(x REFERENCES p)",
        "INSERT INTO p VALUES ('a')",
        "INSERT INTO c VALUES ('A')",
        "INSERT INTO c VALUES ('b')",
        "DELETE FROM p",
        "SELECT * FROM c",
      ] + FINISH)
    list << TriggerScenario.new("a self-reference through a UNIQUE index compares the stored values: TEXT '5' is not INTEGER 5, 'a' is not 'A' (#260, row 5)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, parent TEXT REFERENCES p(u))",
        "INSERT INTO p VALUES (1, 5, '5')",
        "INSERT INTO p VALUES (2, 6, 6)",
        "INSERT INTO p VALUES (3, 7, 7.0)",
        "CREATE TABLE q(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, parent INTEGER REFERENCES q(u))",
        "INSERT INTO q VALUES (1, 5, '5')",
        "CREATE TABLE r(id INTEGER PRIMARY KEY, u TEXT COLLATE NOCASE UNIQUE, parent TEXT REFERENCES r(u))",
        "INSERT INTO r VALUES (1, 'A', 'a')",
        "INSERT INTO r VALUES (2, 'b', 'b')",
        "CREATE TABLE w(id INTEGER NOT NULL PRIMARY KEY, u INTEGER UNIQUE, parent TEXT REFERENCES w(u)) WITHOUT ROWID",
        "INSERT INTO w VALUES (1, 5, '5')",
        "INSERT INTO w VALUES (2, 6, 6)",
        "SELECT * FROM p",
        "SELECT * FROM q",
        "SELECT * FROM r",
        "SELECT * FROM w",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE pointing a row at its own UNIQUE key through another type or case: C deletes the old row before the check (#260, row 8)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, parent TEXT REFERENCES t(u))",
        "INSERT INTO t VALUES (1, 1, NULL)",
        "UPDATE t SET parent = '1' WHERE id = 1",
        "CREATE TABLE n(id INTEGER PRIMARY KEY, u TEXT COLLATE NOCASE UNIQUE, parent TEXT REFERENCES n(u))",
        "INSERT INTO n VALUES (1, 'd', NULL)",
        "UPDATE n SET parent = 'D' WHERE id = 1",
        "SELECT * FROM t",
        "SELECT * FROM n",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE of a PRIMARY KEY that is not the rowid, named by an implied ON UPDATE CASCADE key, deletes the old row first (#265, row 11)",
      [
        "CREATE TABLE t(k TEXT PRIMARY KEY, u INTEGER UNIQUE, parent TEXT REFERENCES t(u))",
        "CREATE TABLE c(x REFERENCES t ON UPDATE CASCADE)",
        "INSERT INTO t VALUES ('a', 5, '5')",
        "PRAGMA foreign_keys = ON",
        "UPDATE t SET k = 'b' WHERE k = 'a'",
        "SELECT * FROM t",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE of a self-referencing UNIQUE parent: NO ACTION keeps the old row as a child of the new key; CASCADE deletes it first (#266, row 12)",
      [
        "CREATE TABLE t1(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, p TEXT REFERENCES t1(u))",
        "INSERT INTO t1 VALUES (1, 10, '20')",
        "CREATE TABLE t2(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, p TEXT REFERENCES t2(u) ON UPDATE CASCADE)",
        "INSERT INTO t2 VALUES (1, 10, '20')",
        "PRAGMA foreign_keys = ON",
        "UPDATE t1 SET u = 20 WHERE id = 1",
        "UPDATE t2 SET u = 20 WHERE id = 1",
        "SELECT * FROM t1",
        "SELECT * FROM t2",
      ] + FINISH)
    list << TriggerScenario.new("at the boundary: ON UPDATE CASCADE on a NOCASE key changed only in case does not run (#267, row 19)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT COLLATE NOCASE PRIMARY KEY) WITHOUT ROWID",
        "CREATE TABLE c(x TEXT REFERENCES p(k) ON UPDATE CASCADE)",
        "INSERT INTO p VALUES ('a')",
        "INSERT INTO c VALUES ('a')",
        "UPDATE p SET k = 'A' WHERE k = 'a'",
        "SELECT * FROM p",
        "SELECT * FROM c",
      ] + FINISH)
    list << TriggerScenario.new("ON UPDATE CASCADE, SET NULL and SET DEFAULT compare the old and new key with the parent column's collation: NOCASE and RTRIM (#267)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT COLLATE NOCASE PRIMARY KEY) WITHOUT ROWID",
        "CREATE TABLE c1(x TEXT REFERENCES p(k) ON UPDATE CASCADE)",
        "CREATE TABLE c2(x TEXT REFERENCES p(k) ON UPDATE SET NULL)",
        "CREATE TABLE c3(x TEXT DEFAULT 'z' REFERENCES p(k) ON UPDATE SET DEFAULT)",
        "INSERT INTO p VALUES ('a')",
        "INSERT INTO c1 VALUES ('a')",
        "INSERT INTO c2 VALUES ('a')",
        "INSERT INTO c3 VALUES ('a')",
        "UPDATE p SET k = 'A' WHERE k = 'a'",
        "SELECT * FROM p",
        "SELECT * FROM c1",
        "SELECT * FROM c2",
        "SELECT * FROM c3",
        "CREATE TABLE r(k TEXT COLLATE RTRIM PRIMARY KEY)",
        "CREATE TABLE d1(x TEXT REFERENCES r(k) ON UPDATE CASCADE)",
        "CREATE TABLE d2(x TEXT REFERENCES r(k) ON UPDATE SET NULL)",
        "CREATE TABLE d3(x TEXT DEFAULT 'z' REFERENCES r(k) ON UPDATE SET DEFAULT)",
        "INSERT INTO r VALUES ('b')",
        "INSERT INTO d1 VALUES ('b')",
        "INSERT INTO d2 VALUES ('b')",
        "INSERT INTO d3 VALUES ('b')",
        "UPDATE r SET k = 'b  ' WHERE k = 'b'",
        "SELECT '[' || k || ']' FROM r",
        "SELECT '[' || x || ']' FROM d1",
        "SELECT x FROM d2",
        "SELECT x FROM d3",
        "UPDATE r SET k = 'c' WHERE k = 'b'",
        "SELECT k FROM r",
        "SELECT x FROM d1",
        "SELECT x FROM d2",
      ] + FINISH)
    list << TriggerScenario.new("ON UPDATE CASCADE reads the parent row as it was before a BEFORE UPDATE trigger changed it (#268, row 20)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(id INTEGER PRIMARY KEY, u INTEGER UNIQUE)",
        "CREATE TABLE c(x REFERENCES p(u) ON UPDATE CASCADE)",
        "INSERT INTO p VALUES (1, 10)",
        "INSERT INTO c VALUES (10)",
        "CREATE TRIGGER tr BEFORE UPDATE ON p BEGIN UPDATE p SET u = 11 WHERE id = 1; END",
        "UPDATE p SET u = 20 WHERE id = 1",
        "SELECT * FROM p",
        "SELECT * FROM c",
      ] + FINISH)
    list << TriggerScenario.new("ON UPDATE SET NULL and a NO ACTION key read the parent row as it was before a BEFORE UPDATE trigger changed it (#268)",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(id INTEGER PRIMARY KEY, u INTEGER UNIQUE)",
        "CREATE TABLE c(x REFERENCES p(u) ON UPDATE SET NULL)",
        "INSERT INTO p VALUES (1, 10)",
        "INSERT INTO c VALUES (10)",
        "CREATE TRIGGER tr BEFORE UPDATE ON p BEGIN UPDATE p SET u = 11 WHERE id = 1; END",
        "UPDATE p SET u = 20 WHERE id = 1",
        "SELECT * FROM p",
        "SELECT * FROM c",
        "CREATE TABLE q(id INTEGER PRIMARY KEY, u INTEGER UNIQUE)",
        "CREATE TABLE d(x REFERENCES q(u))",
        "INSERT INTO q VALUES (1, 10)",
        "PRAGMA foreign_keys = OFF",
        "INSERT INTO d VALUES (11)",
        "PRAGMA foreign_keys = ON",
        "CREATE TRIGGER tq BEFORE UPDATE ON q BEGIN UPDATE q SET u = 11 WHERE id = 1; END",
        "UPDATE q SET u = 20 WHERE id = 1",
        "SELECT * FROM q",
        "SELECT * FROM d",
      ] + FINISH)
    list
  end
end

describe "Grant::SQLiteEngine::Query::WriteRun#update_row foreign keys against C SQLite 3.51.0" do
  linked = SQLiteSQLOracle.version.split(' ').first
  if linked == "3.51.0"
    UpdateForeignKeyOrderFixture.list_of_scenarios.each do |scenario|
      it "matches C: #{scenario.name}" do
        report = TriggerReport.new
        work = File.join(Dir.tempdir, "grant-update-fk-order-#{Random::Secure.hex(6)}")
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
    pending "matches C for an UPDATE's foreign key order (the linked libsqlite3 is #{linked})"
  end
end
