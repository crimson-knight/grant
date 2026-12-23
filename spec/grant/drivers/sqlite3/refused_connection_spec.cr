require "../../../spec_helper"
require "../../../support/sqlite_engine/file_check"

# A connection whose URL cannot be carried out is refused with
# `DB::ConnectionRefused`. The app never gets it, so nobody else can close
# what it had open.
private module RefusedConnection
  # Yields the path of a WAL database with one connection open on it, on
  # *engine*.
  def self.with_a_held_database(engine : Symbol, & : String, DB::Connection ->) : Nil
    before = Grant.settings.sqlite_engine
    folder = File.tempname("grant_refused_connection")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    Grant.settings.sqlite_engine = engine
    holder = DB.connect("sqlite3:#{path}?journal_mode=wal")
    begin
      holder.exec "CREATE TABLE t(a)"
      holder.exec "CREATE INDEX i ON t(a)"
      holder.exec "INSERT INTO t VALUES (1)"
      yield path, holder
    ensure
      holder.close
    end
    SQLiteFileCheck.expect_sound(path, {1, 2})
  ensure
    Grant.settings.sqlite_engine = before if before
    FileUtils.rm_rf(folder) if folder
  end

  def self.open_descriptor_count : Int32
    Dir.children("/dev/fd").size
  end

  # Yields the path of a database with a rollback journal in a folder that
  # takes no new file, and with it a proc that lets the folder take them again.
  # An empty file lies beside it, with ".empty" after the same name.
  def self.with_a_folder_that_takes_no_file(engine : Symbol, & : String, Proc(Nil) ->) : Nil
    before = Grant.settings.sqlite_engine
    folder = File.tempname("grant_refused_by_the_folder")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    Grant.settings.sqlite_engine = engine
    first = DB.connect("sqlite3:#{path}?journal_mode=delete")
    first.exec "CREATE TABLE t(a)"
    first.exec "CREATE INDEX i ON t(a)"
    first.exec "INSERT INTO t VALUES (1)"
    first.close
    File.write("#{path}.empty", "")
    File.chmod(folder, 0o555)
    yield path, -> { File.chmod(folder, 0o755) }
  ensure
    Grant.settings.sqlite_engine = before if before
    if folder
      File.chmod(folder, 0o755)
      FileUtils.rm_rf(folder)
    end
  end
end

{% unless flag?(:win32) %}
  # A journal the system refuses to write, as a full disk does.
  private class JournalWithoutRoom < Grant::SQLiteEngine::PosixJournalFile
    def initialize(path : String, @error_number : Errno)
      super(path)
    end

    def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
      raise IO::Error.from_os_error("Error writing", @error_number)
    end
  end

  private class FileSystemWithoutRoom < Grant::SQLiteEngine::PosixFileSystem
    def initialize(@error_number : Errno)
      super()
    end

    def create_journal(path : String) : Grant::SQLiteEngine::DatabaseFile
      JournalWithoutRoom.new(path, @error_number)
    end
  end
{% end %}

{% unless flag?(:win32) %}
  describe Grant::SQLite3::Engine::GrantEngine::Database do
    describe "#exec" do
      it "gives C's code for a journal without room, and closes afterward" do
        RefusedConnection.with_a_held_database(:grant) do |path, holder|
          holder.exec "PRAGMA journal_mode=delete"
          {Errno::ENOSPC => {13, "database or disk is full"}, Errno::EIO => {10, "disk I/O error"}}.each do |error_number, (code, message)|
            20.times do
              file_system = FileSystemWithoutRoom.new(error_number)
              database = Grant::SQLite3::Engine::GrantEngine::Database.new(Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(file_system, path), path))
              database.exec("PRAGMA journal_mode=wal").should eq(code)
              database.error_message.should eq(message)
              database.exec("INSERT INTO t VALUES (3)").should eq(code)
              database.close.should eq(0)
            end
          end
          holder.exec "PRAGMA journal_mode=wal" # Needs the file for itself.
          holder.exec "INSERT INTO t VALUES (2)"
        end
      end
    end

    describe "#exec on a new file" do
      it "lets go of the file when its first page cannot be written" do
        RefusedConnection.with_a_held_database(:grant) do |path, holder|
          holder.exec "INSERT INTO t VALUES (2)"
          empty = "#{path}.empty"
          database = Grant::SQLite3::Engine::GrantEngine::Database.new(Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(FileSystemWithoutRoom.new(Errno::ENOSPC), empty), empty))
          3.times do
            database.exec("CREATE TABLE t(a)").should eq(13)
            database.error_message.should eq("database or disk is full")
          end
          other = DB.connect("sqlite3:#{empty}?journal_mode=delete")
          other.exec "CREATE TABLE t(a)"
          other.exec "INSERT INTO t VALUES (1)"
          other.close
          database.close.should eq(0)
        end
      end
    end

    describe "#close_unfinished" do
      it "closes a database that has a statement open" do
        RefusedConnection.with_a_held_database(:grant) do |path, holder|
          open_count = 0
          20.times do |round|
            _, database = Grant::SQLite3::Engine::GrantEngine.new.open(path)
            _, statement = database.prepare("SELECT a FROM t")
            statement.step.should eq(100)
            database.close.should eq(5)
            database.close_unfinished
            open_count = RefusedConnection.open_descriptor_count if round == 0
          end
          RefusedConnection.open_descriptor_count.should eq(open_count)
          holder.scalar("PRAGMA journal_mode=delete").should eq("delete")
          holder.exec "INSERT INTO t VALUES (2)"
        end
      end
    end
  end
{% end %}

