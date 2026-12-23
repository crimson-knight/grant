require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/crystal_compiler"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/reference_library"

# A program that has a WAL database open and opens and closes its file once
# more by itself: POSIX then drops every lock it holds on the file. Another
# program that closes must still find that it is not the last one, and leave
# the log. Windows keeps the locks of each handle apart.
private module SharedLog
  alias Engine = Grant::SQLite3::Engine
  LIST_OF_ENGINES = ["libsqlite3", "grant"]
  HELPER_SOURCE   = Path[__DIR__] / ".." / ".." / "support" / "sqlite_engine" / "lock_wait_helper.cr"

  class_property helper_path = ""

  def self.build_helper : Nil
    binary_path = File.tempname("grant_shared_log_helper")
    arguments = ["build", "--no-color", "-o", binary_path, HELPER_SOURCE.normalize.to_s]
    if link_flags = ENV["SPEC_GROUP_LINK_FLAGS"]?
      arguments << "--link-flags" << link_flags unless link_flags.empty?
    end
    output = IO::Memory.new
    status = Process.run(spec_crystal_compiler, arguments, output: output, error: output, chdir: File.expand_path("../../..", __DIR__))
    raise "building the helper failed:\n#{output}" unless status.success?
    self.helper_path = binary_path
  end

  def self.connect(path : String) : Engine::Database
    code, connection = Engine::GrantEngine.new.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end

  def self.run(connection : Engine::Database, sql : String) : Nil
    code = connection.exec(sql)
    raise "#{sql}: #{code} #{connection.error_message}" unless code == Engine::OK_CODE
  end

  # Yields the path of a WAL database and this program's connection to it,
  # which has saved the row 1.
  def self.with_an_app(& : String, Engine::Database ->) : Nil
    folder = File.tempname("grant_shared_log")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    app = connect(path)
    run(app, "PRAGMA journal_mode = WAL; CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES (1)")
    yield path, app
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  # The same with a rollback journal, and in the middle of a transaction that
  # has saved the row 2: this program holds SHARED and RESERVED.
  def self.with_a_writing_app(& : String, Engine::Database ->) : Nil
    with_an_app do |path, app|
      run(app, "PRAGMA journal_mode = DELETE")
      run(app, "BEGIN; INSERT INTO t VALUES (2)")
      yield path, app
    end
  end

  # Opens *path* in another program on *engine*, asks it each statement,
  # closes it and gives its answers.
  def self.answers_of_another_program(engine : String, path : String, list_of_statements : Array(String)) : Array(String)
    input = IO::Memory.new((list_of_statements + ["close"]).join('\n') + "\n")
    output = IO::Memory.new
    Process.run(helper_path, ["session", engine, path], input: input, output: output, error: output)
    lines = output.to_s.lines
    lines.first?.should eq("open")
    lines.last?.should eq("closed")
    lines[1...-1]
  end
end

