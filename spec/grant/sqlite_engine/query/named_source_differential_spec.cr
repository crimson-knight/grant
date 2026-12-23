require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# Which table or view a name means, where more than one file has it (#506).
# C SQLite 3.51.0 looks in TEMP, in main and then in the attached files; a name
# in the body of a view of main means main first, and one in a trigger outside
# TEMP the trigger's own file. The write that runs has to find what its
# compilation found, and to lock that file and no other one. Each scenario runs
# on C and on Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
# main.one has one row, aux.far two, and the table `named` three in TEMP and
# four in aux, so a count tells which one was read.
private SETUP = [
  "CREATE TABLE main.one(a INTEGER PRIMARY KEY, c)", "INSERT INTO main.one VALUES (1, 'main')",
  "CREATE TABLE main.log(n PRIMARY KEY, d)", "INSERT INTO main.log VALUES (1, 1), (2, 2), (3, 3), (4, 4)",
  "CREATE TABLE main.seen(n)",
]
private VIEW          = ["CREATE VIEW main.named AS SELECT a, c FROM one"]
private TEMP_TABLE    = ["CREATE TEMP TABLE named(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.named VALUES (1, 'temp'), (2, 'temp'), (3, 'temp')"]
private AUX_TABLE     = ["aux: CREATE TABLE named(a INTEGER PRIMARY KEY, c)", "aux: INSERT INTO named VALUES (1, 'aux'), (2, 'aux'), (3, 'aux'), (4, 'aux')", "DETACH aux", "attach: aux"]
private LOCKED        = "hold aux: BEGIN EXCLUSIVE"
private HOLDS_NOTHING = ["aux: BEGIN EXCLUSIVE", "main: BEGIN EXCLUSIVE", "DETACH aux", "COMMIT"]

# Each reads the name NAMED.
private READS = {
  "a SELECT"           => "SELECT count(*), max(c) FROM NAMED",
  "a self join"        => "SELECT count(*) FROM NAMED AS x, NAMED AS y",
  "a FROM subquery"    => "SELECT count(*) FROM (SELECT a FROM NAMED)",
  "IN (SELECT)"        => "SELECT 'temp' IN (SELECT c FROM NAMED)",
  "IN name"            => "SELECT (2, 'temp') IN NAMED",
  "DELETE with IN"     => "DELETE FROM main.log WHERE n IN (SELECT a FROM NAMED)",
  "DELETE with a key"  => "DELETE FROM main.log WHERE n = (SELECT max(a) FROM NAMED)",
  "DELETE with EXISTS" => "DELETE FROM main.log WHERE EXISTS (SELECT 1 FROM NAMED WHERE a = n)",
  "UPDATE"             => "UPDATE main.log SET d = (SELECT count(*) FROM NAMED)",
  "UPDATE FROM"        => "UPDATE main.log SET d = x.a + 10 FROM NAMED AS x WHERE x.a = n",
  "INSERT SELECT"      => "INSERT INTO main.log SELECT a + 10, c FROM NAMED",
  "an upsert"          => "INSERT INTO main.log VALUES (1, 5) ON CONFLICT(n) DO UPDATE SET d = (SELECT count(*) FROM NAMED)",
  "RETURNING"          => "INSERT INTO main.log VALUES (20, 1) RETURNING (SELECT count(*) FROM NAMED)",
  "CREATE TABLE AS"    => "CREATE TABLE main.made AS SELECT * FROM NAMED",
  "a folded aggregate" => "UPDATE main.log SET d = (SELECT count(log.n) FROM (SELECT count(log.d) AS k, c FROM NAMED) GROUP BY c LIMIT 1)",
  "a write that fails" => "INSERT OR FAIL INTO main.log SELECT a + 10, a FROM NAMED UNION ALL SELECT 1, 1",
}
# Each writes the table TARGET.
private WRITES = {
  "INSERT" => "INSERT INTO TARGET VALUES (9, 'new')", "UPDATE" => "UPDATE TARGET SET c = 'new' WHERE a = 1", "DELETE" => "DELETE FROM TARGET WHERE a = 1",
  "an upsert" => "INSERT INTO TARGET VALUES (1, 'new') ON CONFLICT(a) DO UPDATE SET c = 'taken'",
}

