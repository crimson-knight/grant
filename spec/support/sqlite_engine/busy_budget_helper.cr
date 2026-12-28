# A helper process of spec/grant/sqlite_engine/busy_budget_spec.cr: opens one
# database through Grant's engine or C SQLite, sets `PRAGMA busy_timeout`,
# prepares one SQL statement, prints "ready", waits for a line on standard
# input, steps the statement once, and prints "done <code> <milliseconds>".
#
#   busy_budget_helper ENGINE PATH BUSY_TIMEOUT_MS SQL
#
# Running the step in its own process keeps C SQLite's blocking sleep from
# stalling the spec process's fibers while the spec signals the `sqlite3`
# lock holder to release its lock.
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

module BusyBudgetHelper
  alias Engine = Grant::SQLite3::Engine

  # Prints *message* on standard error and exits non-zero, finalizing
  # *statement* and closing *database* first.
  def self.fail_with(message : String, database : Engine::Database? = nil,
                     statement : Engine::PreparedStatement? = nil) : NoReturn
    if prepared = statement
      prepared.finalize_statement
    end
    if connection = database
      connection.close
    end
    STDERR.puts message
    STDERR.flush
    exit 1
  end

  # Opens *path* through *engine_name*, prepares *sql* with
  # *timeout_milliseconds*, waits for the spec's signal on standard input,
  # steps once, and prints the result code and elapsed milliseconds.
  def self.perform(engine_name : String, path : String, timeout_milliseconds : UInt16, sql : String) : Nil
    engine = case engine_name
             when "grant"      then Engine::GrantEngine.new
             when "libsqlite3" then Engine::LibSQLite3Engine.new
             else                   fail_with("unknown engine: #{engine_name}")
             end
    code, database = engine.open(path)
    fail_with("open #{code}: #{database.error_message}", database: database) unless code == Engine::OK_CODE
    code = database.exec("PRAGMA busy_timeout=#{timeout_milliseconds}")
    fail_with("busy_timeout #{code}: #{database.error_message}", database: database) unless code == Engine::OK_CODE
    code, statement = database.prepare(sql)
    fail_with("prepare #{code}: #{database.error_message}", database: database, statement: statement) unless code == Engine::OK_CODE
    STDOUT.puts "ready"
    STDOUT.flush
    unless STDIN.gets
      statement.finalize_statement
      database.close
      return
    end
    started = Time.instant
    step_code = statement.step
    elapsed = (Time.instant - started).total_milliseconds
    milliseconds = elapsed <= 0.0 ? 0_u32 : Math.min(elapsed, UInt32::MAX.to_f64).to_u32
    statement.finalize_statement
    database.close
    STDOUT.puts "done #{step_code} #{milliseconds}"
    STDOUT.flush
  end
end

if ARGV.size != 4
  STDERR.puts "usage: busy_budget_helper ENGINE PATH BUSY_TIMEOUT_MS SQL"
  exit 2
end

timeout_milliseconds = ARGV[2].to_u16?
unless timeout_milliseconds
  STDERR.puts "invalid busy_timeout_ms: #{ARGV[2]}"
  exit 2
end

BusyBudgetHelper.perform(ARGV[0], ARGV[1], timeout_milliseconds, ARGV[3])
