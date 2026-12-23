{% skip_file if flag?(:win32) %}

require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/sqlite3_shell"

# Closing a descriptor drops every POSIX lock the program holds on its file,
# so while another connection of the program has the database open, the
# descriptor of one that closes waits for the next one to open (C's
# findReusableFd). Windows gives each connection locks of its own.
private module ReusedDescriptor
  alias Engine = Grant::SQLite3::Engine

  def self.connect(path : String) : Engine::Database
    code, connection = Engine::GrantEngine.new.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end

  def self.run(connection : Engine::Database, sql : String) : Array(String)
    code, statement = connection.prepare(sql)
    raise "#{sql}: #{connection.error_message}" unless code == Engine::OK_CODE
    list_of_values = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      list_of_values << statement.column_text(0)
    end
    statement.finalize_statement
    raise "#{sql}: #{code} #{connection.error_message}" unless code == Engine::DONE_CODE
    list_of_values
  end

  # Yields the path of a new database in *journal_mode* that holds *row*,
  # and one connection that stays open on it.
  def self.with_a_kept_connection(journal_mode : String, row : Int32 = 0, & : String, Engine::Database ->) : Nil
    folder = File.tempname("grant_reused_descriptor")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    create(path, journal_mode, row)
    kept = connect(path)
    yield path, kept
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  def self.create(path : String, journal_mode : String, row : Int32) : Nil
    connection = connect(path)
    run(connection, "PRAGMA journal_mode = #{journal_mode}")
    run(connection, "CREATE TABLE t(a)")
    run(connection, "CREATE INDEX i ON t(a)")
    run(connection, "INSERT INTO t VALUES (#{row})")
    connection.close
  end

  def self.open_descriptor_count : Int32
    Dir.children("/dev/fd").size
  end
end

