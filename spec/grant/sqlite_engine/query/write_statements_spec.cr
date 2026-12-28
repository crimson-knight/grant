require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Fixed scenarios of writes, transactions and schema changes, each
# statement run on C SQLite and on Grant's engine and compared (rows,
# errors, changes(), last_insert_rowid(), total_changes()); after each
# scenario C reads both files and they must hold the same schema and rows,
# with the engine's passing C's integrity_check.
module WriteStatementsSpecFixture
  alias V = Grant::SQLiteEngine::Value

  SCENARIOS = {
    "inserts and rowids" => [
      "CREATE TABLE users (id INTEGER PRIMARY KEY, email VARCHAR(255) NOT NULL, name TEXT, age INTEGER, score REAL, flag BOOL DEFAULT 0)",
      "INSERT INTO users (email, name, age, score) VALUES ('a@x', 'Ada', 36, 9.5)",
      "INSERT INTO users (email, name, age, score) VALUES ('b@x', 'Bob', '17', '3')",
      "INSERT INTO users VALUES (10, 'c@x', 'Cy', NULL, 2, 1)",
      "INSERT INTO users (email) VALUES ('d@x'), ('e@x'), ('f@x')",
      "INSERT INTO users (id, email) VALUES ('20', 'g@x')",
      "INSERT INTO users (id, email) VALUES (2.5, 'h@x')",
      "INSERT INTO users (id, email) VALUES ('abc', 'h@x')",
      "INSERT INTO users (email) VALUES (NULL)",
      "INSERT INTO users (id, email) VALUES (1, 'dup@x')",
      "INSERT INTO users DEFAULT VALUES",
      "INSERT INTO users (nope) VALUES (1)",
      "INSERT INTO users (email, name) VALUES ('x')",
      "INSERT INTO users VALUES (1)",
      "INSERT INTO nope VALUES (1)",
      "SELECT * FROM users ORDER BY id",
    ],
    "big keys and the hidden rowid" => [
      "CREATE TABLE big_keys (id BIGINT PRIMARY KEY, note TEXT)",
      "INSERT INTO big_keys (id, note) VALUES (100, 'a')",
      "INSERT INTO big_keys (id, note) VALUES (50, 'b')",
      "INSERT INTO big_keys (id, note) VALUES (50, 'c')",
      "SELECT rowid, * FROM big_keys",
    ],
    "autoincrement" => [
      "CREATE TABLE posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)",
      "INSERT INTO posts (title) VALUES ('a'), ('b')",
      "DELETE FROM posts WHERE id = 2",
      "INSERT INTO posts (title) VALUES ('c')",
      "INSERT INTO posts (id, title) VALUES (100, 'd')",
      "DELETE FROM posts",
      "INSERT INTO posts (title) VALUES ('e')",
      "SELECT * FROM sqlite_sequence",
      "INSERT INTO posts (title) SELECT title FROM posts WHERE 0",
      "SELECT * FROM posts",
    ],
    "unique constraints and conflict clauses" => [
      "CREATE TABLE t (a INTEGER PRIMARY KEY, b TEXT UNIQUE, c INTEGER, d TEXT NOT NULL DEFAULT 'dd')",
      "CREATE UNIQUE INDEX t_c ON t (c)",
      "INSERT INTO t VALUES (1, 'x', 10, 'one')",
      "INSERT INTO t VALUES (2, 'x', 20, 'two')",
      "INSERT INTO t VALUES (3, 'y', 10, 'three')",
      "INSERT OR IGNORE INTO t VALUES (4, 'x', 40, 'four')",
      "INSERT OR REPLACE INTO t VALUES (5, 'x', 50, 'five')",
      "REPLACE INTO t VALUES (5, 'z', 10, NULL)",
      "INSERT OR REPLACE INTO t (a, b, c) VALUES (6, 'w', NULL)",
      "INSERT OR FAIL INTO t VALUES (7, 'p', 70, 'x'), (8, 'z', 80, 'y'), (9, 'q', 90, 'z')",
      "INSERT OR ABORT INTO t VALUES (11, 'r', 11, 'x'), (12, 'z', 12, 'y')",
      "INSERT INTO t (a, b, c, d) VALUES (13, 'n', 13, NULL)",
      "INSERT OR IGNORE INTO t (a, b, c, d) VALUES (14, 'n', 14, NULL)",
      "SELECT * FROM t ORDER BY a",
    ],
    "new rowids beside conflict clauses" => [
      "CREATE TABLE r (id INTEGER PRIMARY KEY, k TEXT UNIQUE, n INTEGER)",
      "INSERT INTO r (k, n) VALUES ('a', 1), ('b', 2)",
      "INSERT OR REPLACE INTO r (k, n) VALUES ('a', 3)",
      "REPLACE INTO r (k, n) VALUES ('b', 4), ('e', 5)",
      "INSERT INTO r (k, n) VALUES ('b', 6) ON CONFLICT (k) DO UPDATE SET n = excluded.n",
      "INSERT INTO r (k, n) VALUES ('c', 7) ON CONFLICT DO NOTHING",
      "INSERT OR IGNORE INTO r (k, n) VALUES ('c', 8), ('f', 9)",
      "INSERT INTO r (k, n) VALUES ('c', 10)",
      "DELETE FROM r WHERE id = (SELECT max(id) FROM r)",
      "INSERT INTO r (k) VALUES ('g'), ('h')",
      "SELECT rowid, * FROM r ORDER BY id",
    ],
    "composite keys" => [
      "CREATE TABLE memberships (user_id INTEGER, group_id INTEGER, role TEXT, PRIMARY KEY (user_id, group_id))",
      "INSERT INTO memberships VALUES (1, 1, 'a'), (1, 2, 'b')",
      "INSERT INTO memberships VALUES (1, 1, 'c')",
      "INSERT INTO memberships VALUES (NULL, 1, 'd'), (NULL, 1, 'e')",
      "UPDATE memberships SET group_id = 2 WHERE role = 'a'",
      "UPDATE memberships SET role = upper(role) WHERE user_id = 1",
      "SELECT rowid, * FROM memberships",
    ],
    "without rowid key check order" => [
      "CREATE TABLE a (c0, c2 UNIQUE, PRIMARY KEY (c0)) WITHOUT ROWID",
      "INSERT INTO a VALUES (1, 1)",
      "INSERT INTO a VALUES (1, 1)",
      "CREATE TABLE b (c0 PRIMARY KEY, c2 UNIQUE) WITHOUT ROWID",
      "INSERT INTO b VALUES (1, 1)",
      "INSERT INTO b VALUES (1, 1)",
      "CREATE TABLE c (c0 UNIQUE, c2 UNIQUE, PRIMARY KEY (c0)) WITHOUT ROWID",
      "INSERT INTO c VALUES (1, 1)",
      "INSERT INTO c VALUES (1, 1)",
      "CREATE TABLE d (c0 UNIQUE, c2 UNIQUE, c3 UNIQUE, PRIMARY KEY (c2)) WITHOUT ROWID",
      "INSERT INTO d VALUES (1, 1, 1)",
      "INSERT INTO d VALUES (1, 1, 1)",
      "CREATE TABLE e (c0 UNIQUE, c2 UNIQUE, PRIMARY KEY (c0)) WITHOUT ROWID",
      "CREATE UNIQUE INDEX e1 ON e (c2, c0)",
      "INSERT INTO e VALUES (1, 1)",
      "INSERT INTO e VALUES (1, 1)",
    ],
    "check constraints" => [
      "CREATE TABLE c (a INTEGER CHECK (a > 0), b TEXT, CONSTRAINT b_len CHECK (length(b) < 5), CHECK( a < 100 ))",
      "INSERT INTO c VALUES (1, 'ok')",
      "INSERT INTO c VALUES (0, 'ok')",
      "INSERT INTO c VALUES (5, 'toolong')",
      "INSERT INTO c VALUES (500, 'x')",
      "INSERT INTO c VALUES (NULL, NULL)",
      "INSERT OR IGNORE INTO c VALUES (-1, 'x')",
      "UPDATE c SET a = -5",
      "SELECT * FROM c",
    ],
    "upsert" => [
      "CREATE TABLE counters (name TEXT PRIMARY KEY, hits INTEGER NOT NULL DEFAULT 0, note TEXT)",
      "INSERT INTO counters (name, hits) VALUES ('a', 1) ON CONFLICT (name) DO UPDATE SET hits = hits + excluded.hits",
      "INSERT INTO counters (name, hits) VALUES ('a', 5) ON CONFLICT (name) DO UPDATE SET hits = hits + excluded.hits",
      "INSERT INTO counters (name, hits) VALUES ('a', 5) ON CONFLICT DO NOTHING",
      "INSERT INTO counters (name, hits) VALUES ('b', 2), ('a', 3) ON CONFLICT (name) DO UPDATE SET hits = excluded.hits, note = 'up' WHERE counters.hits < 100",
      "INSERT INTO counters (name, hits) VALUES ('a', 1) ON CONFLICT (hits) DO NOTHING",
      "CREATE TABLE items (id INTEGER PRIMARY KEY, sku TEXT UNIQUE, qty INTEGER)",
      "INSERT INTO items VALUES (1, 'x', 1)",
      "INSERT INTO items VALUES (1, 'y', 2) ON CONFLICT (id) DO UPDATE SET qty = excluded.qty, sku = excluded.sku",
      "INSERT INTO items VALUES (2, 'y', 3) ON CONFLICT (sku) DO UPDATE SET qty = qty + 10 RETURNING *",
      "INSERT INTO items VALUES (3, 'z', 3) ON CONFLICT DO UPDATE SET qty = 0 RETURNING id, qty",
      "SELECT * FROM counters ORDER BY name",
      "SELECT * FROM items",
    ],
    "returning" => [
      "CREATE TABLE r (id INTEGER PRIMARY KEY, v TEXT, n REAL)",
      "INSERT INTO r (v, n) VALUES ('a', 1), ('b', 2) RETURNING id, v, n * 2 AS twice",
      "INSERT INTO r (v) VALUES ('c') RETURNING *",
      "UPDATE r SET v = v || '!' WHERE id > 1 RETURNING id, v",
      "DELETE FROM r WHERE id = 1 RETURNING *",
      "DELETE FROM r RETURNING id",
    ],
    "update and delete" => [
      "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, age INTEGER, city TEXT)",
      "CREATE INDEX people_age ON people (age)",
      "INSERT INTO people (name, age, city) VALUES ('a', 30, 'x'), ('b', 40, 'y'), ('c', 50, 'x'), ('d', NULL, NULL)",
      "UPDATE people SET age = age + 1 WHERE city = 'x'",
      "UPDATE people SET age = '77' WHERE name = 'd'",
      "UPDATE people SET id = id + 10 WHERE age > 45",
      "UPDATE people SET id = 1 WHERE name = 'b'",
      "UPDATE people SET (name, city) = ('z', 'zz') WHERE id = 2",
      "UPDATE people SET nope = 1",
      "UPDATE nope SET a = 1",
      "UPDATE people SET rowid = 99 WHERE name = 'z'",
      "CREATE TABLE cities (code TEXT PRIMARY KEY, label TEXT)",
      "INSERT INTO cities VALUES ('x', 'Ex'), ('y', 'Why')",
      "UPDATE people SET city = cities.label FROM cities WHERE cities.code = people.city",
      "DELETE FROM people WHERE age IS NULL",
      "DELETE FROM people WHERE id IN (SELECT id FROM people WHERE age > 45)",
      "SELECT * FROM people ORDER BY id",
      "DELETE FROM people",
      "SELECT count(*) FROM people",
    ],
    "transactions and savepoints" => [
      "CREATE TABLE tx (id INTEGER PRIMARY KEY, v TEXT)",
      "BEGIN",
      "INSERT INTO tx (v) VALUES ('a')",
      "SAVEPOINT s1",
      "INSERT INTO tx (v) VALUES ('b')",
      "SAVEPOINT s2",
      "INSERT INTO tx (v) VALUES ('c')",
      "ROLLBACK TO s2",
      "INSERT INTO tx (v) VALUES ('d')",
      "RELEASE s1",
      "SELECT * FROM tx",
      "BEGIN",
      "COMMIT",
      "COMMIT",
      "BEGIN IMMEDIATE",
      "INSERT INTO tx (v) VALUES ('e')",
      "ROLLBACK",
      "ROLLBACK",
      "SAVEPOINT outer_sp",
      "INSERT INTO tx (v) VALUES ('f')",
      "RELEASE outer_sp",
      "ROLLBACK TO nope",
      "RELEASE nope",
      "BEGIN EXCLUSIVE",
      "INSERT INTO tx (id, v) VALUES (1, 'dup')",
      "INSERT INTO tx (v) VALUES ('g')",
      "END",
      "SELECT * FROM tx",
    ],
    "foreign keys" => [
      "PRAGMA foreign_keys = ON",
      "PRAGMA foreign_keys",
      "CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT)",
      "CREATE TABLE books (id INTEGER PRIMARY KEY, author_id INTEGER REFERENCES authors(id) ON DELETE CASCADE, title TEXT)",
      "CREATE TABLE notes (id INTEGER PRIMARY KEY, author_id INTEGER, body TEXT, FOREIGN KEY (author_id) REFERENCES authors (id) ON DELETE SET NULL ON UPDATE CASCADE)",
      "CREATE TABLE pins (id INTEGER PRIMARY KEY, author_id INTEGER REFERENCES authors ON DELETE RESTRICT)",
      "INSERT INTO authors VALUES (1, 'a'), (2, 'b'), (3, 'c')",
      "INSERT INTO books (author_id, title) VALUES (1, 'x'), (1, 'y'), (2, 'z')",
      "INSERT INTO books (author_id, title) VALUES (9, 'orphan')",
      "INSERT INTO books (author_id, title) VALUES (NULL, 'free')",
      "INSERT INTO notes (author_id, body) VALUES (1, 'n1'), (2, 'n2')",
      "INSERT INTO pins (author_id) VALUES (3)",
      "DELETE FROM authors WHERE id = 1",
      "UPDATE authors SET id = 20 WHERE id = 2",
      "DELETE FROM authors WHERE id = 3",
      "UPDATE books SET author_id = 99",
      "BEGIN",
      "PRAGMA defer_foreign_keys = ON",
      "INSERT INTO books (author_id, title) VALUES (77, 'later')",
      "INSERT INTO authors VALUES (77, 'late')",
      "COMMIT",
      "BEGIN",
      "PRAGMA defer_foreign_keys = ON",
      "INSERT INTO books (author_id, title) VALUES (78, 'never')",
      "COMMIT",
      "ROLLBACK",
      "PRAGMA defer_foreign_keys = OFF",
      "SELECT * FROM books ORDER BY id",
      "SELECT * FROM notes ORDER BY id",
      "DROP TABLE authors",
      "CREATE TABLE kids (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES nobody(id))",
      "INSERT INTO kids (parent_id) VALUES (1)",
      "CREATE TABLE dad (k TEXT)",
      "CREATE TABLE son (dad_k TEXT REFERENCES dad(k))",
      "INSERT INTO son VALUES ('x')",
    ],
    "schema changes" => [
      "CREATE TABLE s (id INTEGER PRIMARY KEY, a TEXT, b INTEGER)",
      "CREATE TABLE s (x)",
      "CREATE TABLE IF NOT EXISTS s (x)",
      "CREATE TABLE sqlite_mine (x)",
      "INSERT INTO s (a, b) VALUES ('one', 1), ('two', 2), ('two', 3)",
      "CREATE INDEX s_a ON s (a)",
      "CREATE INDEX s_a ON s (b)",
      "CREATE INDEX IF NOT EXISTS s_a ON s (b)",
      "CREATE UNIQUE INDEX s_a_unique ON s (a)",
      "CREATE INDEX s_missing ON s (zz)",
      "CREATE INDEX s_partial ON s (b) WHERE b > 1",
      "CREATE VIEW s_view AS SELECT a, b FROM s WHERE b > 1",
      "SELECT * FROM s_view ORDER BY b",
      "INSERT INTO s_view VALUES ('x', 9)",
      "CREATE VIEW s_view AS SELECT 1",
      "ALTER TABLE s ADD COLUMN c TEXT DEFAULT 'cc'",
      "ALTER TABLE s ADD COLUMN d INTEGER NOT NULL DEFAULT 4",
      "ALTER TABLE s ADD COLUMN e NOT NULL",
      "ALTER TABLE s ADD COLUMN a TEXT",
      "SELECT * FROM s ORDER BY id",
      "ALTER TABLE s RENAME COLUMN b TO bee",
      "ALTER TABLE s RENAME TO s2",
      "ALTER TABLE nope RENAME TO s3",
      "SELECT * FROM s2 ORDER BY id",
      "ALTER TABLE s2 DROP COLUMN c",
      "ALTER TABLE s2 DROP COLUMN bee",
      "ALTER TABLE s2 DROP COLUMN id",
      "SELECT * FROM s2 ORDER BY id",
      "DROP INDEX s_a",
      "DROP INDEX s_a",
      "DROP INDEX IF EXISTS s_a",
      "DROP VIEW s_view",
      "DROP TABLE s_view",
      "DROP TABLE s2",
      "DROP TABLE s2",
      "DROP TABLE IF EXISTS s2",
      "CREATE TABLE copied AS SELECT 1 AS one, 'two' AS two, 3.5 AS three, NULL AS four",
      "SELECT * FROM copied",
    ],
    "grant table rebuild" => [
      "CREATE TABLE widgets (id INTEGER PRIMARY KEY AUTOINCREMENT, name VARCHAR(255), price INTEGER)",
      "INSERT INTO widgets (name, price) VALUES ('a', 1), ('b', 2)",
      "BEGIN",
      "CREATE TABLE \"__grant_rebuild_widgets\" (id INTEGER PRIMARY KEY AUTOINCREMENT, name VARCHAR(255) NOT NULL, price INTEGER, created_at TIMESTAMP)",
      "INSERT INTO \"__grant_rebuild_widgets\" (id, name, price) SELECT id, name, price FROM widgets",
      "DROP TABLE widgets",
      "ALTER TABLE \"__grant_rebuild_widgets\" RENAME TO widgets",
      "COMMIT",
      "INSERT INTO widgets (name) VALUES ('c')",
      "SELECT * FROM widgets",
    ],
    "expression indexes" => [
      "CREATE TABLE authors (id INTEGER PRIMARY KEY, email TEXT, name TEXT COLLATE NOCASE, score INTEGER)",
      "INSERT INTO authors (email, name, score) VALUES ('A@x', 'Ada', 3), ('b@x', 'Bob', NULL)",
      "CREATE UNIQUE INDEX authors_lower_email ON authors ((lower(email)))",
      "CREATE INDEX authors_score ON authors (score * 2 DESC, (name))",
      "CREATE INDEX authors_text ON authors (\"not_a_column\", id)",
      "CREATE INDEX authors_nocase ON authors (upper(email) COLLATE NOCASE)",
      "INSERT INTO authors (email, name) VALUES ('a@X', 'Al')",
      "INSERT OR IGNORE INTO authors (email, name) VALUES ('a@X', 'Al')",
      "INSERT INTO authors (email, name, score) VALUES ('c@x', 'Cy', 7) ON CONFLICT DO NOTHING",
      "UPDATE authors SET email = 'B@X' WHERE id = 1",
      "UPDATE OR REPLACE authors SET email = 'B@X' WHERE id = 1",
      "UPDATE authors SET score = score + 1",
      "DELETE FROM authors WHERE lower(email) = 'c@x'",
      "CREATE INDEX authors_bad ON authors (lower(nope))",
      "CREATE INDEX authors_sub ON authors ((SELECT 1))",
      "PRAGMA index_info(authors_lower_email)",
      "PRAGMA index_xinfo(authors_score)",
      "PRAGMA index_list(authors)",
      "PRAGMA integrity_check",
      "SELECT * FROM authors ORDER BY id",
      "SELECT name, sql FROM sqlite_master WHERE type = 'index' ORDER BY name",
    ],
    "temp tables" => [
      "SELECT * FROM sqlite_temp_master",
      "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)",
      "INSERT INTO items (name) VALUES ('main row')",
      "CREATE TEMPORARY TABLE \"scratch\" (id INTEGER PRIMARY KEY AUTOINCREMENT, n INTEGER UNIQUE)",
      "CREATE TEMP TABLE items (id INTEGER PRIMARY KEY, name TEXT, extra TEXT)",
      "CREATE TABLE temp.scratch (x)",
      "CREATE TABLE temp.more (x)",
      "CREATE INDEX scratch_n ON scratch (n DESC)",
      "INSERT INTO scratch (n) VALUES (1), (2)",
      "INSERT INTO scratch (n) VALUES (2)",
      "INSERT INTO items (name, extra) VALUES ('temp row', 'e')",
      "INSERT INTO main.items (name) VALUES ('second main row')",
      "SELECT * FROM items",
      "SELECT * FROM main.items",
      "SELECT * FROM temp.items",
      "SELECT * FROM ITEMS",
      "SELECT * FROM Main.Items",
      "SELECT temp.items.extra, items.name FROM items",
      "SELECT main.items.name FROM main.items",
      "SELECT main.items.name FROM items",
      "SELECT temp.items.name FROM main.items",
      "SELECT temp.i.name FROM items AS i",
      "SELECT main.x.name FROM (SELECT name FROM items) AS x",
      "SELECT count(*) FROM scratch",
      "SELECT type, name, tbl_name, sql FROM sqlite_temp_master ORDER BY name",
      "SELECT type, name, tbl_name, sql FROM temp.sqlite_master ORDER BY name",
      "SELECT name FROM sqlite_master ORDER BY name",
      "SELECT * FROM temp.sqlite_sequence",
      "PRAGMA table_info(items)",
      "SELECT seq, name FROM pragma_database_list",
      "BEGIN",
      "INSERT INTO scratch (n) VALUES (3)",
      "SAVEPOINT s1",
      "INSERT INTO scratch (n) VALUES (4)",
      "CREATE TEMP TABLE later (y)",
      "ROLLBACK TO s1",
      "SELECT n FROM scratch ORDER BY n",
      "SELECT name FROM sqlite_temp_master ORDER BY name",
      "ROLLBACK",
      "SELECT n FROM scratch ORDER BY n",
      "UPDATE scratch SET n = n + 10 WHERE n = 1",
      "DELETE FROM temp.scratch WHERE n = 2",
      "SELECT * FROM scratch",
      "ALTER TABLE scratch ADD COLUMN note TEXT",
      "SELECT * FROM scratch",
      "DROP TABLE items",
      "SELECT * FROM items",
      "DROP TABLE scratch",
      "SELECT * FROM scratch",
      "SELECT type, name FROM sqlite_temp_master ORDER BY name",
      "INSERT INTO nowhere.t VALUES (1)",
      "SELECT * FROM temp.nothing",
    ],
    "attached databases" => [
      "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)",
      "INSERT INTO items (name) VALUES ('main row')",
      "ATTACH DATABASE ':memory:' AS side",
      "ATTACH ':memory:' AS side",
      "ATTACH ':memory:' AS main",
      "CREATE TABLE \"side\".\"things\" (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT NOT NULL DEFAULT 'none')",
      "CREATE INDEX \"side\".\"things_label\" ON \"things\" (\"label\")",
      "CREATE TABLE side.items (x, y)",
      "ALTER TABLE \"side\".\"things\" ADD COLUMN \"note\" TEXT",
      "INSERT INTO side.things (label) VALUES ('first')",
      "INSERT INTO side.things DEFAULT VALUES",
      "INSERT INTO side.items VALUES (1, 2)",
      "SELECT * FROM items",
      "SELECT * FROM side.items",
      "SELECT * FROM things WHERE label = 'first'",
      "UPDATE side.things SET note = 'n'",
      "SELECT type, name, tbl_name, sql FROM side.sqlite_master ORDER BY name",
      "SELECT * FROM side.sqlite_sequence",
      "SELECT seq, name, file FROM pragma_database_list WHERE seq > 0",
      "BEGIN",
      "INSERT INTO side.things (label) VALUES ('rolled back')",
      "ROLLBACK",
      "SELECT count(*) FROM side.things",
      "DETACH DATABASE side",
      "DETACH side",
      "DETACH main",
      "SELECT * FROM side.things",
      "SELECT sql FROM side.sqlite_master",
      "INSERT INTO side.things DEFAULT VALUES",
      "DROP INDEX side.things_label",
      "DROP TABLE IF EXISTS side.things",
      "DROP TABLE side.things",
      "DROP VIEW side.v",
      "ALTER TABLE side.things ADD COLUMN z",
      "SELECT seq, name FROM pragma_database_list",
    ],
    "negated text defaults" => [
      "CREATE TABLE d (id INTEGER PRIMARY KEY, x DEFAULT -'5', y TEXT DEFAULT -'abc', z REAL DEFAULT -'2.5')",
      "INSERT INTO d DEFAULT VALUES",
      "INSERT INTO d (id) VALUES (7)",
      "ALTER TABLE d ADD COLUMN w INTEGER DEFAULT -'12'",
      "SELECT id, x, typeof(x), y, typeof(y), z, typeof(z), w, typeof(w) FROM d ORDER BY id",
    ],
    "pragmas" => [
      "PRAGMA user_version",
      "PRAGMA user_version = 7",
      "PRAGMA user_version",
      "PRAGMA busy_timeout = 5000",
      "PRAGMA synchronous = normal",
      "PRAGMA cache_size = -4000",
      "CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT NOT NULL, kind TEXT DEFAULT 'k')",
      "CREATE INDEX p_name ON p (name)",
      "PRAGMA table_info(p)",
      "PRAGMA index_list(p)",
      "PRAGMA index_info(p_name)",
      "PRAGMA foreign_key_list(p)",
      "PRAGMA integrity_check",
      "PRAGMA no_such_pragma",
    ],
  }

  def self.run(name : String, statements : Array(String)) : Array(String)
    directory = File.join(Dir.tempdir, "grant-write-spec-#{Process.pid}")
    pair = SQLiteWriteOracle::Pair.new(directory, name.gsub(/\W/, "_"))
    failures = [] of String
    begin
      statements.each do |sql|
        if difference = pair.step(sql)
          failures << "#{sql}\n    #{difference}"
        end
      end
      pair.c_step("ROLLBACK") unless pair.autocommit?
      pair.engine_step("ROLLBACK") if pair.session.in_transaction?
      if difference = pair.file_difference
        failures << "after the scenario: #{difference}"
      end
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
    failures
  end
