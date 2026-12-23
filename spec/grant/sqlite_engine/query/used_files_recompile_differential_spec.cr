require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# A prepared statement whose own files kept their schema goes on with its plan
# when the schema of another file changes (#506): the program of C SQLite 3.51.0
# compares the cookies of the files it starts. Each scenario runs on C and on
# Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
private SETUP = [
  "CREATE TABLE aux.item(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.item VALUES (1, 'aux'), (2, 'aux')",
  "CREATE TABLE aux.log(n, d)", "INSERT INTO aux.log VALUES (1, 1), (2, 2), (3, 3)",
  "CREATE TABLE main.kept(n)", "INSERT INTO main.kept VALUES (1), (2), (3)",
]
# Each names aux.item, or a table of its own files, without a schema.
private STATEMENTS = {
  "SELECT"                   => "SELECT * FROM item",
  "a SELECT with a subquery" => "SELECT n FROM log WHERE n IN (SELECT a FROM item)",
  "INSERT"                   => "INSERT INTO item(c) VALUES ('new')",
  "INSERT SELECT"            => "INSERT INTO log SELECT a, c FROM item",
  "an upsert"                => "INSERT INTO item(a, c) VALUES (1, 'new') ON CONFLICT(a) DO UPDATE SET c = (SELECT count(*) FROM item)",
  "UPDATE"                   => "UPDATE item SET c = (SELECT count(*) FROM item) WHERE a = 1",
  "UPDATE FROM"              => "UPDATE log SET d = item.c FROM item WHERE item.a = n",
  "DELETE"                   => "DELETE FROM item WHERE a = 2",
  "DELETE with a subquery"   => "DELETE FROM log WHERE n IN (SELECT a FROM item)",
  # At the boundary: main is one of its files, so it compiles again.
  "DELETE from main"       => "DELETE FROM kept WHERE n IN (SELECT a FROM item)",
  "a SELECT of both files" => "SELECT * FROM item, kept",
  "ALTER TABLE"            => "ALTER TABLE item ADD COLUMN z",
  "DROP TABLE"             => "DROP TABLE item",
  "CREATE INDEX"           => "CREATE INDEX aux.made ON item(c)",
  "PRAGMA table_info"      => "PRAGMA table_info(item)",
}
private CHANGES = {
  "main got a table of the name"       => ["main: CREATE TABLE item(a INTEGER PRIMARY KEY, c)", "main: INSERT INTO item VALUES (9, 'main')"],
  "main got a view of the name"        => ["main: CREATE VIEW item AS SELECT 9 AS a, 'main' AS c"],
  "main got a table called log"        => ["main: CREATE TABLE log(n, d)", "main: INSERT INTO log VALUES (1, 9)"],
  "main got another table"             => ["main: CREATE TABLE another(a)"],
  "aux got another table"              => ["aux: CREATE TABLE another(a)"],
  "this connection makes the table"    => ["CREATE TABLE main.item(a INTEGER PRIMARY KEY, c)", "INSERT INTO main.item VALUES (9, 'main')"],
  "this connection makes a TEMP table" => ["CREATE TEMP TABLE item(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.item VALUES (9, 'temp')"],
}

describe "SQLite engine: a prepared statement after a change of a file it does not use" do
  JOURNAL_MODES.each do |mode, set_mode|
    STATEMENTS.each do |kind, sql|
      CHANGES.each do |change, list_of_lines|
        # Grant gives table_info no rows of a view (#547).
        next if kind == "PRAGMA table_info" && change == "main got a view of the name"
        {"", "BEGIN"}.each do |begin_line|
          transaction = begin_line.empty? ? [] of String : [begin_line]
          ending = begin_line.empty? ? [] of String : ["COMMIT"]
          before = begin_line.empty? ? "alone" : "in a transaction"
          after = ["SELECT * FROM aux.log", "SELECT * FROM main.kept", "SELECT * FROM aux.item", "SELECT * FROM main.item"]
          # Left out, a known fault: an ALTER changes its own file, so a second run
          # compiles again. C still finds aux.item and refuses it; Grant finds the
          # new table of main and alters that one, as 0.32.2 does in its first run.
          once = kind == "ALTER TABLE" && change.in?("main got a table of the name", "main got a view of the name")
          matches_c "#{mode}: #{kind} #{before}, #{change}", SETUP + set_mode + transaction + ["prepare: #{sql}"] + list_of_lines + ["run"] * (once ? 1 : 2) + ending + after
          next if once
          matches_c "#{mode}: #{kind} #{before} after a first run, #{change}", SETUP + set_mode + transaction + ["prepare: #{sql}", "run"] + list_of_lines + ["run"] + ending + after
        end
      end
    end
  end
end

# A trigger that fires as the statement runs looks its names up in its own file.
describe "SQLite engine: a prepared write that fires a trigger after another file changed" do
  JOURNAL_MODES.each do |mode, set_mode|
    {
      "a trigger in aux" => "CREATE TRIGGER aux.fires AFTER INSERT ON item BEGIN INSERT INTO log SELECT count(*), 'fired' FROM item; END",
      "a TEMP trigger"   => "CREATE TEMP TRIGGER fires AFTER INSERT ON aux.item BEGIN INSERT INTO aux.log SELECT count(*), 'fired' FROM aux.item; END",
    }.each do |kind, trigger|
      CHANGES.each do |change, list_of_lines|
        matches_c "#{mode}: #{kind}, #{change}", SETUP + [trigger] + set_mode + ["prepare: INSERT INTO item(c) VALUES ('new')", "run"] + list_of_lines + ["run", "SELECT * FROM aux.log", "SELECT * FROM aux.item"]
      end
    end
  end
end
