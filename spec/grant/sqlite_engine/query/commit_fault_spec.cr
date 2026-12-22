require "spec"
require "file_utils"
require "json"
require "../../../../src/grant/sqlite_engine"
require "../../../../src/grant/sqlite_engine/query"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/two_file_scenarios"

# The files of a directory, whose writes, cuts, syncs and deletes start to
# fail at a chosen one.
private class FailingFileSystem < Grant::SQLiteEngine::FileSystem
  @files = Grant::SQLiteEngine::FileSystem.native
  # The changes made since `#fail_at`, and the first one that fails.
  getter changes = 0_u32
  @first_failure : UInt32? = nil
  @failures_left = 0_u32
  # The `-wal` files whose sync failed after their frames were written.
  getter list_of_unsynced_logs = [] of String

  # Lets *changes* succeed, then fails the next *failures*.
  def fail_after(changes : UInt32, failures : UInt32) : Nil
    @changes = 0_u32
    @first_failure = changes
    @failures_left = failures
  end

  def work_again : Nil
    @first_failure = nil
  end

  # A sync of the file at *path*.
  def sync(path : String) : Nil
    change
  rescue error : File::Error
    @list_of_unsynced_logs << File.basename(path, ".db-wal") if path.ends_with?("-wal")
    raise error
  end

  def change : Nil
    first = @first_failure || return
    if @changes >= first && @failures_left > 0
      @failures_left -= 1
      raise File::Error.from_os_error("the injected fault", Errno::EIO, file: "injected")
    end
    @changes += 1
  end

  def open(path : String) : Grant::SQLiteEngine::DatabaseFile
    FailingFile.new(self, @files.open(path), path)
  end

  def create_journal(path : String) : Grant::SQLiteEngine::DatabaseFile
    change
    FailingFile.new(self, @files.create_journal(path), path)
  end

  def exists?(path : String) : Bool
    @files.exists?(path)
  end

  def delete(path : String) : Nil
    change
    @files.delete(path)
  end

  def open_shared_memory(path : String) : Grant::SQLiteEngine::SharedMemory
    @files.open_shared_memory(path)
  end
end

private class FailingFile < Grant::SQLiteEngine::DatabaseFile
  def initialize(@file_system : FailingFileSystem, @file : Grant::SQLiteEngine::DatabaseFile, @path : String)
  end

  def size : Int64
    @file.size
  end

  def lock_level : Grant::SQLiteEngine::LockLevel
    @file.lock_level
  end

  def reserved_elsewhere? : Bool
    @file.reserved_elsewhere?
  end

  def close : Nil
    @file.close
  end

  def read_at(offset : Int64, buffer : Bytes) : Int32
    @file.read_at(offset, buffer)
  end

  def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
    @file_system.change
    @file.write_at(offset, bytes_to_write)
  end

  def truncate(size : Int64) : Nil
    @file_system.change
    @file.truncate(size)
  end

  def lock(level : Grant::SQLiteEngine::LockLevel) : Bool
    @file.lock(level)
  end

  def unlock(level : Grant::SQLiteEngine::LockLevel) : Nil
    @file.unlock(level)
  end

  def sync : Nil
    @file_system.sync(@path)
    @file.sync
  end

  def sync(mode : Grant::SQLiteEngine::SyncMode) : Nil
    @file_system.sync(@path)
    @file.sync(mode)
  end
end

private NEW = {"main" => "11", "aux" => "12"}

