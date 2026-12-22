require "spec"
require "../../../support/sqlite_engine/replace_differential"
require "../../../support/sqlite_engine/trigger_differential"

# Foreign keys whose parent key is a WITHOUT ROWID table's PRIMARY KEY, on
# Grant's engine against C SQLite 3.51.0 (#253). C finds that key as an
# index of its own (sqlite3FkLocateIndex walks pTab->pIndex, the primary
# key index pPk among them), so the table can refer to itself or be any
# other table's parent; a key whose collation differs from its columns'
# is no parent key there, and C reports "foreign key mismatch". Every
# statement's rows, error, changes() and total_changes() are compared,
# then both files.
module WithoutRowidForeignKeyFixture
  FINISH = ["SELECT changes(), total_changes()", "PRAGMA foreign_key_check"]

  # t refers to itself through its INTEGER PRIMARY KEY (no rowid alias in
  # a WITHOUT ROWID table), with *action* for *event*.
  def self.self_reference(event : String, action : String) : Array(String)
    [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, parent INTEGER DEFAULT 1 REFERENCES t(id) ON #{event} #{action}, n INTEGER) WITHOUT ROWID",
      "INSERT INTO t VALUES (1, NULL, 0), (2, 1, 0), (3, 2, 0)",
    ]
  end

  def self.list_of_scenarios : Array(TriggerScenario)
    list = [] of TriggerScenario
    list << TriggerScenario.new("a self-reference through the INTEGER PRIMARY KEY: valid rows go in, an orphan is refused",
      self_reference("DELETE", "NO ACTION") + [
        "INSERT INTO t VALUES (4, 4, 0)",
        "INSERT INTO t VALUES (5, 99, 0)",
        "INSERT INTO t VALUES (6, NULL, 0), (7, 6, 0)",
        "UPDATE t SET parent = 77 WHERE id = 3",
        "UPDATE t SET parent = 1 WHERE id = 3",
        "DELETE FROM t WHERE id = 1",
        "SELECT * FROM t ORDER BY id",
      ] + FINISH)
    {"CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT"}.each do |action|
      list << TriggerScenario.new("a self-reference with ON DELETE #{action}",
        self_reference("DELETE", action) + [
          "DELETE FROM t WHERE id = 2",
          "SELECT * FROM t ORDER BY id",
        ] + FINISH)
      list << TriggerScenario.new("a self-reference with ON UPDATE #{action}",
        self_reference("UPDATE", action) + [
          "UPDATE t SET id = 20 WHERE id = 2",
          "SELECT * FROM t ORDER BY id",
        ] + FINISH)
    end
    list << TriggerScenario.new("a TEXT PRIMARY KEY parent, named and implied",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT PRIMARY KEY, v) WITHOUT ROWID",
        "CREATE TABLE c(x REFERENCES p(k) ON DELETE CASCADE, y REFERENCES p ON UPDATE CASCADE)",
        "INSERT INTO p VALUES ('a', 1), ('b', 2)",
        "INSERT INTO c VALUES ('a', 'b')",
        "INSERT INTO c VALUES ('z', 'a')",
        "INSERT INTO c VALUES ('a', 'z')",
        "UPDATE p SET k = 'bb' WHERE k = 'b'",
        "DELETE FROM p WHERE k = 'a'",
        "SELECT * FROM c ORDER BY rowid",
      ] + FINISH)
    list << TriggerScenario.new("a two-column PRIMARY KEY parent referred to in the other column order",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a, b, PRIMARY KEY(a, b)) WITHOUT ROWID",
        "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p(b, a))",
        "INSERT INTO p VALUES (1, 2)",
        "INSERT INTO c VALUES (2, 1)",
        "INSERT INTO c VALUES (1, 2)",
        "DELETE FROM p",
        "SELECT * FROM c ORDER BY rowid",
      ] + FINISH)
    list << TriggerScenario.new("a rowid table's UNIQUE(a, b) parent referred to as (b, a): a DELETE finds the child",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a, b, UNIQUE(a, b))",
        "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p(b, a) ON UPDATE CASCADE)",
        "INSERT INTO p VALUES (1, 2), (3, 4)",
        "INSERT INTO c VALUES (2, 1), (4, 3)",
        "DELETE FROM p WHERE a = 1",
        "UPDATE p SET b = 40 WHERE a = 3",
        "SELECT * FROM c ORDER BY rowid",
      ] + FINISH)
    list << TriggerScenario.new("at the boundary: a NOCASE column whose PRIMARY KEY keeps the column's collation is a parent key",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT COLLATE NOCASE PRIMARY KEY) WITHOUT ROWID",
        "CREATE TABLE c(x REFERENCES p(k))",
        "INSERT INTO p VALUES ('a')",
        "INSERT INTO c VALUES ('A')",
        "INSERT INTO c VALUES ('b')",
      ] + FINISH)
    list << TriggerScenario.new("just past the boundary: a PRIMARY KEY with another collation than its column is no parent key, C's mismatch",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT, PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID",
        "INSERT INTO p VALUES ('a')",
        "CREATE TABLE c(x REFERENCES p(k))",
        "INSERT INTO c VALUES ('a')",
      ] + FINISH)
    list << TriggerScenario.new("at the boundary: a key that names no columns takes a PRIMARY KEY with another collation than its column",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(k TEXT NOT NULL, PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID",
        "CREATE TABLE c(x REFERENCES p)",
        "INSERT INTO p VALUES ('a')",
        "INSERT INTO c VALUES ('A')",
        "INSERT INTO c VALUES ('b')",
        "DELETE FROM p",
        "SELECT * FROM c ORDER BY rowid",
      ] + FINISH)
    list << TriggerScenario.new("a self-reference through a NOCASE PRIMARY KEY compares the row's own values with BINARY",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE t(k TEXT NOT NULL, parent TEXT REFERENCES t, PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID",
        "INSERT INTO t VALUES ('a', 'a')",
        "INSERT INTO t VALUES ('b', 'B')",
        "INSERT INTO t VALUES ('c', 'A')",
        "SELECT * FROM t ORDER BY k",
      ] + FINISH)
    list << TriggerScenario.new("a self-reference whose child column stores the value as the key does: an INTEGER one converts '5'",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent INTEGER REFERENCES t(id)) WITHOUT ROWID",
        "INSERT INTO t VALUES (5, '5')",
        "INSERT INTO t VALUES (6, 6.0)",
        "INSERT INTO t VALUES (7, '07')",
        "CREATE TABLE u(id INTEGER NOT NULL PRIMARY KEY, parent REFERENCES u(id)) WITHOUT ROWID",
        "INSERT INTO u VALUES (6, 6.0)",
        "SELECT * FROM t ORDER BY id",
        "SELECT id, parent, typeof(parent) FROM u ORDER BY id",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE pointing a row at its own NOCASE DESC key in another case is refused; another row's key is found",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE n(k TEXT NOT NULL, p TEXT REFERENCES n, PRIMARY KEY(k COLLATE NOCASE DESC)) WITHOUT ROWID",
        "INSERT INTO n VALUES ('d', 'd'), ('e', NULL)",
        "UPDATE n SET p = 'D' WHERE k = 'd'",
        "UPDATE n SET p = 'D' WHERE k = 'e'",
        "UPDATE n SET p = 'd' WHERE k = 'd'",
        "SELECT * FROM n ORDER BY k",
      ] + FINISH)
    list << TriggerScenario.new("an UPDATE that assigns no key column checks no key, not even the table's own (sqlite3FkRequired)",
      [
        "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent TEXT REFERENCES t(id), v) WITHOUT ROWID",
        "INSERT INTO t VALUES (5, '5', 0), (6, '99', 0)",
        "PRAGMA foreign_keys = ON",
        "UPDATE t SET v = 1 WHERE id = 5",
        "UPDATE t SET v = 1 WHERE id = 6",
        "UPDATE t SET parent = parent WHERE id = 6",
        "SELECT * FROM t ORDER BY id",
      ] + FINISH)
    list << TriggerScenario.new("at the boundary: an UPDATE of another table's key column keeps the old row for the lookup (sqlite3FkRequired 1)",
      [
        "CREATE TABLE o(x INTEGER PRIMARY KEY)",
        "INSERT INTO o VALUES (1), (2)",
        "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent TEXT REFERENCES t(id), oo REFERENCES o(x)) WITHOUT ROWID",
        "INSERT INTO t VALUES (5, '5', 1)",
        "CREATE TABLE n(k TEXT NOT NULL, p TEXT REFERENCES n, oo REFERENCES o(x), PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID",
        "INSERT INTO n VALUES ('a', 'A', 1)",
        "PRAGMA foreign_keys = ON",
        "UPDATE t SET oo = 2 WHERE id = 5",
        "UPDATE n SET oo = 2 WHERE k = 'a'",
        "SELECT * FROM t ORDER BY id",
        "SELECT * FROM n ORDER BY k",
      ] + FINISH)
    {"", " WITHOUT ROWID"}.each do |kind|
      list << TriggerScenario.new("a generated child column that reads the assigned column is changed too#{kind.empty? ? " (rowid table)" : ""}",
        [
          "PRAGMA foreign_keys = ON",
          "CREATE TABLE g(id INTEGER NOT NULL PRIMARY KEY, a, p AS (a) REFERENCES g(id))#{kind}",
          "INSERT INTO g(id, a) VALUES (1, 1), (2, 2)",
          "UPDATE g SET a = 99 WHERE id = 1",
          "UPDATE g SET a = 2 WHERE id = 1",
          "SELECT id, a, p FROM g ORDER BY id",
        ] + FINISH)
    end
    list << TriggerScenario.new("a generated child column's key to another table is checked when the column it reads changes",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE o(x INTEGER PRIMARY KEY)",
        "INSERT INTO o VALUES (1), (2)",
        "CREATE TABLE g(id INTEGER PRIMARY KEY, a, b AS (a + 0), p AS (b) STORED REFERENCES o(x))",
        "INSERT INTO g(id, a) VALUES (1, 1)",
        "UPDATE g SET a = 99 WHERE id = 1",
        "UPDATE g SET a = 2 WHERE id = 1",
        "SELECT id, a, b, p FROM g ORDER BY id",
      ] + FINISH)
    list << TriggerScenario.new("a generated child column that reads the INTEGER PRIMARY KEY changes with it, assigned by name or as the rowid",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE o(x INTEGER PRIMARY KEY)",
        "INSERT INTO o VALUES (1), (2)",
        "CREATE TABLE g(id INTEGER PRIMARY KEY, p AS (id + 0) REFERENCES o(x))",
        "INSERT INTO g(id) VALUES (1)",
        "UPDATE g SET rowid = 99 WHERE id = 1",
        "UPDATE g SET id = 98 WHERE id = 1",
        "UPDATE g SET id = 2 WHERE id = 1",
        "SELECT id, p FROM g ORDER BY id",
      ] + FINISH)
    list << TriggerScenario.new("just past the boundary: a key naming part of a two-column PRIMARY KEY is no parent key, C's mismatch",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(a, b, PRIMARY KEY(a, b)) WITHOUT ROWID",
        "INSERT INTO p VALUES (1, 2)",
        "CREATE TABLE c(x REFERENCES p(a))",
        "INSERT INTO c VALUES (1)",
      ] + FINISH)
    list
  end
