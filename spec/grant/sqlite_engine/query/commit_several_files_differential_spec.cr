require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# A COMMIT over a main and an attached file keeps the changes of both or of
# none (#513). C SQLite 3.51.0 (vdbeCommit) locks every changed file, then
# writes every one, and only then makes the first one permanent.
private module CommitSeveralFiles
  alias Modes = TwoFileScenarios::JournalModes

  JOURNALS = Modes.new("DELETE", "DELETE")
  WALS     = Modes.new("WAL", "WAL")
  MAIN_WAL = Modes.new("WAL", "DELETE")
  AUX_WAL  = Modes.new("DELETE", "WAL")

  CHANGES = ["UPDATE main.t SET a = 11 WHERE a = 10", "UPDATE aux.t SET a = 11 WHERE a = 10"]
  LOOK    = ["SELECT a FROM main.t ORDER BY a", "SELECT a FROM aux.t ORDER BY a"]
  # One statement that changes both files: `t` in the trigger is main's.
  TRIGGER = "CREATE TEMP TRIGGER both AFTER UPDATE ON aux.t BEGIN UPDATE t SET a = new.a WHERE a = old.a; END"
  BOTH    = "UPDATE aux.t SET a = 11 WHERE a = 10"

  # Another connection reads *file* until `free`.
  def self.hold(file : String) : Array(String)
    ["hold #{file}: BEGIN", "hold #{file}: SELECT a FROM t"]
  end

  # The change of a file that grows past the limit, and of one that fits.
  LARGE = "300000"
  LIMIT = "limit: 100000"

  def self.grow(file : String) : String
    "UPDATE #{file}.t SET a = 11, filler = zeroblob(#{LARGE}) WHERE a = 10"
  end

  # No transaction is left open, and the next one succeeds.
  AFTER_FAILURE = LOOK + ["COMMIT", "BEGIN", "INSERT INTO main.t(a) VALUES (20)", "INSERT INTO aux.t(a) VALUES (20)", "COMMIT"]

  # A COMMIT of *small*, which fits, and *large*, which does not.
  def self.fail_to_write(large : String, small : String) : Array(String)
    ["BEGIN", "UPDATE #{small}.t SET a = 11", grow(large), LIMIT, "COMMIT", "unlimited"] + AFTER_FAILURE
  end

  # Statements prepared before the schema changes. Two of them name a table
  # without its file, which one file alone has.
  KEEP = [
    "CREATE TABLE main.own(x)", "INSERT INTO main.own VALUES ('main')", "CREATE TABLE aux.only(x)", "INSERT INTO aux.only VALUES ('aux')",
    "keep only: SELECT * FROM only", "keep main: SELECT * FROM own",
    "keep aux: SELECT * FROM aux.only", "keep both: SELECT * FROM only, own",
  ]
  RUN = ["run only", "run main", "run aux", "run both"]

  # The schema changes of a transaction, by the files that they change.
  SCHEMA_CHANGES = {
    "main"       => ["ALTER TABLE main.own ADD COLUMN added DEFAULT 4"],
    "aux"        => ["ALTER TABLE aux.only ADD COLUMN added DEFAULT 5"],
    "both files" => ["ALTER TABLE main.own ADD COLUMN added DEFAULT 4", "ALTER TABLE aux.only ADD COLUMN added DEFAULT 5"],
  }

  # Other changes of the same files, which give them the cookies again that
  # the changes above had before they were undone.
  AGAIN = ["ALTER TABLE main.own ADD COLUMN other DEFAULT 7", "ALTER TABLE aux.only ADD COLUMN other DEFAULT 6"]
end

