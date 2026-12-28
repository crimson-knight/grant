require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/crystal_compiler"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/reference_library"

# A COMMIT held up by readers keeps the PENDING lock (unixLock, winLock): the
# readers that are there finish, and no new one starts until the transaction
# ends (#603). Every step below states C SQLite 3.55.0's answer. Grant's engine
# must give the same one, and the reference build, where it is linked, too.
private module PendingLock
  alias Engine = Grant::SQLite3::Engine

  # A connection's line and its answer.
  alias Steps = Array({String, String})

  # SQLITE_FCNTL_LOCKSTATE stores the connection's lock as os_unix.c and
  # os_win.c number them: 0 (none) to 4 (EXCLUSIVE).
  lib LibLockState
    fun file_control = sqlite3_file_control(database : Grant::LibSQLite3::SQLite3, schema : UInt8*, operation : Int32, argument : Void*) : Int32
  end

  LOCKSTATE_OPERATION = 1

  # Each file starts with these rows in `t`.
  LIST_OF_FIRST_ROWS = [1_u16, 2_u16, 3_u16]
  FOUR_ROWS          = LIST_OF_FIRST_ROWS + [4_u16]
  SETUP              = "CREATE TABLE t(a, filler); CREATE INDEX i ON t(a); INSERT INTO t(a) VALUES (1), (2), (3)"

  # A transaction that outgrows a cache of ten pages.
  ADD_MANY_ROWS    = "WITH RECURSIVE n(x) AS (SELECT 4 UNION ALL SELECT x + 1 FROM n WHERE x < 2000) INSERT INTO t SELECT x, hex(zeroblob(100)) FROM n"
  LIST_OF_ALL_ROWS = (1_u16..2000_u16).to_a

  class_property lock_bytes_helper = ""
  class_property programs_helper = ""

  # Connections of this process to `main.db` and `aux.db`, one engine's own
  # files. A line is "NAME: SQL"; the first line of a name opens it, on
  # `aux.db` when the name starts with "aux".
  # "NAME step: SQL" reads the first row of a SELECT that stays open, "NAME
  # next" its next one, "NAME reset" ends it, and "NAME close" closes the
  # connection. "locks" tells each connection's lock on its own file, or on
  # the one it attached. Two lines hold the PENDING byte in another program,
  # as a reader does while it starts.
  class Connections
    getter main_path : String
    getter aux_path : String
    @connections = {} of String => Engine::Database
    @open_statements = {} of String => Engine::PreparedStatement
    @holder : Process? = nil

    def initialize(@engine : Engine, folder : String, journal_mode : String)
      @main_path = File.join(folder, "main.db")
      @aux_path = File.join(folder, "aux.db")
      {@main_path, @aux_path}.each { |path| PendingLock.make_file(path, journal_mode) }
    end

    def answer(line : String) : String
      return @connections.map { |name, connection| "#{name} #{lock_of(connection)}" }.join(", ") if line == "locks"
      return hold_pending_byte if line == "another program holds the PENDING byte"
      return free_pending_byte if line == "it lets the PENDING byte go"
      command, _, sql = line.partition(": ")
      name, _, verb = command.rpartition(' ')
      case verb
      when "step"  then step(name, sql)
      when "next"  then read_row(name)
      when "reset" then reset(name)
      when "close" then close(name)
      else              run(command, sql)
      end
    end

    private def connection(name : String) : Engine::Database
      @connections[name] ||= PendingLock.open(@engine, name.starts_with?("aux") ? @aux_path : @main_path)
    end

    private def run(name : String, sql : String) : String
      connection = connection(name)
      code, statement = connection.prepare(sql.gsub("AUX_PATH", @aux_path))
      list_of_values = [] of String
      if code == Engine::OK_CODE
        while (code = statement.step) == Engine::ROW_CODE
          list_of_values << statement.column_text(0)
        end
      end
      message = connection.error_message
      statement.finalize_statement
      return "#{code} #{message}" unless code == Engine::DONE_CODE
      list_of_values.empty? ? "done" : list_of_values.join(", ")
    end

    private def step(name : String, sql : String) : String
      code, statement = connection(name).prepare(sql)
      return "#{code} #{connection(name).error_message}" unless code == Engine::OK_CODE
      @open_statements[name] = statement
      read_row(name)
    end

    private def read_row(name : String) : String
      statement = @open_statements[name]
      case code = statement.step
      when Engine::ROW_CODE  then statement.column_text(0)
      when Engine::DONE_CODE then "done"
      else                        "#{code} #{connection(name).error_message}"
      end
    end

    private def reset(name : String) : String
      @open_statements.delete(name).try(&.finalize_statement)
      "done"
    end

    private def close(name : String) : String
      reset(name)
      code = @connections[name].close
      @connections.delete(name)
      code == Engine::OK_CODE ? "done" : code.to_s
    end

    # The connection's lock on its own file, or on the one it attached.
    private def lock_of(connection : Engine::Database) : String
      case connection
      when Engine::GrantEngine::Database
        database = connection.session.list_of_attached.first?.try(&.last) || connection.engine_database
        database.pager.lock_level.to_s.downcase
      when Engine::LibSQLite3Engine::Database
        c_lock_of(connection, "aux") || c_lock_of(connection, "main") || raise "no lock state"
      else raise "no such engine"
      end
    end

    private def c_lock_of(connection : Engine::LibSQLite3Engine::Database, schema : String) : String?
      level = -1
      return unless LibLockState.file_control(connection.@handle, schema, LOCKSTATE_OPERATION, pointerof(level)) == Engine::OK_CODE
      Grant::SQLiteEngine::LockLevel.new(level).to_s.downcase
    end

    private def hold_pending_byte : String
      holder = @holder = Process.new(PendingLock.lock_bytes_helper, [@main_path, "hold"], input: :pipe, output: :pipe, error: :inherit)
      holder.output.read_timeout = Programs::ANSWER_TIMEOUT
      holder.output.gets || "the program ended"
    end

    private def free_pending_byte : String
      return "no program holds it" unless holder = @holder
      @holder = nil
      holder.input.close
      holder.wait.success? ? "done" : "the program failed"
    end

    def close_all : Nil
      free_pending_byte
      @open_statements.each_value(&.finalize_statement)
      @connections.each_value(&.close)
    end
  end

  # Connections of other processes to `main.db`: each group of names, one
  # letter each, is one process of busy_parity_helper.cr, which runs each
  # connection on its own thread. So a statement can wait while the others go on.
  class Programs
    ANSWER_TIMEOUT = 30.seconds
    @list_of_processes = [] of Process
    @process_of = {} of Char => Process
    @waiting_answers = {} of Char => String

    def initialize(engine_name : String, path : String, list_of_groups : Array(String))
      begin
        list_of_groups.each do |names|
          program = Process.new(PendingLock.programs_helper, [engine_name, path, names], input: :pipe, output: :pipe, error: :inherit)
          program.output.read_timeout = ANSWER_TIMEOUT
          @list_of_processes << program
          names.each_char { |name| @process_of[name] = program }
        end
        wait_until_open
      rescue error : Exception
        terminate_all
        raise error
      end
    end

    # Opening a file takes a SHARED lock for a moment, which a "bytes" step
    # must not meet, so the steps begin once every connection is open.
    private def wait_until_open : Nil
      @process_of.each_key { |name| start(name, "opened") }
      @process_of.each_key do |name|
        answer = finish(name)
        next if answer == "opened"
        raise "the connection #{name} did not open: #{answer}"
      end
    end

    private def terminate_all : Nil
      @list_of_processes.each do |program|
        program.input.close unless program.input.closed?
        program.terminate(graceful: false) unless program.terminated?
      end
      @list_of_processes.each(&.wait)
      @list_of_processes.clear
    end

    # Sends *sql* to the connection *name* and does not wait.
    def start(name : Char, sql : String) : Nil
      input = @process_of[name].input
      input.puts "#{name} #{sql}"
      input.flush
    end

    # The answer to what `start` sent to the connection *name*.
    def finish(name : Char) : String
      until answer = @waiting_answers.delete(name)
        line = @process_of[name].output.gets || raise "the process of #{name} has ended"
        fields = line.split('\t', 6)
        succeeded = fields[1] == "0"
        @waiting_answers[line[0]] = succeeded ? (fields[5].empty? ? "done" : fields[5].gsub(";", ", ")) : "#{fields[1]} #{fields[4]}"
      end
      answer
    end

    def run(name : Char, sql : String) : String
      start(name, sql)
      finish(name)
    end

    # Runs *sql* on the connection *name* again and again until it is
    # refused, and returns that answer.
    def run_until_refused(name : Char, sql : String) : String
      deadline = Time.instant + ANSWER_TIMEOUT / 3
      loop do
        answer = run(name, sql)
        return answer if answer.starts_with?("5 ") || Time.instant > deadline
        sleep 2.milliseconds
      end
    end

    def close : Nil
      @list_of_processes.each { |program| program.input.close unless program.input.closed? }
      statuses = @list_of_processes.map(&.wait)
      @list_of_processes.clear
      statuses.each(&.success?.should(be_true))
    end
  end

  # Runs *steps* on the programs *list_of_groups* of each engine and expects
  # each answer; afterward C reads *rows*. "bytes" stands for the locks that
  # one more process finds on the file.
  def self.expect_between_programs(list_of_groups : Array(String), steps : Steps, rows : Array(UInt16)) : Nil
    each_engine do |engine_name, _|
      with_programs_of(engine_name, list_of_groups, rows) do |programs, path|
        answers = steps.map { |line, _| {line, line == "bytes" ? bytes_locked(path) : programs.run(line[0], line[3..])} }
        {engine_name, answers}.should eq({engine_name, steps})
      end
    end
  end

  # C first, where the linked library is the reference build.
  def self.each_engine(& : String, Engine ->) : Nil
    yield "libsqlite3", Engine::LibSQLite3Engine.new if SQLiteEngineReferenceLibrary.linked?
    yield "grant", Engine::GrantEngine.new
  end

  # Runs *steps* on each engine, on files of its own, and expects each
  # answer; afterward C reads *rows* in `main.db` and *aux_rows* in `aux.db`.
  def self.expect_answers(steps : Steps, rows : Array(UInt16), aux_rows : Array(UInt16) = LIST_OF_FIRST_ROWS, journal_mode : String = "DELETE") : Nil
    each_engine do |engine_name, engine|
      with_folder do |folder|
        connections = Connections.new(engine, folder, journal_mode)
        begin
          answers = steps.map { |line, _| {line, connections.answer(line)} }
        ensure
          connections.close_all
        end
        {engine_name, answers}.should eq({engine_name, steps})
        SQLiteFileCheck.expect_sound(connections.main_path, rows)
        SQLiteFileCheck.expect_sound(connections.aux_path, aux_rows)
      end
    end
  end

  # Yields the programs of each engine: the writer W, the reader B and the new
  # readers D and E in one process, in three, and with B in one of its own.
  # Afterward C reads *rows*.
  def self.with_programs(rows : Array(UInt16), & : Programs ->) : Nil
    each_engine do |engine_name, _|
      [["WBDE"], ["W", "B", "DE"], ["WDE", "B"]].each do |list_of_groups|
        with_programs_of(engine_name, list_of_groups, rows) { |programs, _| yield programs }
      end
    end
  end

  def self.with_programs_of(engine_name : String, list_of_groups : Array(String), rows : Array(UInt16), & : Programs, String ->) : Nil
    with_folder do |folder|
      path = File.join(folder, "main.db")
      make_file(path, "DELETE")
      programs = Programs.new(engine_name, path, list_of_groups)
      begin
        yield programs, path
      ensure
        programs.close
      end
      SQLiteFileCheck.expect_sound(path, rows)
    end
  end

  def self.with_folder(& : String ->) : Nil
    folder = File.tempname("grant_pending_lock")
    Dir.mkdir(folder)
    begin
      yield folder
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  def self.open(engine : Engine, path : String) : Engine::Database
    code, connection = engine.open(path)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    connection
  end

  def self.make_file(path : String, journal_mode : String) : Nil
    connection = open(Engine::LibSQLite3Engine.new, path)
    connection.exec("PRAGMA journal_mode = #{journal_mode}; #{SETUP}").should eq(Engine::OK_CODE)
    connection.close
  end

  def self.build_helper(source : String, list_of_flags : Array(String) = [] of String) : String
    binary_path = File.tempname("grant_pending_lock_#{source}")
    arguments = ["build", "--no-color"] + list_of_flags + ["-o", binary_path, File.expand_path("../../support/sqlite_engine/#{source}.cr", __DIR__)]
    if link_flags = ENV["SPEC_GROUP_LINK_FLAGS"]?
      arguments << "--link-flags" << link_flags unless link_flags.empty?
    end
    output = IO::Memory.new
    status = Process.run(spec_crystal_compiler, arguments, output: output, error: output, chdir: File.expand_path("../../..", __DIR__))
    raise "building #{source} failed:\n#{output}" unless status.success?
    binary_path
  end

  def self.bytes_locked(path : String) : String
    output = IO::Memory.new
    Process.run(lock_bytes_helper, [path], output: output, error: Process::Redirect::Inherit).success?.should be_true
    output.to_s.chomp
  end
