require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/sqlite_engine/query"
require "../../support/sqlite_engine/two_file_scenarios"
require "../../support/sqlite_engine/watched_file_system"

# A write, BEGIN IMMEDIATE or BEGIN EXCLUSIVE that one file refuses gives back
# the locks it took on the others (#584). C SQLite 3.51.0 takes them file by
# file (OP_Transaction, sqlite3BtreeBeginTrans) and gives them back when the
# statement ends outside a transaction (sqlite3VdbeHalt, sqlite3BtreeRollback).
private module RefusedWriteLocks
  alias Scenarios = TwoFileScenarios
  alias Modes = TwoFileScenarios::JournalModes
  alias Engine = Grant::SQLiteEngine

  JOURNALS = Modes.new("DELETE", "DELETE")
  WALS     = Modes.new("WAL", "WAL")
  MAIN_WAL = Modes.new("WAL", "DELETE")
  AUX_WAL  = Modes.new("DELETE", "WAL")

  # One statement that changes both files: `t` in the trigger is main's.
  TRIGGER = "CREATE TEMP TRIGGER both AFTER UPDATE ON aux.t BEGIN UPDATE t SET a = new.a WHERE a = old.a; END"
  BOTH    = "UPDATE aux.t SET a = 11 WHERE a = 10"

  # Another connection writes, reads or alone uses *file* until `free`.
  def self.writer(file : String) : Array(String)
    ["hold #{file}: BEGIN IMMEDIATE"]
  end

  def self.reader(file : String) : Array(String)
    ["hold #{file}: BEGIN", "hold #{file}: SELECT a FROM t"]
  end

  def self.owner(file : String) : Array(String)
    ["hold #{file}: BEGIN EXCLUSIVE"]
  end

  # A write to *file* on a third connection, and one in another process.
  def self.others_write(file : String) : Array(String)
    ["#{file}: UPDATE t SET a = a", "process #{file}: UPDATE t SET a = a;"]
  end

  # The lines whose answers differ, as {C's, Grant's}, after which both
  # engines' files hold the rows *main* and *aux*.
  def self.differences(list_of_lines : Array(String), modes : Modes, main : Enumerable(Int32), aux : Enumerable(Int32)) : Array({String, String})
    c = Scenarios.answers(Scenarios::Engine::LibSQLite3Engine.new, list_of_lines, modes, main, aux)
    grant = Scenarios.answers(Scenarios::Engine::GrantEngine.new, list_of_lines, modes, main, aux)
    c.zip(grant).reject { |c_answer, grant_answer| c_answer == grant_answer }
  end

  # An example that names where Grant's answers differ from C's.
  def self.differs_from_c(description : String, list_of_lines : Array(String), modes : Modes, rows : {Int32}, differences : Array({String, String})) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it(description) { differences(list_of_lines, modes, main: rows, aux: rows).should eq(differences) }
  end

  # The lines of *list_of_lines* that waited for the busy_timeout of a second.
  def self.lines_that_waited(engine : Scenarios::Engine, list_of_lines : Array(String)) : Array(String)
    Scenarios.with_files(engine, JOURNALS, main: {10}, aux: {10}) do |files|
      list_of_lines.select { |line| Time.measure { files.answer(line) } >= 0.9.seconds }
    end
  end

  # Yields a session on `app.db` with `aux.db` attached and busy_timeout 100,
  # a connection that writes to each of the two, and the list that gets the
  # file of every lock it tries.
  # `app.db`'s writer ends at the 5th lock and `aux.db`'s at the lock
  # *aux_writer_ends_at*, which no statement here reaches when it is the
  # largest UInt8. With *creates_table* each writer adds a table `u`.
  def self.with_writers_of_two_files(aux_writer_ends_at : UInt8, creates_table : Bool = false, & : Engine::Query::Session, Array(String) ->) : Nil
    folder = File.tempname("grant_refused_locks")
    Dir.mkdir(folder)
    begin
      paths = {"app.db", "aux.db"}.map { |name| File.join(folder, name) }
      paths.each { |path| with_session(path) { |session| {"CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"}.each { |sql| run(session, sql) } } }
      file_system = WatchedFileSystem.new
      with_session(paths[0], file_system) do |session|
        attached = Engine::Database.new(Engine::Pager.open_read_write(file_system, paths[1]), paths[1])
        session.list_of_attached << {"aux", attached}
        session.reset_schema
        run(session, "SELECT * FROM aux.t")
        with_session(paths[0]) do |app_writer|
          with_session(paths[1]) do |aux_writer|
            {app_writer, aux_writer}.each do |writer|
              run(writer, "BEGIN IMMEDIATE")
              run(writer, "CREATE TABLE u(b)") if creates_table
            end
            list_of_locks = [] of String
            file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
              next unless call.lock?
              list_of_locks << File.basename(file)
              run(app_writer, "COMMIT") if list_of_locks.size == 5
              run(aux_writer, "COMMIT") if list_of_locks.size == aux_writer_ends_at
            end
            session.database.pager.busy_timeout = 100.milliseconds
            yield session, list_of_locks
            file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _file| }
          end
        end
        session.close_attached
      end
      paths.each { |path| SQLiteFileCheck.expect_sound(path, {1}) }
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  # Whether *session* holds the RESERVED lock of its main and its attached file.
  def self.reserved_files(session : Engine::Query::Session) : {Bool, Bool}
    {session.database.pager.lock_level.reserved?, session.list_of_attached[0][1].pager.lock_level.reserved?}
  end

  def self.with_session(path : String, file_system : Engine::FileSystem = Engine::FileSystem.native, & : Engine::Query::Session ->) : Nil
    database = Engine::Database.new(Engine::Pager.open_read_write(file_system, path), path)
    begin
      yield Engine::Query::Session.new(database)
    ensure
      database.close
    end
  end

  def self.run(session : Engine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end
end

describe "SQLite engine: the locks of a refused write" do
  {RefusedWriteLocks::JOURNALS, RefusedWriteLocks::WALS, RefusedWriteLocks::MAIN_WAL, RefusedWriteLocks::AUX_WAL}.each do |modes|
    context "with #{modes}" do
      { {"aux", "main"}, {"main", "aux"} }.each do |busy, other|
        writer = [RefusedWriteLocks::TRIGGER] + RefusedWriteLocks.writer(busy)
        others_write = RefusedWriteLocks.others_write(other)
        again = ["free", RefusedWriteLocks::BOTH]

        TwoFileScenarios.matches_c "a write that #{busy} refuses leaves #{other} to others, and runs again",
          writer + [RefusedWriteLocks::BOTH] + others_write + again + others_write, modes, main: {11}, aux: {11}

        {"IMMEDIATE", "EXCLUSIVE"}.each do |kind|
          TwoFileScenarios.matches_c "a BEGIN #{kind} that #{busy} refuses leaves #{other} to others, and runs again",
            writer + ["BEGIN #{kind}"] + others_write + ["free", "BEGIN #{kind}", "#{other}: UPDATE t SET a = a", RefusedWriteLocks::BOTH, "COMMIT"] + others_write, modes, main: {11}, aux: {11}
        end

        TwoFileScenarios.matches_c "a BEGIN IMMEDIATE refused while another connection has #{busy} alone leaves #{other} to others",
          RefusedWriteLocks.owner(busy) + ["BEGIN IMMEDIATE"] + others_write + ["free", "BEGIN IMMEDIATE", "COMMIT"], modes, main: {10}, aux: {10}

        TwoFileScenarios.matches_c "a BEGIN EXCLUSIVE beside a reader of #{busy} leaves #{other} as C does",
          RefusedWriteLocks.reader(busy) + ["BEGIN EXCLUSIVE", "#{other}: UPDATE t SET a = a", "free", "ROLLBACK", "BEGIN EXCLUSIVE", "COMMIT"], modes, main: {10}, aux: {10}

        {"BEGIN", "SAVEPOINT s"}.each do |start|
          TwoFileScenarios.matches_c "a write that #{busy} refuses after #{start} keeps the transaction's locks until COMMIT",
            writer + [start, RefusedWriteLocks::BOTH] + others_write + ["COMMIT"] + others_write + again, modes, main: {11}, aux: {11}

          TwoFileScenarios.matches_c "a write that #{busy} refuses after #{start} keeps the transaction's locks until ROLLBACK",
            writer + [start, RefusedWriteLocks::BOTH] + others_write + ["ROLLBACK"] + others_write + again, modes, main: {11}, aux: {11}

          TwoFileScenarios.matches_c "a write that #{busy} refused after #{start} runs again in the transaction",
            writer + [start, RefusedWriteLocks::BOTH] + again + others_write + ["COMMIT"] + others_write, modes, main: {11}, aux: {11}
        end

        TwoFileScenarios.matches_c "a write that #{busy} refuses in an inner savepoint keeps the transaction's locks through ROLLBACK TO and RELEASE",
          writer + ["BEGIN", "SAVEPOINT s", RefusedWriteLocks::BOTH, "ROLLBACK TO s"] + others_write + ["RELEASE s"] + others_write + ["COMMIT"] + others_write, modes, main: {10}, aux: {10}

        TwoFileScenarios.matches_c "a write and a BEGIN that #{busy} refuses beside an own open SELECT leave #{other} to others",
          ["INSERT INTO main.t(a) VALUES (20)"] + writer + ["step: SELECT a FROM main.t ORDER BY a", RefusedWriteLocks::BOTH, "BEGIN IMMEDIATE", "next"] + others_write + ["reset"] + others_write + again, modes, main: {11, 20}, aux: {11}

        TwoFileScenarios.matches_c "a write that #{busy} refuses leaves a TEMP table as it was",
          ["INSERT INTO scratch VALUES (1)"] + writer + [RefusedWriteLocks::BOTH, "SELECT a FROM scratch"] + others_write + again + ["INSERT INTO scratch VALUES (2)", "SELECT a FROM scratch"], modes, main: {11}, aux: {11}
      end

      {"BEGIN IMMEDIATE", "BEGIN EXCLUSIVE"}.each do |sql|
        TwoFileScenarios.matches_c "a #{sql} over three files leaves the first and the last to others when the middle one refuses it",
          ["attach third"] + RefusedWriteLocks.writer("aux") + [sql] + RefusedWriteLocks.others_write("main") + RefusedWriteLocks.others_write("third") + ["free", sql, "third: UPDATE t SET a = a", "COMMIT"] + RefusedWriteLocks.others_write("third"), modes, main: {10}, aux: {10}

        TwoFileScenarios.matches_c "a #{sql} over three files leaves the first two to others when the last one refuses it",
          ["attach third"] + RefusedWriteLocks.writer("third") + [sql] + RefusedWriteLocks.others_write("main") + RefusedWriteLocks.others_write("aux") + ["free", sql, "aux: UPDATE t SET a = a", "COMMIT"], modes, main: {10}, aux: {10}
      end
    end
  end

  {RefusedWriteLocks::JOURNALS, RefusedWriteLocks::AUX_WAL}.each do |modes|
    context "with #{modes}" do
      {"BEGIN IMMEDIATE", "BEGIN EXCLUSIVE"}.each do |sql|
        TwoFileScenarios.matches_c "a #{sql} refused while rows of a RETURNING statement are open keeps its change and leaves main to others after its last row",
          ["INSERT INTO main.t(a) VALUES (10)", "step: UPDATE main.t SET a = 11 RETURNING a", "attach third"] + RefusedWriteLocks.writer("third") + [sql] + RefusedWriteLocks.others_write("main") + ["next", "next"] + RefusedWriteLocks.others_write("main") + RefusedWriteLocks.others_write("aux") + ["reset", "free", sql, "COMMIT"], modes, main: {11, 11}, aux: {10}
      end
    end
  end

  {RefusedWriteLocks::WALS, RefusedWriteLocks::MAIN_WAL}.each do |modes|
    context "for an old snapshot with #{modes}" do
      old_snapshot = "main: UPDATE t SET a = a"

      TwoFileScenarios.matches_c "a write beside an own open SELECT leaves aux to others",
        [RefusedWriteLocks::TRIGGER, "step: SELECT a FROM main.t UNION ALL SELECT 20", old_snapshot, RefusedWriteLocks::BOTH, "code"] + RefusedWriteLocks.others_write("aux") + ["BEGIN EXCLUSIVE", "code"] + RefusedWriteLocks.others_write("aux") + ["next", "next", RefusedWriteLocks::BOTH], modes, main: {11}, aux: {11}

      TwoFileScenarios.matches_c "a write after a SELECT in a transaction leaves aux to others until it starts again",
        [RefusedWriteLocks::TRIGGER, "BEGIN", "SELECT a FROM main.t", old_snapshot, RefusedWriteLocks::BOTH, "code"] + RefusedWriteLocks.others_write("aux") + ["ROLLBACK", "BEGIN", RefusedWriteLocks::BOTH, "COMMIT"], modes, main: {11}, aux: {11}
    end
  end

  # Another connection that has a file with a rollback journal alone keeps an
  # ATTACH from reading it; a WAL file can be read then.
  {RefusedWriteLocks::JOURNALS, RefusedWriteLocks::MAIN_WAL}.each do |modes|
    context "with #{modes}" do
      TwoFileScenarios.matches_c "an ATTACH refused in a transaction closes only the new file",
        ["BEGIN", "UPDATE main.t SET a = 11"] + RefusedWriteLocks.owner("third") + ["attach third"] + RefusedWriteLocks.others_write("main") + ["SELECT a FROM aux.t", "free", "attach third", "COMMIT"] + RefusedWriteLocks.others_write("main") + RefusedWriteLocks.others_write("third"), modes, main: {11}, aux: {10}

      # C reads the file's header before the first change (lockBtree).
      TwoFileScenarios.matches_c "a write that a file SQLite only reads refuses leaves main to others",
        [RefusedWriteLocks::TRIGGER, "write-protect aux", RefusedWriteLocks::BOTH, "code"] + RefusedWriteLocks.others_write("main") + ["BEGIN", RefusedWriteLocks::BOTH] + RefusedWriteLocks.others_write("main") + ["COMMIT"] + RefusedWriteLocks.others_write("main"), modes, main: {10}, aux: {10}
    end
  end

  describe "where Grant differs from C" do
    # Grant's write takes the locks of every attached file (#512).
    RefusedWriteLocks.differs_from_c "a write to main alone is refused when aux is busy, and leaves main to others",
      RefusedWriteLocks.writer("aux") + ["UPDATE main.t SET a = 10"] + RefusedWriteLocks.others_write("main") + ["free", "UPDATE main.t SET a = 10"], RefusedWriteLocks::JOURNALS, {10}, [
      {"UPDATE main.t SET a = 10 -> 101 []", "UPDATE main.t SET a = 10 -> 5 database is locked []"},
    ]

    RefusedWriteLocks.differs_from_c "an open RETURNING statement on main has aux as well, until its reset",
      ["step: UPDATE main.t SET a = 10 RETURNING a", "hold aux: BEGIN IMMEDIATE", "reset"] + RefusedWriteLocks.others_write("main") + ["free"] + RefusedWriteLocks.others_write("aux"), RefusedWriteLocks::JOURNALS, {10}, [
      {"hold aux: BEGIN IMMEDIATE -> 101 []", "hold aux: BEGIN IMMEDIATE -> 5 database is locked []"},
    ]

    RefusedWriteLocks.differs_from_c "a refused statement leaves main to others at its step, not only at its reset",
      [RefusedWriteLocks::TRIGGER] + RefusedWriteLocks.writer("aux") + ["step: UPDATE aux.t SET a = 10", "main: UPDATE t SET a = a", "reset", "main: UPDATE t SET a = a"], RefusedWriteLocks::JOURNALS, {10}, [
      {"main: UPDATE t SET a = a -> 5 database is locked []", "main: UPDATE t SET a = a -> 101 []"},
    ]

    # A new TEMP table is a write as well (#512).
    RefusedWriteLocks.differs_from_c "a CREATE TEMP TABLE after a refused write is refused too, with C's code for a busy file",
      [RefusedWriteLocks::TRIGGER, "BEGIN"] + RefusedWriteLocks.writer("aux") + [RefusedWriteLocks::BOTH, "CREATE TEMP TABLE new_scratch(a)", "free", "ROLLBACK"], RefusedWriteLocks::JOURNALS, {10}, [
      {"CREATE TEMP TABLE new_scratch(a) -> 101 []", "CREATE TEMP TABLE new_scratch(a) -> 5 database is locked []"},
    ]

    # Which files a transaction has read is not known per file (#498).
    if SQLiteEngineReferenceLibrary.linked?
      it "a write waits for aux only while the transaction has read no file and has had no write refused" do
        lines = [RefusedWriteLocks::TRIGGER, "PRAGMA busy_timeout = 1000"] + RefusedWriteLocks.writer("aux") + [
          "BEGIN", "SELECT a FROM main.t", "UPDATE aux.t SET a = 11", "ROLLBACK", "BEGIN", "UPDATE aux.t SET a = 12", "UPDATE aux.t SET a = 13", "ROLLBACK",
        ]
        RefusedWriteLocks.lines_that_waited(TwoFileScenarios::Engine::LibSQLite3Engine.new, lines).should eq(["UPDATE aux.t SET a = 11", "UPDATE aux.t SET a = 12", "UPDATE aux.t SET a = 13"])
        RefusedWriteLocks.lines_that_waited(TwoFileScenarios::Engine::GrantEngine.new, lines).should eq(["UPDATE aux.t SET a = 12"])
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("a write waits for aux only while the transaction has read no file and has had no write refused")
    end
  end

  describe "#temp_database!" do
    it "gives one database, which joins and leaves the transaction with the files" do
      RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: 20_u8) do |session, _list_of_locks|
        RefusedWriteLocks.run(session, "BEGIN IMMEDIATE")
        temp = session.temp_database!
        temp.pager.in_write_transaction?.should be_true
        RefusedWriteLocks.run(session, "COMMIT")
        temp.pager.in_write_transaction?.should be_false
        session.temp_database!.should be(temp)
      end
    end

    context "at the boundary: a refused write in a transaction has left main's lock" do
      it "joins that transaction alone, and leaves the file that refused the write" do
        RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: UInt8::MAX) do |session, _list_of_locks|
          RefusedWriteLocks.run(session, "BEGIN")
          expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { RefusedWriteLocks.run(session, "INSERT INTO t VALUES (2)") }
          session.temp_database!.pager.in_write_transaction?.should be_true
          RefusedWriteLocks.reserved_files(session).should eq({true, false})
          RefusedWriteLocks.run(session, "ROLLBACK")
          session.temp_database!.pager.in_write_transaction?.should be_false
        end
      end
    end

    context "just past the boundary: a refused write outside a transaction has given main's lock back" do
      it "joins no transaction" do
        RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: UInt8::MAX) do |session, _list_of_locks|
          expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { RefusedWriteLocks.run(session, "INSERT INTO t VALUES (2)") }
          session.temp_database!.pager.in_write_transaction?.should be_false
          RefusedWriteLocks.reserved_files(session).should eq({false, false})
        end
      end
    end
  end

  describe "the wait for a busy file" do
    {"aux", "main"}.each do |busy|
      lines = [RefusedWriteLocks::TRIGGER, "PRAGMA busy_timeout = 1000"] + RefusedWriteLocks.writer(busy) + [
        "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "UPDATE aux.t SET a = 11", "BEGIN", "UPDATE aux.t SET a = 12", "ROLLBACK",
        "BEGIN", "SELECT a FROM #{busy}.t", "UPDATE aux.t SET a = 13", "ROLLBACK",
        "step: SELECT a FROM #{busy}.t UNION ALL SELECT 20", "UPDATE aux.t SET a = 14", "BEGIN IMMEDIATE", "reset",
      ]
      description = "lasts for busy_timeout before the first read of #{busy}, and not at all after it, as in C"
      unless SQLiteEngineReferenceLibrary.linked?
        pending SQLiteEngineReferenceLibrary.pending_reason(description)
        next
      end
      it description do
        {TwoFileScenarios::Engine::LibSQLite3Engine.new, TwoFileScenarios::Engine::GrantEngine.new}.each do |engine|
          RefusedWriteLocks.lines_that_waited(engine, lines).should eq(["BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "UPDATE aux.t SET a = 11", "UPDATE aux.t SET a = 12"])
        end
      end
    end

    # Each try takes two locks. The waits of a busy_timeout of 100 are 1, 2, 5,
    # 10, 15, 20, 25 and the last 22 ms: two for `app.db` and six for `aux.db`,
    # whose last try takes the locks 19 and 20.
    context "at the boundary: the second file's writer ends at the last try of one busy_timeout" do
      it "takes both files" do
        RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: 20_u8) do |session, list_of_locks|
          RefusedWriteLocks.run(session, "BEGIN IMMEDIATE")
          list_of_locks.should eq(["app.db"] * 6 + ["aux.db"] * 14)
          RefusedWriteLocks.reserved_files(session).should eq({true, true})
          RefusedWriteLocks.run(session, "COMMIT")
          RefusedWriteLocks.reserved_files(session).should eq({false, false})
        end
      end
    end

    context "just past the boundary: it ends after that try" do
      it "gives back the first file, and takes both at the next BEGIN" do
        RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: 21_u8) do |session, list_of_locks|
          error = expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { RefusedWriteLocks.run(session, "BEGIN IMMEDIATE") }
          error.result_code.should eq(Grant::SQLiteEngine::SQLError::BUSY)
          list_of_locks.should eq(["app.db"] * 6 + ["aux.db"] * 14)
          session.in_transaction?.should be_false
          RefusedWriteLocks.reserved_files(session).should eq({false, false})
          RefusedWriteLocks.run(session, "BEGIN IMMEDIATE")
          RefusedWriteLocks.reserved_files(session).should eq({true, true})
          RefusedWriteLocks.run(session, "ROLLBACK")
        end
      end
    end

    # C's BEGIN checks no schema, so it takes the locks once and keeps them.
    context "when both writers have added a table" do
      it "takes each file once, and the transaction sees both tables" do
        RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: 19_u8, creates_table: true) do |session, list_of_locks|
          RefusedWriteLocks.run(session, "BEGIN IMMEDIATE")
          list_of_locks.should eq(["app.db"] * 6 + ["aux.db"] * 14)
          RefusedWriteLocks.reserved_files(session).should eq({true, true})
          {"INSERT INTO main.u VALUES (1)", "INSERT INTO aux.u VALUES (1)", "COMMIT"}.each { |sql| RefusedWriteLocks.run(session, sql) }
        end
      end
    end

    it "raises a SQLError with the code of a busy file also when it does not wait" do
      RefusedWriteLocks.with_writers_of_two_files(aux_writer_ends_at: UInt8::MAX) do |session, _list_of_locks|
        expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { RefusedWriteLocks.run(session, "BEGIN IMMEDIATE") }
        session.database.pager.busy_timeout = 0.milliseconds
        error = expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { session.begin_transaction(immediate: true) }
        {error.result_code, error.extended_result_code}.should eq({Grant::SQLiteEngine::SQLError::BUSY, Grant::SQLiteEngine::SQLError::BUSY})
        RefusedWriteLocks.reserved_files(session).should eq({false, false})
      end
    end

    {% unless flag?(:win32) %}
      {RefusedWriteLocks::JOURNALS, RefusedWriteLocks::WALS}.each do |modes|
        {"BEGIN IMMEDIATE", "BEGIN EXCLUSIVE"}.each do |sql|
          { {"soon", "later"}, {"later", "soon"} }.each do |main_writer, aux_writer|
            TwoFileScenarios.matches_c "goes on with #{sql} when main's writer adds a table #{main_writer} and aux's #{aux_writer}, with #{modes}",
              ["PRAGMA busy_timeout = 5000", "#{main_writer} main: CREATE TABLE u(b)", "#{aux_writer} aux: CREATE TABLE u(b)", sql,
               "INSERT INTO main.u VALUES (1)", "INSERT INTO aux.u VALUES (2)", "SELECT b FROM main.u", "SELECT b FROM aux.u", "COMMIT"], modes, main: {10}, aux: {10}
          end
        end
      end

      # The first BEGIN IMMEDIATE lasts longer than the 0.3 seconds until the
      # writer commits, so that COMMIT always meets the reader.
      description = "goes on with BEGIN IMMEDIATE when a reader was in the way of the writer's COMMIT"
      if SQLiteEngineReferenceLibrary.linked?
        it description do
          setup = RefusedWriteLocks.reader("main") + ["soon main: CREATE TABLE u(b)", "PRAGMA busy_timeout = 900"]
          lines = ["BEGIN IMMEDIATE", "free", "PRAGMA busy_timeout = 5000", "BEGIN IMMEDIATE", "INSERT INTO main.u VALUES (1)", "SELECT b FROM main.u", "COMMIT"]
          {TwoFileScenarios::Engine::LibSQLite3Engine.new, TwoFileScenarios::Engine::GrantEngine.new}.each do |engine|
            answers = TwoFileScenarios.answers(engine, setup + lines, RefusedWriteLocks::JOURNALS, main: {10}, aux: {10})
            answers.skip(setup.size).should eq([
              "BEGIN IMMEDIATE -> 5 database is locked []",
              "free -> ",
              "PRAGMA busy_timeout = 5000 -> 101 [\"5000\"]",
              "BEGIN IMMEDIATE -> 101 []",
              "INSERT INTO main.u VALUES (1) -> 101 []",
              "SELECT b FROM main.u -> 101 [\"1\"]",
              "COMMIT -> 101 []",
            ])
          end
        end
      else
        pending SQLiteEngineReferenceLibrary.pending_reason(description)
      end

      # An attached file without a page has no header yet: its schema is number
      # 0, as in a file whose first page another program just wrote.
      describe "for a file that holds nothing yet" do
        new_table = ["CREATE TABLE fresh.v(b)", "INSERT INTO fresh.v VALUES (1)", "SELECT b FROM fresh.v"]
        {"undone fresh: CREATE TABLE u(b)" => "whose writer rolls back", "soon fresh: PRAGMA user_version = 7" => "whose writer stores no table"}.each do |writer, description|
          TwoFileScenarios.matches_c "goes on with a write to a new attached file #{description}",
            ["attach fresh", "PRAGMA busy_timeout = 5000", writer] + new_table + ["hold fresh: PRAGMA user_version"], RefusedWriteLocks::JOURNALS, main: {10}, aux: {10}

          TwoFileScenarios.matches_c "goes on with a write to the other files beside a new attached file #{description}",
            [RefusedWriteLocks::TRIGGER, "attach fresh", "PRAGMA busy_timeout = 5000", writer, RefusedWriteLocks::BOTH], RefusedWriteLocks::JOURNALS, main: {11}, aux: {11}

          TwoFileScenarios.matches_c "goes on with a write to a new main file #{description}",
            ["hold fresh: PRAGMA busy_timeout = 5000", writer, "hold fresh: CREATE TABLE v(b)", "hold fresh: INSERT INTO v VALUES (1)", "hold fresh: SELECT b FROM v", "hold fresh: PRAGMA user_version"], RefusedWriteLocks::JOURNALS, main: {10}, aux: {10}
        end

        TwoFileScenarios.matches_c "goes on with BEGIN IMMEDIATE when the writer of a new attached file has added a table",
          ["attach fresh", "PRAGMA busy_timeout = 5000", "soon fresh: CREATE TABLE u(b)", "BEGIN IMMEDIATE", "INSERT INTO fresh.u VALUES (1)", "SELECT b FROM fresh.u", "COMMIT"], RefusedWriteLocks::JOURNALS, main: {10}, aux: {10}

        # C compiles the statement again within the step.
        RefusedWriteLocks.differs_from_c "a write during whose wait the writer of a new attached file added a table changes nothing, and runs again",
          ["attach fresh", "PRAGMA busy_timeout = 5000", "soon fresh: CREATE TABLE u(b)", "CREATE TABLE fresh.v(b)", "main: UPDATE t SET a = a", "CREATE TABLE IF NOT EXISTS fresh.v(b)", "SELECT name FROM fresh.sqlite_schema"], RefusedWriteLocks::JOURNALS, {10}, [
          {"CREATE TABLE fresh.v(b) -> 101 []", "CREATE TABLE fresh.v(b) -> 17 database schema has changed []"},
        ]
      end

      RefusedWriteLocks.differs_from_c "a write in a savepoint during whose wait aux's schema changed keeps main's lock, runs again, and is undone by ROLLBACK TO",
        [RefusedWriteLocks::TRIGGER, "PRAGMA busy_timeout = 5000", "BEGIN", "SAVEPOINT s", "soon aux: CREATE TABLE u(b)", RefusedWriteLocks::BOTH, "main: UPDATE t SET a = a", RefusedWriteLocks::BOTH, "SELECT a FROM main.t", "ROLLBACK TO s", "SELECT a FROM main.t", "SELECT a FROM aux.t", "COMMIT"], RefusedWriteLocks::JOURNALS, {10}, [
        {"#{RefusedWriteLocks::BOTH} -> 101 []", "#{RefusedWriteLocks::BOTH} -> 17 database schema has changed []"},
      ]

      {"aux", "main"}.each do |busy|
        TwoFileScenarios.matches_c "goes on with the write once #{busy}'s writer has committed",
          [RefusedWriteLocks::TRIGGER, "PRAGMA busy_timeout = 5000", "soon #{busy}: INSERT INTO t(a) VALUES (20)", RefusedWriteLocks::BOTH], RefusedWriteLocks::JOURNALS, main: busy == "main" ? {11, 20} : {11}, aux: busy == "aux" ? {11, 20} : {11}

        TwoFileScenarios.matches_c "goes on with BEGIN IMMEDIATE when #{busy}'s writer has changed the schema",
          ["PRAGMA busy_timeout = 5000", "soon #{busy}: CREATE TABLE u(b)", "BEGIN IMMEDIATE", "INSERT INTO #{busy}.u VALUES (1)", "SELECT b FROM #{busy}.u", "COMMIT"], RefusedWriteLocks::JOURNALS, main: {10}, aux: {10}
      end

      # C compiles the statement again within the step.
      {"aux", "main"}.each do |busy|
        RefusedWriteLocks.differs_from_c "a write during whose wait #{busy}'s schema changed gives both locks back, and runs again",
          [RefusedWriteLocks::TRIGGER, "PRAGMA busy_timeout = 5000", "soon #{busy}: CREATE TABLE u(b)", RefusedWriteLocks::BOTH, "main: UPDATE t SET a = a", "aux: UPDATE t SET a = a", RefusedWriteLocks::BOTH], RefusedWriteLocks::JOURNALS, {11}, [
          {"#{RefusedWriteLocks::BOTH} -> 101 []", "#{RefusedWriteLocks::BOTH} -> 17 database schema has changed []"},
        ]
      end
    {% end %}
  end
end