describe "SQLite engine: COMMIT over several files" do
  {CommitSeveralFiles::JOURNALS, CommitSeveralFiles::WALS, CommitSeveralFiles::MAIN_WAL, CommitSeveralFiles::AUX_WAL}.each do |modes|
    context "with #{modes}" do
      {"main", "aux"}.each do |held|
        hold = CommitSeveralFiles.hold(held)
        waits = (held == "main" ? modes.main : modes.aux) == "DELETE"

        TwoFileScenarios.matches_c "keeps both changes when COMMIT runs again after a reader of #{held}",
          hold + ["BEGIN"] + CommitSeveralFiles::CHANGES + ["COMMIT"] + CommitSeveralFiles::LOOK + ["free", "COMMIT"] + CommitSeveralFiles::LOOK, modes, main: {11}, aux: {11}

        TwoFileScenarios.matches_c "undoes both changes at ROLLBACK after a COMMIT met a reader of #{held}",
          hold + ["BEGIN"] + CommitSeveralFiles::CHANGES + ["COMMIT", "ROLLBACK", "free"] + CommitSeveralFiles::LOOK, modes, main: {waits ? 10 : 11}, aux: {waits ? 10 : 11}

        TwoFileScenarios.matches_c "keeps both changes when the outermost RELEASE runs again after a reader of #{held}",
          hold + ["SAVEPOINT s"] + CommitSeveralFiles::CHANGES + ["RELEASE s", "free", "RELEASE s"] + CommitSeveralFiles::LOOK, modes, main: {11}, aux: {11}

        TwoFileScenarios.matches_c "keeps a TEMP table's change with the others after a reader of #{held}",
          hold + ["BEGIN", "INSERT INTO scratch VALUES (1)"] + CommitSeveralFiles::CHANGES + ["COMMIT", "SELECT a FROM scratch", "free", "COMMIT", "SELECT a FROM scratch"], modes, main: {11}, aux: {11}

        TwoFileScenarios.matches_c "undoes a TEMP table's change with the others after a reader of #{held}",
          hold + ["BEGIN", "INSERT INTO scratch VALUES (1)"] + CommitSeveralFiles::CHANGES + ["COMMIT", "ROLLBACK", "SELECT a FROM scratch"], modes, main: {waits ? 10 : 11}, aux: {waits ? 10 : 11}

        TwoFileScenarios.matches_c "leaves an open savepoint usable when COMMIT meets a reader of #{held}",
          hold + ["BEGIN"] + CommitSeveralFiles::CHANGES + ["SAVEPOINT s", "UPDATE main.t SET a = 12", "UPDATE aux.t SET a = 12", "COMMIT", "ROLLBACK TO s", "free", "COMMIT"], modes, main: {waits ? 11 : 12}, aux: {waits ? 11 : 12}

        TwoFileScenarios.matches_c "leaves an own open SELECT usable when COMMIT meets a reader of #{held}",
          ["INSERT INTO main.t(a) VALUES (20)"] + hold + ["BEGIN"] + CommitSeveralFiles::CHANGES + ["step: SELECT a FROM main.t ORDER BY a", "COMMIT", "free", "COMMIT", "next", "next"] + CommitSeveralFiles::LOOK, modes, main: {11, 20}, aux: {11}

        TwoFileScenarios.matches_c "undoes a statement that changes both files when a reader has #{held}, and stores it once that ended",
          [CommitSeveralFiles::TRIGGER] + hold + [CommitSeveralFiles::BOTH] + CommitSeveralFiles::LOOK + ["free", CommitSeveralFiles::BOTH] + CommitSeveralFiles::LOOK, modes, main: {11}, aux: {11}

        TwoFileScenarios.matches_c "undoes a RETURNING statement in both files when its reset meets a reader of #{held}",
          [CommitSeveralFiles::TRIGGER] + hold + ["step: #{CommitSeveralFiles::BOTH} RETURNING a", "reset"] + CommitSeveralFiles::LOOK, modes, main: {waits ? 10 : 11}, aux: {waits ? 10 : 11}

        TwoFileScenarios.matches_c "undoes a RETURNING statement in both files when its last step meets a reader of #{held}",
          [CommitSeveralFiles::TRIGGER] + hold + ["#{CommitSeveralFiles::BOTH} RETURNING a"] + CommitSeveralFiles::LOOK, modes, main: {waits ? 10 : 11}, aux: {waits ? 10 : 11}

        changed = held == "main" ? "aux" : "main"
        TwoFileScenarios.matches_c "stores a change of #{changed} alone while a reader has #{held}",
          hold + ["BEGIN", "UPDATE #{changed}.t SET a = 11", "COMMIT", "UPDATE #{changed}.t SET a = 12", "free"], modes, main: {held == "main" ? 10 : 12}, aux: {held == "main" ? 12 : 10}
      end
    end
  end

  TwoFileScenarios.matches_c "commits a RETURNING statement in both files when the next statement starts",
    [CommitSeveralFiles::TRIGGER, "step: #{CommitSeveralFiles::BOTH} RETURNING a", "INSERT INTO main.t(a) VALUES (20)", "reset"] + CommitSeveralFiles::LOOK, CommitSeveralFiles::JOURNALS, main: {11, 20}, aux: {11}

  TwoFileScenarios.matches_c "refuses new readers of main after a COMMIT met a reader of aux, until it runs again",
    CommitSeveralFiles.hold("aux") + ["BEGIN"] + CommitSeveralFiles::CHANGES + ["COMMIT", "main: SELECT a FROM t", "free", "main: SELECT a FROM t", "COMMIT", "main: SELECT a FROM t"], CommitSeveralFiles::JOURNALS, main: {11}, aux: {11}

  if SQLiteEngineReferenceLibrary.linked?
    it "waits one busy_timeout for readers that stay on both files, as C" do
      {TwoFileScenarios::Engine::LibSQLite3Engine.new, TwoFileScenarios::Engine::GrantEngine.new}.each do |engine|
        TwoFileScenarios.with_files(engine, CommitSeveralFiles::JOURNALS, main: {10}, aux: {10}) do |files|
          (CommitSeveralFiles.hold("main") + CommitSeveralFiles.hold("aux") + ["PRAGMA busy_timeout = 1000", "BEGIN"] + CommitSeveralFiles::CHANGES).each { |line| files.answer(line) }
          answer = ""
          elapsed = Time.measure { answer = files.answer("COMMIT") }
          answer.should eq("5 database is locked []")
          elapsed.should be >= 1.second
          elapsed.should be < 2.seconds
        end
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("waits one busy_timeout for readers that stay on both files, as C")
  end

  describe "a statement prepared before the schema changes of the transaction" do
    CommitSeveralFiles::SCHEMA_CHANGES.each do |changed, sql|
      keep = CommitSeveralFiles::KEEP
      run = CommitSeveralFiles::RUN
      again = CommitSeveralFiles::AGAIN

      ["main", "aux"].cartesian_product([CommitSeveralFiles::JOURNALS, CommitSeveralFiles::WALS]).each do |held, modes|
        rows = modes == CommitSeveralFiles::JOURNALS ? 10 : 11
        start = keep + CommitSeveralFiles.hold(held) + ["BEGIN"] + CommitSeveralFiles::CHANGES + sql + run + ["COMMIT"] + run
        place = "after a change of #{changed} when COMMIT met a reader of #{held}, with #{modes}"

        TwoFileScenarios.matches_c "runs as in C #{place}, and once COMMIT ran again",
          start + ["free", "COMMIT"] + run, modes, main: {11}, aux: {11}

        TwoFileScenarios.matches_c "runs as in C #{place}, and after ROLLBACK and another change",
          start + ["ROLLBACK", "free"] + run + again + run, modes, main: {rows}, aux: {rows}
      end

      TwoFileScenarios.matches_c "runs as in C when a reader of main refuses each statement that changes #{changed}",
        keep + CommitSeveralFiles.hold("main") + sql + run + ["free"] + again + run, CommitSeveralFiles::JOURNALS, main: {10}, aux: {10}

      TwoFileScenarios.matches_c "runs as in C when a reader of aux refuses each statement that changes #{changed}",
        keep + CommitSeveralFiles.hold("aux") + sql + run + ["free"] + again + run, CommitSeveralFiles::JOURNALS, main: {10}, aux: {10}

      TwoFileScenarios.matches_c "runs as in C after the outermost RELEASE of a change of #{changed} met a reader, and after ROLLBACK TO",
        keep + CommitSeveralFiles.hold("aux") + ["SAVEPOINT s"] + CommitSeveralFiles::CHANGES + sql + ["RELEASE s"] + run + ["ROLLBACK TO s"] + run + again + run + ["free", "RELEASE s"] + run,
        CommitSeveralFiles::JOURNALS, main: {10}, aux: {10}
    end
  end

  {% unless flag?(:win32) %}
    describe "a file that cannot be written" do
      CommitSeveralFiles::SCHEMA_CHANGES.each do |changed, sql|
        ["main", "aux"].cartesian_product([CommitSeveralFiles::JOURNALS, CommitSeveralFiles::WALS]).each do |large, modes|
          small = large == "main" ? "aux" : "main"
          # Between two WAL files main's commit is permanent before aux's is
          # written.
          rows = large == "aux" && modes == CommitSeveralFiles::WALS ? 11 : 10

          TwoFileScenarios.matches_c "leaves a statement prepared before a change of #{changed} as in C when COMMIT cannot write #{large}, with #{modes}",
            CommitSeveralFiles::KEEP + ["BEGIN", "UPDATE #{small}.t SET a = 11", CommitSeveralFiles.grow(large)] + sql + CommitSeveralFiles::RUN.first(2) +
            [CommitSeveralFiles::LIMIT, "COMMIT", "unlimited"] + CommitSeveralFiles::RUN + CommitSeveralFiles::AGAIN + CommitSeveralFiles::RUN,
            modes, main: {rows}, aux: {10}
        end
      end

      {CommitSeveralFiles::JOURNALS, CommitSeveralFiles::WALS, CommitSeveralFiles::MAIN_WAL, CommitSeveralFiles::AUX_WAL}.each do |modes|
        TwoFileScenarios.matches_c "changes neither file with #{modes} when main fails",
          CommitSeveralFiles.fail_to_write("main", "aux"), modes, main: {10, 20}, aux: {10, 20}
      end

      {CommitSeveralFiles::JOURNALS, CommitSeveralFiles::AUX_WAL}.each do |modes|
        TwoFileScenarios.matches_c "changes neither file with #{modes} when aux fails",
          CommitSeveralFiles.fail_to_write("aux", "main"), modes, main: {10, 20}, aux: {10, 20}
      end

      TwoFileScenarios.matches_c "keeps main's change with #{CommitSeveralFiles::WALS} when aux fails after it",
        CommitSeveralFiles.fail_to_write("aux", "main"), CommitSeveralFiles::WALS, main: {11, 20}, aux: {10, 20}

      # C ends main's WAL commit in the same step that writes aux.
      if SQLiteEngineReferenceLibrary.linked?
        it "changes neither file with #{CommitSeveralFiles::MAIN_WAL} when aux fails, where C keeps main's change" do
          lines = CommitSeveralFiles.fail_to_write("aux", "main")
          c = TwoFileScenarios.answers(TwoFileScenarios::Engine::LibSQLite3Engine.new, lines, CommitSeveralFiles::MAIN_WAL, main: {11, 20}, aux: {10, 20})
          grant = TwoFileScenarios.answers(TwoFileScenarios::Engine::GrantEngine.new, lines, CommitSeveralFiles::MAIN_WAL, main: {10, 20}, aux: {10, 20})
          c.zip(grant).reject { |c_answer, grant_answer| c_answer == grant_answer }.should eq([
            {"SELECT a FROM main.t ORDER BY a -> 101 [\"11\"]", "SELECT a FROM main.t ORDER BY a -> 101 [\"10\"]"},
          ])
        end
      else
        pending SQLiteEngineReferenceLibrary.pending_reason("changes neither file with #{CommitSeveralFiles::MAIN_WAL} when aux fails, where C keeps main's change")
      end

      TwoFileScenarios.matches_c "undoes a statement that changes both files",
        [CommitSeveralFiles::TRIGGER, CommitSeveralFiles::LIMIT, CommitSeveralFiles.grow("aux"), "unlimited"] + CommitSeveralFiles::AFTER_FAILURE,
        CommitSeveralFiles::JOURNALS, main: {10, 20}, aux: {10, 20}

      {"DELETE", "WAL"}.each do |journal_mode|
        modes = CommitSeveralFiles::Modes.new(journal_mode, "DELETE")
        single = ["SELECT a FROM t", "COMMIT", "BEGIN", "INSERT INTO t(a) VALUES (20)", "COMMIT"]

        TwoFileScenarios.matches_c "ends the transaction of a single file in #{journal_mode} mode, unchanged",
          ["BEGIN", CommitSeveralFiles.grow("main"), CommitSeveralFiles::LIMIT, "COMMIT", "unlimited"] + single, modes, main: {10, 20}, aux: {10}, attaches: false

        TwoFileScenarios.matches_c "leaves the transaction open and empty when the outermost RELEASE of a single file in #{journal_mode} mode fails",
          ["SAVEPOINT s", "SAVEPOINT inner", CommitSeveralFiles.grow("main"), CommitSeveralFiles::LIMIT, "RELEASE s", "unlimited", "BEGIN", "main: UPDATE t SET a = 9", "SELECT a FROM t", "INSERT INTO t(a) VALUES (20)", "ROLLBACK TO inner", "INSERT INTO t(a) VALUES (30)", "RELEASE s", "SELECT a FROM t", "COMMIT"], modes, main: {9, 30}, aux: {10}, attaches: false

        TwoFileScenarios.matches_c "undoes a statement of a single file in #{journal_mode} mode",
          [CommitSeveralFiles::LIMIT, CommitSeveralFiles.grow("main"), "unlimited"] + single, modes, main: {10, 20}, aux: {10}, attaches: false

        # The rows still to read are those the transaction left alone.
        TwoFileScenarios.matches_c "lets an own open SELECT read on in #{journal_mode} mode",
          ["INSERT INTO t(a) VALUES (30), (40)", "BEGIN", CommitSeveralFiles.grow("main"), "step: SELECT a FROM t WHERE a > 20 ORDER BY a", CommitSeveralFiles::LIMIT, "COMMIT", "unlimited", "next", "next"] + single, modes, main: {10, 20, 30, 40}, aux: {10}, attaches: false

        TwoFileScenarios.matches_c "drops a new table when COMMIT fails in #{journal_mode} mode, beside an own open SELECT",
          ["INSERT INTO t(a) VALUES (30), (40)", "BEGIN", "CREATE TABLE u(b)", CommitSeveralFiles.grow("main"), "step: SELECT a FROM t WHERE a > 20 ORDER BY a", CommitSeveralFiles::LIMIT, "COMMIT", "unlimited", "next", "reset", "SELECT b FROM u"] + single, modes, main: {10, 20, 30, 40}, aux: {10}, attaches: false
      end
    end
  {% end %}
end