describe "SQLite engine: a name that is a view of main and a table of another file" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"named", "main.named", "aux.named"}.each do |name|
      READS.each do |kind, sql|
        read = sql.gsub("NAMED", name)
        after = ["SELECT * FROM main.log"]
        matches_c "#{mode}: #{kind} of #{name}", SETUP + AUX_TABLE + VIEW + set_mode + [read] + after
        matches_c "#{mode}: #{kind} of #{name} while aux is locked", SETUP + AUX_TABLE + VIEW + set_mode + ["SELECT count(*) FROM aux.named", LOCKED, read, "free", read] + after
        matches_c "#{mode}: the locks of #{kind} of #{name}", SETUP + AUX_TABLE + VIEW + set_mode + ["BEGIN", read] + HOLDS_NOTHING + after
      end
    end
    WRITES.each do |kind, sql|
      {"aux.named" => AUX_TABLE, "temp.named" => TEMP_TABLE, "named" => TEMP_TABLE}.each do |target, table|
        matches_c "#{mode}: #{kind} into #{target}", SETUP + table + VIEW + set_mode + [sql.sub("TARGET", target), "SELECT * FROM #{target}", "SELECT * FROM main.named"]
      end
      # At the boundary: the view itself is refused.
      matches_c "#{mode}: #{kind} into the view", SETUP + AUX_TABLE + VIEW + set_mode + [sql.sub("TARGET", "named"), sql.sub("TARGET", "main.named"), "SELECT * FROM aux.named"]
    end
    {"CREATE INDEX aux.made ON named(c)", "CREATE INDEX made ON named(c)", "ALTER TABLE named ADD COLUMN z", "ALTER TABLE aux.named ADD COLUMN z", "ALTER TABLE named RENAME TO other",
     "ALTER TABLE named RENAME COLUMN c TO z", "ALTER TABLE named DROP COLUMN c", "ANALYZE named"}.each do |sql|
      matches_c "#{mode}: #{sql}", SETUP + AUX_TABLE + VIEW + set_mode + [sql, "SELECT * FROM aux.named", "SELECT name FROM aux.sqlite_schema"]
    end
    {"INSERT" => "INSERT INTO TARGET VALUES (9, 'new')", "UPDATE" => "UPDATE TARGET SET c = 'new'", "DELETE" => "DELETE FROM TARGET"}.each do |event, sql|
      {"named", "main.named"}.each do |target|
        fires = ["CREATE TRIGGER main.fires INSTEAD OF #{event} ON named BEGIN INSERT INTO seen VALUES (7); END"]
        matches_c "#{mode}: INSTEAD OF #{event} on the view beside a TEMP table, #{target}", SETUP + VIEW + fires + TEMP_TABLE + set_mode + [sql.sub("TARGET", target), "SELECT * FROM seen", "SELECT * FROM temp.named"]
        matches_c "#{mode}: INSTEAD OF #{event} on the view beside a WITH table, #{target}", SETUP + VIEW + fires + set_mode + ["WITH named(a, c) AS (VALUES (1, 1), (2, 2)) " + sql.sub("TARGET", target), "SELECT * FROM seen"]
        matches_c "#{mode}: INSTEAD OF #{event} on the view, #{target}", SETUP + AUX_TABLE + VIEW + set_mode +
                                                                         ["CREATE TRIGGER main.fires INSTEAD OF #{event} ON named BEGIN INSERT INTO seen VALUES (7); END", sql.sub("TARGET", target), "SELECT * FROM seen", "SELECT * FROM aux.named"]
      end
    end
  end
end

