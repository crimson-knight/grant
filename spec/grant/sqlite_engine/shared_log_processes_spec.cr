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

  def self.connect(path : String, engine : String = "grant") : Engine::Database
    driver = engine == "grant" ? Engine::GrantEngine.new : Engine::LibSQLite3Engine.new
    code, connection = driver.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end

  def self.run(connection : Engine::Database, sql : String) : Nil
    code = connection.exec(sql)
    raise "#{sql}: #{code} #{connection.error_message}" unless code == Engine::OK_CODE
  end

  def self.with_names(engine : String, & : String, String ->) : Nil
    folder = File.tempname("grant_names")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    initial = connect(path, engine)
    run(initial, "PRAGMA journal_mode=DELETE; CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES (1)")
    initial.close.should eq(0)
    yield path, File.join(folder, "second.db")
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  def self.expect_rows(db : Engine::Database, expected : String) : Nil
    code, statement = db.prepare("SELECT group_concat(a) FROM t")
    begin
      code.should eq(0)
      statement.step.should eq(100)
      statement.column_text(0).should eq(expected)
      statement.step.should eq(101)
    ensure
      statement.finalize_statement
    end
  end

  def self.expect_writer(engine : String, path : String, expected : String) : Nil
    answers_of_another_program(engine, path, ["INSERT INTO t VALUES (3)"]).should eq([expected])
  end

  def self.check_close(engine : String, path : String, other_path : String, owner_first : Bool) : Nil
    first = connect(owner_first ? path : other_path, engine)
    second = connect(owner_first ? other_path : path, engine)
    owner, peer = owner_first ? {first, second} : {second, first}
    begin
      run(owner, "BEGIN IMMEDIATE; INSERT INTO t VALUES (2)")
      expect_writer(engine, path, "5 database is locked")
      peer.close.should eq(0)
      expect_writer(engine, path, "5 database is locked")
      run(owner, "COMMIT")
    ensure
      owner.close
    end
    expect_writer(engine, path, "101")
    SQLiteFileCheck.expect_sound(path, {1, 2, 3})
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