end

describe "A COMMIT on Grant's SQLite engine that readers hold up" do
  it "runs every step on C SQLite 3.55.0 too" do
    pending!("needs the library of scripts/build_reference_sqlite.sh") unless SQLiteEngineReferenceLibrary.linked?
    list_of_names = [] of String
    PendingLock.each_engine { |engine_name, _| list_of_names << engine_name }
    list_of_names.should eq(["libsqlite3", "grant"])
  end

  context "before, during and after a COMMIT that readers of the same process hold up" do
    it "refuses a new reader of the attached file (the lines of issue 603)" do
      PendingLock.expect_answers([
        {"aux B step: SELECT a FROM t ORDER BY a", "1"},
        {"W: ATTACH 'AUX_PATH' AS aux", "done"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO aux.t(a) VALUES (4)", "done"},
        {"locks", "aux B shared, W reserved"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "aux B shared, W pending"},
        {"aux D: SELECT a FROM t", "5 database is locked"},
        {"aux B reset", "done"},
        {"W: COMMIT", "done"},
        {"locks", "aux B none, W none, aux D none"},
        {"aux D: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS, aux_rows: PendingLock::FOUR_ROWS)
    end

    it "refuses a new reader of the main file (the lines of issue 603 with one file)" do
      PendingLock.expect_answers([
        {"B step: SELECT a FROM t ORDER BY a", "1"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"B reset", "done"},
        {"W: COMMIT", "done"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "takes PENDING at the refused COMMIT and EXCLUSIVE never, and gives all locks back at the COMMIT that succeeds" do
      PendingLock.expect_answers([
        {"locks", ""},
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"locks", "B shared, W none"},
        {"W: SELECT a FROM t", "1, 2, 3"},
        {"locks", "B shared, W shared"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"locks", "B shared, W reserved"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B shared, W pending"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B shared, W pending"},
        {"B: COMMIT", "done"},
        {"locks", "B none, W pending"},
        {"W: COMMIT", "done"},
        {"locks", "B none, W none"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "holds PENDING until the last of two readers has ended" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"C: BEGIN", "done"},
        {"C: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B shared, C shared, W pending"},
        {"B: COMMIT", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B none, C shared, W pending"},
        {"B: SELECT a FROM t", "5 database is locked"},
        {"C: COMMIT", "done"},
        {"W: COMMIT", "done"},
        {"B: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "holds PENDING until the last of three readers has ended" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"C: BEGIN", "done"},
        {"C: SELECT a FROM t", "1, 2, 3"},
        {"E: BEGIN", "done"},
        {"E: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B shared, C shared, E shared, W pending"},
        {"E: COMMIT", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"B: COMMIT", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B none, C shared, E none, W pending"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"C: COMMIT", "done"},
        {"W: COMMIT", "done"},
        {"locks", "B none, C none, E none, W none, D none"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "refuses a new connection, one that was idle, and one with a BEGIN that has read nothing" do
      PendingLock.expect_answers([
        {"I: SELECT a FROM t", "1, 2, 3"},
        {"J: BEGIN", "done"},
        {"B step: SELECT a FROM t", "1"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"I: SELECT a FROM t", "1, 2, 3"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "I none, J none, B shared, W pending"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"I: SELECT a FROM t", "5 database is locked"},
        {"J: SELECT a FROM t", "5 database is locked"},
        {"locks", "I none, J none, B shared, W pending, D none"},
        {"B reset", "done"},
        {"W: COMMIT", "done"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
        {"I: SELECT a FROM t", "1, 2, 3, 4"},
        {"J: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "lets the readers that were there go on to their last row and read again in their transaction" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B step: SELECT a FROM t ORDER BY a", "1"},
        {"C step: SELECT a FROM t ORDER BY a", "1"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"B next", "2"},
        {"C next", "2"},
        {"B next", "3"},
        {"C next", "3"},
        {"B next", "done"},
        {"C next", "done"},
        {"C: SELECT a FROM t", "5 database is locked"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"B: SELECT count(*) FROM t", "3"},
        {"locks", "B shared, C none, W pending"},
        {"W: SELECT count(*) FROM t", "4"},
        {"C reset", "done"},
        {"C: SELECT a FROM t", "5 database is locked"},
        {"B: COMMIT", "done"},
        {"B: SELECT a FROM t", "5 database is locked"},
        {"W: COMMIT", "done"},
        {"B: SELECT count(*) FROM t", "4"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "keeps PENDING while the writer goes on writing, and stores all of it" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"W: INSERT INTO t(a) VALUES (5)", "done"},
        {"locks", "B shared, W pending"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"B: COMMIT", "done"},
        {"W: COMMIT", "done"},
        {"D: SELECT a FROM t", "1, 2, 3, 4, 5"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS + [4_u16, 5_u16])
    end

    it "keeps PENDING when a RELEASE that ends the transaction is refused" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: SAVEPOINT s", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: RELEASE s", "5 database is locked"},
        {"locks", "B shared, W pending"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"B: COMMIT", "done"},
        {"W: RELEASE s", "done"},
        {"locks", "B none, W none, D none"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::FOUR_ROWS)
    end
  end

  context "when the writer gives up" do
    it "lets new readers in after ROLLBACK, beside the readers that were there" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"locks", "B shared, W pending, D none"},
        {"W: ROLLBACK", "done"},
        {"locks", "B shared, W none, D none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"B: SELECT a FROM t", "1, 2, 3"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "lets new readers in after ROLLBACK while the writer's own SELECT is open" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W step: SELECT a FROM t", "1"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "B shared, W pending"},
        {"W: ROLLBACK", "done"},
        {"locks", "B shared, W shared"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"W reset", "done"},
        {"locks", "B shared, W none, D none"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "lets new readers in after the writer's connection has closed" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"W close", "done"},
        {"locks", "B shared, D none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"B: COMMIT", "done"},
        {"D: SELECT a FROM t", "1, 2, 3"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end
  end

  context "with a second writer or a connection that only reads" do
    it "refuses a second writer until the first one has ended, then lets it write" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"X: BEGIN IMMEDIATE", "5 database is locked"},
        {"X: INSERT INTO t(a) VALUES (5)", "5 database is locked"},
        {"X: BEGIN", "done"},
        {"X: INSERT INTO t(a) VALUES (5)", "5 database is locked"},
        {"B: INSERT INTO t(a) VALUES (5)", "5 database is locked"},
        {"locks", "B shared, W pending, X none"},
        {"B: COMMIT", "done"},
        {"X: INSERT INTO t(a) VALUES (5)", "5 database is locked"},
        {"W: COMMIT", "done"},
        {"X: INSERT INTO t(a) VALUES (5)", "done"},
        {"X: COMMIT", "done"},
        {"locks", "B none, W none, X none"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS + [4_u16, 5_u16])
    end

    it "refuses a new reader that has query_only on, and lets one that was there go on" do
      PendingLock.expect_answers([
        {"B: PRAGMA query_only = 1", "done"},
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W: COMMIT", "5 database is locked"},
        {"D: PRAGMA query_only = 1", "done"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"B: COMMIT", "done"},
        {"W: COMMIT", "done"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
      ], rows: PendingLock::FOUR_ROWS)
    end
  end

  context "with other statements that need the whole file" do
    it "lets new readers in after BEGIN EXCLUSIVE was refused" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN EXCLUSIVE", "5 database is locked"},
        {"locks", "B shared, W none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"W: SELECT a FROM t", "1, 2, 3"},
        {"B: COMMIT", "done"},
        {"W: BEGIN EXCLUSIVE", "done"},
        {"locks", "B none, W exclusive, D none"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"W: COMMIT", "done"},
        {"D: SELECT a FROM t", "1, 2, 3"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "keeps PENDING after BEGIN EXCLUSIVE was refused beside a SELECT of its own, until that SELECT ends" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W step: SELECT a FROM t ORDER BY a", "1"},
        {"W: BEGIN EXCLUSIVE", "5 database is locked"},
        {"locks", "B shared, W pending"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"W: SELECT a FROM t", "1, 2, 3"},
        {"W next", "2"},
        {"locks", "B shared, W pending, D none"},
        {"X: BEGIN IMMEDIATE", "5 database is locked"},
        {"W reset", "done"},
        {"locks", "B shared, W none, D none, X none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"X: BEGIN IMMEDIATE", "done"},
        {"X: ROLLBACK", "done"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "begins the EXCLUSIVE transaction that was refused beside a SELECT of its own, when the reader has ended" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W step: SELECT a FROM t ORDER BY a", "1"},
        {"W: BEGIN EXCLUSIVE", "5 database is locked"},
        {"B: COMMIT", "done"},
        {"W: BEGIN EXCLUSIVE", "done"},
        {"locks", "B none, W exclusive"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"W next", "2"},
        {"W: COMMIT", "done"},
        {"locks", "B none, W shared"},
        {"W reset", "done"},
        {"locks", "B none, W none"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "writes one row outside a transaction after BEGIN EXCLUSIVE was refused beside a SELECT of its own" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W step: SELECT a FROM t ORDER BY a", "1"},
        {"W: BEGIN EXCLUSIVE", "5 database is locked"},
        {"W: BEGIN", "done"},
        {"W: SELECT a FROM t", "1, 2, 3"},
        {"W: COMMIT", "done"},
        {"locks", "B shared, W pending"},
        {"B: COMMIT", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"locks", "B none, W shared"},
        {"W reset", "done"},
        {"locks", "B none, W none"},
      ], rows: PendingLock::FOUR_ROWS)
    end

    it "gives back all locks of a pager without an open read when its exclusive write was refused" do
      PendingLock.with_folder do |folder|
        path = File.join(folder, "main.db")
        PendingLock.make_file(path, "DELETE")
        reader, writer = Array.new(2) { Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path) }
        begin
          reader.acquire_read_lock
          expect_raises(Grant::SQLiteEngine::Busy, /\Adatabase is locked\z/) { writer.begin_write(exclusive: true) }
          {reader.lock_level, writer.lock_level}.map(&.to_s).should eq({"Shared", "None"})
          reader.release_read_lock
          writer.begin_write(exclusive: true)
          {reader.lock_level, writer.lock_level}.map(&.to_s).should eq({"None", "Exclusive"})
          writer.rollback
          writer.lock_level.to_s.should eq("None")
        ensure
          reader.close
          writer.close
        end
        SQLiteFileCheck.expect_sound(path, PendingLock::LIST_OF_FIRST_ROWS)
      end
    end

    it "lets new readers in after a single INSERT was refused" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: INSERT INTO t(a) VALUES (4)", "5 database is locked"},
        {"locks", "B shared, W none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"W: SELECT a FROM t", "1, 2, 3"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "lets new readers in after a single INSERT was refused beside a SELECT of the writer" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W step: SELECT a FROM t ORDER BY a", "1"},
        {"W: INSERT INTO t(a) VALUES (4)", "5 database is locked"},
        {"locks", "B shared, W shared"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"W next", "2"},
        {"W reset", "done"},
        {"locks", "B shared, W none, D none"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "lets new readers in after PRAGMA journal_mode = WAL was refused" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: PRAGMA journal_mode = WAL", "5 database is locked"},
        {"locks", "B shared, W none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end
  end

  context "with busy_timeout" do
    it "waits one busy_timeout in all before BEGIN EXCLUSIVE is refused, also beside a SELECT of its own" do
      PendingLock.each_engine do |engine_name, engine|
        PendingLock.with_folder do |folder|
          connections = PendingLock::Connections.new(engine, folder, "DELETE")
          begin
            ["B: BEGIN", "B: SELECT a FROM t", "W: PRAGMA busy_timeout = 800"].each { |line| connections.answer(line) }
            {false, true}.each do |has_an_open_select|
              connections.answer("W step: SELECT a FROM t") if has_an_open_select
              answer = ""
              waited = Time.measure { answer = connections.answer("W: BEGIN EXCLUSIVE") }
              {engine_name, has_an_open_select, answer}.should eq({engine_name, has_an_open_select, "5 database is locked"})
              waited.should be_close(1100.milliseconds, 350.milliseconds)
            end
          ensure
            connections.close_all
          end
          SQLiteFileCheck.expect_sound(connections.main_path, PendingLock::LIST_OF_FIRST_ROWS)
        end
      end
    end
  end

  context "with a transaction larger than its cache" do
    it "takes PENDING at the statement that wants to spill, before the COMMIT" do
      PendingLock.expect_answers([
        {"W: PRAGMA cache_size = 10", "done"},
        {"W: PRAGMA cache_spill = 1", "done"},
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"locks", "W none, B shared"},
        {"W: #{PendingLock::ADD_MANY_ROWS}", "done"},
        {"locks", "W pending, B shared"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: COMMIT", "5 database is locked"},
        {"locks", "W pending, B shared, D none"},
        {"B: COMMIT", "done"},
        {"W: COMMIT", "done"},
        {"locks", "W none, B none, D none"},
        {"D: SELECT count(*) FROM t", "2000"},
      ], rows: PendingLock::LIST_OF_ALL_ROWS)
    end

    it "lets new readers in after ROLLBACK of a transaction that wanted to spill" do
      PendingLock.expect_answers([
        {"W: PRAGMA cache_size = 10", "done"},
        {"W: PRAGMA cache_spill = 1", "done"},
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: #{PendingLock::ADD_MANY_ROWS}", "done"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"W: ROLLBACK", "done"},
        {"locks", "W none, B shared, D none"},
        {"D: SELECT a FROM t", "1, 2, 3"},
      ], rows: PendingLock::LIST_OF_FIRST_ROWS)
    end

    it "holds EXCLUSIVE from the spill on when nobody reads" do
      PendingLock.expect_answers([
        {"W: PRAGMA cache_size = 10", "done"},
        {"W: PRAGMA cache_spill = 1", "done"},
        {"D: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: #{PendingLock::ADD_MANY_ROWS}", "done"},
        {"locks", "W exclusive, D none"},
        {"D: SELECT a FROM t", "5 database is locked"},
        {"W: COMMIT", "done"},
        {"locks", "W none, D none"},
        {"D: SELECT count(*) FROM t", "2000"},
      ], rows: PendingLock::LIST_OF_ALL_ROWS)
    end
  end

  context "in WAL mode" do
    it "commits beside a reader, and a new reader starts at once" do
      PendingLock.expect_answers([
        {"B: BEGIN", "done"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN", "done"},
        {"W: INSERT INTO t(a) VALUES (4)", "done"},
        {"locks", "B shared, W shared"},
        {"W: COMMIT", "done"},
        {"locks", "B shared, W shared"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
        {"B: SELECT a FROM t", "1, 2, 3"},
        {"W: BEGIN EXCLUSIVE", "done"},
        {"D: SELECT a FROM t", "1, 2, 3, 4"},
        {"W: COMMIT", "done"},
        {"locks", "B shared, W shared, D shared"},
      ], rows: PendingLock::FOUR_ROWS, aux_rows: PendingLock::LIST_OF_FIRST_ROWS, journal_mode: "WAL")
    end
  end

  {% unless flag?(:win32) %}
    context "with readers in other programs" do
      it "begins the steps once every connection is open, and refuses a file that does not open" do
        PendingLock.with_folder do |folder|
          path = File.join(folder, "main.db")
          PendingLock.make_file(path, "DELETE")
          PendingLock.each_engine do |engine_name, _|
            programs = PendingLock::Programs.new(engine_name, path, ["WD", "B"])
            PendingLock.bytes_locked(path).should eq("none")
            programs.close
            expect_raises(Exception, "the connection A did not open: 14 open: ") do
              PendingLock::Programs.new(engine_name, File.join(folder, "missing", "main.db"), ["A"])
            end
            expect_raises(Exception, "the connection W did not open: 14 open: ") do
              PendingLock::Programs.new(engine_name, File.join(folder, "missing", "main.db"), ["WD", "B"])
            end
            PendingLock.bytes_locked(path).should eq("none")
          end
        end
      end

      it "refuses new readers of its own and of a third program while another program reads, whose own new readers start" do
        PendingLock.expect_between_programs(["WD", "BE", "F"], [
          {"bytes", "none"},
          {"B: BEGIN", "done"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"bytes", "SHARED read"},
          {"W: BEGIN", "done"},
          {"W: INSERT INTO t(a) VALUES (4)", "done"},
          {"bytes", "RESERVED write, SHARED read"},
          {"W: COMMIT", "5 database is locked"},
          {"bytes", "PENDING write, RESERVED write, SHARED read"},
          {"D: SELECT a FROM t", "5 database is locked"},
          {"E: SELECT a FROM t", "1, 2, 3"},
          {"F: SELECT a FROM t", "5 database is locked"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"W: COMMIT", "5 database is locked"},
          {"B: COMMIT", "done"},
          {"bytes", "PENDING write, RESERVED write, SHARED read"},
          {"W: COMMIT", "done"},
          {"bytes", "none"},
          {"D: SELECT a FROM t", "1, 2, 3, 4"},
          {"E: SELECT a FROM t", "1, 2, 3, 4"},
          {"F: SELECT a FROM t", "1, 2, 3, 4"},
        ], rows: PendingLock::FOUR_ROWS)
      end

      it "refuses new readers of its own and of another program while its own program reads" do
        PendingLock.expect_between_programs(["WBD", "E"], [
          {"B: BEGIN", "done"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"bytes", "SHARED read"},
          {"W: BEGIN", "done"},
          {"W: INSERT INTO t(a) VALUES (4)", "done"},
          {"bytes", "RESERVED write, SHARED read"},
          {"W: COMMIT", "5 database is locked"},
          {"bytes", "PENDING write, RESERVED write, SHARED read"},
          {"D: SELECT a FROM t", "5 database is locked"},
          {"E: SELECT a FROM t", "5 database is locked"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"W: COMMIT", "5 database is locked"},
          {"B: COMMIT", "done"},
          {"bytes", "PENDING write, RESERVED write, SHARED read"},
          {"W: COMMIT", "done"},
          {"bytes", "none"},
          {"D: SELECT a FROM t", "1, 2, 3, 4"},
          {"E: SELECT a FROM t", "1, 2, 3, 4"},
        ], rows: PendingLock::FOUR_ROWS)
      end

      it "waits for the readers of both programs" do
        PendingLock.expect_between_programs(["WBD", "CE"], [
          {"B: BEGIN", "done"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"C: BEGIN", "done"},
          {"C: SELECT a FROM t", "1, 2, 3"},
          {"W: BEGIN", "done"},
          {"W: INSERT INTO t(a) VALUES (4)", "done"},
          {"W: COMMIT", "5 database is locked"},
          {"bytes", "PENDING write, RESERVED write, SHARED read"},
          {"D: SELECT a FROM t", "5 database is locked"},
          {"E: SELECT a FROM t", "1, 2, 3"},
          {"B: COMMIT", "done"},
          {"W: COMMIT", "5 database is locked"},
          {"bytes", "PENDING write, RESERVED write, SHARED read"},
          {"D: SELECT a FROM t", "5 database is locked"},
          {"C: COMMIT", "done"},
          {"W: COMMIT", "done"},
          {"bytes", "none"},
          {"D: SELECT a FROM t", "1, 2, 3, 4"},
          {"E: SELECT a FROM t", "1, 2, 3, 4"},
        ], rows: PendingLock::FOUR_ROWS)
      end

      it "lets readers of both programs in after ROLLBACK" do
        PendingLock.expect_between_programs(["WD", "BE"], [
          {"B: BEGIN", "done"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"W: BEGIN", "done"},
          {"W: INSERT INTO t(a) VALUES (4)", "done"},
          {"W: COMMIT", "5 database is locked"},
          {"D: SELECT a FROM t", "5 database is locked"},
          {"W: ROLLBACK", "done"},
          {"bytes", "SHARED read"},
          {"D: SELECT a FROM t", "1, 2, 3"},
          {"E: SELECT a FROM t", "1, 2, 3"},
        ], rows: PendingLock::LIST_OF_FIRST_ROWS)
      end

      it "keeps no lock after BEGIN EXCLUSIVE and a single INSERT were refused by another program" do
        PendingLock.expect_between_programs(["WD", "BE"], [
          {"B: BEGIN", "done"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"W: BEGIN EXCLUSIVE", "5 database is locked"},
          {"bytes", "SHARED read"},
          {"D: SELECT a FROM t", "1, 2, 3"},
          {"W: INSERT INTO t(a) VALUES (4)", "5 database is locked"},
          {"bytes", "SHARED read"},
          {"D: SELECT a FROM t", "1, 2, 3"},
        ], rows: PendingLock::LIST_OF_FIRST_ROWS)
      end

      it "keeps RESERVED and takes no PENDING lock while a reader of another program is starting" do
        PendingLock.expect_answers([
          {"B: BEGIN", "done"},
          {"B: SELECT a FROM t", "1, 2, 3"},
          {"W: BEGIN", "done"},
          {"W: INSERT INTO t(a) VALUES (4)", "done"},
          {"another program holds the PENDING byte", "held"},
          {"W: COMMIT", "5 database is locked"},
          {"locks", "B shared, W reserved"},
          {"D: SELECT a FROM t", "1, 2, 3"},
          {"it lets the PENDING byte go", "done"},
          {"W: COMMIT", "5 database is locked"},
          {"locks", "B shared, W pending, D none"},
          {"D: SELECT a FROM t", "5 database is locked"},
          {"B: COMMIT", "done"},
          {"W: COMMIT", "done"},
        ], rows: PendingLock::FOUR_ROWS)
      end

      it "commits within busy_timeout while new readers keep asking" do
        PendingLock.with_programs(rows: PendingLock::FOUR_ROWS) do |programs|
          programs.run('W', "PRAGMA busy_timeout = 20000")
          programs.run('B', "BEGIN")
          programs.run('B', "SELECT a FROM t").should eq("1, 2, 3")
          programs.run('W', "BEGIN")
          programs.run('W', "INSERT INTO t(a) VALUES (4)").should eq("done")
          programs.start('W', "COMMIT")
          programs.run_until_refused('D', "SELECT a FROM t").should eq("5 database is locked")
          20.times { {'D', 'E'}.each { |name| programs.run(name, "SELECT a FROM t").should eq("5 database is locked") } }
          programs.run('B', "COMMIT").should eq("done")
          programs.finish('W').should eq("done")
          programs.run('D', "SELECT a FROM t").should eq("1, 2, 3, 4")
        end
      end

      it "lets a new reader with busy_timeout in once the writer has finished" do
        PendingLock.with_programs(rows: PendingLock::FOUR_ROWS) do |programs|
          programs.run('B', "BEGIN")
          programs.run('B', "SELECT a FROM t")
          programs.run('W', "BEGIN")
          programs.run('W', "INSERT INTO t(a) VALUES (4)")
          programs.run('W', "COMMIT").should eq("5 database is locked")
          programs.run('D', "PRAGMA busy_timeout = 20000")
          programs.start('D', "SELECT a FROM t")
          sleep 200.milliseconds
          programs.run('B', "COMMIT").should eq("done")
          programs.run('W', "COMMIT").should eq("done")
          programs.finish('D').should eq("1, 2, 3, 4")
        end
      end

      it "keeps new readers out while BEGIN EXCLUSIVE waits, and begins once the readers have ended" do
        PendingLock.with_programs(rows: PendingLock::LIST_OF_FIRST_ROWS) do |programs|
          programs.run('W', "PRAGMA busy_timeout = 20000")
          programs.run('B', "BEGIN")
          programs.run('B', "SELECT a FROM t")
          programs.start('W', "BEGIN EXCLUSIVE")
          programs.run_until_refused('D', "SELECT a FROM t").should eq("5 database is locked")
          20.times { {'D', 'E'}.each { |name| programs.run(name, "SELECT a FROM t").should eq("5 database is locked") } }
          programs.run('B', "COMMIT").should eq("done")
          programs.finish('W').should eq("done")
          programs.run('D', "SELECT a FROM t").should eq("5 database is locked")
          programs.run('W', "COMMIT").should eq("done")
          programs.run('D', "SELECT a FROM t").should eq("1, 2, 3")
        end
      end
    end

    before_all do
      PendingLock.lock_bytes_helper = PendingLock.build_helper("lock_bytes_helper")
      PendingLock.programs_helper = PendingLock.build_helper("busy_parity_helper", ["-Dpreview_mt", "-Dexecution_context"])
    end

    after_all do
      {PendingLock.lock_bytes_helper, PendingLock.programs_helper}.each { |path| {path, "#{path}.dwarf"}.each { |file| File.delete?(file) } }
    end
  {% end %}
end
