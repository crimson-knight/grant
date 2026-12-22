require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# C SQLite 3.51.0 compiles a whole write while it prepares it: every DO
# UPDATE a constraint check can reach, and every trigger that a DO UPDATE, a
# REPLACE delete or a foreign key action can fire. One that does not compile
# refuses the statement, whether or not a row would run it (#452). Errors,
# changes() and stored rows are compared with C.
private def matches_c(description : String, statements : Enumerable(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-late-programs-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, statements.to_a))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

private TABLE = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE, d UNIQUE)", "INSERT INTO t VALUES (1, 1, 1, 1), (2, 2, 2, 2)"]
private USERS = ["CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT UNIQUE, name TEXT, n INTEGER)", "INSERT INTO users(email, name, n) VALUES ('a', 'A', 1), ('b', 'B', 2)"]

# Each of *writes* on its own tables: *setup*, the write, changes() and the
# rows of *table*.
private def each_matches_c(description : String, setup : Array(String), writes : Enumerable(String), table : String = "t") : Nil
  writes.each { |sql| matches_c "#{description}: #{sql}", setup + [sql, "SELECT changes()", "SELECT * FROM #{table}"] }
end

# A trigger *name* whose body writes a table that is gone.
private def broken(name : String, fires : String, table : String = "t") : String
  "CREATE TRIGGER #{name} #{fires} ON #{table} BEGIN INSERT INTO gone_#{name} VALUES (1); END"
end