end

describe "Grant::SQLiteEngine::Query::ParentLookup.locate for a WITHOUT ROWID parent against C SQLite 3.51.0" do
  linked = SQLiteSQLOracle.version.split(' ').first
  if linked == "3.51.0"
    WithoutRowidForeignKeyFixture.list_of_scenarios.each do |scenario|
      it "matches C: #{scenario.name}" do
        report = TriggerReport.new
        work = File.join(Dir.tempdir, "grant-without-rowid-fk-#{Random::Secure.hex(6)}")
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
    pending "matches C for WITHOUT ROWID parent keys (the linked libsqlite3 is #{linked})"
  end
end

# C compares a row with itself by its stored values, so it refuses a row that is
# its own parent through another type once the old row is deleted, or not yet
# there. The engine compares it as any other parent (#382).
describe "a WITHOUT ROWID row that is its own parent through another type" do
  named = ReplaceDifferential::Named::CRefusedAValidKey
  on = "PRAGMA foreign_keys = ON"
  text = [on, "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent TEXT REFERENCES t(id), v) WITHOUT ROWID"]
  {"'5'", "5", "'05'"}.each do |value|
    ReplaceDifferential.check_named("is accepted: #{value} in a TEXT column under INTEGER 5", named, text + ["INSERT INTO t VALUES (5, #{value}, 0)"])
  end
  ReplaceDifferential.check_named("is accepted: '5' in a column without a type", named,
    [on, "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent REFERENCES t(id)) WITHOUT ROWID", "INSERT INTO t VALUES (5, '5')"])
  ReplaceDifferential.check("is refused when the value is another's: '6' under 5", text + ["INSERT INTO t VALUES (5, '6', 0)"])

  rows = text + ["INSERT INTO t VALUES (1, NULL, 0), (2, NULL, 0)"]
  {"UPDATE t SET parent = '1' WHERE id = 1", "UPDATE t SET parent = 1 WHERE id = 1", "UPDATE t SET id = 3, parent = 3 WHERE id = 1"}.each do |sql|
    ReplaceDifferential.check_named("is accepted from #{sql}", named, rows + [sql])
  end
  ReplaceDifferential.check("is found when it is another row's key", rows + ["UPDATE t SET parent = '1' WHERE id = 2"])

  # ON UPDATE CASCADE makes C delete the old row first (sqlite3FkRequired 2);
  # with NO ACTION the look-up still finds it.
  {" ON UPDATE NO ACTION" => [] of ReplaceDifferential::Named, " ON UPDATE CASCADE" => [named]}.each do |action, list_of_named|
    if SQLiteEngineReferenceLibrary.linked?
      it "is accepted from an UPDATE of a UNIQUE column another table names#{action}" do
        result = ReplaceDifferential.run([
          "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent TEXT REFERENCES t(id), u UNIQUE) WITHOUT ROWID",
          "CREATE TABLE c(x REFERENCES t(u)#{action})", "INSERT INTO t VALUES (5, '5', 1)", on, "UPDATE t SET u = 9 WHERE id = 5",
        ])
        result.difference.should be_nil
        result.list_of_named.should eq(list_of_named)
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("an UPDATE of a UNIQUE column another table names#{action}")
    end
  end
end
