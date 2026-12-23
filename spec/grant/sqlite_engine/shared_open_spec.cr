require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/sqlite3_shell"

# Answers for the file at `not_seen_path` as it was before another connection
# made it, which is what a connection knows that looked for it just before.
class File
  class_property not_seen_path : String? = nil

  def self.exists?(path : Path | String) : Bool
    path.to_s != @@not_seen_path && !info?(path).nil?
  end
end

private module SharedOpen
  alias Engine = Grant::SQLiteEngine
  alias C = Grant::SQLite3::Engine

  # The wal-index of one connection. While `refusing?` is set, a try for a read
  # mark fails and then finds another connection rebuilding the index.
  class InterruptedMemory < Engine::SharedMemory
    property? refusing = false
    @rebuilding = false

    def initialize(@memory : Engine::SharedMemory)
    end

    def map_region(index : Int32, grow : Bool) : Bool
      @memory.map_region(index, grow)
    end

    def mapped_region_count : Int32
      @memory.mapped_region_count
    end

    def region_address(index : Int32) : UInt8*
      @memory.region_address(index)
    end

    def read_u32(offset : Int32) : UInt32
      @memory.read_u32(offset)
    end

    def write_u32(offset : Int32, value : UInt32) : Nil
      @memory.write_u32(offset, value)
    end

    def read_u16(offset : Int32) : UInt16
      @memory.read_u16(offset)
    end

    def write_u16(offset : Int32, value : UInt16) : Nil
      @memory.write_u16(offset, value)
    end

    def write_bytes(offset : Int32, bytes : Bytes) : Nil
      @memory.write_bytes(offset, bytes)
    end

    def zero(offset : Int32, count : Int32) : Nil
      @memory.zero(offset, count)
    end

    def unlock(slot : Int32, count : Int32 = 1) : Nil
      @memory.unlock(slot, count)
    end

    def close(delete : Bool) : Nil
      @memory.close(delete)
    end

    def read_into(offset : Int32, buffer : Bytes) : Nil
      @memory.read_into(offset, buffer)
      buffer.fill(0_u8) if @rebuilding && refusing?
    end

    def lock_shared(slot : Int32) : Bool
      return @memory.lock_shared(slot) unless refusing?
      @rebuilding = true
      false
    end

    def lock_exclusive(slot : Int32, count : Int32 = 1) : Bool
      return false if @rebuilding && refusing?
      @memory.lock_exclusive(slot, count)
    end
  end

  class InterruptedFileSystem < Engine::FileSystem
    getter memory : InterruptedMemory?
    @native : Engine::FileSystem = Engine::FileSystem.native

    def open(path : String) : Engine::DatabaseFile
      @native.open(path)
    end

    def exists?(path : String) : Bool
      @native.exists?(path)
    end

    def delete(path : String) : Nil
      @native.delete(path)
    end

    def open_shared_memory(path : String) : Engine::SharedMemory
      @memory = InterruptedMemory.new(@native.open_shared_memory(path))
    end
  end

  def self.with_folder(& : String ->) : Nil
    folder = File.tempname("grant_shared_open")
    Dir.mkdir(folder)
    yield File.realpath(folder)
  ensure
    File.not_seen_path = nil
    FileUtils.rm_rf(folder) if folder
  end

  # A connection as a Grant app's driver has it.
  def self.connect(path : String, file_system : Engine::FileSystem = Engine::FileSystem.native) : C::Database
    C::GrantEngine::Database.new(Engine::Database.new(Engine::Pager.open_read_write(file_system, path), path))
  end

  # The first column of each row of *sql*, or its result code and error.
  def self.answer(connection : C::Database, sql : String) : Array(String)
    code, statement = connection.prepare(sql)
    list_of_values = [] of String
    if code == C::OK_CODE
      while (code = statement.step) == C::ROW_CODE
        list_of_values << statement.column_text(0)
      end
    end
    message = code == C::DONE_CODE ? nil : "#{code} #{connection.error_message}"
    statement.finalize_statement
    message ? [message] : list_of_values
  end

  # The same for each statement, read by C SQLite.
  def self.read_with_c(path : String, list_of_statements : Array(String)) : Array(String)
    code, connection = C::LibSQLite3Engine.new.open(path)
    raise "open failed (#{code})" unless code == C::OK_CODE
    answers = list_of_statements.flat_map { |sql| answer(connection, sql) }
    connection.close
    answers
  end
end

