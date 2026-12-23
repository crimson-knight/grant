require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/crystal_compiler"
require "../../support/sqlite_engine/file_check"

# A program whose first look at a WAL database is refused because another
# program is rebuilding the log's index, next to C SQLite. Its next statement
# must join the log. One that goes on without it writes into the database file
# itself: the log then hides its rows, and the next checkpoint copies over them.
#
# Each program is the "session" role of lock_wait_helper.cr. The locks of the
# other programs are held here, so every step comes in one fixed order.
private module WalJoin
  alias Engine = Grant::SQLite3::Engine
  alias Layout = Grant::SQLiteEngine::WalIndexLayout
  LIST_OF_ENGINES = ["libsqlite3", "grant"]
  HELPER_SOURCE   = Path[__DIR__] / ".." / ".." / "support" / "sqlite_engine" / "lock_wait_helper.cr"

  class_property helper_path = ""

  def self.build_helper : Nil
    binary_path = File.tempname("grant_wal_join_helper")
    arguments = ["build", "--no-color", "-o", binary_path, HELPER_SOURCE.normalize.to_s]
    if link_flags = ENV["SPEC_GROUP_LINK_FLAGS"]?
      arguments << "--link-flags" << link_flags unless link_flags.empty?
    end
    output = IO::Memory.new
    status = Process.run(spec_crystal_compiler, arguments, output: output, error: output, chdir: File.expand_path("../../..", __DIR__))
    raise "building the helper failed:\n#{output}" unless status.success?
    self.helper_path = binary_path
  end

  # Runs *list_of_statements* with C, each to its end.
  def self.run_with_c(path : String, list_of_statements : Array(String)) : Array(String)
    code, database = Engine::LibSQLite3Engine.new.open(path)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    answers = list_of_statements.flat_map do |sql|
      code, statement = database.prepare(sql)
      raise "#{sql}: #{database.error_message}" unless code == Engine::OK_CODE
      list_of_values = [] of String
      while (code = statement.step) == Engine::ROW_CODE
        list_of_values << statement.column_text(0)
      end
      raise "#{sql}: #{database.error_message}" unless code == Engine::DONE_CODE
      statement.finalize_statement
      list_of_values
    end
    database.close
    answers
  end

  # Yields the path of a WAL database that no program has open. *in_the_file*
  # is in the database file; the commit *in_the_log* is only in its `-wal`.
  def self.with_a_log(in_the_file : Array(String), in_the_log : String, & : String ->) : Nil
    folder = File.tempname("grant_wal_join")
    Dir.mkdir(folder)
    source, path = File.join(folder, "source.db"), File.join(folder, "shared.db")
    code, writer = Engine::LibSQLite3Engine.new.open(source)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    list_of_statements = ["PRAGMA journal_mode = WAL", "PRAGMA wal_autocheckpoint = 0"] + in_the_file + ["PRAGMA wal_checkpoint(TRUNCATE)", in_the_log]
    list_of_statements.each { |sql| raise "#{sql}: #{writer.error_message}" unless writer.exec(sql) == Engine::OK_CODE }
    # The last connection to close empties the log, so the copy comes first.
    ["", "-wal"].each { |suffix| FileUtils.cp("#{source}#{suffix}", "#{path}#{suffix}") }
    writer.close
    yield path
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  # Yields a program that opened *path* while another held it exclusively, and
  # whose first read then met one that was rebuilding the log's index.
  def self.with_a_refused_program(engine : String, path : String, & : (String -> String) ->) : Nil
    file_system = Grant::SQLiteEngine::FileSystem.native
    closing = file_system.open(path)
    closing.lock(Grant::SQLiteEngine::LockLevel::Shared).should be_true
    closing.lock(Grant::SQLiteEngine::LockLevel::Exclusive).should be_true
    program = Process.new(helper_path, ["session", engine, path], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Inherit)
    ask = ->(sql : String) do
      program.input.puts sql
      program.input.flush
      program.output.gets || "the program ended"
    end
    begin
      program.output.gets.should eq("open")
      closing.close
      rebuilding = file_system.open_shared_memory("#{path}-shm")
      rebuilding.map_region(0, grow: true)
      rebuilding.lock_exclusive(Layout::WRITE_LOCK, Layout.read_lock(0) - Layout::WRITE_LOCK).should be_true
      ask.call("SELECT count(*) FROM t").should start_with("5 ")
      rebuilding.close(false)
      yield ask
      ask.call("close").should eq("closed")
    ensure
      program.input.close
      program.wait
    end
  end
