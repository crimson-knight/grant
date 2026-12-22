require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# Names in foreign keys, triggers and views are read in the database that
# holds them, whatever TEMP or attached table shares the name (#401).
# Results, errors, change counts and stored rows are compared with C
# SQLite 3.51.0.
private def matches_c(description : String, *statements : String) : Nil
  matches_c(description, statements.to_a)
end

private def matches_c(description : String, statements : Array(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-bound-names-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, statements))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

private ON     = "PRAGMA foreign_keys = ON"
private ATTACH = "ATTACH 'o.db' AS aux"
private PARENT = "CREATE TABLE p(id INTEGER PRIMARY KEY, k UNIQUE)"

describe "SQLite engine: names bound to their own database" do
  describe "a foreign key of main while a TEMP table shares a name" do
    {"CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT", "NO ACTION"}.each do |action|
      matches_c "runs ON DELETE and ON UPDATE #{action} on main's child", ON, PARENT,
        "CREATE TABLE c(x DEFAULT 3 REFERENCES p(id) ON DELETE #{action} ON UPDATE #{action})",
        "INSERT INTO p VALUES (1, 1), (2, 2), (3, 3)", "INSERT INTO c VALUES (1), (2)", "CREATE TEMP TABLE c AS SELECT * FROM c",
        "DELETE FROM p WHERE id = 1", "UPDATE p SET id = 9 WHERE id = 2", "SELECT * FROM main.c", "SELECT * FROM temp.c",
        "PRAGMA foreign_key_check"
    end
    matches_c "looks a parent up in main", ON, PARENT, "CREATE TABLE c(x REFERENCES p(id) ON DELETE CASCADE)", "INSERT INTO p VALUES (1, 1), (2, 2)",
      "CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO c VALUES (2)", "INSERT INTO temp.p VALUES (3)", "INSERT INTO c VALUES (3)",
      "UPDATE c SET x = 3", "UPDATE c SET x = 1", "DELETE FROM temp.p", "DELETE FROM main.p", "SELECT * FROM main.c"
    matches_c "checks a deferred key in main at COMMIT", ON, PARENT, "CREATE TABLE c(x REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)",
      "CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO temp.p VALUES (1)", "BEGIN", "INSERT INTO c VALUES (1)", "COMMIT",
      "INSERT INTO main.p VALUES (1, 1)", "COMMIT", "SELECT * FROM c"
    matches_c "reports main's missing parent and mismatch", ON, "CREATE TABLE c(x REFERENCES p(id))", "CREATE TABLE d(x REFERENCES q(id))",
      "CREATE TABLE q(id)", "CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "CREATE TEMP TABLE q(id INTEGER PRIMARY KEY)",
      "INSERT INTO c VALUES (1)", "INSERT INTO d VALUES (1)", "INSERT INTO c VALUES (NULL)"
    matches_c "runs for REPLACE, a DELETE of every row and DROP TABLE", ON, PARENT, "CREATE TABLE c(x REFERENCES p(id) ON DELETE CASCADE)",
      "INSERT INTO p VALUES (1, 1), (2, 2), (3, 3)", "INSERT INTO c VALUES (1), (2), (3)", "CREATE TEMP TABLE c(x)", "INSERT INTO temp.c VALUES (1)",
      "REPLACE INTO p VALUES (4, 1)", "SELECT * FROM main.c", "DROP TABLE p", "SELECT * FROM main.c", "SELECT * FROM temp.c"
    matches_c "is what PRAGMA foreign_key_check reads", PARENT, "CREATE TABLE c(x REFERENCES p(id))", "INSERT INTO c VALUES (1), (2)",
      "INSERT INTO p VALUES (1, 1)", "CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO temp.p VALUES (2)", "PRAGMA foreign_key_check",
      "PRAGMA foreign_key_check(c)", "CREATE TEMP TABLE c(x REFERENCES p(id))", "INSERT INTO temp.c VALUES (1)", "PRAGMA foreign_key_check",
      "PRAGMA foreign_key_check(c)"
  end

  describe "a foreign key of TEMP or of an attached database" do
    {"CASCADE", "SET NULL", "RESTRICT", "NO ACTION"}.each do |action|
      matches_c "stays in the attached database with #{action}", ON, PARENT, "CREATE TABLE c(x REFERENCES p(id) ON DELETE #{action} ON UPDATE #{action})",
        "INSERT INTO p VALUES (1, 1)", "INSERT INTO c VALUES (1)", ATTACH, "CREATE TABLE aux.p(id INTEGER PRIMARY KEY)",
        "CREATE TABLE aux.c(x REFERENCES p(id) ON DELETE #{action} ON UPDATE #{action})", "INSERT INTO aux.c VALUES (1)",
        "INSERT INTO aux.p VALUES (1), (2), (3)", "INSERT INTO aux.c VALUES (1), (2)", "UPDATE aux.p SET id = 7 WHERE id = 2",
        "DELETE FROM aux.p WHERE id = 1", "SELECT * FROM aux.c", "SELECT * FROM main.c", "DELETE FROM main.p", "SELECT * FROM main.c",
        "SELECT * FROM aux.c", "DROP TABLE aux.p", "SELECT * FROM aux.c"
    end
    matches_c "names the attached database in an error", ON, PARENT, "INSERT INTO p VALUES (1, 1)", ATTACH, "CREATE TABLE aux.c(x REFERENCES p(id))",
      "INSERT INTO aux.c VALUES (1)", "CREATE TABLE aux.p(id)", "INSERT INTO aux.c VALUES (1)"
    matches_c "stays in TEMP", ON, PARENT, "INSERT INTO p VALUES (1, 1)", "CREATE TEMP TABLE c(x REFERENCES p(id) ON DELETE CASCADE)",
      "INSERT INTO c VALUES (1)", "DELETE FROM p", "CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO c VALUES (1)", "INSERT INTO p VALUES (1)",
      "INSERT INTO c VALUES (1)", "DELETE FROM p", "SELECT * FROM c"
  end

  describe "a foreign key's parent (#273)" do
    matches_c "is missing or mismatched in the child's own database", ON, "ATTACH ':memory:' AS aux", "CREATE TEMP TABLE c0(x REFERENCES nosuch(a))",
      "INSERT INTO c0 VALUES (NULL)", "CREATE TABLE mp(a INTEGER PRIMARY KEY, b)", "INSERT INTO mp VALUES (1, 2)", "CREATE TEMP TABLE tc(x REFERENCES mp(a))",
      "INSERT INTO tc VALUES (1)", "CREATE TABLE aux.c1(x REFERENCES nosuch(a))", "INSERT INTO aux.c1 VALUES (NULL)",
      "CREATE TABLE pu(a INTEGER PRIMARY KEY, b UNIQUE)", "CREATE TABLE aux.pu(a INTEGER PRIMARY KEY, b)", "CREATE TABLE aux.cu(x REFERENCES pu(b))",
      "INSERT INTO aux.cu VALUES (NULL)", "SELECT * FROM tc"
    matches_c "cannot be a view", ON, "CREATE TABLE vt(a)", "CREATE VIEW vp AS SELECT a FROM vt", "CREATE TABLE cv(x REFERENCES VP(a))", "DELETE FROM cv WHERE 0",
      "INSERT INTO cv VALUES (NULL)", "UPDATE cv SET x = 1", "PRAGMA foreign_key_check(cv)", "PRAGMA foreign_key_check", "PRAGMA foreign_keys = OFF",
      "INSERT INTO cv VALUES (1)", "PRAGMA foreign_key_check(cv)"
  end

  describe "a trigger" do
    body = "BEGIN UPDATE t1 SET b = (SELECT y FROM m WHERE x = new.a) WHERE a = new.a; INSERT INTO m VALUES (new.a + 1, 'step'); " \
           "INSERT INTO log SELECT y FROM m; UPDATE t1 SET b = b || m.y FROM m WHERE m.x = new.a AND a = new.a; " \
           "DELETE FROM log WHERE z IN (SELECT y FROM m WHERE x = 5) AND 4 IN (SELECT x FROM m); END"
    tables = ->(schema : String) { ["t1(a, b)", "m(x, y)", "log(z)"].map { |table| "CREATE TABLE #{schema}#{table}" } }
    main, attached = tables.call(""), tables.call("aux.")
    matches_c "of main reads main past a TEMP table", main[0], main[1], main[2], "INSERT INTO m VALUES (2, 'main'), (5, 'gone')",
      "CREATE TRIGGER r AFTER INSERT ON t1 WHEN EXISTS (SELECT 1 FROM m WHERE x = new.a) #{body}", "CREATE TEMP TABLE m(x, y)",
      "INSERT INTO temp.m VALUES (2, 'temp'), (3, 'temp'), (7, 'temp')", "CREATE TEMP TABLE log(z)", "INSERT INTO t1(a) VALUES (2), (3), (7)",
      "SELECT * FROM t1", "SELECT * FROM main.m", "SELECT * FROM temp.m", "SELECT * FROM main.log", "SELECT * FROM temp.log"
    matches_c "of an attached database reads its own tables", main[0], main[1], main[2], "INSERT INTO m VALUES (2, 'main')", ATTACH, attached[0],
      attached[1], attached[2], "CREATE TRIGGER aux.r AFTER INSERT ON t1 WHEN EXISTS (SELECT 1 FROM m WHERE x = new.a) #{body}",
      "INSERT INTO aux.t1(a) VALUES (2)", "SELECT * FROM aux.log", "INSERT INTO aux.m VALUES (3, 'aux'), (5, 'gone')", "INSERT INTO aux.t1(a) VALUES (3), (2)",
      "SELECT * FROM aux.t1", "SELECT * FROM aux.m", "SELECT * FROM aux.log", "SELECT * FROM main.t1", "SELECT * FROM main.m", "SELECT * FROM main.log"
    matches_c "writes its own upserts and WITH from its own tables", main[0], "CREATE TABLE m(x PRIMARY KEY, y)", "INSERT INTO m VALUES (2, 'main')",
      "CREATE TRIGGER r AFTER INSERT ON t1 BEGIN INSERT INTO m VALUES (new.a, 'new') ON CONFLICT(x) DO UPDATE SET y = (SELECT group_concat(y) FROM m); END",
      "CREATE TEMP TABLE m(x PRIMARY KEY, y)", "INSERT INTO temp.m VALUES (2, 'temp')", "INSERT INTO t1(a) VALUES (2), (4)", "SELECT * FROM main.m",
      "SELECT * FROM temp.m"
    matches_c "names its database when a table is missing", main[0], ATTACH, attached[0], main[1],
      "CREATE TRIGGER aux.r AFTER INSERT ON t1 BEGIN INSERT INTO t1 SELECT * FROM m; END",
      "CREATE TRIGGER r AFTER INSERT ON t1 BEGIN UPDATE t1 SET b = (SELECT y FROM gone); END", "CREATE TEMP TABLE gone(y)",
      "INSERT INTO aux.t1(a) VALUES (1)", "INSERT INTO main.t1(a) VALUES (1)", "SELECT * FROM aux.t1", "SELECT * FROM main.t1"
    matches_c "of TEMP follows the search order", main[0], main[1], main[2], "INSERT INTO m VALUES (2, 'main')",
      "CREATE TEMP TRIGGER r AFTER INSERT ON main.t1 BEGIN INSERT INTO log SELECT y FROM m; END", "INSERT INTO t1(a) VALUES (1)",
      "CREATE TEMP TABLE m(x, y)", "INSERT INTO m VALUES (2, 'temp')", "INSERT INTO t1(a) VALUES (1)", "SELECT * FROM log"
    matches_c "of an attached database updates FROM its table (triggerupfrom-3.0)", "CREATE TABLE mmm(x, y)", "INSERT INTO mmm VALUES (1, 'one'), (2, 'two')",
      ATTACH, "CREATE TABLE aux.t1(a, b)", "CREATE TABLE aux.mmm(x, y)", "INSERT INTO aux.mmm VALUES (1, 'ONE'), (2, 'TWO')",
      "CREATE TRIGGER aux.ttt AFTER INSERT ON t1 BEGIN UPDATE t1 SET b = y FROM mmm WHERE x = new.a AND a = new.a; END",
      "INSERT INTO t1(a) VALUES (2)", "SELECT * FROM t1"
  end

  describe "a TEMP trigger" do
    {"main.t", "t", "aux.t"}.each do |table|
      {"main.t", "aux.t"}.each do |dropped|
        matches_c "on #{table} goes only with its own table when #{dropped} is dropped", ATTACH, "CREATE TABLE t(a)", "CREATE TABLE aux.t(a)", "CREATE TABLE log(z)",
          "CREATE TEMP TRIGGER r AFTER INSERT ON #{table} BEGIN INSERT INTO log VALUES (new.a); END", "DROP TABLE #{dropped}",
          "SELECT name FROM temp.sqlite_schema", "INSERT INTO t VALUES (5)", "SELECT * FROM log"
      end
    end
    matches_c "on a view goes with the view, not with an attached table of its name", ATTACH, "CREATE TABLE m(x)", "CREATE VIEW v AS SELECT x FROM m",
      "CREATE TABLE aux.v(x)", "CREATE TEMP TRIGGER r INSTEAD OF INSERT ON main.v BEGIN INSERT INTO m VALUES (new.x); END", "DROP TABLE aux.v",
      "INSERT INTO v VALUES (1)", "SELECT * FROM m", "DROP VIEW v", "SELECT name FROM temp.sqlite_schema"
  end

  describe "a view" do
    matches_c "reads main past a TEMP table, from a trigger too", "CREATE TABLE t(a)", "CREATE TABLE m(x)", "CREATE TABLE log(z)", "INSERT INTO m VALUES (1), (2)",
      "CREATE VIEW v AS SELECT x FROM m WHERE x IN (SELECT x FROM m)", "CREATE VIEW w AS SELECT x + 10 AS x FROM v",
      "CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT INTO log SELECT x FROM w; END", "CREATE TEMP TABLE m(x)", "INSERT INTO temp.m VALUES (5)",
      "SELECT * FROM v", "SELECT * FROM w", "SELECT v.x, m.x FROM v, m", "INSERT INTO t VALUES (1)", "SELECT * FROM log",
      "WITH m(x) AS (SELECT 7) SELECT v.x, m.x FROM v, m", "DROP TABLE main.m", "SELECT * FROM v"
    matches_c "is hidden by a TEMP table of its name", "CREATE TABLE m(x)", "INSERT INTO m VALUES (1)", "CREATE VIEW v AS SELECT x FROM m",
      "CREATE TEMP TABLE v(x)", "INSERT INTO v VALUES (5)", "UPDATE v SET x = x + 1", "SELECT * FROM v", "SELECT * FROM main.v", "SELECT * FROM temp.v",
      "INSERT INTO main.v VALUES (1)", "DELETE FROM main.v", "DELETE FROM v", "SELECT * FROM v"
    matches_c "of main leaves an attached table of its name alone", "CREATE TABLE m(x)", "INSERT INTO m VALUES (1)", "CREATE VIEW v AS SELECT x FROM m", ATTACH,
      "CREATE TABLE aux.v(x)", "INSERT INTO aux.v VALUES (5)", "UPDATE aux.v SET x = 6", "CREATE INDEX aux.i ON v(x)", "SELECT * FROM aux.v", "SELECT * FROM v",
      "INSERT INTO v VALUES (1)", "DELETE FROM aux.v", "SELECT * FROM aux.v"
    matches_c "fires its INSTEAD OF triggers past a TEMP table", "CREATE TABLE m(x)", "INSERT INTO m VALUES (1), (2)", "CREATE VIEW v AS SELECT x FROM m",
      "CREATE TRIGGER vi INSTEAD OF INSERT ON v BEGIN INSERT INTO m SELECT new.x + max(x) FROM m; END",
      "CREATE TRIGGER vu INSTEAD OF UPDATE ON v BEGIN UPDATE m SET x = new.x WHERE x = old.x; END",
      "CREATE TRIGGER vd INSTEAD OF DELETE ON v BEGIN DELETE FROM m WHERE x = old.x; END", "CREATE TABLE t(a)",
      "CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT INTO v VALUES (new.a); UPDATE v SET x = x * 2 WHERE x > 2; DELETE FROM v WHERE x = 1; END",
      "CREATE TEMP TABLE m(x)", "INSERT INTO temp.m VALUES (50)", "INSERT INTO v VALUES (3)", "UPDATE v SET x = x + 1", "DELETE FROM v WHERE x = 2",
      "CREATE TEMP TABLE v(x)", "INSERT INTO temp.v VALUES (9)", "INSERT INTO t VALUES (4)", "WITH v AS (SELECT 3 AS x) DELETE FROM main.v WHERE x = 3",
      "SELECT * FROM main.m", "SELECT * FROM temp.m", "SELECT * FROM temp.v"
  end

  describe "with no shared name" do
    matches_c "works as before", ON, PARENT, "CREATE TABLE c(x REFERENCES p(id) ON DELETE CASCADE)", "CREATE TABLE log(z)", ATTACH, "CREATE TABLE aux.q(id INTEGER PRIMARY KEY)",
      "CREATE TABLE aux.d(x REFERENCES q(id) ON DELETE CASCADE)", "CREATE TABLE aux.alog(z)", "CREATE TRIGGER aux.r AFTER DELETE ON d BEGIN INSERT INTO alog SELECT old.x; END",
      "CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT INTO log SELECT old.x; END", "INSERT INTO p VALUES (1, 1)", "INSERT INTO c VALUES (1)", "INSERT INTO q VALUES (1)",
      "INSERT INTO d VALUES (1)", "INSERT INTO d VALUES (2)", "DELETE FROM p", "DELETE FROM q", "SELECT * FROM log", "SELECT * FROM alog", "SELECT * FROM c", "SELECT * FROM d"
    matches_c "leaves main's foreign keys alone while an attached file holds the same names", ON, PARENT, "CREATE TABLE c(x REFERENCES p(id) ON DELETE CASCADE)", ATTACH,
      "CREATE TABLE aux.p(id INTEGER PRIMARY KEY)", "CREATE TABLE aux.c(x REFERENCES p(id) ON DELETE CASCADE)", "INSERT INTO p VALUES (1, 1)", "INSERT INTO c VALUES (1)",
      "INSERT INTO c VALUES (2)", "DELETE FROM p", "SELECT * FROM c", "SELECT count(*) FROM aux.c"
  end
