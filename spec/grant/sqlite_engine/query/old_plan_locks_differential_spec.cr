require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# A statement that finds at its run that another connection has changed a
# schema (#506). C SQLite 3.51.0 starts the files of the statement by number and
# stops at the first one that changed, or that is locked; in a transaction those
# locks stay, whether or not the statement compiles again. Each scenario runs on
# C and on Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
private SETUP = [
  "CREATE TABLE main.only_main(a INTEGER PRIMARY KEY, c)", "INSERT INTO main.only_main VALUES (1, 'main')",
  "CREATE TABLE aux.only_aux(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.only_aux VALUES (1, 'aux'), (2, 'aux')",
  "CREATE INDEX aux.by_c ON only_aux(c)",
  "CREATE TABLE main.log(n, d)", "CREATE TABLE aux.log(n, d)",
]
# What another connection can still lock, and whether the file can go.
private PROBES = ["aux: BEGIN IMMEDIATE", "aux: BEGIN EXCLUSIVE", "main: BEGIN IMMEDIATE", "main: BEGIN EXCLUSIVE", "DETACH aux", "COMMIT", "SELECT * FROM main.log"]

private STATEMENTS = {
  "SELECT"                     => "SELECT * FROM only_aux",
  "a SELECT of both files"     => "SELECT * FROM only_aux, only_main",
  "INSERT"                     => "INSERT INTO only_aux VALUES (7, 'new')",
  "UPDATE"                     => "UPDATE only_aux SET c = 'new'",
  "DELETE"                     => "DELETE FROM only_aux",
  "INSERT from aux into main"  => "INSERT INTO main.log SELECT * FROM only_aux",
  "INSERT from main into aux"  => "INSERT INTO only_aux SELECT a + 10, c FROM only_main",
  "ALTER TABLE RENAME"         => "ALTER TABLE only_aux RENAME TO other",
  "ALTER TABLE with its file"  => "ALTER TABLE aux.only_aux RENAME TO other",
  "ALTER TABLE ADD COLUMN"     => "ALTER TABLE only_aux ADD COLUMN y",
  "DROP TABLE"                 => "DROP TABLE only_aux",
  "DROP TABLE IF EXISTS"       => "DROP TABLE IF EXISTS only_aux",
  "CREATE TABLE IF NOT EXISTS" => "CREATE TABLE IF NOT EXISTS aux.only_aux(a)",
  "DROP TABLE IF EXISTS, none" => "DROP TABLE IF EXISTS aux.none",
  "DROP INDEX"                 => "DROP INDEX by_c",
  "CREATE INDEX"               => "CREATE INDEX aux.made ON only_aux(c, a)",
  "CREATE TABLE AS"            => "CREATE TABLE main.made AS SELECT * FROM only_aux",
  "REINDEX"                    => "REINDEX aux.only_aux",
}
private TRANSACTIONS = {
  "in a transaction"                       => ["BEGIN"],
  "in a transaction that has read main"    => ["BEGIN", "SELECT * FROM main.log"],
  "in a transaction that has written main" => ["BEGIN", "INSERT INTO main.log VALUES (0, 0)"],
  "without a transaction"                  => [] of String,
}
private CHANGES = {
  "aux lost the table"    => "aux: DROP TABLE only_aux",
  "aux got a column"      => "aux: ALTER TABLE only_aux ADD COLUMN z",
  "aux got another table" => "aux: CREATE TABLE another(a)",
  "main lost its table"   => "main: DROP TABLE only_main",
  "nothing changed"       => "aux: SELECT 1",
}

describe "SQLite engine: the locks of a statement whose schema another connection changed" do
  JOURNAL_MODES.each do |mode, set_mode|
    STATEMENTS.each do |kind, sql|
      TRANSACTIONS.each do |transaction, begin_lines|
        CHANGES.each do |change, line|
          matches_c "#{mode}: #{kind} #{transaction}, #{change}", SETUP + set_mode + begin_lines + ["prepare: #{sql}", line, "run"] + PROBES
        end
      end
    end
  end
end

