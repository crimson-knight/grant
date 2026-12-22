require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# A COMMIT of two files whose writes fail partway: a file may grow to 100,000
# bytes and no further, which the large row of one of them passes (#513). C
# SQLite 3.51.0 writes and syncs both files before either becomes permanent.
private SETUP = [
  "CREATE TABLE main.t(id INTEGER PRIMARY KEY, q)", "INSERT INTO main.t VALUES (1, 10)", "CREATE TABLE aux.t(id INTEGER PRIMARY KEY, q)", "INSERT INTO aux.t VALUES (1, 10)", "CREATE TEMP TABLE scratch(a)",
]
private MODES = {
  "rollback journals"         => [] of String,
  "WAL"                       => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "main in WAL mode, aux not" => ["main: PRAGMA journal_mode = WAL"],
  "aux in WAL mode, main not" => ["aux: PRAGMA journal_mode = WAL"],
}

describe "SQLite engine: a COMMIT that cannot write one of its files" do
  {% unless flag?(:win32) %}
    MODES.each do |mode, set_mode|
      {"main" => "aux", "aux" => "main"}.each do |large, small|
        grow = "INSERT INTO #{large}.t VALUES (2, zeroblob(300000))"
        change = "UPDATE #{small}.t SET q = 11"
        seen = ["SELECT id, substr(q, 1, 2), length(q) FROM main.t", "SELECT id, substr(q, 1, 2), length(q) FROM aux.t", "main: SELECT id, substr(q, 1, 2), length(q) FROM t", "aux: SELECT id, substr(q, 1, 2), length(q) FROM t"]
        again = ["COMMIT", "BEGIN", change, "INSERT INTO #{large}.t VALUES (3, 3)", "COMMIT"]
        alone = SETUP + set_mode + ["limit: 100000", grow, "unlimited"] + seen + again.skip(1) + seen
        TwoFileScenarios.matches_c "#{mode}: #{large} alone does not fit", alone
        # The statement fails itself, when its journal or WAL is full. That ends
        # the transaction.
        unless mode.includes?("WAL")
          rows = ["WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n WHERE i < 400) INSERT INTO #{large}.t SELECT i, zeroblob(3000) FROM n"]
          many = "UPDATE #{large}.t SET q = zeroblob(2999) WHERE id > 1"
          counts = {"main", "aux"}.map { |file| "SELECT count(*), sum(length(q)) FROM #{file}.t" }.to_a
          TwoFileScenarios.matches_c "#{mode}: the journal of #{large} does not fit in a transaction", SETUP + rows + ["BEGIN", change, "SAVEPOINT s", "limit: 100000", many, "unlimited"] + counts + ["COMMIT"] + again.skip(1).reject(&.includes?("(3, 3)")) + counts
          TwoFileScenarios.matches_c "#{mode}: the journal of #{large} does not fit", SETUP + rows + ["limit: 100000", many, "unlimited"] + counts
        end
        # C stores main and rolls aux back; see below.
        next if large == "aux" && mode.starts_with?("main in WAL mode")
        TwoFileScenarios.matches_c "#{mode}: #{large} does not fit", SETUP + set_mode + ["BEGIN", change, grow, "limit: 100000", "COMMIT", "unlimited"] + seen + again + seen
        TwoFileScenarios.matches_c "#{mode}: #{large} does not fit, in the other order", SETUP + set_mode + ["BEGIN", grow, change, "SAVEPOINT s", "limit: 100000", "COMMIT", "unlimited"] + seen + again + seen
      end
    end

    # A named difference: C writes main's WAL, which stores it, before it tries
    # aux. Grant writes the rollback-journal files first, so none is stored.
    it "stores neither file when aux cannot be written, though main is in WAL mode" do
      lines = SETUP + MODES["main in WAL mode, aux not"] + ["BEGIN", "UPDATE main.t SET q = 11", "INSERT INTO aux.t VALUES (2, zeroblob(300000))", "limit: 100000", "COMMIT", "unlimited", "SELECT q FROM main.t", "SELECT q FROM aux.t", "COMMIT"]
      outcome(Grant::SQLite3::Engine::GrantEngine.new, lines).should eq(["COMMIT -> 10 disk I/O error []", "unlimited", %(SELECT q FROM main.t -> 101  ["10"]), %(SELECT q FROM aux.t -> 101  ["10"]), "COMMIT -> 1 cannot commit - no transaction is active []"])
      if SQLiteEngineReferenceLibrary.linked?
        outcome(Grant::SQLite3::Engine::LibSQLite3Engine.new, lines)[2].should eq(%(SELECT q FROM main.t -> 101  ["11"]))
      end
    end

    it "names the files a failed COMMIT stored" do
      with_directory do |directory|
        _, database = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(directory, "main.db"))
        lines = ["PRAGMA journal_mode = WAL", "CREATE TABLE t(q)", "ATTACH '#{File.join(directory, "aux.db")}' AS aux", "CREATE TABLE aux.t(q)", "BEGIN", "INSERT INTO main.t VALUES (1)", "INSERT INTO aux.t VALUES (zeroblob(300000))"]
        _, second = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(directory, "aux.db"))
        TwoFileScenarios.run(second, "PRAGMA journal_mode = WAL")
        second.close
        lines.each { |sql| TwoFileScenarios.run(database, sql) }
        TwoFileScenarios.limit_file_size(100_000_u64)
        TwoFileScenarios.run(database, "COMMIT").should eq("10 disk I/O error []")
        TwoFileScenarios.limit_file_size(nil)
        database.error_message.should eq("disk I/O error (COMMIT stored the changes to main and rolled the others back)")
        database.close
      end
    end
  {% end %}
end

# The last five answers to *lines* before the files are read.
private def outcome(engine : Grant::SQLite3::Engine, lines : Array(String)) : Array(String)
  with_directory { |directory| TwoFileScenarios.outcome(engine, directory, lines).first(lines.size).last(5) }
end

private def with_directory(& : String -> T) : T forall T
  directory = File.join(Dir.tempdir, "grant-commit-failure-#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end