end

# Yields a session on the database at *path*.
private def with_session(path : String, & : Grant::SQLiteEngine::Query::Session ->) : Nil
  database = Grant::SQLiteEngine::Database.open(path, read_write: true)
  begin
    yield Grant::SQLiteEngine::Query::Session.new(database)
  ensure
    database.close
  end
end

private def rows_of(session : Grant::SQLiteEngine::Query::Session, sql : String) : Array(Array(Grant::SQLiteEngine::Value))
  query = session.prepare(sql)
  list = [] of Array(Grant::SQLiteEngine::Value)
  while query.step
    list << query.row.dup
  end
  list
end

# Yields a session whose main database holds the table m and the view v,
# after *statements*, and the path of its file.
private def with_view(*statements : String?, & : Grant::SQLiteEngine::Query::Session, String ->) : Nil
  path = File.tempname("grant-session-view", ".db")
  with_session(path) do |session|
    {"CREATE TABLE m(x)", "CREATE VIEW v AS SELECT x FROM m", *statements}.each { |sql| rows_of(session, sql) if sql }
    yield session, path
  end
ensure
  {"", "-wal", "-shm", "-journal"}.each { |suffix| File.delete?("#{path}#{suffix}") } if path
end

# What C does to the table a TEMP trigger is on: it is looked up when the
# trigger is created and when C reads the schema again, in the TEMP schema's
# row order, and never because a later table takes the name.
describe "SQLite engine: the table a TEMP trigger is on" do
  base = ["CREATE TABLE t(a)", "CREATE TABLE log(z)", "CREATE TABLE x1(q, r)", "CREATE INDEX ix ON x1(q)", ATTACH]
  on = ->(table : String) { "CREATE TEMP TRIGGER r AFTER INSERT ON #{table} BEGIN INSERT INTO log VALUES (new.a); END" }
  orders = {
    "a trigger before the TEMP table"                 => base + [on.call("t"), "CREATE TEMP TABLE t(a)"],
    "a trigger that names main before the TEMP table" => base + [on.call("main.t"), "CREATE TEMP TABLE t(a)"],
    "a trigger after the TEMP table"                  => base + ["CREATE TEMP TABLE t(a)", on.call("t")],
    "a trigger on an attached table before main's"    => base[1..] + ["CREATE TABLE aux.t(a)", on.call("t"), "CREATE TABLE main.t(a)"],
  }
  events = {
    "nothing"                      => [] of String,
    "CREATE TABLE"                 => ["CREATE TABLE main.zz(q)"],
    "CREATE TEMP TABLE"            => ["CREATE TEMP TABLE zz(q)"],
    "another CREATE TEMP TRIGGER"  => ["CREATE TEMP TRIGGER r2 AFTER INSERT ON t BEGIN INSERT INTO log VALUES ('r2:' || new.a); END"],
    "RENAME of another table"      => ["ALTER TABLE x1 RENAME TO x2"],
    "RENAME of another TEMP table" => ["CREATE TEMP TABLE y1(q)", "ALTER TABLE y1 RENAME TO y2"],
    "RENAME COLUMN"                => ["ALTER TABLE x1 RENAME COLUMN q TO q2"],
    "ADD COLUMN on main"           => ["ALTER TABLE main.t ADD COLUMN n"],
    "DROP COLUMN"                  => ["ALTER TABLE x1 DROP COLUMN r"],
    "ATTACH and DETACH"            => ["ATTACH ':memory:' AS more", "DETACH more"],
    "a table in a new file"        => ["ATTACH 'new.db' AS more", "CREATE TABLE more.zz(q)", "CREATE TABLE more.zy(q)"],
    "a table in a memory database" => ["ATTACH ':memory:' AS more", "CREATE TABLE more.zz(q)"],
    "a table in a temporary file"  => ["ATTACH '' AS more", "CREATE TABLE more.zz(q)"],
    "ATTACH in a missing folder"   => ["ATTACH 'nofolder/x.db' AS more"],
    "ATTACH under a used name"     => ["ATTACH 'p.db' AS aux"],
    "DETACH of an unknown name"    => ["DETACH nosuch"],
    "a CREATE TABLE that fails"    => ["CREATE TABLE f AS SELECT abs(-9223372036854775808)"],
    "one that fails before COMMIT" => ["BEGIN", "CREATE TABLE f AS SELECT abs(-9223372036854775808)", "COMMIT"],
    "a ROLLBACK TO after a CREATE" => ["BEGIN", "CREATE TABLE main.zz(q)", "SAVEPOINT s", "INSERT INTO x1 VALUES (1, 1)", "ROLLBACK TO s", "COMMIT"],
    "INSERT OR ROLLBACK"           => ["CREATE TABLE u(a UNIQUE)", "INSERT INTO u VALUES (1)", "BEGIN", "CREATE TABLE main.zz(q)", "INSERT OR ROLLBACK INTO u VALUES (1)"],
    "DETACH"                       => ["DETACH aux"],
    "a rolled back CREATE TABLE"   => ["BEGIN", "CREATE TABLE main.zz(q)", "ROLLBACK"],
    "a rolled back TEMP table"     => ["BEGIN", "CREATE TEMP TABLE zz(q)", "ROLLBACK"],
    "a rolled back INSERT"         => ["BEGIN", "INSERT INTO x1 VALUES (1, 1)", "ROLLBACK"],
    "ROLLBACK TO"                  => ["SAVEPOINT s", "CREATE TABLE main.zz(q)", "ROLLBACK TO s", "RELEASE s"],
    "VACUUM"                       => ["VACUUM"],
    "VACUUM, then CREATE TABLE"    => ["VACUUM", "CREATE TABLE main.zz(q)"],
    "ANALYZE"                      => ["ANALYZE"],
    "REINDEX"                      => ["REINDEX"],
    "PRAGMA writable_schema=RESET" => ["PRAGMA writable_schema = RESET"],
    "DROP INDEX"                   => ["DROP INDEX ix"],
    "DROP TABLE main.t"            => ["DROP TABLE main.t"],
    "DROP TABLE IF EXISTS main.t"  => ["DROP TABLE IF EXISTS main.t"],
    "main.t dropped and created"   => ["DROP TABLE main.t", "CREATE TABLE main.t(a)"],
    "VACUUM, then DROP TABLE"      => ["VACUUM", "DROP TABLE main.t"],
    "DETACH, then DROP TABLE"      => ["DETACH aux", "DROP TABLE main.t"],
    "DROP TABLE temp.t"            => ["DROP TABLE temp.t"],
    "temp.t dropped and created"   => ["DROP TABLE temp.t", "CREATE TEMP TABLE t(a)"],
    "VACUUM, then DROP temp.t"     => ["VACUUM", "DROP TABLE temp.t"],
    "a rolled back DROP of temp.t" => ["BEGIN", "CREATE TEMP TABLE u(q)", "DROP TABLE temp.t", "ROLLBACK"],
  }
  tail = ["INSERT INTO main.t(a) VALUES ('main')", "INSERT INTO temp.t(a) VALUES ('temp')", "INSERT INTO aux.t(a) VALUES ('aux')", "SELECT * FROM log",
          "SELECT name, tbl_name FROM temp.sqlite_schema", "DROP TRIGGER r", "INSERT INTO t(a) VALUES ('last')", "SELECT * FROM log"]
  orders.each do |order, setup|
    events.each do |event, statements|
      next if order.includes?("attached") && event.includes?("temp.t")
      matches_c "#{order}: #{event}", setup + statements + tail
    end
  end

  # A rename of the trigger's table in main or an attached file rewrites the
  # trigger (#430), so that its name leads to the table afterwards too.
  orders.each do |order, setup|
    made = {"temp.t" => "CREATE TEMP TABLE t(a)", "main.t" => "CREATE TABLE main.t(a)", "aux.t" => "CREATE TABLE aux.t(a)"}
    made.each do |table, create|
      next unless setup.includes?(create) || (table == "main.t" && setup.includes?("CREATE TABLE t(a)"))
      renamed = "#{table.partition('.').first}.t9"
      rename = setup + ["ALTER TABLE #{table} RENAME TO t9", "SELECT name, tbl_name, sql FROM temp.sqlite_schema"]
      matches_c "#{order}: RENAME of #{table}", rename + tail + ["INSERT INTO t9(a) VALUES ('t9')", "SELECT * FROM log"]
      {
        "DROP TRIGGER"         => ["DROP TRIGGER r"],
        "the trigger again"    => [on.call(renamed), "DROP TRIGGER r"],
        "DROP TABLE"           => ["DROP TABLE #{renamed}"],
        "the old name again"   => ["CREATE TABLE #{table}(a)", "INSERT INTO #{table} VALUES ('again')"],
        "the name back"        => ["ALTER TABLE #{renamed} RENAME TO t", "INSERT INTO #{table}(a) VALUES ('back')"],
        "a second rename"      => ["ALTER TABLE #{renamed} RENAME TO t8", "DROP TRIGGER r"],
        "the TEMP table's own" => ["ALTER TABLE temp.t RENAME TO t7"],
      }.each do |event, statements|
        # Needs a TEMP table still called t.
        next if event == "the TEMP table's own" && (table == "temp.t" || !setup.includes?(made["temp.t"]))
        # C refuses the first rename.
        next if table == "temp.t" && order.includes?("names main")
        matches_c "#{order}: RENAME of #{table}, then #{event}", rename + statements + ["SELECT name, tbl_name, sql FROM temp.sqlite_schema", "INSERT INTO #{renamed}(a) VALUES ('t9')", "SELECT * FROM log"]
      end
      matches_c "#{order}: RENAME of #{table} rolled back", setup + ["BEGIN", "ALTER TABLE #{table} RENAME TO t9", "ROLLBACK", "SELECT name, tbl_name, sql FROM temp.sqlite_schema"] + tail
    end
  end

  describe "when a table that a TEMP trigger reads is renamed" do
    {"main", "aux"}.each do |schema|
      {[] of String, ["CREATE TEMP TABLE m(x, y)"]}.each do |hidden|
        {
          "TRIGGER r AFTER INSERT ON k BEGIN INSERT INTO log SELECT m.x FROM m; END", "TRIGGER r AFTER INSERT ON k BEGIN INSERT INTO log SELECT m.x FROM #{schema}.m; INSERT INTO log SELECT m.x FROM m; END",
          "TRIGGER r AFTER INSERT ON k WHEN (SELECT count(*) FROM #{schema}.m) = 1 BEGIN UPDATE OR IGNORE m SET y = 1 WHERE m.x = 2; DELETE FROM m WHERE m.x = 7; INSERT INTO m VALUES (new.a, 0); END",
        }.each do |object|
          # C refuses this rename once the name is hidden (#430).
          next if object.includes?("UPDATE OR") && !hidden.empty?
          matches_c "#{schema}.m, #{hidden.empty? ? "seen" : "hidden"}, in #{object}", [ATTACH, "CREATE TABLE #{schema}.m(x, y)", "INSERT INTO m VALUES (2, 3)", "CREATE TABLE k(a)", "CREATE TABLE log(z)"] + hidden +
                                                                                       ["CREATE TEMP #{object}", "ALTER TABLE #{schema}.m RENAME TO m2", "SELECT name, tbl_name, sql FROM temp.sqlite_schema", "INSERT INTO k VALUES (5)", "SELECT * FROM log", "SELECT * FROM m2"]
        end
      end
    end
  end

  # C refuses the TEMP table's rename while the trigger is on a namesake, and
  # not once that has another name.
  describe "when a TEMP table with the name of the trigger's table is renamed" do
    {"main", "aux"}.each do |schema|
      names = [ATTACH, "CREATE TABLE #{schema}.t(a)", "CREATE TABLE log(z)", "CREATE TEMP TABLE t(a)", on.call("#{schema}.t")]
      after = ["ALTER TABLE temp.t RENAME TO t2", "SELECT name, tbl_name, sql FROM temp.sqlite_schema"]
      matches_c "with the trigger on #{schema}.t", names + after
      matches_c "after #{schema}.t was renamed", names + ["ALTER TABLE #{schema}.t RENAME TO t9"] + after + ["INSERT INTO t9 VALUES ('t9')", "INSERT INTO t2 VALUES ('t2')", "SELECT * FROM log"]
      it "is renamed under PRAGMA writable_schema, and the trigger stays on #{schema}.t" do
        with_view(nil) do |session|
          (names.map(&.sub("o.db", ":memory:")) + ["PRAGMA writable_schema = ON", after[0], "INSERT INTO #{schema}.t VALUES ('t')", "INSERT INTO t2 VALUES ('t2')"]).each { |sql| rows_of(session, sql) }
          rows_of(session, "SELECT * FROM log").should eq([["t"] of Grant::SQLiteEngine::Value])
        end
      end
    end
  end

  # C 3.51.0 moves the trigger from aux.t to main.t in each of these, except
  # where nothing but the statement's own name was wrong.
  describe "after an ATTACH that fails" do
    moved = {"ATTACH '/nofolder/x.db' AS p" => "main", "ATTACH 'junk' AS p" => "main", "ATTACH ':memory:' AS aux" => "aux", "SELECT 1" => "aux"}
    moved.each do |attach, expected|
      it "is #{expected}.t for a statement prepared before #{attach}" do
        junk = File.tempname("grant-junk", ".db")
        File.write(junk, "not a database file " * 100)
        with_view("CREATE TABLE log(z)", "ATTACH ':memory:' AS aux", "CREATE TABLE aux.t(a)", on.call("t"), "CREATE TABLE main.t(a)") do |session|
          list = {"main", "aux"}.map { |schema| session.prepare("INSERT INTO #{schema}.t VALUES ('#{schema}')") }
          sql = attach.sub("'junk'", "'#{junk}'")
          attach.starts_with?("SELECT") ? rows_of(session, sql) : expect_raises(Grant::SQLiteEngine::Error) { rows_of(session, sql) }
          list.each(&.step)
          rows_of(session, "SELECT * FROM log").should eq([[expected] of Grant::SQLiteEngine::Value])
        end
      ensure
        File.delete?(junk) if junk
      end
    end

    it "leaves a locked file out, so that a retry attaches it" do
      with_view("CREATE TABLE t(a)", "CREATE TABLE log(z)", on.call("t")) do |session|
        file = File.tempname("grant-locked", ".db")
        with_session(file) do |other|
          {"CREATE TABLE x(q)", "BEGIN EXCLUSIVE"}.each { |sql| rows_of(other, sql) }
          expect_raises(Grant::SQLiteEngine::Error, "database is locked") { rows_of(session, "ATTACH '#{file}' AS p") }
          session.list_of_attached.should be_empty
          rows_of(other, "ROLLBACK")
          rows_of(session, "ATTACH '#{file}' AS p")
          rows_of(session, "SELECT count(*) FROM p.x").should eq([[0_i64] of Grant::SQLiteEngine::Value])
        end
      ensure
        File.delete?(file) if file
      end
    end
  end

  # The body and WHEN of a TEMP trigger on another database's table follow
  # a TEMP table they name; the name after ON stays.
  describe "when a TEMP table that a trigger's body names is renamed" do
    setup = ["ATTACH ':memory:' AS aux", "CREATE TABLE main.t(a)", "CREATE TABLE main.log(z, y)", "CREATE TABLE main.o(z)", "CREATE TABLE aux.log(z, y)", "CREATE TABLE aux.t(a)", "CREATE TEMP TABLE log(z, y)", "CREATE TEMP TABLE tt(a)"]
    rename = ["ALTER TABLE temp.log RENAME TO log2"]
    rows = ["INSERT INTO main.t VALUES (2)", "INSERT INTO aux.t VALUES (3)", "INSERT INTO tt VALUES (4)", "SELECT * FROM temp.log2", "SELECT * FROM main.log", "SELECT * FROM aux.log", "SELECT * FROM o", "SELECT tbl_name, sql FROM temp.sqlite_schema WHERE type = 'trigger'"]
    {
      "ON main.t BEGIN INSERT INTO log(z) VALUES (new.a)", "ON aux.t BEGIN INSERT INTO log(z) VALUES (new.a)", "ON t BEGIN INSERT INTO log(z) VALUES (new.a)", "ON tt BEGIN INSERT INTO log(z) VALUES (new.a)",
      "ON main.t WHEN (SELECT count(log.z) FROM log) = 0 BEGIN INSERT INTO log(z) VALUES (new.a)", "ON main.t WHEN (SELECT count(log.z) FROM main.log) = 0 BEGIN INSERT INTO o VALUES (new.a)",
      "ON main.t BEGIN INSERT INTO log(z) VALUES (new.a); UPDATE log SET y = 1 WHERE log.z = new.a; DELETE FROM log WHERE log.z = 9", "ON main.t BEGIN UPDATE o SET z = log.z FROM log WHERE o.z = log.y",
      "ON main.t BEGIN INSERT INTO o SELECT count(log.z) FROM temp.log", "ON main.t BEGIN INSERT INTO o SELECT count(temp.log.z) FROM temp.log", "ON main.t BEGIN INSERT INTO o SELECT count(l.z) FROM o, log AS l",
      "ON main.t BEGIN SELECT 1",
    }.each { |body| matches_c "in #{body}", setup + ["CREATE TEMP TRIGGER r AFTER INSERT #{body}; END"] + rename + rows }

    describe "with no other table of that name" do
      alone = setup.reject(&.includes?("CREATE TABLE main.log")).reject(&.includes?("CREATE TABLE aux.log")) + ["CREATE TABLE aux.o(z)", "INSERT INTO temp.log VALUES (2, 0), (3, 0), (8, 8)"]
      alone_rows = ["INSERT INTO main.t VALUES (2)", "INSERT INTO aux.t VALUES (3)", "SELECT * FROM temp.log2", "SELECT * FROM main.o"]
      {"main.t", "aux.t"}.each do |table|
        {"INSERT INTO log(z) VALUES (new.a)", "UPDATE log SET y = 1 WHERE z = new.a", "DELETE FROM log WHERE z = new.a", "INSERT INTO main.o SELECT z FROM log", "SELECT z FROM log"}.each do |body|
          matches_c "in #{body} on #{table}", alone + ["CREATE TEMP TRIGGER r AFTER INSERT ON #{table} BEGIN #{body.sub("main.o", "o")}; END"] + rename + alone_rows
        end
        matches_c "in a WHEN on #{table}", alone + ["CREATE TEMP TRIGGER r AFTER INSERT ON #{table} WHEN (SELECT max(z) FROM log) = 8 BEGIN INSERT INTO o VALUES (new.a); END"] + rename + alone_rows
      end
    end

    describe "at the boundary: another table of that name" do
      {
        "ON main.t BEGIN INSERT INTO o SELECT count(log.z) FROM main.log", "ON main.t BEGIN INSERT INTO o SELECT count(main.log.z) FROM main.log", "ON aux.t BEGIN INSERT INTO o SELECT count(z) FROM aux.log", "ON main.t BEGIN INSERT INTO o SELECT count(log.z) FROM o AS log",
        "ON main.log BEGIN INSERT INTO o VALUES (new.z)", "ON aux.log BEGIN INSERT INTO log(z) VALUES (new.z)", "ON main.log BEGIN SELECT 1",
      }.each { |body| matches_c "in #{body}", setup + ["CREATE TEMP TRIGGER r AFTER INSERT #{body}; END"] + rename + rows }
      {"ON log", "ON temp.log"}.each { |on| matches_c "a trigger #{on}", setup + ["CREATE TEMP TRIGGER r AFTER INSERT #{on} BEGIN INSERT INTO o SELECT count(z) FROM log; END"] + rename + ["INSERT INTO log2 VALUES (1, 1)"] + rows }
    end
  end

  describe "for an INSTEAD OF trigger on a view a TEMP table hides" do
    view = base + ["CREATE VIEW v AS SELECT a FROM t", "CREATE TEMP TRIGGER r INSTEAD OF INSERT ON v BEGIN INSERT INTO log VALUES ('fired:' || new.a); END", "CREATE TEMP TABLE v(a)"]
    view_tail = ["INSERT INTO main.v(a) VALUES ('main')", "INSERT INTO temp.v(a) VALUES ('temp')", "INSERT INTO v VALUES ('bare')", "SELECT * FROM log", "SELECT name, tbl_name FROM temp.sqlite_schema", "SELECT * FROM temp.v", "DROP TRIGGER r"]
    {"nothing", "ADD COLUMN on main", "ATTACH and DETACH", "a rolled back CREATE TABLE"}.each { |event| matches_c event, view + events[event] + view_tail }
    {"DROP VIEW main.v", "DROP VIEW IF EXISTS main.v", "DROP TABLE temp.v"}.each { |drop| matches_c drop, view + [drop] + view_tail }
    {"INSERT INTO v VALUES (5)", "INSERT INTO temp.v VALUES (5)", "UPDATE v SET x = 5", "DELETE FROM v"}.each do |write|
      event = write.split.first
      matches_c "#{write} runs no trigger that deletes rows", ["CREATE TABLE m(x)", "CREATE TABLE log(z)", "INSERT INTO log VALUES ('keep1'), ('keep2')", "CREATE VIEW v AS SELECT x FROM m",
                                                               "CREATE TEMP TRIGGER r INSTEAD OF #{event} ON v BEGIN DELETE FROM log; END", "CREATE TEMP TABLE v(x)", "INSERT INTO temp.v VALUES (1)", write, "SELECT * FROM log", "SELECT * FROM temp.v"]
    end
  end

  # C 3.51.0's results, since the comparison above has one connection.
  describe "after a change by another connection" do
    {"CREATE TABLE y(q)" => "main", "INSERT INTO x VALUES (1)" => "aux"}.each do |change, expected|
      it "fires on #{expected} after #{change} in a file attached after the trigger" do
        with_view("CREATE TABLE log(z)") do |session, path|
          later = "#{path}-later.db"
          with_session(later) { |other| rows_of(other, "CREATE TABLE x(q)") }
          {"ATTACH ':memory:' AS aux", "CREATE TABLE aux.t(a)", on.call("t"), "CREATE TABLE main.t(a)", "ATTACH '#{later}' AS later", "SELECT count(*) FROM later.x"}.each { |sql| rows_of(session, sql) }
          with_session(later) { |other| rows_of(other, change) }
          {"SELECT count(*) FROM later.x", "INSERT INTO main.t(a) VALUES ('main')", "INSERT INTO aux.t(a) VALUES ('aux')"}.each { |sql| rows_of(session, sql) }
          rows_of(session, "SELECT * FROM log").should eq([[expected] of Grant::SQLiteEngine::Value])
        ensure
          File.delete?(later) if later
        end
      end
    end

    it "looks the name up after a rollback, whatever the other connection does to the cookie" do
      with_view("CREATE TABLE log(z)", "ATTACH ':memory:' AS aux", "CREATE TABLE aux.t(a)", on.call("t"), "CREATE TABLE main.t(a)") do |session, path|
        {"BEGIN", "CREATE TABLE zz(q)", "ROLLBACK"}.each { |sql| rows_of(session, sql) }
        with_session(path) { |other| rows_of(other, "CREATE TABLE zy(q)") }
        {"INSERT INTO main.t VALUES ('main')", "INSERT INTO aux.t VALUES ('aux')"}.each { |sql| rows_of(session, sql) }
        rows_of(session, "SELECT * FROM log").should eq([["main"] of Grant::SQLiteEngine::Value])
      end
    end

    {"trigger" => {"CREATE TABLE zz(q)" => ["main"], "INSERT INTO log VALUES ('other')" => ["other", "main"], "DROP TABLE t" => [] of String, "ALTER TABLE t RENAME TO t9" => [] of String},
     "table"   => {"CREATE TABLE zz(q)" => ["temp"], "INSERT INTO log VALUES ('other')" => ["other", "temp"], "DROP TABLE t" => ["temp"], "ALTER TABLE t RENAME TO t9" => ["temp"]}}.each do |first, changes|
      changes.each do |change, expected|
        it "fires on #{expected} after #{change}, the #{first} created first" do
          with_view("CREATE TABLE t(a)", "CREATE TABLE log(z)") do |session, path|
            hidden = [on.call("t"), "CREATE TEMP TABLE t(a)"]
            hidden.reverse! if first == "table"
            hidden.each { |sql| rows_of(session, sql) }
            with_session(path) { |other| rows_of(other, change) }
            rows_of(session, "INSERT INTO main.t(a) VALUES ('main')") unless change.includes?(" t")
            rows_of(session, "INSERT INTO temp.t(a) VALUES ('temp')")
            rows_of(session, "SELECT * FROM log").should eq(expected.map { |value| [value] of Grant::SQLiteEngine::Value })
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#view" do
    it "finds a view of main by its name alone and by main's, in any case" do
      with_view(nil) do |session|
        {nil, "main", "MAIN"}.each { |schema| session.view("v", schema).try(&.name).should eq("v") }
      end
    end

    context "at the boundary: a TEMP table of the view's name" do
      it "hides the view from the name alone, but not from main's" do
        with_view("CREATE TEMP TABLE v(x)") do |session|
          session.view("v").should be_nil
          session.view("v", "main").try(&.name).should eq("v")
        end
      end
    end

    context "just past the boundary: a name that is no view of main" do
      it "returns nil for another schema, a table and an unknown name" do
        with_view(nil) do |session|
          session.view("v", "temp").should be_nil
          session.view("v", "aux").should be_nil
          session.view("m").should be_nil
          session.view("nosuch", "main").should be_nil
        end
      end
    end
  end
end