describe Grant::SQLiteEngine::FileByteSource do
  describe ".new" do
    it "opens the file a link leads to, by the name the connections use" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        File.symlink(path, "#{path}.link")
        Grant::SQLiteEngine::FileByteSource.new("#{path}.link").close
        before = ReusedDescriptor.open_descriptor_count
        source = Grant::SQLiteEngine::FileByteSource.new(path)
        ReusedDescriptor.open_descriptor_count.should eq(before)
        source.size.should eq(File.size(path))
        source.close
        kept.close
      end
    end

    context "at the boundary: an empty file" do
      it "has no byte to read" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          File.write("#{path}.empty", "")
          source = Grant::SQLiteEngine::FileByteSource.new("#{path}.empty")
          source.size.should eq(0)
          source.read_at(0_i64, Bytes.new(1)).should eq(0)
          source.close
          kept.close
        end
      end
    end

    context "just past the boundary: no file" do
      it "raises and makes none" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          expect_raises(File::NotFoundError) { Grant::SQLiteEngine::FileByteSource.new("#{path}.missing") }
          File.exists?("#{path}.missing").should be_false
          kept.close
        end
      end
    end
  end

  describe "#read_at" do
    it "reads from the place it is given" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        source = Grant::SQLiteEngine::FileByteSource.new(path)
        magic = Bytes.new(6)
        source.read_at(0_i64, magic).should eq(6)
        String.new(magic).should eq("SQLite")
        source.close
        kept.close
      end
    end

    context "at the boundary: the last byte of the file" do
      it "gives what there is" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.read_at(source.size - 1, Bytes.new(6)).should eq(1)
          source.read_at(source.size, Bytes.new(6)).should eq(0)
          source.close
          kept.close
        end
      end
    end

    context "just past the boundary: a source that is closed" do
      it "raises, also while another source reads the same file" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          other = Grant::SQLiteEngine::FileByteSource.new(path)
          expect_raises(IO::Error, "Closed stream") { source.read_at(0_i64, Bytes.new(16)) }
          other.close
          kept.close
        end
      end
    end
  end

  describe "#close" do
    it "leaves the file to the next source while a connection has it open" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        Grant::SQLiteEngine::FileByteSource.new(path).close
        before = ReusedDescriptor.open_descriptor_count
        10.times { Grant::SQLiteEngine::FileByteSource.new(path).close }
        ReusedDescriptor.open_descriptor_count.should eq(before)
        kept.close
      end
    end

    context "at the boundary: closed twice" do
      it "does nothing the second time" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          other = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          other.read_at(0_i64, Bytes.new(6)).should eq(6)
          other.close
          kept.close
        end
      end
    end

    context "just past the boundary: the last connection has closed" do
      it "has closed the file, so a read raises" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          before = ReusedDescriptor.open_descriptor_count
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          kept.close
          ReusedDescriptor.open_descriptor_count.should eq(before - 1)
          expect_raises(IO::Error, "Closed stream") { source.read_at(0_i64, Bytes.new(16)) }
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::PosixFile do
  describe "#close" do
    context "at the boundary: one connection of the program still has the file" do
      it "leaves that one's lock in place for other programs" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          code, reading = kept.prepare("SELECT a FROM t")
          code.should eq(0)
          reading.step.should eq(100)
          ReusedDescriptor.connect(path).close
          shell = SQLiteEngineShell.new(path)
          shell.run("PRAGMA busy_timeout = 0; INSERT INTO t VALUES (1);").join('\n').should contain("database is locked")
          reading.finalize_statement
          shell.run("INSERT INTO t VALUES (2);").should be_empty
          shell.close
          kept.close
          SQLiteFileCheck.expect_sound(path, {0, 2})
        end
      end
    end

    context "just past the boundary: the last connection of the program" do
      it "closes every descriptor, and the closed file raises" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          kept.close
          before = ReusedDescriptor.open_descriptor_count
          first = Grant::SQLiteEngine::PosixFile.new(path)
          first.lock(Grant::SQLiteEngine::LockLevel::Shared).should be_true
          second = Grant::SQLiteEngine::PosixFile.new(path)
          second.lock(Grant::SQLiteEngine::LockLevel::Shared).should be_true
          first.close
          ReusedDescriptor.open_descriptor_count.should eq(before + 2)
          second.close
          ReusedDescriptor.open_descriptor_count.should eq(before)
          expect_raises(IO::Error, "Error reading the size") { second.size }
        end
      end
    end

    {"DELETE", "WAL"}.each do |journal_mode|
      it "leaves a descriptor another connection saves rows through, beside one that reads and writes, in #{journal_mode} mode" do
        ReusedDescriptor.with_a_kept_connection(journal_mode) do |path, kept|
          ReusedDescriptor.connect(path).close
          (1..20).each do |round|
            code, reading = kept.prepare("SELECT a FROM t ORDER BY a")
            code.should eq(0)
            reading.step.should eq(100)
            other = ReusedDescriptor.connect(path)
            ReusedDescriptor.run(other, "SELECT count(*) FROM t").should eq([(2 * round - 1).to_s])
            other.close
            # The kept connection reads on, and its lock is still there.
            (2 * round - 2).times { reading.step.should eq(100) }
            reading.step.should eq(101)
            reading.finalize_statement
            other = ReusedDescriptor.connect(path)
            ReusedDescriptor.run(other, "INSERT INTO t VALUES (#{2 * round - 1})")
            ReusedDescriptor.run(kept, "SELECT count(*) FROM t").should eq([(2 * round).to_s])
            other.close
            ReusedDescriptor.run(kept, "INSERT INTO t VALUES (#{2 * round})")
          end
          kept.close
          SQLiteFileCheck.expect_sound(path, 0..40)
        end
      end

      it "holds no more descriptors after 2,000 connections beside one that stays, in #{journal_mode} mode" do
        ReusedDescriptor.with_a_kept_connection(journal_mode) do |path, kept|
          ReusedDescriptor.run(kept, "SELECT count(*) FROM t").should eq(["1"])
          open_count = 0
          2_000.times do |round|
            other = ReusedDescriptor.connect(path)
            ReusedDescriptor.run(other, "SELECT count(*) FROM t").should eq(["1"])
            other.close
            open_count = ReusedDescriptor.open_descriptor_count if round == 0
          end
          ReusedDescriptor.open_descriptor_count.should eq(open_count)
          kept.close
          SQLiteFileCheck.expect_sound(path, {0})
        end
      end
    end

    it "leaves no descriptor to a connection that opens another file put at the same path" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        ReusedDescriptor.run(kept, "SELECT a FROM t").should eq(["0"])
        ReusedDescriptor.connect(path).close
        replacement = "#{path}.new"
        ReusedDescriptor.create(replacement, "DELETE", row: 7)
        File.rename(replacement, path)
        other = ReusedDescriptor.connect(path)
        ReusedDescriptor.run(other, "SELECT a FROM t").should eq(["7"])
        ReusedDescriptor.run(other, "INSERT INTO t VALUES (8)")
        # The kept connection still has the file it opened.
        ReusedDescriptor.run(kept, "SELECT a FROM t").should eq(["0"])
        kept.close
        other.close
        SQLiteFileCheck.expect_sound(path, {7, 8})
      end
    end
  end
