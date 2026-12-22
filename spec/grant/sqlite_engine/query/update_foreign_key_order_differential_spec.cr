require "spec"
require "../../../support/sqlite_engine/replace_differential"
require "../../../support/sqlite_engine/trigger_differential"

# The foreign key work of an UPDATE in C SQLite 3.51.0's order, on Grant's
# engine against C (#259, #260, #265 to #268). sqlite3Update checks the old
# row (regOld, read before the BEFORE UPDATE triggers; the engine reads the
# stored row, foreign_key_orphan_difference_spec.cr), deletes the index
# entries it moves, or the whole old row when sqlite3FkRequired returns 2
# or the key changes, checks the new row against the b-trees as they are
# then, writes the new row, and runs the ON UPDATE actions only when the
# key changes under the parent column's collation. sqlite3FkLocateIndex
# takes a rowid table's PRIMARY KEY as it is for a key that names no
# columns. The rows of the design note that already matched C are covered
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
    list << TriggerScenario.new("ON UPDATE SET NULL after a BEFORE UPDATE trigger changed the parent key and cleared the child (#268)",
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

# With ON UPDATE CASCADE C deletes the old row first (#266, row 12) and then
# refuses the UPDATE, because it compares the row with itself by its stored
# values: TEXT '20' is not its own INTEGER 20 (#382). With NO ACTION the old row,
# still stored, is counted as a child that finds its parent, and C accepts.
describe "an UPDATE that gives an orphan a parent, itself" do
  {"" => [] of ReplaceDifferential::Named, " ON UPDATE CASCADE" => [ReplaceDifferential::Named::CRefusedAValidKey]}.each do |action, list_of_named|
    if SQLiteEngineReferenceLibrary.linked?
      it "is accepted with#{action.presence || " NO ACTION"}" do
        result = ReplaceDifferential.run([
          "CREATE TABLE t(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, p TEXT REFERENCES t(u)#{action})", "INSERT INTO t VALUES (1, 10, '20')",
          "PRAGMA foreign_keys = ON", "UPDATE t SET u = 20 WHERE id = 1",
        ])
        result.difference.should be_nil
        result.list_of_named.should eq(list_of_named)
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("an UPDATE that gives an orphan a parent#{action}")
    end
  end
end

# fkLookupParent compares a new row with itself by its stored values (#260,
# row 5): it refuses TEXT '5' under its own INTEGER 5 and 'a' under its own
# NOCASE 'A', though both rows have a parent. The engine compares them as it does
# for any other row, by the parent key's type and collation (#382).
describe "a new row that is its own parent through another type or case" do
  {"TEXT '5' for INTEGER 5"                           => {"INTEGER", "TEXT", "5, '5'", ""},
   "'a' for a NOCASE 'A'"                             => {"TEXT COLLATE NOCASE", "TEXT", "'A', 'a'", ""},
   "TEXT '5' for INTEGER 5, in a WITHOUT ROWID table" => {"INTEGER", "TEXT", "5, '5'", " WITHOUT ROWID"}}.each do |kind, parts|
    parent_type, child_type, values, without_rowid = parts
    table = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, u #{parent_type} UNIQUE, p #{child_type} REFERENCES t(u))#{without_rowid}"]
    ReplaceDifferential.check_named("is accepted: #{kind}", ReplaceDifferential::Named::CRefusedAValidKey, table + ["INSERT INTO t VALUES (1, #{values})"])
    ReplaceDifferential.check_named("is accepted from an UPDATE that sets the reference: #{kind} (#260, row 8)", ReplaceDifferential::Named::CRefusedAValidKey,
      table + ["INSERT INTO t VALUES (1, #{values.split(", ")[0]}, NULL)", "UPDATE t SET p = #{values.split(", ")[1]} WHERE id = 1"])
    ReplaceDifferential.check("is refused when its key is another's: #{kind}", table + ["INSERT INTO t VALUES (1, #{values.split(", ")[0]}, 'x')"])
  end
  ReplaceDifferential.check_named("is accepted from an UPDATE of another key that deletes the old row first (#265, row 11)", ReplaceDifferential::Named::CRefusedAValidKey,
    ["CREATE TABLE t(k TEXT PRIMARY KEY, u INTEGER UNIQUE, p TEXT REFERENCES t(u))", "CREATE TABLE c(x REFERENCES t ON UPDATE CASCADE)",
     "INSERT INTO t VALUES ('a', 5, '5')", "PRAGMA foreign_keys = ON", "UPDATE t SET k = 'b' WHERE k = 'a'"])
  ReplaceDifferential.check("matches C where both sides are stored alike",
    ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, p TEXT REFERENCES t(u))",
     "CREATE TABLE q(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, p INTEGER REFERENCES q(u))", "INSERT INTO q VALUES (1, 5, '5')"])
end
