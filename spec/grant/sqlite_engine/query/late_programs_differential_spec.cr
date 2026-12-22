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

describe "SQLite engine: a valid upsert with a value only Grant cannot run" do
  window = "INSERT INTO t(b) VALUES (%d) ON CONFLICT(b) DO UPDATE SET a = 9, b = (SELECT row_number() OVER () FROM t)"
  rows_of = ->(session : Grant::SQLiteEngine::Query::Session, sql : String) do
    query = session.prepare(sql)
    rows = [] of Array(Grant::SQLiteEngine::Value)
    while query.step
      rows << query.row.dup
    end
    rows
  end
  new_session = -> do
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE t(a, b UNIQUE)", "INSERT INTO t VALUES (1, 1)"].each { |sql| rows_of.call(session, sql) }
    session
  end

  it "stores a row that conflicts with none" do
    session = new_session.call
    rows_of.call(session, window % 2)
    rows_of.call(session, "SELECT a, b FROM t ORDER BY b").should eq([[1_i64, 1_i64], [nil, 2_i64]])
  end

  it "changes nothing at the first conflict" do
    session = new_session.call
    expect_raises(Grant::SQLiteEngine::UnsupportedSQL, /row_number/) { rows_of.call(session, window % 1) }
    rows_of.call(session, "SELECT a, b FROM t").should eq([[1_i64, 1_i64]])
  end
end

# Forms Grant refused only at a conflict before every DO UPDATE was compiled at
# prepare. C runs each, so the row that meets no conflict is stored too.
describe "SQLite engine: a valid DO UPDATE is accepted whether or not a row conflicts" do
  setup = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)", "CREATE TABLE w(v)", "INSERT INTO w VALUES (7)", "CREATE TABLE u(x INTEGER PRIMARY KEY)", "INSERT INTO u VALUES (1), (2)"]
  {8, 1}.each do |key|
    each_matches_c "reads the INSERT's WITH", setup, {
      "WITH w(v) AS (SELECT 42) INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE SET b = (SELECT v FROM w)",
      "WITH q(v) AS (SELECT 42) INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE SET b = 5 WHERE 42 IN (SELECT v FROM q)",
      "WITH q(v) AS (SELECT 42) INSERT INTO t(a, c) SELECT 8, #{key} FROM q WHERE 1 ON CONFLICT(c) DO UPDATE SET b = (SELECT v + excluded.a + t.a FROM q)",
      "WITH RECURSIVE q(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM q WHERE v < 5) INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(v) FROM q)",
      "WITH t(v) AS (SELECT 42) INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE SET b = (SELECT v FROM t)",
      "WITH q(v) AS (SELECT 42) INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE SET b = (SELECT nosuch FROM q)",
      "INSERT INTO t(a, c) WITH q(v) AS (SELECT 42) SELECT 8, #{key} FROM q WHERE 1 ON CONFLICT(c) DO UPDATE SET b = (SELECT v FROM q)",
      "WITH q(v) AS (SELECT 42) INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE SET nocol = (SELECT v FROM q)",
    }
    hex = {"0x00000000000000001", "-0x00000000000000001", "0x0000000000000000000FFFFFFFFFFFFFFFF", "0x00000000000000000", "0x10000000000000000"}
    each_matches_c "reads a hex literal with leading zeros", setup, hex.flat_map { |literal|
      {"SET b = #{literal}", "SET b = 1 WHERE #{literal}"}.map { |set| "INSERT INTO t(a, c) VALUES (8, #{key}) ON CONFLICT(c) DO UPDATE #{set}" }.to_a
    }
  end
end

