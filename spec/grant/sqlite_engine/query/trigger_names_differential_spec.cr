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
