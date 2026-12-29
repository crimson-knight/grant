require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/watched_file_system"

# Leaves the pager as a reload that never finished would: it counts no page.
class Grant::SQLiteEngine::Pager
  def count_no_page(@pages_unknown : Bool) : Nil
    @cache.clear
    @page_count = 0_u32
    @header = nil
  end
end

private module FailedStorage
  alias Engine = Grant::SQLiteEngine
  alias C = Grant::SQLite3::Engine
  alias Call = WatchedFileSystem::Call

  # Yields a connection through watched files, its pager, and another
  # connection, on one database in *journal_mode* that holds the row 1.
  def self.with_two_connections(journal_mode : String, & : String, C::Database, Engine::Pager, C::Database, WatchedFileSystem ->) : Nil
    folder = File.tempname("grant_failed_storage")
    Dir.mkdir(folder)
    path = File.join(File.realpath(folder), "app.db")
    file_system = WatchedFileSystem.new
    pager = Engine::Pager.open_read_write(file_system, path)
    connection = C::GrantEngine::Database.new(Engine::Database.new(pager, path))
    {"PRAGMA journal_mode = #{journal_mode}", "CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"}.each { |sql| run(connection, sql) }
    _, other = C::GrantEngine.new.open(path)
    yield path, connection, pager, other, file_system
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  # The first column of each row of *sql*; raises with the code of an error.
  def self.run(connection : C::Database, sql : String) : Array(String)
    code, statement = connection.prepare(sql)
    list_of_values = [] of String
    if code == C::OK_CODE
      while (code = statement.step) == C::ROW_CODE
        list_of_values << statement.column_text(0)
      end
    end
    message = connection.error_message
    statement.finalize_statement
    raise "#{sql}: #{code} #{message}" unless code == C::DONE_CODE
    list_of_values
  end
end

describe "A write when page 1 cannot be read after another connection's commit" do
  it "keeps the whole database for the rest of the transaction" do
    FailedStorage.with_two_connections("WAL") do |path, connection, pager, other, file_system|
      FailedStorage.run(connection, "BEGIN")
      pager.acquire_read_lock
      FailedStorage.run(other, "INSERT INTO t VALUES (2)")
      failures = 0_u8
      file_system.watcher = WatchedFileSystem::Watcher.new do |call, _|
        if call.read? && failures == 0
          failures += 1
          raise IO::Error.from_os_error("Error reading", Errno::EIO)
        end
      end
      expect_raises(IO::Error) { pager.begin_write }
      failures.should eq(1)
      FailedStorage.run(connection, "CREATE TABLE IF NOT EXISTS u(b)")
      FailedStorage.run(connection, "COMMIT")
      pager.release_read_lock
      FailedStorage.run(connection, "SELECT a FROM t").should eq(["1", "2"])
      FailedStorage.run(other, "INSERT INTO t VALUES (3)")
      FailedStorage.run(connection, "SELECT name FROM sqlite_schema ORDER BY name").should eq(["i", "t", "u"])
      other.close
      connection.close
      SQLiteFileCheck.expect_sound(path, {1, 2, 3})
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#begin_write" do
    it "makes the first page of an empty database" do
      FailedStorage.with_two_connections("DELETE") do |path, connection, _, other, _|
        pager = Grant::SQLiteEngine::Pager.open_read_write(WatchedFileSystem.new, "#{path}.empty")
        pager.begin_write
        pager.page_count.should eq(1)
        pager.commit
        File.size("#{path}.empty").should eq(4096)
        pager.close
        other.close
        connection.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end

    context "at the boundary: a database of a few pages" do
      it "makes no page" do
        FailedStorage.with_two_connections("DELETE") do |path, connection, pager, other, _|
          pages = pager.page_count
          pager.begin_write
          pager.page_count.should eq(pages)
          pager.rollback
          other.close
          connection.close
          SQLiteFileCheck.expect_sound(path, {1})
        end
      end
    end

    context "just past the boundary: no page is counted, and the file has some" do
      {"WAL", "DELETE"}.each do |journal_mode|
        {true, false}.each do |known_as_unknown|
          it "raises before it writes, then reads the database again, in #{journal_mode} mode (#{known_as_unknown ? "a reload failed" : "whatever the cause"})" do
            FailedStorage.with_two_connections(journal_mode) do |path, connection, pager, other, file_system|
              FailedStorage.run(connection, "BEGIN")
              pager.acquire_read_lock
              pager.count_no_page(known_as_unknown)
              writes = 0_u8
              file_system.watcher = WatchedFileSystem::Watcher.new { |call, _| writes += 1 if call.write? }
              expect_raises(Grant::SQLiteEngine::Error, "refused to write: the first page of the database has not been read") { pager.begin_write }
              writes.should eq(0)
              FailedStorage.run(other, "INSERT INTO t VALUES (2)")
              FailedStorage.run(connection, "CREATE TABLE IF NOT EXISTS u(b)")
              FailedStorage.run(connection, "COMMIT")
              pager.release_read_lock
              FailedStorage.run(connection, "INSERT INTO t VALUES (3)")
              other.close
              connection.close
              SQLiteFileCheck.expect_sound(path, {1, 2, 3})
            end
          end
        end
      end
    end
  end
end