describe "A refused SQLite connection" do
  {:grant, :libsqlite3}.each do |engine|
    it "keeps no lock, so the next one opens once the other connection has closed, on #{engine}" do
      RefusedConnection.with_a_held_database(engine) do |path, holder|
        50.times do
          expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{path}?journal_mode=delete") }
        end
        holder.close
        connection = DB.connect("sqlite3:#{path}?journal_mode=delete")
        connection.scalar("PRAGMA journal_mode").should eq("delete")
        connection.exec "INSERT INTO t VALUES (2)"
        connection.close
      end
    end

    it "says why, on #{engine}" do
      RefusedConnection.with_a_held_database(engine) do |path, holder|
        holder.exec "INSERT INTO t VALUES (2)"
        error = expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{path}?journal_mode=delete") }
        error.cause.try(&.message).should eq("database is locked")
      end
    end

    {% unless flag?(:win32) %}
      it "lets go of a file whose folder takes no journal, on #{engine}" do
        pending!("root writes into every folder") if LibC.getuid == 0
        RefusedConnection.with_a_folder_that_takes_no_file(engine) do |path, let_it_take_files|
          open_count = 0
          50.times do |round|
            {path, "#{path}.empty"}.each do |file|
              error = expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{file}?journal_mode=wal") }
              error.cause.try(&.message).should eq("attempt to write a readonly database")
            end
            open_count = RefusedConnection.open_descriptor_count if round == 0
          end
          RefusedConnection.open_descriptor_count.should eq(open_count)
          let_it_take_files.call
          connection = DB.connect("sqlite3:#{path}?journal_mode=wal")
          connection.scalar("PRAGMA journal_mode").should eq("wal")
          connection.exec "INSERT INTO t VALUES (2)"
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 2})
          connection = DB.connect("sqlite3:#{path}.empty?journal_mode=wal")
          connection.exec "CREATE TABLE t(a)"
          connection.close
        end
      end

      it "keeps no descriptor, on #{engine}" do
        RefusedConnection.with_a_held_database(engine) do |path, holder|
          holder.exec "INSERT INTO t VALUES (2)"
          open_count = 0
          20.times do |round|
            expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{path}?journal_mode=delete") }
            expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{File.dirname(path)}") }
            open_count = RefusedConnection.open_descriptor_count if round == 1
          end
          RefusedConnection.open_descriptor_count.should eq(open_count)
        end
      end

      it "leaves as many descriptors as connections when others open and close beside one that stays, on #{engine}" do
        RefusedConnection.with_a_held_database(engine) do |path, holder|
          holder.exec "INSERT INTO t VALUES (2)"
          open_count = 0
          20.times do |round|
            connection = DB.connect("sqlite3:#{path}")
            connection.scalar("SELECT count(*) FROM t").should eq(2)
            connection.close
            open_count = RefusedConnection.open_descriptor_count if round == 1
          end
          RefusedConnection.open_descriptor_count.should eq(open_count)
        end
      end
    {% end %}
  end
end
