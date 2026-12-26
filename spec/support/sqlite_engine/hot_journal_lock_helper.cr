# Standalone process for hot_journal_lock_spec. The probes below are linked
# only into this program. They stop at real lock and page writes without
# changing any lock request or its result.
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

module HotJournalLockHelper
  alias Engine = Grant::SQLite3::Engine

  ROLE = ARGV[0]
  @@paused = false
  @@restored = false

  def self.signal(message : String) : Nil
    STDOUT.puts message
    STDOUT.flush
  end

  def self.wait(message : String) : Nil
    signal(message)
    Process.exit(1) unless STDIN.gets == "go"
  end

  # Stop just before PENDING on the old path, or just before upgrading
  # the shared range on the direct path. Both still hold SHARED here.
  def self.before_upgrade : Nil
    return if @@paused || ROLE != "pause"
    @@paused = true
    wait("shared")
  end

  def self.after_page : Nil
    return if @@restored
    @@restored = true
    wait("one page") if ROLE == "pause"
    return unless ROLE == "interrupt"
    signal("one page")
    Process.exit(0)
  end

  # The public sqlite3_file and sqlite3_io_methods prefix through xLock.
  # Take the initial SHARED on the connection's own file. The SELECT
  # reuses it and lets C's pager detect and play back the journal itself.
  lib LibFile
    struct Handle
      methods : Methods*
    end

    struct Methods
      version : Int32
      close : Void*
      read : Void*
      write : Void*
      truncate : Void*
      sync : Void*
      file_size : Void*
      lock : (Handle*, Int32 -> Int32)
    end

    fun file_control = sqlite3_file_control(database : Grant::LibSQLite3::SQLite3, schema : UInt8*, operation : Int32, argument : Handle**) : Int32
  end

  FILE_POINTER = 7
  SHARED_LOCK  = 1

  def self.hold_shared(connection : Engine::LibSQLite3Engine::Database) : Nil
    raise "file pointer" unless LibFile.file_control(connection.@handle, "main", FILE_POINTER, out file) == 0
    raise "shared lock" unless file.value.methods.value.lock.call(file, SHARED_LOCK) == 0
    before_upgrade
  end

  def self.read_row(connection : Engine::Database) : String
    code, statement = connection.prepare("SELECT a FROM t NOT INDEXED")
    begin
      code = statement.step if code == Engine::OK_CODE
      return "#{code} #{connection.error_message}" unless code == Engine::ROW_CODE
      row = statement.column_text(0)
      raise "extra row or error" unless statement.step == Engine::DONE_CODE
      @@restored ? "restored #{row}" : "read #{row}"
    ensure
      statement.finalize_statement
    end
  end

  def self.run : Nil
    engine = ARGV[1] == "grant" ? Engine::GrantEngine.new : Engine::LibSQLite3Engine.new
    wait("ready") if ROLE == "race"
    code, connection = engine.open(ARGV[2])
    raise "open #{code} #{connection.error_message}" unless code == 0
    begin
      if ROLE == "pause" && connection.is_a?(Engine::LibSQLite3Engine::Database)
        hold_shared(connection)
      end
      raise connection.error_message unless connection.exec("PRAGMA busy_timeout=5000") == 0
      answer = read_row(connection)
      if ROLE == "race" && answer == "5 database is locked"
        wait(answer)
        answer = read_row(connection)
      end
      signal(answer)
    ensure
      connection.close
    end
  end
end

module Grant::SQLiteEngine
  {% if flag?(:win32) %}
    class WindowsFile
      private def take_pending_lock(*, exclusive : Bool) : Bool
        HotJournalLockHelper.before_upgrade if exclusive
        previous_def
      end

      private def release_read_lock : Nil
        HotJournalLockHelper.before_upgrade if @lock_level.shared?
        previous_def
      end

      def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
        previous_def
        HotJournalLockHelper.after_page
      end
    end
  {% else %}
    class PosixFile
      private def set_lock(type : Int32, start : Int64, length : Int64) : Bool
        if type == LibFileLock::F_WRLCK && (start == PENDING_BYTE || start == SHARED_FIRST)
          HotJournalLockHelper.before_upgrade
        end
        previous_def
      end

      def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
        previous_def
        HotJournalLockHelper.after_page
      end
    end
  {% end %}
end

HotJournalLockHelper.run
