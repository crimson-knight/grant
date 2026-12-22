require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# Which file a table name without a schema means, where a main and an attached
# file both have a table t (#506). Each scenario runs on C SQLite 3.51.0 and on
# Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
# main.t has one row and aux.t three, so a count tells which one was read.
private SETUP = [
  "CREATE TABLE main.t(a INTEGER PRIMARY KEY, c)", "INSERT INTO main.t VALUES (1, 'main')",
  "CREATE TABLE aux.t(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.t VALUES (1, 'aux'), (2, 'aux'), (3, NULL)",
]

describe "SQLite engine: the file of the table in x IN (SELECT column FROM file.table)" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"main" => "aux", "aux" => "main"}.each do |read, free|
      sql = "SELECT 'x' IN (SELECT c FROM #{read}.t)"
      matches_c "#{mode}: a read of #{read}.t leaves #{free} to another connection", SETUP + set_mode + ["BEGIN", sql, "#{free}: UPDATE t SET c = 9 WHERE a = 1", "UPDATE #{free}.t SET c = 8 WHERE a = 1", "COMMIT", "SELECT * FROM #{free}.t"]
      matches_c "#{mode}: a read of #{read}.t while #{free} is locked", SETUP + set_mode + ["hold #{free}: BEGIN EXCLUSIVE", sql, "free", sql]
      matches_c "#{mode}: a read of #{read}.t while #{read} is locked", SETUP + set_mode + ["hold #{read}: BEGIN EXCLUSIVE", sql, "free", sql]
    end
  end
  # C takes whether the set holds a NULL from the first entry of the index.
  ["main", "aux"].each do |indexed|
    ["main", "aux"].each do |read|
      matches_c "a descending index in #{indexed}, a read of #{read}.t", SETUP + ["INSERT INTO main.t VALUES (2, NULL)", "CREATE INDEX #{indexed}.i ON t(c DESC)", "SELECT 'x' IN (SELECT c FROM #{read}.t)"]
    end
  end
end

# FILE.src and its child FILE.kid fire the trigger, which writes FILE.seen and
# FILE.mark. aux.t alone has a column d.
private def tables(file : String) : Array(String)
  ["main: CREATE TABLE t(a INTEGER PRIMARY KEY, c)", "main: INSERT INTO t VALUES (1, 'main')",
   "aux: CREATE TABLE t(a INTEGER PRIMARY KEY, c, d)", "aux: INSERT INTO t VALUES (1, 'x', 4), (2, 'y', 5), (3, NULL, 6)",
   "#{file}: CREATE TABLE src(a INTEGER PRIMARY KEY, c)", "#{file}: INSERT INTO src VALUES (0, 0)",
   "#{file}: CREATE TABLE kid(x REFERENCES src(a) ON DELETE CASCADE ON UPDATE CASCADE)", "#{file}: INSERT INTO kid VALUES (0)",
   "#{file}: CREATE TABLE seen(n)", "#{file}: CREATE TABLE mark(n PRIMARY KEY, d)", "#{file}: INSERT INTO mark VALUES (1, 1), (2, 2), (3, 3)"]
end

# How a trigger fires: at once, or late, from inside another statement. The
# event, its table, and the statements, with FILE for the file.
private FIRINGS = {
  "an INSERT"                    => {"INSERT", "src", ["INSERT INTO FILE.src VALUES (1, 5)"]},
  "an upsert's UPDATE"           => {"UPDATE", "src", ["INSERT INTO FILE.src VALUES (0, 5) ON CONFLICT(a) DO UPDATE SET c = 6"]},
  "the DELETE of a REPLACE"      => {"DELETE", "src", ["PRAGMA recursive_triggers = ON", "INSERT OR REPLACE INTO FILE.src VALUES (0, 7)"]},
  "ON DELETE CASCADE"            => {"DELETE", "kid", ["PRAGMA foreign_keys = ON", "DELETE FROM FILE.src WHERE a = 0"]},
  "ON UPDATE CASCADE"            => {"UPDATE", "kid", ["PRAGMA foreign_keys = ON", "UPDATE FILE.src SET a = 9 WHERE a = 0"]},
  "the DROP TABLE of the parent" => {"DELETE", "kid", ["PRAGMA foreign_keys = ON", "DROP TABLE FILE.src"]},
}
private BODIES = {
  "a FROM"                          => "INSERT INTO seen SELECT count(*) FROM t;",
  "a join and a subquery"           => "INSERT INTO seen SELECT count(*) FROM t AS x, t AS y WHERE x.a IN (SELECT a FROM t);",
  "x IN (SELECT column FROM t)"     => "INSERT INTO seen SELECT 'z' IN (SELECT c FROM t);",
  "a WITH table of the same name"   => "INSERT INTO seen WITH t AS (SELECT 77 AS a) SELECT a FROM t;",
  "an UPDATE with a subquery"       => "UPDATE mark SET d = 9 WHERE n = (SELECT max(a) FROM t);",
  "a DELETE with a subquery"        => "DELETE FROM mark WHERE n = (SELECT max(a) FROM t);",
  "a DELETE with IN"                => "DELETE FROM mark WHERE n IN (SELECT a FROM t);",
  "an UPDATE FROM"                  => "UPDATE mark SET d = t.a + 10 FROM t WHERE t.a = mark.n;",
  "an aggregate of the row written" => "UPDATE mark SET d = (SELECT count(mark.n) FROM (SELECT count(mark.d) AS k, c FROM t) GROUP BY c LIMIT 1);",
  "an aggregate of either table"    => "UPDATE mark SET d = (SELECT count(mark.n) FROM (SELECT sum(d) AS k, c FROM t) GROUP BY c LIMIT 1);",
  "two steps and sqlite_schema"     => "INSERT INTO seen SELECT count(*) FROM t; INSERT INTO seen SELECT count(*) FROM sqlite_schema;",
}