describe "A commit when the automatic checkpoint after it fails" do
  {Errno::ENOSPC => FailedStorage::Call::Write, Errno::EIO => FailedStorage::Call::Sync}.each do |error_number, refused_call|
    it "answers that the rows are saved, and each is there once (#{error_number})" do
      FailedStorage.with_two_connections("WAL") do |path, connection, _, other, file_system|
        FailedStorage.run(connection, "PRAGMA wal_autocheckpoint = 1")
        refusals = 0_u8
        file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
          if call == refused_call && file == path
            refusals += 1
            raise IO::Error.from_os_error("Error writing", error_number)
          end
        end
        FailedStorage.run(connection, "INSERT INTO t VALUES (2)")
        refusals.should eq(1)
        {"BEGIN", "INSERT INTO t VALUES (3)", "COMMIT"}.each { |sql| FailedStorage.run(connection, sql) }
        refusals.should eq(2)
        FailedStorage.run(other, "SELECT a FROM t").should eq(["1", "2", "3"])
        file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _path| }
        other.close
        connection.close
        SQLiteFileCheck.expect_sound(path, {1, 2, 3})
      end
    end
  end
end

describe "A write in a transaction when the storage fails" do
  # C SQLite ends the transaction for every SQLITE_IOERR (sqlite3VdbeHalt).
  # Here nothing of the statement has reached the file, so it goes alone.
  it "undoes the statement that cannot read a page, and keeps the transaction" do
    FailedStorage.with_two_connections("DELETE") do |path, connection, _, other, file_system|
      FailedStorage.run(connection, "CREATE TABLE s(v)")
      FailedStorage.run(connection, "INSERT INTO s SELECT 'r' || value || printf('%1000s', '') FROM (WITH RECURSIVE n(value) AS (SELECT 1 UNION ALL SELECT value + 1 FROM n WHERE value < 40) SELECT value FROM n)")
      connection.close
      pager = Grant::SQLiteEngine::Pager.open_read_write(file_system, path)
      connection = FailedStorage::C::GrantEngine::Database.new(Grant::SQLiteEngine::Database.new(pager, path))
      {"BEGIN", "INSERT INTO t VALUES (2)"}.each { |sql| FailedStorage.run(connection, sql) }
      reads = 0_u8
      file_system.watcher = WatchedFileSystem::Watcher.new do |call, _|
        next unless call.read?
        reads += 1
        raise IO::Error.from_os_error("Error reading", Errno::EIO) if reads == 5
      end
      expect_raises(Exception, "INSERT INTO t SELECT 100 + rowid FROM s WHERE length(v) > 0: 10 disk I/O error") do
        FailedStorage.run(connection, "INSERT INTO t SELECT 100 + rowid FROM s WHERE length(v) > 0")
      end
      reads.should eq(5)
      file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _path| }
      FailedStorage.run(connection, "SELECT a FROM t").should eq(["1", "2"])
      {"INSERT INTO t VALUES (3)", "COMMIT"}.each { |sql| FailedStorage.run(connection, sql) }
      other.close
      connection.close
      SQLiteFileCheck.expect_sound(path, {1, 2, 3})
    end
  end

  it "ends the transaction whose COMMIT cannot write" do
    FailedStorage.with_two_connections("DELETE") do |path, connection, _, other, file_system|
      {"BEGIN", "INSERT INTO t VALUES (2)"}.each { |sql| FailedStorage.run(connection, sql) }
      file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
        raise IO::Error.from_os_error("Error writing", Errno::EIO) if call.write? && file == path
      end
      expect_raises(Exception, "COMMIT: 10 disk I/O error") { FailedStorage.run(connection, "COMMIT") }
      file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _path| }
      expect_raises(Exception, "COMMIT: 1 cannot commit - no transaction is active") { FailedStorage.run(connection, "COMMIT") }
      FailedStorage.run(connection, "SELECT a FROM t").should eq(["1"])
      other.close
      connection.close
      SQLiteFileCheck.expect_sound(path, {1})
    end
  end
end

describe "A restore when page 1 cannot be read after the copy" do
  it "lets go of the file, and the next statement reads the copy" do
    FailedStorage.with_two_connections("DELETE") do |path, connection, pager, other, file_system|
      source = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, "#{path}.source", page_size: 1024)
      copy = FailedStorage::C::GrantEngine::Database.new(Grant::SQLiteEngine::Database.new(source, "#{path}.source"))
      {"CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (7)"}.each { |sql| FailedStorage.run(copy, sql) }
      rewritten = false
      failures = 0_u8
      file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
        rewritten = true if call.write? && file == path
        if call.read? && file == path && rewritten && failures == 0
          failures += 1
          raise IO::Error.from_os_error("Error reading", Errno::EIO)
        end
      end
      expect_raises(IO::Error) { pager.replace_contents_with(source) }
      failures.should eq(1)
      FailedStorage.run(other, "INSERT INTO t VALUES (8)")
      FailedStorage.run(connection, "SELECT a FROM t").should eq(["7", "8"])
      FailedStorage.run(connection, "INSERT INTO t VALUES (9)")
      {copy, other, connection}.each(&.close)
      SQLiteFileCheck.expect_sound(path, {7, 8, 9})
    end
  end
end