describe "Opening a file that another connection has just made" do
  it "keeps the commits in its -wal file" do
    SharedOpen.with_folder do |folder|
      path = File.join(folder, "shared.db")
      SharedOpen.read_with_c(path, ["PRAGMA journal_mode = WAL", "CREATE TABLE t(a)", "CREATE INDEX i ON t(a)"]).should eq(["wal"])
      first = SharedOpen.connect(path)
      SharedOpen.answer(first, "INSERT INTO t VALUES ('saved first')").should be_empty
      File.not_seen_path = "#{path}-wal"
      second = SharedOpen.connect(path)
      File.not_seen_path = nil
      SharedOpen.answer(second, "INSERT INTO t VALUES ('saved second')").should be_empty
      second.close
      first.close
      SQLiteFileCheck.expect_sound(path, {"saved first", "saved second"})
    end
  end

  it "keeps a new database" do
    SharedOpen.with_folder do |folder|
      path = File.join(folder, "new.db")
      first = SharedOpen.connect(path)
      SharedOpen.answer(first, "CREATE TABLE t(a)").should be_empty
      SharedOpen.answer(first, "CREATE INDEX i ON t(a)").should be_empty
      SharedOpen.answer(first, "INSERT INTO t VALUES ('saved first')").should be_empty
      File.not_seen_path = path
      second = SharedOpen.connect(path)
      File.not_seen_path = nil
      SharedOpen.answer(second, "SELECT a FROM t").should eq(["saved first"])
      second.close
      first.close
      SQLiteFileCheck.expect_sound(path, {"saved first"})
    end
  end
end

describe Grant::SQLiteEngine::WriteAheadLog do
  describe "#begin_read" do
    it "tells the next read of a change that a refused one had already seen" do
      SharedOpen.with_folder do |folder|
        path = File.join(folder, "shared.db")
        SharedOpen.read_with_c(path, ["PRAGMA journal_mode = WAL", "CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"]).should eq(["wal"])
        file_system = SharedOpen::InterruptedFileSystem.new
        reader = SharedOpen.connect(path, file_system)
        writer = SharedOpen.connect(path)
        SharedOpen.answer(writer, "INSERT INTO t VALUES (2)").should be_empty
        SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2"])
        SharedOpen.answer(writer, "INSERT INTO t VALUES (3)").should be_empty
        memory = file_system.memory || raise "no wal-index was opened"
        memory.refusing = true
        SharedOpen.answer(reader, "SELECT a FROM t").first.should start_with("5 ")
        memory.refusing = false
        SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2", "3"])
        writer.close
        reader.close
        SQLiteFileCheck.expect_sound(path, {1, 2, 3})
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#begin_write" do
    it "takes an empty log beside a rollback-journal database for none, as C does" do
      SharedOpen.with_folder do |folder|
        path = File.join(folder, "shared.db")
        SharedOpen.read_with_c(path, ["CREATE TABLE t(a)", "CREATE INDEX i ON t(a)"])
        File.write("#{path}-wal", "")
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "INSERT INTO t VALUES (1)").should be_empty
        SharedOpen.answer(connection, "PRAGMA journal_mode").should eq(["delete"])
        shell = SQLiteEngineShell.new(path)
        shell.run("INSERT INTO t VALUES (2); PRAGMA journal_mode;").should eq(["delete"])
        shell.close
        connection.close
        SQLiteFileCheck.expect_sound(path, {1, 2})
      end
    end

    it "refuses to write around a log that appears beside the database, before it writes anything" do
      SharedOpen.with_folder do |folder|
        path = File.join(folder, "shared.db")
        SharedOpen.read_with_c(path, ["CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"])
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "BEGIN").should be_empty
        SharedOpen.answer(connection, "SELECT a FROM t").should eq(["1"])
        before = File.read(path)
        File.write("#{path}-wal", "a log")
        SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").first.should start_with("1 refused to write around the write-ahead log")
        File.read(path).should eq(before)
        File.exists?("#{path}-journal").should be_false
        File.delete("#{path}-wal")
        SharedOpen.answer(connection, "ROLLBACK").should be_empty
        SharedOpen.answer(connection, "INSERT INTO t VALUES (3)").should be_empty
        connection.close
        SQLiteFileCheck.expect_sound(path, {1, 3})
      end
    end
  end

  describe "#close" do
    it "lets go of the database when the closing checkpoint raises" do
      SharedOpen.with_folder do |folder|
        path = File.join(folder, "shared.db")
        SharedOpen.read_with_c(path, ["PRAGMA journal_mode = WAL", "CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"]).should eq(["wal"])
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
        File.open("#{path}-wal", "r+b", &.truncate(100))
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, "is truncated") { connection.close }
        # Leaving WAL mode needs the lock no other connection may share.
        shell = SQLiteEngineShell.new(path)
        shell.run("PRAGMA journal_mode = DELETE;").should eq(["delete"])
        shell.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end
  end
end