# A main and an attached file of two connections in *directory*, each made in
# WAL mode or not, with an open transaction that changed both.
private class TwoFiles
  getter file_system = FailingFileSystem.new
  getter database : Grant::SQLite3::Engine::GrantEngine::Database

  def initialize(@directory : String, list_in_wal_mode : Array(String), first : String)
    engine = Grant::SQLite3::Engine::GrantEngine.new
    NEW.each_key do |name|
      _, database = engine.open(path(name))
      TwoFileScenarios.run(database, "PRAGMA journal_mode = WAL") if list_in_wal_mode.includes?(name)
      TwoFileScenarios.run(database, "CREATE TABLE t(q, filler)")
      TwoFileScenarios.run(database, "INSERT INTO t VALUES (10, zeroblob(9000))")
      database.close
    end
    @database = Grant::SQLite3::Engine::GrantEngine::Database.new(open("main"))
    @database.session.list_of_attached << {"aux", open("aux")}
    @database.session.reset_schema
    run("BEGIN")
    [first, first == "main" ? "aux" : "main"].each { |name| run("UPDATE #{name}.t SET q = #{NEW[name]}, filler = zeroblob(30000)") }
  end

  def path(name : String) : String
    File.join(@directory, "#{name}.db")
  end

  private def open(name : String) : Grant::SQLiteEngine::Database
    Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(@file_system, path(name)))
  end

  def run(sql : String) : Array(String)
    answer = TwoFileScenarios.run(@database, sql)
    answer.should start_with("101  ")
    Array(String).from_json(answer.lchop("101  "))
  end

  # What a program that opens copies of the files finds in each, as after a
  # crash: a journal left behind is rolled back.
  def stored : Hash(String, String)
    copies = File.join(@directory, "copies")
    FileUtils.rm_rf(copies)
    FileUtils.mkdir_p(copies)
    Dir.each_child(@directory) { |name| FileUtils.cp(File.join(@directory, name), copies) if name.includes?(".db") && !name.ends_with?("-shm") }
    NEW.to_h do |name, _|
      _, database = Grant::SQLite3::Engine::LibSQLite3Engine.new.open(File.join(copies, "#{name}.db"))
      rows = TwoFileScenarios.run(database, "SELECT q, (SELECT integrity_check FROM pragma_integrity_check) FROM t")
      database.close
      {name, rows}
    end
  end

  def close : Nil
    @database.close.should eq(0)
  end
end

private def stored_row(value : String) : String
  %(101  ["#{value}|ok"])
end

private def with_directory(& : String ->) : Nil
  directory = File.join(Dir.tempdir, "grant-commit-fault-#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

# Every change of a file that a COMMIT makes fails once, alone and with all
# that follow it, in both orders of files (#513). COMMIT must store both files
# or neither, or name the ones it stored.
describe "SQLite engine: a COMMIT of two files with a fault at each of its writes, syncs and deletes" do
  if SQLiteEngineReferenceLibrary.linked?
    [[] of String, ["main"], ["aux"], ["main", "aux"]].each do |list_in_wal_mode|
      {"main", "aux"}.each do |first|
        {1_u32, 2_u32, UInt32::MAX}.each do |failures|
          it "stores what it says, with #{list_in_wal_mode.empty? ? "no file" : list_in_wal_mode.join(" and ")} in WAL mode, #{first} written first and #{failures == UInt32::MAX ? "every later change" : failures} failing" do
            count = 0_u32
            partial = 0_u32
            loop do
              finished = false
              with_directory do |directory|
                files = TwoFiles.new(directory, list_in_wal_mode, first)
                files.file_system.fail_after(count, failures)
                _, commit = files.database.prepare("COMMIT")
                code = commit.step
                message = code == Grant::SQLite3::Engine::DONE_CODE ? nil : files.database.error_message
                commit.finalize_statement
                code.should eq(10) if message
                files.file_system.work_again
                expected = NEW.to_h do |name, value|
                  kept = message.nil? || message.matches?(/stored the changes to [^)]*\b#{name}\b[^)]* and rolled/)
                  {name, kept ? value : "10"}
                end
                where = "after #{count} changes: #{message.inspect}"
                # Frames whose sync failed are in the WAL. No connection reads
                # them, but a crash at that moment can bring them back, as in C.
                after_a_crash = expected.map { |name, value| {name, stored_row(files.file_system.list_of_unsynced_logs.includes?(name) ? NEW[name] : value)} }.to_h
                {where, files.stored}.should eq({where, after_a_crash})
                if message
                  partial += 1 if message.includes?("stored")
                  TwoFileScenarios.run(files.database, "COMMIT").should eq("1 cannot commit - no transaction is active []")
                end
                {where, NEW.keys.map { |name| files.run("SELECT q FROM #{name}.t") }}.should eq({where, NEW.keys.map { |name| [expected[name]] }})
                files.run("BEGIN")
                NEW.each_key { |name| files.run("UPDATE #{name}.t SET q = 13") }
                files.run("COMMIT")
                {where, files.stored.values}.should eq({where, [stored_row("13")] * 2})
                files.close
                finished = message.nil?
              end
              break if finished
              count += 1
            end
            count.should be > 5
            # Only the end of the second file comes after a file is stored.
            partial.should be > 0
          end
        end
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("a COMMIT with faults")
  end
end
