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

  # A new WAL gets its header synced before it gets a frame.
  WAL_HEADER_SIZE = 32

  # A sync of the file at *path*.
  def sync(path : String) : Nil
    change
  rescue error : File::Error
    @list_of_unsynced_logs << File.basename(path, ".db-wal") if path.ends_with?("-wal") && File.size(path) > WAL_HEADER_SIZE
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

{% unless flag?(:win32) %}
  # C's VFS, to put a function of the spec in the place of its `pwrite`.
  private lib LibReferenceFiles
    struct Vfs
      version : Int32
      size_of_file : Int32
      maximum_path : Int32
      next_vfs : Void*
      name : UInt8*
      data : Void*
      list_of_methods : StaticArray(Void*, 13)
      set_system_call : (Vfs*, UInt8*, Void*) -> Int32
      get_system_call : Void*
      next_system_call : Void*
    end

    fun vfs_find = sqlite3_vfs_find(name : UInt8*) : Vfs*
    fun dup(descriptor : Int32) : Int32
    fun pwrite(descriptor : Int32, data : Void*, size : LibC::SizeT, offset : LibC::OffT) : LibC::SSizeT
  end

  # Makes the sync after C's write number *n* fail: that write goes to the
  # file, and then its descriptor leads to a pipe, which cannot be synced.
  private module FailingSync
    class_property writes = 0_u32
    class_property last_write : UInt32? = nil
    class_property swapped : {Int32, Int32}? = nil

    WRITE = ->(descriptor : Int32, data : Void*, size : LibC::SizeT, offset : LibC::OffT) do
      written = LibReferenceFiles.pwrite(descriptor, data, size, offset)
      FailingSync.writes += 1
      if FailingSync.writes == FailingSync.last_write
        FailingSync.swapped = {descriptor, LibReferenceFiles.dup(descriptor)}
        ends = uninitialized StaticArray(Int32, 2)
        LibC.pipe(ends)
        LibC.dup2(ends[1], descriptor)
        ends.each { |pipe_end| LibC.close(pipe_end) }
      end
      written
    end

    # The number of writes C makes in the block. The sync after write number
    # *last_write* fails.
    def self.after(last_write : UInt32?, & : ->) : UInt32
      vfs = LibReferenceFiles.vfs_find(nil)
      self.writes, self.last_write = 0_u32, last_write
      vfs.value.set_system_call.call(vfs, "pwrite".to_unsafe, WRITE.pointer).should eq(0)
      begin
        yield
      ensure
        vfs.value.set_system_call.call(vfs, "pwrite".to_unsafe, Pointer(Void).null)
        if swapped = self.swapped
          LibC.dup2(swapped[1], swapped[0])
          LibC.close(swapped[1])
          self.swapped = nil
        end
      end
      writes
    end
  end

  # A COMMIT writes the frames to the WAL and syncs it. When only the sync
  # fails, COMMIT fails and no connection reads the frames, but they are in
  # the file. A crash at that moment leaves them for the next connection,
  # which takes them for a commit. C does the same.
  describe "SQLite engine: a COMMIT in WAL mode whose sync fails after its frames are written" do
    # What COMMIT answers, what the connection then reads, and what is read
    # from copies of the files, as after a crash.
    outcome = ->(database : Grant::SQLite3::Engine::Database, directory : String, commit : Proc(Proc(String), String)) do
      answer = commit.call(-> { TwoFileScenarios.run(database, "COMMIT") })
      read = TwoFileScenarios.run(database, "SELECT q FROM t")
      copies = File.join(directory, "copies")
      FileUtils.mkdir_p(copies)
      {"main.db", "main.db-wal"}.each { |name| FileUtils.cp(File.join(directory, name), copies) }
      _, copy = Grant::SQLite3::Engine::LibSQLite3Engine.new.open(File.join(copies, "main.db"))
      after_a_crash = TwoFileScenarios.run(copy, "SELECT q FROM t")
      copy.close
      {answer, read, after_a_crash}
    end
    prepare = ->(database : Grant::SQLite3::Engine::Database) do
      ["PRAGMA journal_mode = WAL", "CREATE TABLE t(q)", "INSERT INTO t VALUES (10)", "BEGIN", "UPDATE t SET q = 11"].each { |sql| TwoFileScenarios.run(database, sql).should start_with("101") }
    end

    if SQLiteEngineReferenceLibrary.linked?
      it "answers an error and can bring the rows back after a crash, as in C" do
        with_directory do |directory|
          count = 0_u32
          2.times do |round|
            folder = File.join(directory, round.to_s)
            FileUtils.mkdir_p(folder)
            _, database = Grant::SQLite3::Engine::LibSQLite3Engine.new.open(File.join(folder, "main.db"))
            prepare.call(database)
            answers = outcome.call(database, folder, ->(commit : Proc(String)) do
              answer = ""
              count = FailingSync.after(round == 0 ? nil : count) { answer = commit.call }
              count.should be > 0
              answer
            end)
            database.close
            # The first round counts the writes of a COMMIT that succeeds.
            answers.should eq(round == 0 ? {"101  []", %(101  ["11"]), %(101  ["11"])} : {"10 disk I/O error []", %(101  ["10"]), %(101  ["11"])})
          end
        end

        with_directory do |directory|
          file_system = FailingFileSystem.new
          path = File.join(directory, "main.db")
          database = Grant::SQLite3::Engine::GrantEngine::Database.new(Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(file_system, path), path))
          prepare.call(database)
          answers = outcome.call(database, directory, ->(commit : Proc(String)) do
            file_system.fail_after(1_u32, 1_u32)
            commit.call.tap { file_system.work_again }
          end)
          file_system.list_of_unsynced_logs.should eq(["main"])
          answers.should eq({"10 disk I/O error []", %(101  ["10"]), %(101  ["11"])})
          database.close
        end
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("a COMMIT whose sync fails")
    end
  end
{% end %}