describe "SQLite engine: an upsert is compiled whole when it is prepared" do
  misspelled = "INSERT INTO users(email, name, n) VALUES ('new', 'x', 1), ('a', 'y', 2), ('b', 'z', 3) ON CONFLICT(email) DO UPDATE SET name = excluded.nmae"
  matches_c "leaves nothing of a refused upsert in a transaction", USERS + ["BEGIN", misspelled, "SELECT changes()", "COMMIT", "SELECT * FROM users"]
  matches_c "refuses a misspelled column when nothing conflicts", USERS + [misspelled.sub("('a', 'y', 2), ('b', 'z', 3)", "('c', 'y', 2)"), "SELECT * FROM users"]
  matches_c "stores the rows of a valid upsert, whether or not one conflicts", USERS + [misspelled.sub("nmae", "name"), misspelled.sub("nmae", "name").sub("'new'", "'other'"), "SELECT changes()", "SELECT * FROM users"]

  setup = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "CREATE TABLE u(x INTEGER PRIMARY KEY, y TEXT)", "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)"]
  {"count(*)", "sum(excluded.a)", "(SELECT sum(t.a) FROM u)", "(SELECT x FROM u ORDER BY excluded.a)", "(SELECT x FROM u LIMIT t.a)", "nosuch", "excluded.nosuch", "nofunc(1)"}.each do |form|
    each_matches_c "refuses an invalid value or WHERE", setup, {9, 2}.flat_map { |key|
      ["INSERT INTO t(a, c) VALUES (20, #{key}) ON CONFLICT(c) DO UPDATE SET b = #{form}", "INSERT INTO t(a, c) VALUES (20, #{key}) ON CONFLICT(c) DO UPDATE SET b = 1 WHERE #{form}"]
    }
  end

  each_matches_c "refuses the first error in C's order", TABLE, {
    "INSERT INTO t(c) VALUES (9) ON CONFLICT(d) DO UPDATE SET b = one ON CONFLICT(c) DO UPDATE SET b = two", "INSERT INTO t(a, c) VALUES (9, 9) ON CONFLICT(c) DO UPDATE SET b = one ON CONFLICT(a) DO UPDATE SET b = two",
    "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET nocol = 1", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = nosuch, nocol = 1", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET nocol = 1, b = nosuch",
    "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = nosuch WHERE nowhere", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = nosuch RETURNING noret", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = 1 RETURNING noret",
    "INSERT INTO t(c) VALUES (9) ON CONFLICT(b) DO UPDATE SET b = nosuch", "INSERT INTO t(nocol) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = nosuch", "INSERT INTO t(c) VALUES (nosrc) ON CONFLICT(c) DO UPDATE SET b = nosuch",
    "INSERT INTO t(c) SELECT 9 WHERE 0 ON CONFLICT(c) DO UPDATE SET b = nosuch", "INSERT OR IGNORE INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = nosuch", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = 1 ON CONFLICT DO UPDATE SET b = nosuch",
  }
  # Grant does not run window functions; what C refuses beside one is refused.
  window = "(SELECT row_number() OVER () FROM u)"
  setup = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE, g AS (b + 1))", "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)", "CREATE TABLE u(x INTEGER PRIMARY KEY, y)", "INSERT INTO u VALUES (1, 1), (2, 2)"]
  {1, 9}.each do |key|
    each_matches_c "refuses an invalid SET list or WHERE beside a value Grant cannot run", setup, {
      "b = 7, nocol = #{window}", "b = #{window}, nocol = 1", "b = 7, g = #{window}", "b = #{window}, g = 1", "nocol = #{window}, b = 7", "b = #{window}, c = nosuch", "b = nosuch, nocol = #{window}",
      "b = #{window} WHERE nosuch", "b = 1, c = #{window} WHERE count(*)",
    }.map { |list| "INSERT INTO t(c) VALUES (#{key}) ON CONFLICT(c) DO UPDATE SET #{list}" }
  end
  each_matches_c "accepts a wrong name in a clause no constraint check reaches", TABLE, {
    "INSERT INTO t(c) VALUES (9) ON CONFLICT(a) DO UPDATE SET b = nosuch", "INSERT INTO t(c) VALUES (9) ON CONFLICT(a) DO UPDATE SET nocol = 1", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = 1 ON CONFLICT(c) DO UPDATE SET b = nosuch",
  }
  each_matches_c "refuses the same name once the check reaches it", TABLE, {"INSERT INTO t(a, c) VALUES (9, 9) ON CONFLICT(a) DO UPDATE SET b = nosuch", "INSERT INTO t(a, c) VALUES (9, 9) ON CONFLICT(a) DO UPDATE SET nocol = 1"}
  each_matches_c "accepts any DO UPDATE on a table without a key", ["CREATE TABLE t(b)"], {"INSERT INTO t VALUES (9) ON CONFLICT DO UPDATE SET b = nosuch"}
  each_matches_c "refuses one in a trigger the statement fires", ["CREATE TABLE q(z)", "CREATE TABLE t(a INTEGER PRIMARY KEY, c UNIQUE, m)", "CREATE TRIGGER g AFTER INSERT ON q BEGIN INSERT INTO t(c) VALUES (new.z) ON CONFLICT(c) DO UPDATE SET m = new.nope; END"],
    {"INSERT INTO q VALUES (1)", "INSERT INTO q SELECT 1 WHERE 0"}
end