describe "SQLite engine: the target of an ON CONFLICT clause" do
  setup = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b UNIQUE, d)", "INSERT INTO t VALUES (1, 1, 5)"]
  each_matches_c "is the rowid by any of its names", setup, {"rowid", "OID", "_rowid_", "a", "t.a", "t.rowid", "rowid) WHERE (d > 1", "a) WHERE (d > 1", "a COLLATE binary", "rowid COLLATE binary", "q.rowid"}.map { |target| "INSERT INTO t VALUES (1, 9, 9) ON CONFLICT(#{target}) DO UPDATE SET d = excluded.d + 1" }
  each_matches_c "is a column named as the rowid is", ["CREATE TABLE t(oid UNIQUE, d)", "INSERT INTO t VALUES (1, 1)"], {"oid", "rowid"}.map { |target| "INSERT INTO t(rowid, oid) VALUES (1, 1) ON CONFLICT(#{target}) DO UPDATE SET d = 7" }
  each_matches_c "is no rowid of a WITHOUT ROWID table", ["CREATE TABLE t(k COLLATE nocase PRIMARY KEY, d) WITHOUT ROWID", "INSERT INTO t VALUES ('x', 1)"], {"rowid", "k", "k) WHERE (d", "k COLLATE nocase", "k COLLATE binary", "t.k", "d"}.map { |target| "INSERT INTO t VALUES ('X', 9) ON CONFLICT(#{target}) DO UPDATE SET d = 7" }
  each_matches_c "takes a WHERE that a full index has no use for", setup, {"b) WHERE (d > 2", "b) WHERE (nosuch", "b) WHERE (nofunc(1)", "b, b", "b, a", "t.b", "nosuch", "d", "b COLLATE binary", "b COLLATE nocase"}.map { |target| "INSERT INTO t VALUES (5, 1, 9) ON CONFLICT(#{target}) DO UPDATE SET d = 30" }
  each_matches_c "names the table by its alias", setup, {"q.b", "t.b"}.map { |target| "INSERT INTO t AS q VALUES (5, 1, 9) ON CONFLICT(#{target}) DO UPDATE SET d = q.d + 1" }
  partial = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, d)", "CREATE UNIQUE INDEX i ON t(b) WHERE d > 2", "INSERT INTO t VALUES (1, 1, 5)"]
  each_matches_c "needs the WHERE of a partial index", partial, {"b", "b) WHERE (d > 2", "b) WHERE (d > 3"}.map { |target| "INSERT INTO t VALUES (5, 1, 9) ON CONFLICT(#{target}) DO UPDATE SET d = 30" }

  addresses = ["CREATE TABLE t(a INTEGER PRIMARY KEY, email, n)", "CREATE UNIQUE INDEX i ON t(lower(email))", "INSERT INTO t VALUES (1, 'a@b', 0)"]
  {"A@b", "new"}.each do |email|
    each_matches_c "is an index expression, for #{email}", addresses, {"lower(email)", "LOWER(\"Email\")", "(lower(t.email))", "lower([email])", "lower(email) COLLATE binary", "lower(email) COLLATE nocase", "upper(email)", "lower(n)", "lower(nosuch)", "lower('email')", "email", "count(email)"}.map { |target| "INSERT INTO t(email, n) VALUES ('#{email}', 1) ON CONFLICT(#{target}) DO UPDATE SET n = n + 40" }
  end
  each_matches_c "is an index expression beside a column", ["CREATE TABLE t(a INTEGER PRIMARY KEY, email, n)", "CREATE UNIQUE INDEX i ON t(lower(email) COLLATE nocase, n, n || 'Xy')", "INSERT INTO t VALUES (1, 'a@b', 0)"],
    {"n, n || 'Xy', lower(email)", "lower(email) COLLATE nocase, n, n || 'Xy'", "lower(email) COLLATE binary, n, n || 'Xy'", "lower(email), n, n || 'xy'", "lower(email), n"}.map { |target| "INSERT INTO t(email, n) VALUES ('A@b', 0) ON CONFLICT(#{target}) DO UPDATE SET n = 40" }

  # Each in a trigger that only a DO UPDATE fires.
  fired = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (1, 1, 1)", "CREATE TABLE e(x UNIQUE, y)", "CREATE UNIQUE INDEX ei ON e(lower(y))", "CREATE VIEW v AS SELECT x, y FROM e", "CREATE TABLE log(z)", "CREATE TRIGGER vi INSTEAD OF UPDATE ON v BEGIN INSERT INTO log VALUES (new.x); END", "INSERT INTO e VALUES (1, 'q')"]
  {"INSERT INTO e(rowid, x) VALUES (1, 4) ON CONFLICT(rowid) DO UPDATE SET x = 5", "INSERT INTO e VALUES (3, 'Q') ON CONFLICT(lower(y)) DO UPDATE SET x = 5", "INSERT INTO e VALUES (1, 'z') ON CONFLICT(x) WHERE x > 0 DO UPDATE SET y = 'w'", "UPDATE v SET rowid = 5", "UPDATE v SET oid = 'x'", "UPDATE v SET y = 3, rowid = 5"}.each do |body|
    {"e", "log"}.each { |table| each_matches_c "is accepted in a trigger with #{body}, #{table}", fired + ["CREATE TRIGGER g AFTER UPDATE ON t BEGIN #{body}; END"], {9, 1}.map { |key| "INSERT INTO t(c) VALUES (#{key}) ON CONFLICT(c) DO UPDATE SET b = 2" }, table: table }
  end
