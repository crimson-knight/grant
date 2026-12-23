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
    # While this is set, the first region asked for after a read mark is taken
    # cannot be mapped, once.
    property? losing_a_region = false
    @rebuilding = false
    @mark_taken = false

    def initialize(@memory : Engine::SharedMemory)
    end

    def map_region(index : Int32, grow : Bool) : Bool
      if losing_a_region? && @mark_taken
        @losing_a_region = @mark_taken = false
        raise Engine::Error.new("could not map the wal-index file")
      end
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
      @mark_taken = true if losing_a_region?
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

# Yields a connection that has read the row 1 and reads on, another that
# has saved the row 2 since, and the wal-index of the first.
private def with_a_newer_commit(& : String, SharedOpen::C::Database, SharedOpen::C::Database, SharedOpen::InterruptedMemory, Grant::SQLiteEngine::Pager ->) : Nil
  SharedOpen.with_folder do |folder|
    path = File.join(folder, "shared.db")
    file_system = SharedOpen::InterruptedFileSystem.new
    pager = Grant::SQLiteEngine::Pager.open_read_write(file_system, path)
    reader = SharedOpen::C::GrantEngine::Database.new(Grant::SQLiteEngine::Database.new(pager, path))
    SharedOpen.answer(reader, "PRAGMA journal_mode = WAL").should eq(["wal"])
    {"CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"}.each { |sql| SharedOpen.answer(reader, sql).should be_empty }
    SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1"])
    writer = SharedOpen.connect(path)
    pager.acquire_read_lock
    SharedOpen.answer(writer, "INSERT INTO t VALUES (2)").should be_empty
    memory = file_system.memory || raise "no wal-index was opened"
    yield path, reader, writer, memory, pager
    writer.close
    reader.close
    SQLiteFileCheck.expect_sound(path, {1, 2, 3})
  end
end

describe "A write that needs a newer snapshot" do
  it "takes it and keeps the other connection's row" do
    with_a_newer_commit do |path, reader, writer, memory, pager|
      pager.begin_write
      pager.rollback
      pager.release_read_lock
      SharedOpen.answer(reader, "INSERT INTO t VALUES (3)").should be_empty
    end
  end

  it "reads everything again after the wal-index could not be mapped, and keeps the other connection's row" do
    with_a_newer_commit do |path, reader, writer, memory, pager|
      memory.losing_a_region = true
      expect_raises(Grant::SQLiteEngine::Error, "could not map the wal-index file") { pager.begin_write }
      memory.losing_a_region?.should be_false
      pager.release_read_lock
      SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2"])
      SharedOpen.answer(reader, "INSERT INTO t VALUES (3)").should be_empty
    end
  end

  it "can be tried again under the same read" do
    with_a_newer_commit do |path, reader, writer, memory, pager|
      memory.losing_a_region = true
      expect_raises(Grant::SQLiteEngine::Error, "could not map the wal-index file") { pager.begin_write }
      pager.begin_write
      pager.rollback
      pager.release_read_lock
      SharedOpen.answer(reader, "INSERT INTO t VALUES (3)").should be_empty
    end
  end

  it "keeps its own snapshot when another connection is writing" do
    with_a_newer_commit do |path, reader, writer, memory, pager|
      SharedOpen.answer(writer, "BEGIN IMMEDIATE").should be_empty
      expect_raises(Grant::SQLiteEngine::Busy, "database is locked") { pager.begin_write }
      SharedOpen.answer(writer, "INSERT INTO t VALUES (3)").should be_empty
      SharedOpen.answer(writer, "COMMIT").should be_empty
      pager.release_read_lock
      SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2", "3"])
    end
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

# A WAL database at *path* that C made, holding the row 1.
private def with_wal_database(& : String ->) : Nil
  SharedOpen.with_folder do |folder|
    path = File.join(folder, "shared.db")
    SharedOpen.read_with_c(path, ["PRAGMA journal_mode = WAL", "CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"]).should eq(["wal"])
    yield path
  end
end

# The same with a rollback journal.
private def with_journal_database(& : String ->) : Nil
  SharedOpen.with_folder do |folder|
    path = File.join(folder, "shared.db")
    SharedOpen.read_with_c(path, ["CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"])
    yield path
  end
end

# The end of the first frame of a log with 4,096-byte pages: the header of the
# log, the header of the frame, the page (fileformat2.html §4.1 and §4.2).
FIRST_FRAME_END = 32_u16 + 24_u16 + 4_096_u16

# Cuts the log at *path* one byte before the end of its first frame.
private def cut_first_frame(path : String) : Nil
  File.size(path).should be > FIRST_FRAME_END
  File.open(path, "r+b", &.truncate(FIRST_FRAME_END - 1))
end

