require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# A SELECT that is still open keeps every file of the connection in its read
# transaction (#506): btreeEndTransaction of C SQLite 3.51.0 gives no file back
# while another statement reads. A second statement then sees one state of a file
# however often it runs, and another connection cannot take the file. Each
# scenario runs on C and on Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
private SETUP = [
  "CREATE TABLE main.log(n, d)", "INSERT INTO main.log VALUES (1, 1), (2, 2), (3, 3)",
  "CREATE TABLE aux.log(n, d)", "INSERT INTO aux.log VALUES (1, 1), (2, 2), (3, 3)",
  "CREATE TABLE main.only_main(a INTEGER PRIMARY KEY, c)", "INSERT INTO main.only_main VALUES (1, 'main')",
  "CREATE TABLE aux.only_aux(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.only_aux VALUES (1, 'aux')",
  "CREATE TEMP TABLE own(n)", "INSERT INTO own VALUES (1), (2), (3)",
]
private PROBES = ["aux: BEGIN IMMEDIATE", "aux: BEGIN EXCLUSIVE", "main: BEGIN IMMEDIATE", "main: BEGIN EXCLUSIVE"]
# What stays open. At the boundary: a statement that reads no file, which keeps none.
private OPEN = {
  "a SELECT of main" => "SELECT n FROM main.log", "a SELECT of aux" => "SELECT n FROM aux.log",
  "a SELECT of both" => "SELECT x.n FROM main.log AS x, aux.log AS y", "a SELECT of TEMP" => "SELECT n FROM own",
  "a SELECT of no file" => "SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3",
}
# What runs beside it, and ends.
private BESIDE = {
  "a SELECT"                      => ["SELECT * FROM FILE.TABLE"],
  "a count"                       => ["SELECT count(*) FROM FILE.TABLE"],
  "an INSERT"                     => ["INSERT INTO FILE.TABLE VALUES (5, 'own')"],
  "a DELETE of no row"            => ["DELETE FROM FILE.TABLE WHERE a = 99"],
  "an INSERT that fails"          => ["INSERT INTO FILE.TABLE VALUES (1, 'taken')"],
  "a transaction that reads"      => ["BEGIN", "SELECT * FROM FILE.TABLE", "COMMIT"],
  "a transaction that writes"     => ["BEGIN", "INSERT INTO FILE.TABLE VALUES (5, 'own')", "COMMIT"],
  "a transaction that is undone"  => ["BEGIN", "INSERT INTO FILE.TABLE VALUES (5, 'own')", "ROLLBACK"],
  "a savepoint"                   => ["SAVEPOINT s", "INSERT INTO FILE.TABLE VALUES (5, 'own')", "RELEASE s"],
  "INSERT OR ROLLBACK that fails" => ["BEGIN", "INSERT OR ROLLBACK INTO FILE.TABLE VALUES (1, 'taken')"],
  "a missing table"               => ["SELECT * FROM FILE.nobody"],
  "PRAGMA table_info"             => ["PRAGMA FILE.table_info(TABLE)"],
  "PRAGMA quick_check"            => ["PRAGMA FILE.quick_check"],
  "PRAGMA encoding"               => ["PRAGMA encoding"],
  "PRAGMA page_count"             => ["PRAGMA FILE.page_count"],
  "pragma_optimize(0)"            => ["SELECT * FROM pragma_optimize(0)"],
  "pragma_table_info"             => ["SELECT name FROM pragma_table_info('TABLE', 'FILE')"],
}

describe "SQLite engine: a statement that ends beside an open SELECT" do
  JOURNAL_MODES.each do |mode, set_mode|
    OPEN.each do |open_kind, open_sql|
      BESIDE.each do |kind, list_of_lines|
        {"main" => "only_main", "aux" => "only_aux"}.each do |file, table|
          # Grant reads main's header for the page count of any file (#357).
          next if kind == "PRAGMA page_count" && file == "aux"
          lines = list_of_lines.map(&.sub("FILE", file).sub("TABLE", table))
          again = "SELECT * FROM #{file}.#{table}"
          theirs = "#{file}: INSERT INTO #{table} VALUES (70, 'theirs')"
          matches_c "#{mode}: #{kind} of #{file} beside #{open_kind}, another connection writes", SETUP + set_mode + ["step: #{open_sql}"] + lines +
                                                                                                  [theirs, again, "INSERT INTO #{file}.#{table} VALUES (80, 'late')", again, "reset", again, theirs.sub("70", "71"), again]
          matches_c "#{mode}: the locks of #{kind} of #{file} beside #{open_kind}", SETUP + set_mode + ["step: #{open_sql}"] + lines + PROBES + ["DETACH aux", "reset"] + PROBES + ["DETACH aux"]
        end
      end
    end
  end
end

# The locks go with the last statement that reads, not with the one that opened them.
describe "SQLite engine: transactions around an open SELECT" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"main" => "only_main", "aux" => "only_aux"}.each do |file, table|
      {"COMMIT", "ROLLBACK"}.each do |finish|
        read = "SELECT * FROM #{file}.#{table}"
        matches_c "#{mode}: a SELECT opened in a transaction outlives its #{finish}, #{file} read", SETUP + set_mode + ["BEGIN", read, "step: SELECT n FROM aux.log", finish] + PROBES + [read, "reset"] + PROBES
        matches_c "#{mode}: a transaction that begins beside a SELECT, #{file} read, #{finish} after it", SETUP + set_mode + ["step: SELECT n FROM main.log", read, "BEGIN", "reset"] + PROBES + [finish] + PROBES
      end
    end
  end
end
