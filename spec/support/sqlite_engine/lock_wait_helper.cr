# A helper process of spec/grant/sqlite_engine/lock_wait_processes_spec.cr:
# one connection, through Grant's engine or C SQLite, doing one job on a
# database other processes use at the same time. It prints what happened
# and exits 0 when every statement succeeded.
#
#   lock_wait_helper ROLE ENGINE PATH
#
# ROLE: writer_to_kill (inserts until killed, and prints a line for each
# row it saved), reader (counts the rows),
# inserter (INSERTS_EACH single-row transactions), wal_switcher (turns the
# database to WAL, then inserts one row), session (runs each line it reads
# and prints one line for it, until "close"). ENGINE: grant or libsqlite3.
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

module LockWaitHelper
  alias Engine = Grant::SQLite3::Engine

  INSERTS_EACH = 40

  # The busy timeout of every role but the inserter, in milliseconds.
  BUSY_TIMEOUT_MILLISECONDS = 5_000_u16

  # The inserters' busy timeout, in milliseconds: longer than all the
  # inserters' work takes. A busy handler polls, and the lock goes to
  # whoever asks first once it is free: the inserter that just committed
  # asks again at once, while one that waits sleeps up to 100 ms between
  # tries. So a waiting inserter can lose every try until the others have
  # committed all their rows (C SQLite 3.51.0 does the same; issue #170).
  # With the drive's write cache flushed at each sync, as Windows always
  # does, the 160 transactions of four inserters took from 25 seconds to
  # over a minute on a slow disk, and one waiting inserter was refused
  # after 60 seconds once. Five minutes bounds a lost turn with room to
  # spare; a refusal still means the waits did not work.
  INSERTER_BUSY_TIMEOUT_MILLISECONDS = 300_000_u32

  # Prints *message* and exits with *status*, closing *database* first (and
  # finalizing *statement*) so the connection unmaps the wal-index before it
  # lets go of the dead man switch, as a closing connection does. A process
  # that exits with the file still mapped lets go of its locks first on
  # Windows, and the next opener could not empty the file.
  def self.leave(message : String, status : Int32 = 1, database : Engine::Database? = nil,
                 statement : Engine::PreparedStatement? = nil) : NoReturn
    statement.try(&.finalize_statement)
    database.try(&.close)
    STDOUT.puts message
    STDOUT.flush
    exit status
  end

  # The settings each connection starts with. Inserters flush the drive's
  # write cache at every sync (PRAGMA fullfsync: F_FULLFSYNC on macOS; the
  # sync Windows always makes, and plain fsync elsewhere), so their
  # transactions hold the lock as long as they do on Windows.
  def self.pragmas_for(role : String) : String
    if role == "inserter"
      "PRAGMA busy_timeout=#{INSERTER_BUSY_TIMEOUT_MILLISECONDS}; PRAGMA synchronous=FULL; PRAGMA fullfsync=1;"
    else
      "PRAGMA busy_timeout=#{BUSY_TIMEOUT_MILLISECONDS}; PRAGMA synchronous=FULL;"
    end
  end

  # Whole milliseconds since *started*, for a refusal's message.
  def self.milliseconds_since(started : Time::Instant) : UInt32
    (Time.instant - started).total_milliseconds.to_u32
  end

  # Runs the statement on each line of the input and prints its result code,
  # then the first column of its rows or its error. The spec beside it decides
  # what other programs hold between two lines.
  def self.answer_lines(database : Engine::Database) : NoReturn
    STDOUT.puts "open"
    STDOUT.flush
    while (sql = STDIN.gets) && sql != "close"
      code, statement = database.prepare(sql)
      list_of_values = [] of String
      if code == Engine::OK_CODE
        while (code = statement.step) == Engine::ROW_CODE
          list_of_values << statement.column_text(0)
        end
      end
      message = code == Engine::DONE_CODE ? list_of_values.join(", ") : database.error_message
      statement.finalize_statement
      STDOUT.puts "#{code} #{message}".rstrip
      STDOUT.flush
    end
    leave("closed", 0, database)
  end

  def self.perform(role : String, engine_name : String, path : String) : NoReturn
    engine = engine_name == "grant" ? Engine::GrantEngine.new : Engine::LibSQLite3Engine.new
    code, database = engine.open(path)
    leave("open #{code} #{database.error_message}") unless code == Engine::OK_CODE
    answer_lines(database) if role == "session"
    started = Time.instant
    code = database.exec(pragmas_for(role))
    unless code == Engine::OK_CODE
      leave("#{engine_name} pragmas #{code} #{database.error_message} after #{milliseconds_since(started)} ms", database: database)
    end
    case role
    when "wal_switcher"
      code = database.exec("PRAGMA journal_mode=WAL; INSERT INTO entries (label) VALUES ('#{Process.pid}')")
      leave("switch: #{code} #{database.error_message}", database: database) unless code == Engine::OK_CODE
      leave("rows 1", 0, database)
    when "writer_to_kill"
      number = 0
      loop do
        code = database.exec("BEGIN IMMEDIATE; INSERT INTO entries (label, filler) VALUES ('row #{number}', randomblob(2000)); COMMIT;")
        leave("insert #{number}: #{code} #{database.error_message}", database: database) unless code == Engine::OK_CODE
        STDOUT.puts "saved"
        STDOUT.flush
        number += 1
      end
    when "inserter"
      INSERTS_EACH.times do |number|
        started = Time.instant
        code = database.exec("INSERT INTO entries (label, filler) VALUES ('#{Process.pid} #{number}', randomblob(200))")
        next if code == Engine::OK_CODE
        leave("#{engine_name} insert #{number}: #{code} #{database.error_message} after #{milliseconds_since(started)} ms", database: database)
      end
      leave("rows #{INSERTS_EACH}", 0, database)
    else
      code, statement = database.prepare("SELECT count(*) FROM entries")
      leave("prepare #{code} #{database.error_message}", database: database) unless code == Engine::OK_CODE
      code = statement.step
      leave("step #{code} #{database.error_message}", database: database, statement: statement) unless code == Engine::ROW_CODE
      leave("rows #{statement.column_int64(0)}", 0, database, statement)
    end
  end
end

LockWaitHelper.perform(ARGV[0], ARGV[1], ARGV[2])