describe Grant::SQLiteEngine::WriteAheadLog do
  describe "#begin_read" do
    it "shows a commit of another connection" do
      with_wal_database do |path|
        reader = SharedOpen.connect(path)
        writer = SharedOpen.connect(path)
        SharedOpen.answer(writer, "INSERT INTO t VALUES (2)").should be_empty
        SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2"])
        writer.close
        reader.close
        SQLiteFileCheck.expect_sound(path, {1, 2})
      end
    end

    context "at the boundary: a refused read with no commit before it" do
      it "leaves the next read the rows as they were" do
        with_wal_database do |path|
          file_system = SharedOpen::InterruptedFileSystem.new
          reader = SharedOpen.connect(path, file_system)
          writer = SharedOpen.connect(path)
          SharedOpen.answer(writer, "INSERT INTO t VALUES (2)").should be_empty
          SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2"])
          memory = file_system.memory || raise "no wal-index was opened"
          memory.refusing = true
          SharedOpen.answer(reader, "SELECT a FROM t").first.should start_with("5 ")
          memory.refusing = false
          SharedOpen.answer(reader, "SELECT a FROM t").should eq(["1", "2"])
          writer.close
          reader.close
          SQLiteFileCheck.expect_sound(path, {1, 2})
        end
      end
    end

    context "just past the boundary: a refused read that has already seen one commit" do
      it "tells the next read of it" do
        with_wal_database do |path|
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

  describe "#close" do
    it "copies the log into the database and removes both files, as the last connection" do
      with_wal_database do |path|
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
        connection.close
        File.exists?("#{path}-wal").should be_false
        File.exists?("#{path}-shm").should be_false
        SQLiteFileCheck.expect_sound(path, {1, 2})
      end
    end

    context "at the boundary: one other connection has the database open" do
      it "leaves both files to it" do
        with_wal_database do |path|
          first = SharedOpen.connect(path)
          last = SharedOpen.connect(path)
          SharedOpen.answer(first, "INSERT INTO t VALUES (2)").should be_empty
          SharedOpen.answer(last, "SELECT a FROM t").should eq(["1", "2"])
          first.close
          File.exists?("#{path}-wal").should be_true
          File.exists?("#{path}-shm").should be_true
          SharedOpen.answer(last, "INSERT INTO t VALUES (3)").should be_empty
          last.close
          File.exists?("#{path}-wal").should be_false
          SQLiteFileCheck.expect_sound(path, {1, 2, 3})
        end
      end
    end

    context "just past the boundary: a log whose first frame lacks one byte" do
      it "raises, and keeps the log for the next open" do
        with_wal_database do |path|
          connection = SharedOpen.connect(path)
          SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
          cut_first_frame("#{path}-wal")
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, "is truncated") { connection.close }
          File.exists?("#{path}-wal").should be_true
          SQLiteFileCheck.expect_sound(path, {1})
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#begin_write" do
    it "writes through the rollback journal of a database without a log" do
      with_journal_database do |path|
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
        connection.close
        SQLiteFileCheck.expect_sound(path, {1, 2})
      end
    end

    context "at the boundary: an empty log beside the database" do
      it "takes it for none, as C does" do
        with_journal_database do |path|
          File.write("#{path}-wal", "")
          connection = SharedOpen.connect(path)
          SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
          SharedOpen.answer(connection, "PRAGMA journal_mode").should eq(["delete"])
          shell = SQLiteEngineShell.new(path)
          shell.run("INSERT INTO t VALUES (3); PRAGMA journal_mode;").should eq(["delete"])
          shell.close
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 2, 3})
        end
      end
    end

    context "just past the boundary: a log of one byte that appears after the read" do
      it "refuses to write around it, before it writes anything" do
        with_journal_database do |path|
          connection = SharedOpen.connect(path)
          SharedOpen.answer(connection, "BEGIN").should be_empty
          SharedOpen.answer(connection, "SELECT a FROM t").should eq(["1"])
          before = File.read(path)
          File.write("#{path}-wal", "w")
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
  end

  describe "#leave_wal_mode" do
    it "copies the log into the database and removes it" do
      with_wal_database do |path|
        pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
        pager.leave_wal_mode
        pager.wal_mode?.should be_false
        File.exists?("#{path}-wal").should be_false
        pager.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end

    context "at the boundary: another connection has just closed" do
      it "leaves with every row in the database" do
        with_wal_database do |path|
          connection = SharedOpen.connect(path)
          other = SharedOpen.connect(path)
          SharedOpen.answer(other, "INSERT INTO t VALUES (2)").should be_empty
          other.close
          SharedOpen.answer(connection, "PRAGMA journal_mode = DELETE").should eq(["delete"])
          SharedOpen.answer(connection, "INSERT INTO t VALUES (3)").should be_empty
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 2, 3})
        end
      end
    end

    context "just past the boundary: another connection is open" do
      it "raises Busy, and both write on through the log" do
        with_wal_database do |path|
          pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
          connection = SharedOpen.connect(path)
          expect_raises(Grant::SQLiteEngine::Busy) { pager.leave_wal_mode }
          pager.wal_mode?.should be_true
          SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
          pager.close
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 2})
        end
      end

      it "reports a log whose first frame lacks one byte, and writes on without it" do
        with_wal_database do |path|
          connection = SharedOpen.connect(path)
          SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
          cut_first_frame("#{path}-wal")
          SharedOpen.answer(connection, "PRAGMA journal_mode = DELETE").first.should contain("is truncated")
          SharedOpen.answer(connection, "SELECT a FROM t").should eq(["1"])
          SharedOpen.answer(connection, "INSERT INTO t VALUES (3)").should be_empty
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 3})
        end
      end
    end
  end

  describe "#replace_contents_with" do
    it "gives a database the rows of another" do
      with_journal_database do |path|
        target = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, "#{path}.copy")
        source = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
        target.replace_contents_with(source)
        source.close
        target.close
        SQLiteFileCheck.expect_sound("#{path}.copy", {1})
      end
    end

    context "at the boundary: the first copy of a database in WAL mode" do
      it "turns the copy to WAL mode, and it writes on through its log" do
        with_wal_database do |path|
          target = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, "#{path}.copy")
          source = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
          target.wal_mode?.should be_false
          target.replace_contents_with(source)
          target.wal_mode?.should be_true
          other = SharedOpen.connect("#{path}.copy")
          SharedOpen.answer(other, "INSERT INTO t VALUES (2)").should be_empty
          other.close
          source.close
          target.close
          SQLiteFileCheck.expect_sound("#{path}.copy", {1, 2})
        end
      end
    end

    context "just past the boundary: the database itself" do
      it "raises, and the database keeps its rows" do
        with_wal_database do |path|
          pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
          expect_raises(Grant::SQLiteEngine::Error, "source and destination must be distinct") { pager.replace_contents_with(pager) }
          pager.close
          SQLiteFileCheck.expect_sound(path, {1})
        end
      end
    end
  end

  describe "#close" do
    it "rolls back an open transaction and lets go of the database" do
      with_wal_database do |path|
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "BEGIN").should be_empty
        SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
        connection.close
        shell = SQLiteEngineShell.new(path)
        shell.run("PRAGMA journal_mode = DELETE;").should eq(["delete"])
        shell.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end

    context "at the boundary: a log whose first frame is whole" do
      it "copies it into the database" do
        with_wal_database do |path|
          connection = SharedOpen.connect(path)
          SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
          File.size("#{path}-wal").should be > FIRST_FRAME_END
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 2})
        end
      end
    end

    context "just past the boundary: a log whose first frame lacks one byte" do
      it "raises, and lets go of the database all the same" do
        with_wal_database do |path|
          connection = SharedOpen.connect(path)
          SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
          cut_first_frame("#{path}-wal")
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
end