end

describe Grant::SQLiteEngine::ProcessLockTable::FileLocks do
  describe "#release" do
    it "keeps the descriptor while another connection has the file" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        locks = Grant::SQLiteEngine::ProcessLockTable::FileLocks.new
        first, second = Grant::SQLiteEngine::PosixFile.new(path), Grant::SQLiteEngine::PosixFile.new(path)
        locks.set(first, Grant::SQLiteEngine::LockLevel::None)
        locks.set(second, Grant::SQLiteEngine::LockLevel::None)
        descriptor = Grant::SQLiteEngine::PosixDescriptor.open(path)
        locks.release(first, descriptor)
        Grant::SQLiteEngine::PosixDescriptor.size(descriptor, path).should eq(File.size(path))
        locks.take_unused(path).should eq(descriptor)
        locks.release(second, descriptor)
        {first, second, kept}.each(&.close)
      end
    end

    context "at the boundary: the last connection but one" do
      it "closes nothing yet" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          before = ReusedDescriptor.open_descriptor_count
          other = ReusedDescriptor.connect(path)
          other.close
          ReusedDescriptor.open_descriptor_count.should eq(before + 1)
          kept.close
          ReusedDescriptor.open_descriptor_count.should eq(before - 1)
        end
      end
    end

    context "just past the boundary: the last connection" do
      it "closes the descriptor, which then raises" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          locks = Grant::SQLiteEngine::ProcessLockTable::FileLocks.new
          file = Grant::SQLiteEngine::PosixFile.new(path)
          locks.set(file, Grant::SQLiteEngine::LockLevel::None)
          descriptor = Grant::SQLiteEngine::PosixDescriptor.open(path)
          locks.release(file, descriptor)
          expect_raises(IO::Error, "Error reading the size") { Grant::SQLiteEngine::PosixDescriptor.size(descriptor, path) }
          locks.take_unused(path).should be_nil
          file.close
          kept.close
        end
      end
    end
  end

  describe "#close_with_the_last" do
    it "keeps a file opened for reading while a connection has it" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        source = Grant::SQLiteEngine::FileByteSource.new(path)
        before = ReusedDescriptor.open_descriptor_count
        source.close
        ReusedDescriptor.open_descriptor_count.should eq(before)
        kept.close
        ReusedDescriptor.open_descriptor_count.should eq(before - 2)
      end
    end

    context "at the boundary: no connection has it" do
      it "closes it at once" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          kept.close
          before = ReusedDescriptor.open_descriptor_count
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          source.close
          ReusedDescriptor.open_descriptor_count.should eq(before)
        end
      end
    end

    context "just past the boundary: a file that is closed" do
      it "raises when it is read" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          kept.close
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          expect_raises(IO::Error, "Closed stream") { source.read_at(0_i64, Bytes.new(16)) }
        end
      end
    end
  end

  describe "#take_waiting_file" do
    it "serves 2,000 readers beside a connection with one descriptor, each from the start and to the present end" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        Grant::SQLiteEngine::Database.open(path).close
        before = ReusedDescriptor.open_descriptor_count
        2_000.times do |number|
          if number % 500 == 0
            ReusedDescriptor.run(kept, "INSERT INTO t WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 500) SELECT x + #{number} FROM n")
          end
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.size.should eq(File.size(path))
          magic = Bytes.new(15)
          source.read_at(0_i64, magic).should eq(15)
          String.new(magic).should eq("SQLite format 3")
          source.read_at(source.size - 1, magic).should eq(1)
          source.close
        end
        ReusedDescriptor.open_descriptor_count.should eq(before)
        kept.close
        ReusedDescriptor.open_descriptor_count.should eq(before - 2)
        SQLiteFileCheck.expect_sound(path, 0..2_000)
      end
    end

    it "keeps the connection's locks and its descriptors when a program restores from a file it may only read" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        File.chmod(path, 0o444)
        copy = ReusedDescriptor.connect(":memory:")
        copy.restore_from_file(path).should eq(0)
        before = ReusedDescriptor.open_descriptor_count
        ReusedDescriptor.run(kept, "BEGIN IMMEDIATE")
        100.times { copy.restore_from_file(path).should eq(0) }
        ReusedDescriptor.open_descriptor_count.should eq(before)
        ReusedDescriptor.run(copy, "SELECT count(*) FROM t").should eq(["1"])
        File.chmod(path, 0o644)
        shell = SQLiteEngineShell.new(path)
        SQLiteEngineShell.busy?(shell.run("INSERT INTO t VALUES (9);")).should be_true
        ReusedDescriptor.run(kept, "ROLLBACK")
        shell.run("INSERT INTO t VALUES (1);").should be_empty
        shell.close
        copy.close
        kept.close
        SQLiteFileCheck.expect_sound(path, {0, 1})
      end
    end

    context "at the boundary: two readers at once, and one closed twice" do
      it "gives the file to one of them only" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          first = Grant::SQLiteEngine::FileByteSource.new(path)
          first.close
          first.close
          second, third = Grant::SQLiteEngine::FileByteSource.new(path), Grant::SQLiteEngine::FileByteSource.new(path)
          first.close
          Grant::SQLiteEngine::ProcessLockTable.for(File.realpath(path)).take_waiting_file(path).should be_nil
          byte = Bytes.new(1)
          {second, third}.each { |source| source.read_at(0_i64, byte).should eq(1) }
          {second, third}.each(&.close)
          kept.close
        end
      end
    end

    context "just past the boundary: another file under the same name, and a source that is closed" do
      it "gives none, and the closed one raises" do
        ReusedDescriptor.with_a_kept_connection("DELETE", row: 5) do |path, kept|
          source = Grant::SQLiteEngine::FileByteSource.new(path)
          source.close
          File.rename(path, "#{path}.moved")
          File.write(path, "another file")
          other = Grant::SQLiteEngine::FileByteSource.new(path)
          other.size.should eq(12)
          other.close
          expect_raises(IO::Error, "Closed stream") { source.read_at(0_i64, Bytes.new(16)) }
          kept.close
        end
      end
    end
  end

  describe "#take_unused" do
    it "gives each descriptor to one connection only" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        locks = Grant::SQLiteEngine::ProcessLockTable::FileLocks.new
        holder, file = Grant::SQLiteEngine::PosixFile.new(path), Grant::SQLiteEngine::PosixFile.new(path)
        locks.set(holder, Grant::SQLiteEngine::LockLevel::None)
        descriptor = Grant::SQLiteEngine::PosixDescriptor.open(path)
        locks.release(file, descriptor)
        locks.take_unused(path).should eq(descriptor)
        locks.take_unused(path).should be_nil
        locks.release(holder, descriptor)
        {holder, file, kept}.each(&.close)
      end
    end

    context "at the boundary: the same file under a new name" do
      it "gives its descriptor" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          locks = Grant::SQLiteEngine::ProcessLockTable::FileLocks.new
          holder, file = Grant::SQLiteEngine::PosixFile.new(path), Grant::SQLiteEngine::PosixFile.new(path)
          locks.set(holder, Grant::SQLiteEngine::LockLevel::None)
          descriptor = Grant::SQLiteEngine::PosixDescriptor.open(path)
          locks.release(file, descriptor)
          File.rename(path, "#{path}.moved")
          locks.take_unused(path).should be_nil
          locks.take_unused("#{path}.moved").should eq(descriptor)
          locks.release(holder, descriptor)
          {holder, file, kept}.each(&.close)
        end
      end
    end

    context "just past the boundary: another file under the same name, and a descriptor closed since" do
      it "gives none" do
        ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
          locks = Grant::SQLiteEngine::ProcessLockTable::FileLocks.new
          holder, file = Grant::SQLiteEngine::PosixFile.new(path), Grant::SQLiteEngine::PosixFile.new(path)
          locks.set(holder, Grant::SQLiteEngine::LockLevel::None)
          descriptor = Grant::SQLiteEngine::PosixDescriptor.open(path)
          locks.release(file, descriptor)
          File.rename(path, "#{path}.moved")
          File.write(path, "another file")
          locks.take_unused(path).should be_nil
          locks.release(holder, descriptor)
          locks.take_unused("#{path}.moved").should be_nil
          expect_raises(IO::Error, "Error reading the size") { Grant::SQLiteEngine::PosixDescriptor.size(descriptor, path) }
          {holder, file, kept}.each(&.close)
        end
      end
    end
  end
end