describe "SQLite engine: a TEMP table with the name of a view of main" do
  READS.each do |kind, sql|
    {"named", "main.named", "temp.named"}.each do |name|
      matches_c "#{kind} of #{name}", SETUP + VIEW + TEMP_TABLE + [sql.gsub("NAMED", name), "SELECT * FROM main.log"]
    end
  end
end

# sqlite3FixSelect binds the names of a view's body to main.
describe "SQLite engine: a view of main that names a table TEMP has too" do
  temp = ["CREATE TEMP TABLE one(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.one VALUES (1, 'temp'), (2, 'temp'), (3, 'temp')"]
  {
    "a plain body"       => "SELECT a, c FROM one",
    "a star"             => "SELECT * FROM one",
    "a subquery"         => "SELECT a, (SELECT count(*) FROM one) AS c FROM one",
    "a WITH table"       => "WITH w AS (SELECT * FROM one) SELECT a, c FROM w",
    "a view in the view" => "SELECT a, c FROM inner_view",
  }.each do |kind, body|
    views = ["CREATE VIEW main.inner_view AS SELECT a, c FROM one", "CREATE VIEW main.named AS #{body}"]
    READS.each do |read, sql|
      matches_c "#{kind}: #{read}", SETUP + views + temp + [sql.gsub("NAMED", "named"), "SELECT * FROM main.log"]
    end
    matches_c "#{kind}: the statement reads both", SETUP + views + temp + ["SELECT (SELECT count(*) FROM named), (SELECT count(*) FROM one)"]
  end
end

describe "SQLite engine: a name in a trigger that TEMP or a view of main has too" do
  {"main" => VIEW, "aux" => AUX_TABLE + VIEW}.each do |file, made|
    {
      "a FROM"                    => "INSERT INTO seen SELECT count(*) FROM named;",
      "a DELETE with IN"          => "DELETE FROM kept WHERE n IN (SELECT a FROM named);",
      "an UPDATE with a subquery" => "UPDATE kept SET n = n + 10 WHERE n = (SELECT max(a) FROM named);",
    }.each do |kind, body|
      tables = ["CREATE TABLE #{file}.src(n)", "CREATE TABLE #{file}.kept(n)", "INSERT INTO #{file}.kept VALUES (1), (2), (3), (4)"]
      tables << "CREATE TABLE aux.seen(n)" if file == "aux"
      fire = ["CREATE TRIGGER #{file}.fires AFTER INSERT ON src BEGIN #{body} END", "INSERT INTO #{file}.src VALUES (1)", "SELECT * FROM #{file}.seen", "SELECT * FROM #{file}.kept"]
      matches_c "a trigger in #{file}, #{kind}", SETUP + made + tables + fire
      matches_c "a trigger in #{file}, #{kind}, with a TEMP table", SETUP + made + TEMP_TABLE + tables + fire
    end
  end
end

# A view is part of main's schema, even when its rows come from no file.
describe "SQLite engine: a view of main that reads no table" do
  constant = ["CREATE VIEW main.constant AS SELECT 1 AS a, 2 AS c"]
  reads = {"SELECT * FROM constant", "SELECT count(*) FROM constant", "SELECT EXISTS (SELECT 1 FROM main.constant)", "DELETE FROM aux.t WHERE a IN (SELECT a FROM constant)", "INSERT INTO aux.t SELECT a + 10, c FROM constant"}
  tables = SETUP + ["CREATE TABLE aux.t(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.t VALUES (1, 1), (2, 2)"] + constant
  JOURNAL_MODES.each do |mode, set_mode|
    # At the boundary: a SELECT of no view reads no file.
    (reads.to_a + ["SELECT 1", "SELECT * FROM aux.t"]).each do |sql|
      {"EXCLUSIVE", "IMMEDIATE"}.each do |lock|
        matches_c "#{mode}: #{sql} while main is locked #{lock}", tables + set_mode + [sql.starts_with?("SELECT") ? sql : "SELECT 1", "hold main: BEGIN #{lock}", sql, "free", sql]
      end
      matches_c "#{mode}: the locks of #{sql} in a transaction", tables + set_mode + ["BEGIN", sql, "main: BEGIN EXCLUSIVE", "DETACH aux", "COMMIT"]
    end
  end