describe "SQLite engine: triggers a write can fire are compiled when it is prepared" do
  write = "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO UPDATE SET b = "
  {"AFTER UPDATE", "BEFORE UPDATE", "AFTER UPDATE OF b"}.each { |fires| each_matches_c "refuses #{fires} fired by a DO UPDATE", TABLE + [broken("g", fires)], {write + "1", write + "nosuch"} }
  each_matches_c "accepts one the DO UPDATE does not fire", TABLE + [broken("g", "AFTER UPDATE OF d")], {write + "1"}
  # C matches UPDATE OF against the names as the SET list writes them.
  log = ["CREATE TABLE log(n)", "CREATE TRIGGER g AFTER UPDATE OF a ON t BEGIN INSERT INTO log VALUES ('a'); END", "CREATE TRIGGER h BEFORE UPDATE OF rowid ON t BEGIN INSERT INTO log VALUES ('rowid'); END"]
  {"a", "rowid", "_rowid_", "A", "ROWID"}.each do |name|
    upsert = "INSERT INTO t(c) VALUES (1) ON CONFLICT(c) DO UPDATE SET #{name} = 5"
    each_matches_c "compiles UPDATE OF a only for a SET list that writes it", TABLE + [broken("g", "AFTER UPDATE OF a")], {upsert, "UPDATE t SET #{name} = 5 WHERE c = 1"}
    each_matches_c "compiles UPDATE OF rowid only for a SET list that writes it", TABLE + [broken("g", "AFTER UPDATE OF rowid")], {upsert, "UPDATE t SET #{name} = 5 WHERE c = 1"}
    each_matches_c "fires the one whose name is written", TABLE + log, {upsert, "UPDATE t SET #{name} = 5 WHERE c = 1"}, table: "log"
  end
  each_matches_c "refuses the first error: a DO UPDATE before AFTER INSERT", TABLE + [broken("g", "AFTER INSERT")], {write + "1", write + "nosuch", "INSERT INTO t(c) VALUES (9) RETURNING noret"}
  each_matches_c "refuses the first error: BEFORE INSERT before a DO UPDATE", TABLE + [broken("g", "BEFORE INSERT"), broken("h", "AFTER INSERT")], {write + "1", write + "nosuch", "INSERT INTO t(c) VALUES (9) RETURNING noret"}
  each_matches_c "refuses the first error: UPDATE triggers before RETURNING", TABLE + [broken("g", "BEFORE UPDATE"), broken("h", "AFTER UPDATE")], {write + "1 RETURNING noret", "UPDATE t SET c = 5 WHERE a = 1 RETURNING noret"}

  recursive = ["PRAGMA recursive_triggers = 1"]
  each_matches_c "refuses one a REPLACE delete fires", recursive + TABLE + [broken("g", "AFTER DELETE")], {"REPLACE INTO t(c) VALUES (9)", "UPDATE OR REPLACE t SET c = 9 WHERE a = 1", "INSERT INTO t(c) VALUES (9) ON CONFLICT(c) DO NOTHING"}
  each_matches_c "accepts one no REPLACE delete fires", recursive + TABLE + [broken("g", "AFTER DELETE")], {"UPDATE OR REPLACE t SET b = 9 WHERE a = 1", "INSERT INTO t(c) VALUES (9)"}
  each_matches_c "accepts it with recursive_triggers off", TABLE + [broken("g", "AFTER DELETE")], {"REPLACE INTO t(c) VALUES (9)", "REPLACE INTO t(c) VALUES (1)", "UPDATE OR REPLACE t SET c = 9 WHERE a = 1"}
  each_matches_c "follows recursive_triggers when it changes", TABLE + [broken("g", "AFTER DELETE"), "REPLACE INTO t(c) VALUES (9)"] + recursive, {"REPLACE INTO t(c) VALUES (9)"}

  parent = ["PRAGMA foreign_keys = 1", "CREATE TABLE t(a INTEGER PRIMARY KEY, b)", "INSERT INTO t VALUES (1, 1), (2, 2)"]
  {"ON DELETE CASCADE", "ON DELETE SET NULL", "ON DELETE SET DEFAULT", "ON UPDATE CASCADE", "ON UPDATE SET NULL", "ON DELETE RESTRICT"}.each do |action|
    {"DELETE", "UPDATE"}.each do |event|
      each_matches_c "with #{action} and a broken AFTER #{event} trigger on the child", parent + ["CREATE TABLE k(x REFERENCES t(a) #{action})", broken("g", "AFTER #{event}", "k")],
        {"DELETE FROM t WHERE a = 1", "UPDATE t SET a = 5 WHERE a = 1", "UPDATE t SET b = 5 WHERE a = 1", "REPLACE INTO t VALUES (7, 7)", "INSERT INTO t VALUES (7, 7) ON CONFLICT(a) DO UPDATE SET a = 9"}
    end
  end
  each_matches_c "reaches the second child of a cascade", parent + ["CREATE TABLE k(x REFERENCES t(a) ON DELETE CASCADE, y PRIMARY KEY)", "CREATE TABLE kk(z REFERENCES k(y) ON DELETE CASCADE)", broken("g", "AFTER DELETE", "kk")],
    {"DELETE FROM t WHERE a = 1", "DELETE FROM t WHERE 0", "UPDATE t SET b = 3"}
  each_matches_c "reaches the action of a write in a trigger", parent + ["CREATE TABLE k(x REFERENCES t(a) ON DELETE CASCADE)", broken("g", "AFTER DELETE", "k"), "CREATE TABLE q(z)", "CREATE TRIGGER h AFTER INSERT ON q BEGIN DELETE FROM t; END"], {"INSERT INTO q VALUES (1)", "INSERT INTO q SELECT 1 WHERE 0"}
  each_matches_c "refuses a missing parent table before any trigger", ["PRAGMA foreign_keys = 1", "CREATE TABLE t(a INTEGER PRIMARY KEY, c UNIQUE, m REFERENCES nop(x))", broken("g", "BEFORE INSERT"), broken("h", "AFTER UPDATE"), broken("i", "AFTER DELETE")],
    {"INSERT INTO t(c) VALUES (1)", "INSERT INTO t(c) VALUES (1) ON CONFLICT(c) DO UPDATE SET m = nosuch", "INSERT INTO t(c) VALUES (1) RETURNING noret", "UPDATE t SET m = 1", "DELETE FROM t"}
  each_matches_c "reaches a DO UPDATE in an INSTEAD OF trigger", TABLE + ["CREATE VIEW v AS SELECT b, c FROM t", broken("g", "AFTER UPDATE"), "CREATE TRIGGER h INSTEAD OF INSERT ON v BEGIN INSERT INTO t(b, c) VALUES (new.b, new.c) ON CONFLICT(c) DO UPDATE SET b = 5; END"], {"INSERT INTO v VALUES (3, 3)", "INSERT INTO v SELECT 3, 3 WHERE 0"}