end

describe "SQLite engine: an UPDATE of a view that sets the rowid" do
  view = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b)", "INSERT INTO t VALUES (1, 1), (2, 2)", "CREATE VIEW v AS SELECT a, b FROM t", "CREATE TABLE log(z)", "CREATE TRIGGER g INSTEAD OF UPDATE ON v BEGIN INSERT INTO log VALUES (new.a || '|' || new.b); END", "CREATE TRIGGER g2 INSTEAD OF UPDATE OF rowid ON v BEGIN INSERT INTO log VALUES ('rowid'); END"]
  each_matches_c "runs its triggers", view, {"UPDATE v SET rowid = 5", "UPDATE v SET oid = 5, b = 8", "UPDATE v SET rowid = '7' WHERE a = 2", "UPDATE v SET rowid = 'x'", "UPDATE v SET rowid = NULL", "UPDATE v SET rowid = nosuch", "UPDATE v SET rowed = 5"}, table: "log"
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
  # `INSERT INTO t SELECT * FROM s` compiles no DEFAULT where C copies the
  # stored rows, and compiles it where one of the copy's conditions fails.
  columns = "(a INTEGER PRIMARY KEY, b TEXT NOT NULL ON CONFLICT REPLACE DEFAULT (app(1)), c)"
  rows = ["INSERT INTO s VALUES (1, 'x', 1)"]
  copy = "INSERT INTO t SELECT * FROM s"
  each_matches_c "is not needed where C copies the table", ["CREATE TABLE t#{columns}", "CREATE TABLE s#{columns.sub(" ON CONFLICT REPLACE", "")}"] + rows, {
    copy, "INSERT INTO t SELECT * FROM main.s AS q", "INSERT OR ABORT INTO t SELECT * FROM s", "INSERT OR ROLLBACK INTO t SELECT * FROM s", "INSERT OR FAIL INTO t SELECT * FROM s", "INSERT OR IGNORE INTO t SELECT * FROM s", "INSERT OR REPLACE INTO t SELECT * FROM s",
    "INSERT INTO t(a, b, c) SELECT * FROM s", "INSERT INTO t SELECT a, b, c FROM s", "INSERT INTO t SELECT s.* FROM s", "INSERT INTO t SELECT * FROM s WHERE 1", "INSERT INTO t SELECT * FROM s ORDER BY a", "INSERT INTO t SELECT * FROM s LIMIT 5", "INSERT INTO t SELECT DISTINCT * FROM s",
    "INSERT INTO t SELECT ALL * FROM s", "INSERT INTO t SELECT * FROM s GROUP BY a", "INSERT INTO t SELECT * FROM (SELECT * FROM s)", "INSERT INTO t SELECT * FROM s UNION ALL SELECT * FROM s WHERE 0", "INSERT INTO t SELECT * FROM s RETURNING a", "WITH q AS (SELECT 1) INSERT INTO t SELECT * FROM s", "INSERT INTO t SELECT * FROM t",
  }
  {
    {columns, columns}, {columns, columns.sub("c)", "d)")}, {columns, columns.sub("c)", "c TEXT)")}, {columns, columns.sub("c)", "c COLLATE nocase)")}, {columns, columns.sub("c)", "c NOT NULL)")}, {columns.sub("c)", "c NOT NULL)"), columns},
    {columns, columns.sub("app(1)", "app(2)")}, {columns, columns.sub("c)", "c DEFAULT 1)")}, {columns.sub("c)", "c DEFAULT x)"), columns.sub("c)", "c DEFAULT 'x')")}, {columns.sub("c)", "c DEFAULT x)"), columns.sub("c)", "c DEFAULT x)")},
    {columns.sub(" PRIMARY KEY", ""), columns}, {columns, columns.sub(" PRIMARY KEY", "")}, {columns.sub(" PRIMARY KEY", ""), columns.sub(" PRIMARY KEY", "")}, {columns.sub("KEY", "KEY ON CONFLICT IGNORE"), columns}, {columns.sub("KEY", "KEY ON CONFLICT ROLLBACK"), columns}, {columns.sub("KEY", "KEY AUTOINCREMENT"), columns},
    {columns.sub("c)", "c UNIQUE)"), columns.sub("c)", "c UNIQUE)")}, {columns, columns.sub("c)", "c UNIQUE)")}, {columns.sub("c)", "c CHECK (c > 0))"), columns}, {columns.sub("c)", "c CHECK (c > 0))"), columns.sub("c)", "c, CONSTRAINT k CHECK (c > 0))")}, {columns, columns.sub("c)", "c CHECK (c > 0))")},
    {columns.sub("c)", "c REFERENCES s(a))"), columns}, {"#{columns} WITHOUT ROWID", "#{columns} WITHOUT ROWID"}, {columns, "#{columns} WITHOUT ROWID"}, {columns.sub("c)", "c ANY) STRICT"), columns}, {columns, columns.sub("c)", "c ANY) STRICT")},
  }.each do |table, source|
    each_matches_c "follows C's conditions for a copy of s#{source} to t#{table}", ["CREATE TABLE t#{table}", "CREATE TABLE s#{source}"] + rows, {copy}
  end
  {"t(c)", "t(c DESC)", "t(c COLLATE nocase)", "t(c) WHERE a > 0", "t(c + 1)", "t(c, b)"}.each do |index|
    {index, "t(c)", "t(c + 1)"}.each do |other|
      each_matches_c "copies with an index on #{index} from one on #{other}", ["CREATE TABLE t#{columns}", "CREATE TABLE s#{columns}", "CREATE INDEX i ON #{index}", "CREATE INDEX j ON s#{other.lchop("t")}"] + rows, {copy}
    end
  end
  # What the copy compares by meaning, and what it compares as written.
  checked = ->(check : String) { columns.sub("c)", "c CHECK (#{check}))") }
  {
    {"c > 0", "C > 0"}, {"c > 0", "\"c\" > 0"}, {"c > 0", "(c) > 0"}, {"c > 0", "c >= 0"}, {"c = 1", "c == 1"}, {"c <> 0", "c != 0"}, {"abs(c) > 0", "ABS(c) > 0"}, {"c IS NOT NULL", "c NOTNULL"}, {"c > 'x'", "c > 'X'"},
    {"c > 0", "0 < c"}, {"c > 0 AND c > 0", "c > 0"}, {"c > 0", "a > 0"}, {"c IS DISTINCT FROM 0", "c IS NOT 0"},
  }.each do |own, other|
    each_matches_c "compares CHECK (#{own}) and CHECK (#{other}) as C does", ["CREATE TABLE t#{checked.call(own)}", "CREATE TABLE s#{checked.call(other)}"] + rows, {copy}
  end
  each_matches_c "compares the columns of a CHECK by position", ["CREATE TABLE t#{checked.call("t.c > 0")}", "CREATE TABLE s#{columns.sub("c)", "d CHECK (s.d > 0))")}"] + rows, {copy}
  {"app( 1 )", " app(1) ", "APP(1)", "(app(1))"}.each do |default|
    each_matches_c "compares DEFAULT (app(1)) and DEFAULT (#{default}) as C does", ["CREATE TABLE t#{columns}", "CREATE TABLE s#{columns.sub("app(1)", default)}"] + rows, {copy}
  end
  {"DEFAULT 1", "DEFAULT (1)", "DEFAULT ( 1 )", "DEFAULT +1", "DEFAULT + 1", "DEFAULT x", "DEFAULT \"x\"", "DEFAULT (1 + 1)", "DEFAULT (1+1)"}.each_cons_pair do |own, other|
    each_matches_c "compares #{own} and #{other} as C does", ["CREATE TABLE t#{columns.sub("c)", "c #{own})")}", "CREATE TABLE s#{columns.sub("c)", "c #{other})")}"] + rows, {copy}
  end
  schema_columns = "type, name, tbl_name, rootpage, sql"
  {"sqlite_schema", "sqlite_master", "main.sqlite_schema", "SQLITE_Schema", "sqlite_temp_schema", "sqlite_schema WHERE 1"}.each do |schema_table|
    {schema_columns, schema_columns.sub("name,", "name TEXT NOT NULL ON CONFLICT REPLACE DEFAULT (app(1)),"), schema_columns.sub("name,", "name DEFAULT (app(1)),")}.each do |saved|
      each_matches_c "stores the rows of the schema table in (#{saved})", ["CREATE TABLE t(#{saved})", "CREATE TEMP TABLE r(a)"], {"INSERT INTO t SELECT * FROM #{schema_table}", "INSERT OR ROLLBACK INTO t SELECT * FROM #{schema_table}"}
    end
  end
  matches_c "stores the rows of the schema table in a trigger", ["CREATE TABLE t(#{schema_columns})", "CREATE TABLE r(a)", "CREATE TRIGGER g AFTER INSERT ON r BEGIN INSERT INTO t SELECT * FROM sqlite_schema; END", "INSERT INTO r VALUES (1)", "SELECT * FROM t"]
  each_matches_c "copies no table with an INSERT trigger", ["CREATE TABLE t#{columns}", "CREATE TABLE s#{columns}", "CREATE TRIGGER g AFTER INSERT ON t BEGIN SELECT 1; END"] + rows, {copy}
  each_matches_c "copies a table with an UPDATE trigger", ["CREATE TABLE t#{columns}", "CREATE TABLE s#{columns}", "CREATE TRIGGER g AFTER UPDATE ON t BEGIN SELECT 1; END"] + rows, {copy}
  each_matches_c "copies no table with a foreign key while they are enforced", ["PRAGMA foreign_keys = 1", "CREATE TABLE t#{columns.sub("c)", "c REFERENCES s(a))")}", "CREATE TABLE s#{columns}"] + rows, {copy}
  each_matches_c "copies from a view never, and from a TEMP table", ["CREATE TABLE t#{columns}", "CREATE TABLE r#{columns}", "CREATE VIEW v AS SELECT * FROM r", "CREATE TEMP TABLE s#{columns}"] + rows, {copy, "INSERT INTO t SELECT * FROM v"}
  each_matches_c "is needed by ON DELETE SET DEFAULT", ["PRAGMA foreign_keys = 1", "CREATE TABLE t(a PRIMARY KEY)", "INSERT INTO t VALUES (1)", "CREATE TABLE k(x DEFAULT (nofunc(1)) REFERENCES t(a) ON DELETE SET DEFAULT)"], {"DELETE FROM t", "UPDATE t SET a = 2"}
end