end

# Compares the answers alone: CREATE VIEW aux.shown stores its view in main
# (#356), so the lists of names in the two files differ.
private def answers_as_c(description : String, list_of_lines : Array(String)) : Nil
  return pending SQLiteEngineReferenceLibrary.pending_reason(description) unless SQLiteEngineReferenceLibrary.linked?
  it description do
    work = File.join(Dir.tempdir, "grant-made-view-#{Random::Secure.hex(6)}")
    begin
      expected, actual = {Grant::SQLite3::Engine::LibSQLite3Engine.new, Grant::SQLite3::Engine::GrantEngine.new}.map_with_index do |engine, index|
        TwoFileScenarios.outcome(engine, File.join(work, index.to_s), list_of_lines).reject(&.includes?("FROM sqlite_schema"))
      end
      actual.should eq(expected)
    ensure
      FileUtils.rm_rf(work)
    end
  end
end

# A statement that writes, measures or indexes aux.shown finds the view in main;
# without a view the name is unknown.
describe "SQLite engine: a statement on a view made in an attached file" do
  targets = {
    "INSERT"         => "INSERT INTO TARGET VALUES (9, 'new')",
    "INSERT SELECT"  => "INSERT INTO TARGET SELECT 1, 2",
    "DEFAULT VALUES" => "INSERT INTO TARGET DEFAULT VALUES",
    "REPLACE"        => "REPLACE INTO TARGET VALUES (1, 'new')",
    "an upsert"      => "INSERT INTO TARGET VALUES (1, 'new') ON CONFLICT DO NOTHING",
    "RETURNING"      => "INSERT INTO TARGET VALUES (9, 'new') RETURNING a",
    "UPDATE"         => "UPDATE TARGET SET c = 'new'",
    "DELETE"         => "DELETE FROM TARGET WHERE a = 1",
    "ANALYZE"        => "ANALYZE TARGET",
  }
  tables = SETUP + ["CREATE TABLE aux.far(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.far VALUES (1, 'aux'), (2, 'aux')"]
  shown = ["CREATE VIEW aux.shown AS SELECT a, c FROM far"]
  JOURNAL_MODES.each do |mode, set_mode|
    targets.each do |kind, sql|
      answers_as_c "#{mode}: #{kind}", tables + shown + set_mode + [sql.sub("TARGET", "aux.shown"), "SELECT * FROM aux.far"]
      # Just past the boundary: a name that no file has, in aux and in TEMP.
      {"aux.nobody", "temp.shown", "main.nobody"}.each do |name|
        answers_as_c "#{mode}: #{kind} of #{name}", tables + shown + set_mode + [sql.sub("TARGET", name), "SELECT * FROM aux.far"]
      end
    end
    answers_as_c "#{mode}: CREATE INDEX", tables + shown + set_mode + ["CREATE INDEX aux.made ON shown(c)", "CREATE INDEX aux.made ON nobody(c)", "SELECT * FROM aux.far"]
    answers_as_c "#{mode}: the locks of ANALYZE", tables + shown + set_mode + ["SELECT count(*) FROM aux.far", "hold main: BEGIN IMMEDIATE", "ANALYZE aux.shown", "free", "hold aux: BEGIN IMMEDIATE", "ANALYZE aux.shown", "free"]
    # A trigger that a foreign key action fires is compiled as it fires. TEMP can
    # have a table of the view's name, which a trigger of aux does not mean.
    family = ["PRAGMA foreign_keys = ON", "CREATE TABLE aux.parent(id INTEGER PRIMARY KEY)", "CREATE TABLE aux.child(id INTEGER PRIMARY KEY, x REFERENCES parent(id) ON DELETE CASCADE)",
              "CREATE TABLE aux.counted(n)", "INSERT INTO aux.parent VALUES (1), (2)", "INSERT INTO aux.child VALUES (1, 1), (2, 2)"]
    {"shown" => "SELECT count(*) FROM shown", "a join" => "SELECT count(*) FROM far JOIN shown USING (a)", "an IN" => "SELECT a FROM far WHERE a IN (SELECT a FROM shown)"}.each do |kind, query|
      {"nothing else" => [] of String, "a table of TEMP" => ["CREATE TEMP TABLE shown(a, c)", "INSERT INTO temp.shown VALUES (1, 'temp')"]}.each do |beside, more|
        fires = ["CREATE TRIGGER aux.fires AFTER DELETE ON child BEGIN INSERT INTO counted #{query}; END"]
        answers_as_c "#{mode}: a cascade fires a trigger that reads #{kind} beside #{beside}", tables + more + shown + family + set_mode + fires +
                                                                                               ["DELETE FROM aux.parent WHERE id = 1", "prepare: DELETE FROM aux.parent", "run", "SELECT * FROM aux.counted", "SELECT * FROM aux.child"]
      end
    end
    answers_as_c "#{mode}: a statement prepared before the view is made", tables + ["ATTACH ':memory:' AS third", "CREATE TABLE third.shown(a, c)", "INSERT INTO third.shown VALUES (1, 'third')"] + set_mode +
                                                                          ["prepare: SELECT far.a, shown.c FROM aux.far JOIN shown USING (a)", "run"] + shown + ["run"]
    # C refuses to prepare it while no file has the table; Grant refuses its run.
    {"a table" => ["CREATE TABLE main.later(a)", "INSERT INTO main.later VALUES (7)"], "a view" => ["CREATE VIEW main.later AS SELECT 7 AS a"]}.each do |kind, made|
      it "#{mode}: an upsert prepared before #{kind} of main is made reads it" do
        work = File.join(Dir.tempdir, "grant-made-view-#{Random::Secure.hex(6)}")
        begin
          lines = tables + set_mode + ["prepare: INSERT INTO aux.far VALUES (1, 2) ON CONFLICT(a) DO UPDATE SET c = (SELECT max(a) FROM later)", "run"] + made + ["run", "SELECT * FROM aux.far"]
          answers = TwoFileScenarios.outcome(Grant::SQLite3::Engine::GrantEngine.new, work, lines)
          answers[tables.size + set_mode.size + 1].should eq("run -> 1 no such table: later []")
          answers[lines.size - 1].should eq(%(SELECT * FROM aux.far -> 101  ["1|7", "2|aux"]))
        ensure
          FileUtils.rm_rf(work)
        end
      end
    end
    # main's own view is not one of aux: nothing is made in aux for it.
    it "#{mode}: ANALYZE of main's own view under the name of aux makes no table in aux" do
      work = File.join(Dir.tempdir, "grant-made-view-#{Random::Secure.hex(6)}")
      begin
        lines = tables + set_mode + ["CREATE VIEW own AS SELECT 1 AS a", "ANALYZE aux.own", "SELECT count(*) FROM aux.sqlite_stat1"]
        TwoFileScenarios.outcome(Grant::SQLite3::Engine::GrantEngine.new, work, lines)[lines.size - 1].should eq("SELECT count(*) FROM aux.sqlite_stat1 -> 1 no such table: aux.sqlite_stat1 []")
      ensure
        FileUtils.rm_rf(work)
      end
    end
    answers_as_c "#{mode}: a trigger that writes it", tables + shown + set_mode + ["CREATE TRIGGER aux.fires AFTER INSERT ON far BEGIN INSERT INTO shown VALUES (5, 6); END", "INSERT INTO aux.far VALUES (9, 'new')", "SELECT * FROM aux.far"]
  end
end