end

describe "SQLite engine: a DEFAULT is compiled when the write that needs it is prepared" do
  setup = ["CREATE TABLE t(a UNIQUE, b DEFAULT (nofunc(1)))", "INSERT INTO t VALUES (0, 0)"]
  each_matches_c "refuses a DEFAULT whose function is missing", setup, {"INSERT INTO t(a) VALUES (1)", "INSERT INTO t(a) SELECT 1 WHERE 0", "INSERT INTO t DEFAULT VALUES", "INSERT INTO t(a) VALUES (1) ON CONFLICT(a) DO UPDATE SET a = nosuch"}
  each_matches_c "accepts the INSERT that gives the column a value", setup, {"INSERT INTO t(a, b) VALUES (1, 2)", "INSERT INTO t VALUES (1, 2)", "INSERT INTO t(a, b) VALUES (0, 2) ON CONFLICT(a) DO UPDATE SET b = 5"}
  each_matches_c "names the function before a broken trigger", setup + [broken("g", "BEFORE INSERT")], {"INSERT INTO t(a) VALUES (1)", "INSERT INTO t(a, b) VALUES (1, 1)"}
  {"abs(1, 2)", "count(1)", "coalesce(1)", "1 + nofunc(2) + nob(1)"}.each { |default| each_matches_c "names the last function it cannot call in #{default}", ["CREATE TABLE t(a, b DEFAULT (#{default}))"], {"INSERT INTO t(a) VALUES (1)"} }
  each_matches_c "names the last column's", ["CREATE TABLE t(a, b DEFAULT (nofunc(1)), c DEFAULT (nob(1)))"], {"INSERT INTO t(a) VALUES (1)", "INSERT INTO t(a, c) VALUES (1, 1)"}
  each_matches_c "is needed where REPLACE turns a NULL into it", ["CREATE TABLE t(a UNIQUE, b NOT NULL DEFAULT (nofunc(1)))"], {"INSERT OR REPLACE INTO t(a, b) SELECT 1, 2 WHERE 0", "INSERT INTO t(a, b) VALUES (1, 2)", "INSERT OR IGNORE INTO t(a, b) VALUES (1, 2)"}
  each_matches_c "is needed by ON DELETE SET DEFAULT", ["PRAGMA foreign_keys = 1", "CREATE TABLE t(a PRIMARY KEY)", "INSERT INTO t VALUES (1)", "CREATE TABLE k(x DEFAULT (nofunc(1)) REFERENCES t(a) ON DELETE SET DEFAULT)"], {"DELETE FROM t", "UPDATE t SET a = 2"}
end