end

describe "Grant::SQLiteEngine::Query write statements" do
  # Scenarios whose C answers differ between SQLite releases and builds
  # (DROP COLUMN's index checks, which macOS's build, with
  # legacy_alter_table on, refuses as "SQL logic error"): compared only
  # against the reference library, SQLite 3.51.0.
  reference_only = {"schema changes"}
  library_is_reference = SQLiteEngineReferenceLibrary.linked?
  WriteStatementsSpecFixture::SCENARIOS.each do |name, statements|
    if reference_only.includes?(name) && !library_is_reference
      pending SQLiteEngineReferenceLibrary.pending_reason("matching C SQLite 3.51.0: #{name}")
      next
    end
    it "matches C SQLite: #{name}" do
      failures = WriteStatementsSpecFixture.run(name, statements)
      failures.should eq([] of String)
    end
  end
end

describe "SQLite 3.55 schema boundaries" do
  if SQLiteEngineReferenceLibrary.linked?
    {"", " WITHOUT ROWID"}.each do |suffix|
      {"rowid", "OiD", "_ROWID_"}.each do |column|
        it "checks ADD, DROP and both sides of RENAME for #{column}#{suffix}" do
          WriteStatementsSpecFixture.run("aliases", [
            "CREATE TABLE t(k INTEGER PRIMARY KEY, x)#{suffix}",
            "INSERT INTO t VALUES(1, 2)",
            "ALTER TABLE t DROP COLUMN #{column}",
            "ALTER TABLE t RENAME COLUMN #{column} TO y",
            "ALTER TABLE t RENAME COLUMN x TO #{column}",
            "ALTER TABLE t ADD COLUMN #{column}",
            "CREATE TABLE u(k INTEGER PRIMARY KEY, #{column}, x)#{suffix}",
            "INSERT INTO u VALUES(1, 2, 3)",
            "ALTER TABLE u RENAME COLUMN #{column} TO y",
            "ALTER TABLE u DROP COLUMN #{column}",
            "SELECT * FROM t", "SELECT * FROM u",
          ]).should eq([] of String)
        end
      end
    end

    {"JOIN t b USING(x)", "JOIN u b USING(x)", "NATURAL JOIN u b", "JOIN u b USING(k)"}.each do |join|
      it "checks a renamed column in #{join}" do
        WriteStatementsSpecFixture.run("joins", [
          "CREATE TABLE t(k, x)", "CREATE TABLE u(k, x)",
          "CREATE VIEW v AS SELECT * FROM t a #{join}",
          "ALTER TABLE t RENAME COLUMN x TO z",
          "SELECT sql FROM sqlite_schema WHERE name = 'v'",
          "SELECT * FROM v",
        ]).should eq([] of String)
      end
    end

    {"-- tail", "/* open", "/* closed */", "/* kept */ -- tail"}.each do |ending|
      it "stores a complete column definition ending in #{ending}" do
        WriteStatementsSpecFixture.run("fragment", [
          "CREATE TABLE t(a)",
          "ALTER TABLE t ADD COLUMN b TEXT DEFAULT 'x--y' #{ending}",
          "SELECT sql FROM sqlite_schema WHERE name='t'",
        ]).should eq([] of String)
      end
    end

    it "evaluates a parenthesized NULL before checking NOT NULL or REFERENCES" do
      WriteStatementsSpecFixture.run("defaults", [
        "PRAGMA foreign_keys=ON", "CREATE TABLE p(k PRIMARY KEY)", "CREATE TABLE t(a)", "INSERT INTO t VALUES(1)",
        "ALTER TABLE t ADD COLUMN b REFERENCES p(k) DEFAULT (NULL)",
        "ALTER TABLE t ADD COLUMN c NOT NULL DEFAULT (+NULL)",
        "ALTER TABLE t ADD COLUMN d DEFAULT (7)", "SELECT * FROM t",
      ]).should eq([] of String)
    end

    {65_000_u16, 65_001_u16}.each do |count|
      it "limits a trigger to 65000 steps at #{count}" do
        sql = "CREATE TRIGGER tr AFTER INSERT ON t BEGIN " + "SELECT 1;" * count + "END"
        WriteStatementsSpecFixture.run("steps", ["CREATE TABLE t(a)", sql, "SELECT name FROM sqlite_schema WHERE type = 'trigger'"]).should eq([] of String)
      end
    end

    it "refuses to rename a USING key read within a trigger" do
      WriteStatementsSpecFixture.run("trigger_join", [
        "CREATE TABLE t(x)", "CREATE TABLE u(x)",
        "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT * FROM t JOIN u USING(x); END",
        "ALTER TABLE t RENAME COLUMN x TO z",
        "SELECT sql FROM sqlite_schema WHERE name = 'tr'",
      ]).should eq([] of String)
    end
  end
end