end

describe "A program that was refused while another rebuilt the log's index" do
  before_all { WalJoin.build_helper }
  after_all do
    File.delete?(WalJoin.helper_path)
    File.delete?("#{WalJoin.helper_path}.dwarf")
  end

  WalJoin::LIST_OF_ENGINES.each do |engine|
    it "keeps the row it saves next, with #{engine}" do
      WalJoin.with_a_log(["CREATE TABLE t(id INTEGER PRIMARY KEY, a)", "CREATE INDEX i ON t(a)"], "INSERT INTO t(a) VALUES ('in the log')") do |path|
        WalJoin.with_a_refused_program(engine, path) do |ask|
          ask.call("INSERT INTO t(a) VALUES ('saved after it')").should eq("101")
        end
        SQLiteFileCheck.expect_sound(path, {"in the log", "saved after it"})
      end
    end

    it "reads the commits that are only in the log, with #{engine}" do
      WalJoin.with_a_log(["CREATE TABLE t(id INTEGER PRIMARY KEY, a)", "CREATE INDEX i ON t(a)", "INSERT INTO t(a) VALUES ('in the file')"], "INSERT INTO t(a) VALUES ('in the log')") do |path|
        WalJoin.with_a_refused_program(engine, path) do |ask|
          ask.call("SELECT a FROM t ORDER BY id").should eq("101 in the file, in the log")
          ask.call("SELECT count(*) FROM t").should eq("101 2")
        end
        SQLiteFileCheck.expect_sound(path, {"in the file", "in the log"})
      end
    end

    it "leaves the file sound when the log changed the table and it changes the index too, with #{engine}" do
      in_the_file = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a, b)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1, 'one', 0)"]
      WalJoin.with_a_log(in_the_file, "UPDATE t SET b = 1") do |path|
        WalJoin.with_a_refused_program(engine, path) do |ask|
          ask.call("INSERT INTO t VALUES (2, 'two', 0)").should eq("101")
        end
        WalJoin.run_with_c(path, ["SELECT a || b FROM t ORDER BY id"]).should eq(["one1", "two0"])
        SQLiteFileCheck.expect_sound(path, {"one", "two"})
      end
    end

    it "leaves the file sound when the log and it both need new pages, with #{engine}" do
      in_the_file = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a, b)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1, 'one', 0)"]
      WalJoin.with_a_log(in_the_file, "UPDATE t SET b = zeroblob(9000)") do |path|
        WalJoin.with_a_refused_program(engine, path) do |ask|
          ask.call("WITH RECURSIVE n(i) AS (VALUES (2) UNION ALL SELECT i + 1 FROM n WHERE i < 61) INSERT INTO t SELECT i, hex(zeroblob(90)) || i, 0 FROM n").should eq("101")
        end
        SQLiteFileCheck.expect_sound(path, ["one"] + (2..61).map { |i| "#{"0" * 180}#{i}" })
      end
    end

    # The database file says how many pages it has on its first page. A log
    # whose commit adds no page does not hold that page, and a checkpoint
    # cuts the file to the size the log knows.
    it "leaves a file that opens when it adds pages and the log adds none, with #{engine}" do
      in_the_file = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a, b)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1, 'one', 0)"]
      WalJoin.with_a_log(in_the_file, "UPDATE t SET b = 1") do |path|
        WalJoin.with_a_refused_program(engine, path) do |ask|
          ask.call("WITH RECURSIVE n(i) AS (VALUES (2) UNION ALL SELECT i + 1 FROM n WHERE i < 61) INSERT INTO t SELECT i, i, hex(zeroblob(90)) FROM n").should eq("101")
        end
        SQLiteFileCheck.expect_sound(path, ["one"] + (2..61).to_a)
      end
    end
  end
end