# C compiles an expired statement again before it starts a file, with the
# schemas it remembers (#506). It finds a file that has moved by starting it. A
# name that no file has is refused before that, and a rollback of DDL or VACUUM
# makes it forget the schemas.
private EXPIRING = {
  "DETACH"                             => ["DETACH aux"],
  "DETACH and ATTACH"                  => ["DETACH aux", "attach: aux"],
  "ATTACH"                             => ["ATTACH ':memory:' AS third"],
  "ATTACH and DETACH of another file"  => ["ATTACH ':memory:' AS third", "DETACH third"],
  "a change of TEMP"                   => ["CREATE TEMP TABLE noted(a)"],
  "PRAGMA foreign_keys"                => ["PRAGMA foreign_keys = ON"],
  "PRAGMA foreign_keys and back"       => ["PRAGMA foreign_keys = ON", "PRAGMA foreign_keys = OFF"],
  "PRAGMA recursive_triggers with OFF" => ["PRAGMA recursive_triggers = OFF"],
  "PRAGMA recursive_triggers and back" => ["PRAGMA recursive_triggers = ON", "PRAGMA recursive_triggers = OFF"],
  "CREATE INDEX"                       => ["CREATE INDEX main.i ON only_main(c)"],
  "VACUUM"                             => ["VACUUM"],
  "ROLLBACK of a CREATE TABLE"         => ["BEGIN", "CREATE TABLE main.undone(a)", "ROLLBACK"],
  "ROLLBACK TO before a CREATE TABLE"  => ["SAVEPOINT s", "CREATE TABLE main.undone(a)", "ROLLBACK TO s", "RELEASE s"],
  "ROLLBACK of a row"                  => ["BEGIN", "INSERT INTO main.log VALUES (0, 0)", "ROLLBACK"],
}

describe "SQLite engine: the locks of a statement that has expired" do
  JOURNAL_MODES.each do |mode, set_mode|
    STATEMENTS.each do |kind, sql|
      EXPIRING.each do |event, lines|
        {"nothing changed", "aux lost the table"}.each do |change|
          # Left out, each as in 0.32.2: a statement that reads main has its read
          # lock before it is refused, and Grant refuses DDL as it runs (#271).
          forgotten = change == "aux lost the table" && (event.includes?("CREATE TABLE") || event == "VACUUM")
          next if (event == "DETACH" || (forgotten && event != "VACUUM")) && kind.in?("a SELECT of both files", "INSERT from aux into main", "INSERT from main into aux", "CREATE TABLE AS")
          next if forgotten && kind.in?("ALTER TABLE RENAME", "ALTER TABLE with its file", "CREATE INDEX")
          matches_c "#{mode}: #{kind} after #{event}, #{change}", SETUP + set_mode + ["prepare: #{sql}"] + lines + [CHANGES[change], "BEGIN", "run"] + PROBES
        end
      end
    end
  end
end

# The first file is locked by the time the second one refuses.
describe "SQLite engine: the locks of a statement that finds a file locked" do
  JOURNAL_MODES.each do |mode, set_mode|
    STATEMENTS.each do |kind, sql|
      {"EXCLUSIVE", "IMMEDIATE"}.each do |lock|
        {"in a transaction", "without a transaction"}.each do |transaction|
          {"aux", "main"}.each do |file|
            matches_c "#{mode}: #{kind} #{transaction} while #{file} is locked #{lock}", SETUP + set_mode + ["SELECT * FROM only_aux"] + TRANSACTIONS[transaction] +
                                                                                         ["prepare: #{sql}", "hold #{file}: BEGIN #{lock}", "run", "free"] + PROBES
          end
        end
      end
    end
  end
end

# A name that no file has is refused before a file is locked.
describe "SQLite engine: DDL in a transaction that is refused or changes nothing" do
  {
    "ALTER TABLE none RENAME TO other", "DROP TABLE none", "DROP INDEX none", "DROP VIEW none", "DROP TRIGGER none", "CREATE INDEX made ON none(a)",
    "DROP TABLE sqlite_master", "DROP TABLE sqlite_temp_schema", "DROP INDEX sqlite_schema",
    # At the boundary: a file that has the name, or one that is named.
    "ALTER TABLE only_main RENAME TO other", "DROP TABLE only_main",
    # A statement that finds nothing to do keeps the read locks of the files it asked.
    "DROP TABLE IF EXISTS none", "DROP TABLE IF EXISTS aux.none", "DROP TABLE IF EXISTS main.none", "DROP INDEX IF EXISTS none", "DROP VIEW IF EXISTS none", "DROP TRIGGER IF EXISTS none",
    "CREATE TABLE IF NOT EXISTS only_main(a)", "CREATE TABLE IF NOT EXISTS aux.only_aux(a)", "CREATE INDEX IF NOT EXISTS aux.by_c ON only_aux(c)",
  }.each do |sql|
    JOURNAL_MODES.each do |mode, set_mode|
      matches_c "#{mode}: #{sql}", SETUP + set_mode + ["BEGIN", sql] + PROBES
      # Left out, each as in 0.32.2: a table that is there, where Grant keeps a
      # read lock on main after query_only refused the statement, and ALTER
      # TABLE sqlite_master, which locks main before it is refused.
      matches_c "#{mode}: #{sql} with PRAGMA query_only", SETUP + set_mode + ["PRAGMA query_only = ON", "BEGIN", sql] + PROBES if sql.includes?("none")
    end
  end
end