# The lines that make the trigger, in FILE itself or in TEMP on a table of FILE.
private def trigger(file : String, temporary : Bool, event : String, table : String, body : String) : String
  temporary ? "CREATE TEMP TRIGGER fires AFTER #{event} ON #{file}.#{table} BEGIN #{body} END" : "CREATE TRIGGER #{file}.fires AFTER #{event} ON #{table} BEGIN #{body} END"
end

private TEMP_TABLE = ["CREATE TEMP TABLE t(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.t VALUES (1, 'temp'), (2, 'temp')"]

describe "SQLite engine: the file of a table name without a schema in a trigger" do
  [{"main", false}, {"aux", false}, {"main", true}, {"aux", true}].each do |file, temporary|
    place = temporary ? "a TEMP trigger on #{file}" : "a trigger in #{file}"
    FIRINGS.each do |firing, (event, table, list_of_lines)|
      fire = list_of_lines.map(&.gsub("FILE", file))
      rows = ["SELECT * FROM #{file}.seen", "SELECT * FROM #{file}.mark"]
      BODIES.each do |reads, body|
        create = trigger(file, temporary, event, table, body)
        JOURNAL_MODES.each do |mode, set_mode|
          matches_c "#{mode}: #{place} fired by #{firing}, #{reads}", tables(file) + set_mode + [create] + fire + rows
        end
        matches_c "#{place} fired by #{firing}, #{reads}, with a TEMP table t", tables(file) + TEMP_TABLE + [create] + fire + rows
      end

      create = trigger(file, temporary, event, table, BODIES["a FROM"])
      other = file == "main" ? "aux" : "main"
      JOURNAL_MODES.each do |mode, set_mode|
        matches_c "#{mode}: #{place} fired by #{firing} in a transaction", tables(file) + set_mode + [create, "INSERT INTO #{file}.seen VALUES (50)"] + fire[0...-1] + ["BEGIN", "INSERT INTO #{file}.seen VALUES (60)", fire.last, "COMMIT"] + rows
        next if temporary
        matches_c "#{mode}: #{place} fired by #{firing} while #{other} is locked", tables(file) + set_mode + [create, "hold #{other}: BEGIN EXCLUSIVE"] + fire + ["free"] + rows
      end
      matches_c "#{place} fired by #{firing}, a WHEN that reads t", tables(file) + [create.sub(" BEGIN ", " WHEN (SELECT count(*) FROM t) = 3 BEGIN ")] + fire + rows
    end
  end

  # C refuses the statement: "no such table: aux.only". 0.32.2 ran it.
  FIRINGS.each do |firing, (event, table, list_of_lines)|
    it "reads a table that only main has in a trigger of the attached file fired by #{firing}" do
      directory = File.tempname("trigger_names")
      begin
        create = trigger("aux", false, event, table, "INSERT INTO seen SELECT count(*) FROM only;")
        lines = tables("aux") + ["CREATE TABLE main.only(a)", "INSERT INTO main.only VALUES (1), (2), (3), (4)", create] + list_of_lines.map(&.gsub("FILE", "aux")) + ["SELECT * FROM aux.seen"]
        answers = TwoFileScenarios.outcome(TwoFileScenarios::Engine::GrantEngine.new, directory, lines).first(lines.size)
        answers.last(2).map(&.partition(" -> ").last).should eq([%(101  []), %(101  ["4"])])
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end
end