describe Grant::SQLiteEngine::SharedMemory do
  before_all { SharedLog.build_helper }
  after_all do
    File.delete?(SharedLog.helper_path)
    File.delete?("#{SharedLog.helper_path}.dwarf")
  end

  describe "#shared_elsewhere?" do
    # On Windows the answer is always no: its locks belong to each handle, and
    # no close of another one can drop them.
    it "is true while a second connection has the log's index open" do
      SharedLog.with_an_app do |path, app|
        app.close.should eq(0)
        file_system = Grant::SQLiteEngine::FileSystem.native
        first = file_system.open_shared_memory("#{path}-shm")
        first.shared_elsewhere?.should be_false
        second = file_system.open_shared_memory("#{path}-shm")
        first.shared_elsewhere?.should eq({{ !flag?(:win32) }})
        second.close(false)
        first.shared_elsewhere?.should be_false
        first.close(true)
      end
    end

    # The two ways in which the app itself drops its locks on the file.
    list_of_ways_to_lose_locks = {"copied the file", "opened and closed the file"}
    list_of_ways = {
      "copied the file"                   => ->(path : String) { File.copy(path, "#{path}.copy") },
      "opened and closed the file"        => ->(path : String) { File.open(path, &.size); nil },
      "restored a copy in memory from it" => ->(path : String) { SharedLog.connect(":memory:").restore_from_file(path).should eq(0) },
      "did nothing with the file"         => ->(path : String) { nil },
    }
    SharedLog::LIST_OF_ENGINES.each do |engine|
      list_of_ways.each do |way, act|
        it "keeps the log for a program that #{way} while another program on #{engine} saves and closes" do
          if engine == "libsqlite3" && list_of_ways_to_lose_locks.includes?(way) && !SQLiteEngineReferenceLibrary.linked?
            pending!(SQLiteEngineReferenceLibrary.pending_reason("the log's lock (before 3.51.0, C SQLite deletes the log here)"))
          end
          SharedLog.with_an_app do |path, app|
            act.call(path)
            SharedLog.answers_of_another_program(engine, path, ["INSERT INTO t VALUES (10)"]).should eq(["101"])
            File.exists?("#{path}-wal").should be_true
            File.exists?("#{path}-shm").should be_true
            SharedLog.run(app, "INSERT INTO t VALUES (2)")
            SharedLog.answers_of_another_program(engine, path, ["INSERT INTO t VALUES (11)"]).should eq(["101"])
            SharedLog.run(app, "INSERT INTO t VALUES (3)")
            app.close.should eq(0)
            File.exists?("#{path}-wal").should be_false
            SQLiteFileCheck.expect_sound(path, {1, 2, 3, 10, 11})
          end
        end
      end
    end

    context "at the boundary: the other program has closed" do
      it "is false, so the last connection removes the log" do
        SharedLog.with_an_app do |path, app|
          File.copy(path, "#{path}.copy")
          app.close.should eq(0)
          SharedLog.answers_of_another_program("grant", path, ["INSERT INTO t VALUES (2)", "PRAGMA journal_mode = DELETE"]).should eq(["101", "101 delete"])
          File.exists?("#{path}-wal").should be_false
          SQLiteFileCheck.expect_sound(path, {1, 2})
        end
      end
    end

    context "just past the boundary: the other program is open and has lost its locks on the file" do
      it "is true, so leaving WAL mode raises Busy and both go on" do
        SharedLog.with_an_app do |path, app|
          File.copy(path, "#{path}.copy")
          SharedLog.answers_of_another_program("grant", path, ["PRAGMA journal_mode = DELETE", "INSERT INTO t VALUES (2)"]).should eq(["5 database is locked", "101"])
          File.copy(path, "#{path}.copy")
          pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
          expect_raises(Grant::SQLiteEngine::Busy) { pager.leave_wal_mode }
          pager.close
          SharedLog.run(app, "INSERT INTO t VALUES (3)")
          app.close.should eq(0)
          SQLiteFileCheck.expect_sound(path, {1, 2, 3})
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::DatabaseFile do
  before_all { SharedLog.build_helper }
  after_all do
    File.delete?(SharedLog.helper_path)
    File.delete?("#{SharedLog.helper_path}.dwarf")
  end

  # What Grant itself does with a file the program has open. An app's own
  # File.copy drops the locks here, as it does with C, which warns of it.
  describe "#lock" do
    it "keeps other programs from writing until it is given back" do
      SharedLog.with_an_app do |path, app|
        app.close.should eq(0)
        file = Grant::SQLiteEngine::FileSystem.native.open(path)
        file.lock(Grant::SQLiteEngine::LockLevel::Shared).should be_true
        file.lock(Grant::SQLiteEngine::LockLevel::Exclusive).should be_true
        Grant::SQLiteEngine::Database.open(path).close
        SharedLog.answers_of_another_program("grant", path, ["INSERT INTO t VALUES (10)"]).should eq(["5 database is locked"])
        file.close
        SharedLog.answers_of_another_program("grant", path, ["INSERT INTO t VALUES (11)"]).should eq(["101"])
        SQLiteFileCheck.expect_sound(path, {1, 11})
      end
    end

    list_of_ways = {
      "restores a copy in memory from it" => ->(path : String) { SharedLog.connect(":memory:").restore_from_file(path).should eq(0) },
      "reads it without a connection"     => ->(path : String) { Grant::SQLiteEngine::Database.open(path).close },
      "attaches it to another connection" => ->(path : String) do
        other = SharedLog.connect(":memory:")
        SharedLog.run(other, "ATTACH '#{path}' AS app; SELECT count(*) FROM app.t; DETACH app")
        other.close.should eq(0)
      end,
      "is refused to vacuum into it" => ->(path : String) do
        other = SharedLog.connect(":memory:")
        other.exec("VACUUM INTO '#{path}'").should eq(1)
        other.error_message.should eq("output file already exists")
        other.close.should eq(0)
      end,
    }
    SharedLog::LIST_OF_ENGINES.each do |engine|
      list_of_ways.each do |way, act|
        it "holds through a program that #{way}, against another program on #{engine}" do
          SharedLog.with_a_writing_app do |path, app|
            act.call(path)
            SharedLog.answers_of_another_program(engine, path, ["INSERT INTO t VALUES (10)"]).should eq(["5 database is locked"])
            SharedLog.run(app, "COMMIT")
            SharedLog.answers_of_another_program(engine, path, ["INSERT INTO t VALUES (11)"]).should eq(["101"])
            app.close.should eq(0)
            SQLiteFileCheck.expect_sound(path, {1, 2, 11})
          end
        end
      end
    end

    context "at the boundary: the transaction has ended" do
      it "lets another program write" do
        SharedLog.with_a_writing_app do |path, app|
          SharedLog.run(app, "COMMIT")
          SharedLog.connect(":memory:").restore_from_file(path).should eq(0)
          SharedLog.answers_of_another_program("grant", path, ["INSERT INTO t VALUES (10)"]).should eq(["101"])
          app.close.should eq(0)
          SQLiteFileCheck.expect_sound(path, {1, 2, 10})
        end
      end
    end

    context "just past the boundary: the transaction is being written to the file" do
      it "refuses the restore as well, and the copy in memory keeps its rows" do
        SharedLog.with_a_writing_app do |path, app|
          SharedLog.run(app, "ROLLBACK")
          file = Grant::SQLiteEngine::FileSystem.native.open(path)
          file.lock(Grant::SQLiteEngine::LockLevel::Shared).should be_true
          file.lock(Grant::SQLiteEngine::LockLevel::Exclusive).should be_true
          copy = SharedLog.connect(":memory:")
          SharedLog.run(copy, "CREATE TABLE kept(a)")
          copy.restore_from_file(path).should eq(5)
          expect_raises(Exception, "database is locked") { SharedLog.run(app, "SELECT count(*) FROM t") }
          SharedLog.run(copy, "SELECT count(*) FROM kept")
          file.close
          copy.restore_from_file(path).should eq(0)
          copy.close
          app.close.should eq(0)
          SQLiteFileCheck.expect_sound(path, {1})
        end
      end
    end
  end
end

describe "Restoring from a copy" do
  it "reads one that may not be written" do
    SharedLog.with_an_app do |path, app|
      app.close.should eq(0)
      File.chmod(path, 0o444)
      copy = SharedLog.connect(":memory:")
      copy.restore_from_file(path).should eq(0)
      SharedLog.run(copy, "INSERT INTO t VALUES (2)")
      copy.restore_from_file("#{path}.none").should eq(14)
      File.exists?("#{path}.none").should be_false
      copy.close
      File.chmod(path, 0o644)
      SQLiteFileCheck.expect_sound(path, {1})
    end
  end
end