describe Grant::SQLiteEngine::WriteAheadLog do
  next if {{ flag?(:win32) }}

  before_all { SharedLog.build_helper }
  after_all do
    File.delete?(SharedLog.helper_path)
    File.delete?("#{SharedLog.helper_path}.dwarf")
  end

  SharedLog::LIST_OF_ENGINES.each do |engine|
    describe "#read_page" do
      it "shares the WAL index but reads its own log through a hard link in one process on #{engine}" do
        if engine == "libsqlite3" && !SQLiteEngineReferenceLibrary.linked?
          pending!(SQLiteEngineReferenceLibrary.pending_reason("WAL through a hard link"))
        end
        SharedLog.with_names(engine) do |path, other|
          File.link(path, other)
          owner = SharedLog.connect(path, engine)
          begin
            SharedLog.run(owner, "PRAGMA journal_mode=WAL; INSERT INTO t VALUES (2)")
            SharedLog.expect_rows(owner, "1,2")
            peer = SharedLog.connect(other, engine)
            begin
              peer.exec("SELECT a FROM t").should eq(10)
              peer.error_message.should eq("disk I/O error")
              File.size("#{path}-wal").should be > 0
              File.size("#{other}-wal").should eq(0)
              File.exists?("#{path}-shm").should be_true
              File.exists?("#{other}-shm").should be_false
            ensure
              peer.close.should eq(0)
            end
            SharedLog.expect_rows(owner, "1,2")
          ensure
            owner.close.should eq(0)
          end
          SharedLog.expect_writer(engine, path, "101")
          SQLiteFileCheck.expect_sound(path, {1, 2, 3})
        end
      end

      context "at the boundary: all frames are checkpointed" do
        it "reads both rows through a hard link on #{engine}" do
          SharedLog.with_names(engine) do |path, other|
            File.link(path, other)
            owner = SharedLog.connect(path, engine)
            begin
              SharedLog.run(owner, "PRAGMA journal_mode=WAL; INSERT INTO t VALUES (2); PRAGMA wal_checkpoint(TRUNCATE)")
              peer = SharedLog.connect(other, engine)
              begin
                SharedLog.expect_rows(peer, "1,2")
              ensure
                peer.close.should eq(0)
              end
            ensure
              owner.close.should eq(0)
            end
            SharedLog.expect_writer(engine, path, "101")
            SQLiteFileCheck.expect_sound(path, {1, 2, 3})
          end
        end
      end

      context "just past the boundary: page one is in the first log" do
        it "reports a short read at the statement and releases the alias last on #{engine}" do
          if engine == "libsqlite3" && !SQLiteEngineReferenceLibrary.linked?
            pending!(SQLiteEngineReferenceLibrary.pending_reason("WAL through a hard link"))
          end
          SharedLog.with_names(engine) do |path, other|
            File.link(path, other)
            owner = SharedLog.connect(path, engine)
            SharedLog.run(owner, "PRAGMA journal_mode=WAL; PRAGMA user_version=7; INSERT INTO t VALUES (2)")
            peer = SharedLog.connect(other, engine)
            begin
              begin
                peer.exec("SELECT a FROM t").should eq(10)
                peer.error_message.should eq("disk I/O error")
              ensure
                owner.close.should eq(0)
              end
              expect_raises(Exception, "SELECT a FROM t: 10 disk I/O error") do
                SharedLog.run(peer, "SELECT a FROM t")
              end
            ensure
              peer.close.should eq(0)
            end
            SharedLog.expect_writer(engine, path, "101")
            SQLiteFileCheck.expect_sound(path, {1, 2, 3})
          end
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

  {% unless flag?(:win32) %}
    describe "one file with two names" do
      SharedLog::LIST_OF_ENGINES.each do |engine|
        {"DELETE", "WAL"}.each do |mode|
          {false, true}.each do |linked|
            it "refuses a second #{mode} writer by #{linked ? "a hard link" : "the same name"} on #{engine} and checks the files after close" do
              SharedLog.with_names(engine) do |path, other|
                Process.run("ln", [path, other]).success?.should be_true if linked
                owner = SharedLog.connect(path, engine)
                begin
                  SharedLog.run(owner, "PRAGMA journal_mode=#{mode}")
                  peer = SharedLog.connect(linked ? other : path, engine)
                  begin
                    SharedLog.run(owner, "BEGIN IMMEDIATE; INSERT INTO t VALUES (2)")
                    peer.exec("BEGIN IMMEDIATE").should eq(5)
                    peer.error_message.should eq("database is locked")
                  ensure
                    peer.close.should eq(0)
                  end
                  SharedLog.expect_writer(engine, path, "5 database is locked")
                  SharedLog.run(owner, "COMMIT")
                ensure
                  owner.close.should eq(0)
                end
                expected = linked ? ["app.db", "second.db"] : ["app.db"]
                if linked && mode == "WAL"
                  expected << "second.db-wal"
                  File.size("#{other}-wal").should eq(0)
                end
                Dir.children(File.dirname(path)).sort.should eq(expected)
                SharedLog.expect_writer(engine, path, "101")
                SQLiteFileCheck.expect_sound(path, {1, 2, 3})
                Dir.children(File.dirname(path)).sort.should eq(expected)
              end
            end
          end
        end

        {true, false}.each do |owner_first|
          {true, false}.each do |original|
            it "keeps DELETE locks on #{engine}, owner opens #{owner_first ? "first" : "last"} by the #{original ? "original" : "linked"} name" do
              SharedLog.with_names(engine) do |path, other|
                File.link(path, other)
                owner, peer = original ? {path, other} : {other, path}
                SharedLog.check_close(engine, owner, peer, owner_first)
              end
            end
          end
        end

        it "keeps DELETE locks through a relative and an absolute name on #{engine}" do
          SharedLog.with_names(engine) do |path, _|
            SharedLog.check_close(engine, path, Path[path].relative_to(Dir.current).to_s, true)
          end
        end

        it "keeps DELETE locks through a symbolic link on #{engine}" do
          SharedLog.with_names(engine) do |path, other|
            File.symlink(path, other)
            SharedLog.check_close(engine, path, other, false)
          end
        end

        it "keeps DELETE locks at three names, including one removed while open on #{engine}" do
          SharedLog.with_names(engine) do |path, other|
            third = "#{other}.third"
            File.link(path, other)
            File.link(path, third)
            owner = SharedLog.connect(path, engine)
            peer = SharedLog.connect(other, engine)
            last = SharedLog.connect(third, engine)
            begin
              SharedLog.run(owner, "BEGIN IMMEDIATE")
              peer.exec("BEGIN IMMEDIATE").should eq(5)
              peer.error_message.should eq("database is locked")
              File.delete(other)
              peer.close.should eq(0)
              SharedLog.expect_writer(engine, third, "5 database is locked")
              last.close.should eq(0)
              SharedLog.expect_writer(engine, path, "5 database is locked")
              SharedLog.run(owner, "COMMIT")
            ensure
              owner.close
            end
            SharedLog.expect_writer(engine, third, "101")
            SQLiteFileCheck.expect_sound(path, {1, 3})
          end
        end

        it "allows independent writers on equal basenames in two folders on #{engine}" do
          SharedLog.with_names(engine) do |path, _|
            SharedLog.with_names(engine) do |other, _|
              first = SharedLog.connect(path, engine)
              second = SharedLog.connect(other, engine)
              SharedLog.run(first, "BEGIN IMMEDIATE; INSERT INTO t VALUES (2)")
              SharedLog.run(second, "BEGIN IMMEDIATE; INSERT INTO t VALUES (4)")
              SharedLog.run(first, "COMMIT")
              SharedLog.run(second, "COMMIT")
              first.close.should eq(0)
              second.close.should eq(0)
              {path, other}.each { |file| SharedLog.expect_writer(engine, file, "101") }
              SQLiteFileCheck.expect_sound(path, {1, 2, 3})
              SQLiteFileCheck.expect_sound(other, {1, 3, 4})
            end
          end
        end

        it "uses a separate WAL beside each hard link in two processes on #{engine}" do
          SharedLog.with_names(engine) do |path, other|
            File.link(path, other)
            app = SharedLog.connect(path, engine)
            begin
              SharedLog.run(app, "PRAGMA journal_mode=WAL; INSERT INTO t VALUES (2)")
              File.size("#{path}-wal").should be > 0
              File.exists?("#{other}-wal").should be_false
              read_rows = "SELECT a FROM t ORDER BY a"
              SharedLog.answers_of_another_program(engine, other, [read_rows, "INSERT INTO t VALUES (3)", read_rows]).should eq(["101 1", "101", "101 1, 3"])
              File.size("#{other}-wal").should be > 0
              SharedLog.expect_rows(app, "1,2")
            ensure
              app.close
            end
            SharedLog.answers_of_another_program(engine, path, ["INSERT INTO t VALUES (4)"]).should eq(["101"])
            SQLiteFileCheck.expect_sound(path, {1, 2, 4})
          end
        end

        it "copies into an empty volume fixture once and refuses to overwrite the database on #{engine}" do
          folder = ENV["GRANT_TEST_FAT_DIRECTORY"]?
          path = File.tempname("grant_copy", dir: folder || Dir.tempdir)
          begin
            source = SharedLog.connect(":memory:", engine)
            begin
              SharedLog.run(source, "CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES (1)")
              SharedLog.run(source, "VACUUM INTO '#{path}'")
              SharedLog.run(source, "INSERT INTO t VALUES (2)")
              source.exec("VACUUM INTO '#{path}'").should eq(1)
              source.error_message.should eq("output file already exists")
            ensure
              source.close.should eq(0)
            end
            SharedLog.expect_writer(engine, path, "101")
            SQLiteFileCheck.expect_sound(path, {1, 3})
          ensure
            File.delete?(path)
          end
        end

        it "copies into an empty volume fixture that a connection has open, which then locks the copy on #{engine}" do
          folder = ENV["GRANT_TEST_FAT_DIRECTORY"]?
          path = File.tempname("grant_open_copy", dir: folder || Dir.tempdir)
          begin
            owner = SharedLog.connect(path, engine)
            begin
              source = SharedLog.connect(":memory:", engine)
              begin
                SharedLog.run(source, "CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES (1)")
                SharedLog.run(source, "VACUUM INTO '#{path}'")
              ensure
                source.close.should eq(0)
              end
              SharedLog.run(owner, "BEGIN IMMEDIATE")
              peer = SharedLog.connect(path, engine)
              begin
                peer.exec("BEGIN IMMEDIATE").should eq(5)
                peer.error_message.should eq("database is locked")
              ensure
                peer.close.should eq(0)
              end
              SharedLog.expect_writer(engine, path, "5 database is locked")
              SharedLog.run(owner, "INSERT INTO t VALUES (2); COMMIT")
            ensure
              owner.close.should eq(0)
            end
            Grant::SQLiteEngine::ProcessLockTable.for(path).should be_nil
            SharedLog.expect_writer(engine, path, "101")
            SQLiteFileCheck.expect_sound(path, {1, 2, 3})
          ensure
            File.delete?(path)
          end
        end

        it "opens an empty volume fixture, writes, shares the lock and reopens on #{engine}" do
          folder = ENV["GRANT_TEST_FAT_DIRECTORY"]?
          path = File.tempname("grant_fat", dir: folder || Dir.tempdir)
          begin
            File.write(path, "")
            owner = SharedLog.connect(path, engine)
            begin
              File.read(path).should eq(folder ? "S" : "")
              locks = Grant::SQLiteEngine::ProcessLockTable.for(path)
              locks.should_not be_nil if engine == "grant"
              SharedLog.run(owner, "PRAGMA journal_mode=DELETE; CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES (1); BEGIN IMMEDIATE")
              Grant::SQLiteEngine::ProcessLockTable.for(path).should be(locks) if engine == "grant"
              peer = SharedLog.connect(path, engine)
              begin
                SharedLog.expect_rows(peer, "1")
                peer.exec("BEGIN IMMEDIATE").should eq(5)
                peer.error_message.should eq("database is locked")
              ensure
                peer.close.should eq(0)
              end
              SharedLog.expect_writer(engine, path, "5 database is locked")
              SharedLog.run(owner, "COMMIT")
            ensure
              owner.close.should eq(0)
            end
            Grant::SQLiteEngine::ProcessLockTable.for(path).should be_nil
            SharedLog.expect_writer(engine, path, "101")
            SQLiteFileCheck.expect_sound(path, {1, 3})
          ensure
            File.delete?(path)
          end
        end
      end

      it "keeps a writer's locks through a read-only hard link" do
        SharedLog.with_names("grant") do |path, other|
          File.link(path, other)
          owner = SharedLog.connect(path)
          begin
            SharedLog.run(owner, "BEGIN IMMEDIATE")
            Grant::SQLiteEngine::Database.open(other).close
            SharedLog.expect_writer("libsqlite3", path, "5 database is locked")
            SharedLog.run(owner, "COMMIT")
          ensure
            owner.close
          end
          SharedLog.expect_writer("libsqlite3", path, "101")
          SQLiteFileCheck.expect_sound(path, {1, 3})
        end
      end
    end
  {% end %}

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