describe Grant::SQLiteEngine::FileSystem do
  describe ".holds_something?" do
    it "is true for a file with content" do
      SharedOpen.with_folder do |folder|
        path = File.join(folder, "log")
        File.write(path, "a log")
        Grant::SQLiteEngine::FileSystem.holds_something?(path).should be_true
      end
    end

    context "at the boundary: one byte" do
      it "is true" do
        SharedOpen.with_folder do |folder|
          path = File.join(folder, "log")
          File.write(path, "a")
          Grant::SQLiteEngine::FileSystem.holds_something?(path).should be_true
        end
      end
    end

    context "just past the boundary: no byte, no file, and a name no file can have" do
      it "is false for an empty file and for none, and raises for the name" do
        SharedOpen.with_folder do |folder|
          path = File.join(folder, "log")
          Grant::SQLiteEngine::FileSystem.holds_something?(path).should be_false
          File.write(path, "")
          Grant::SQLiteEngine::FileSystem.holds_something?(path).should be_false
          expect_raises(ArgumentError) { Grant::SQLiteEngine::FileSystem.holds_something?("#{path}\0") }
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe ".open" do
    it "reads a database together with its log" do
      with_wal_database do |path|
        connection = SharedOpen.connect(path)
        SharedOpen.answer(connection, "INSERT INTO t VALUES (2)").should be_empty
        File.copy(path, "#{path}.copy")
        File.copy("#{path}-wal", "#{path}.copy-wal")
        connection.close
        database = Grant::SQLiteEngine::Database.open("#{path}.copy")
        database.rows("t").map(&.values.first).should eq([1_i64, 2_i64])
        database.close
      end
    end

    context "at the boundary: a database without a log" do
      it "reads the file alone" do
        with_journal_database do |path|
          database = Grant::SQLiteEngine::Database.open(path)
          database.rows("t").map(&.values.first).should eq([1_i64])
          database.close
        end
      end
    end

    context "just past the boundary: no database" do
      it "raises, and makes no file" do
        SharedOpen.with_folder do |folder|
          path = File.join(folder, "none.db")
          expect_raises(File::NotFoundError) { Grant::SQLiteEngine::Database.open(path) }
          File.exists?(path).should be_false
        end
      end
    end
  end
end
