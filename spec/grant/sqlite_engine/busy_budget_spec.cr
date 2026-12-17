require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/sqlite_engine/sqlite3_shell"

# C SQLite gives one statement one busy budget: sqlite3VdbeExec sets
# db->busyHandler.nBusy to 0 as each step starts, and every lock wait of
# that step (the SHARED wait in pager_wait_on_lock, the RESERVED retries
# in sqlite3BtreeBeginTrans, the EXCLUSIVE wait at commit) counts calls on
# that one handler, so busy_timeout bounds the step's total sleep (#216).
#
# Each case prepares an INSERT, then a `sqlite3` process holds EXCLUSIVE
# for HOLD, commits, holds RESERVED for HOLD and commits again, on its own
# clock, while the INSERT steps with busy_timeout 1000: the INSERT waits
# for SHARED, then for RESERVED. Both engines run it, on a rollback
# journal, and must give the same result in about the same time.
module BusyBudget
  alias Engine = Grant::SQLite3::Engine

  # SQLITE_BUSY.
  BUSY_CODE                 =     5
  BUSY_TIMEOUT_MILLISECONDS = 1_000
  # Two 650 ms holds: 1,300 ms of waiting, past one budget.
  PAST_THE_BUDGET = 650
  # Two 300 ms holds: 600 ms of waiting, within one budget.
  WITHIN_THE_BUDGET = 300

  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_busy_budget").tap { |path| Dir.mkdir_p(path) } }

  record Outcome, code : Int32, milliseconds : Int64

  # Steps one INSERT on *engine* while a `sqlite3` process holds the
  # database's locks for *hold_milliseconds* twice; the result code and
  # how long the step took.
  def self.insert_while_held(engine : Symbol, hold_milliseconds : Int32) : Outcome
    path = File.join(scratch, "#{engine}_#{hold_milliseconds}.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    code, database = Engine.named(engine).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    exec(database, "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); " \
                   "PRAGMA busy_timeout=#{BUSY_TIMEOUT_MILLISECONDS}")
    code, statement = database.prepare("INSERT INTO t (v) VALUES ('waiter')")
    raise "prepare #{code} #{database.error_message}" unless code == Engine::OK_CODE
    shell = SQLiteEngineShell.new(path, busy_timeout: 10_000)
    begin
      shell.run("BEGIN EXCLUSIVE; INSERT INTO t (v) VALUES ('first');")
      seconds = hold_milliseconds / 1000
      shell.send_without_waiting(".system sleep #{seconds}\nCOMMIT;\nBEGIN IMMEDIATE;\n" \
                                 "INSERT INTO t (v) VALUES ('second');\n.system sleep #{seconds}\nCOMMIT;")
      started = Time.instant
      code = statement.step
      milliseconds = (Time.instant - started).total_milliseconds.to_i64
      statement.finalize_statement
      shell.run("SELECT 1;")
      Outcome.new(code, milliseconds)
    ensure
      shell.close
      database.close
    end
  end

  def self.exec(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end
end

Spec.after_suite { FileUtils.rm_rf(BusyBudget.scratch) }

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_transaction" do
    it "refuses a statement whose SHARED and RESERVED waits together pass busy_timeout, after about one timeout, as C does" do
      c = BusyBudget.insert_while_held(:libsqlite3, BusyBudget::PAST_THE_BUDGET)
      engine = BusyBudget.insert_while_held(:grant, BusyBudget::PAST_THE_BUDGET)
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      c.milliseconds.should be_close(BusyBudget::BUSY_TIMEOUT_MILLISECONDS, 250)
      engine.milliseconds.should be_close(BusyBudget::BUSY_TIMEOUT_MILLISECONDS, 250)
    end

    context "at the boundary: two waits whose total stays within busy_timeout" do
      it "inserts the row on both engines" do
        c = BusyBudget.insert_while_held(:libsqlite3, BusyBudget::WITHIN_THE_BUDGET)
        engine = BusyBudget.insert_while_held(:grant, BusyBudget::WITHIN_THE_BUDGET)
        {c.code, engine.code}.should eq({Grant::SQLite3::Engine::DONE_CODE, Grant::SQLite3::Engine::DONE_CODE})
      end
    end

    context "just past the boundary: two waits whose total passes busy_timeout" do
      it "refuses the INSERT with SQLITE_BUSY on both engines" do
        c = BusyBudget.insert_while_held(:libsqlite3, BusyBudget::PAST_THE_BUDGET)
        engine = BusyBudget.insert_while_held(:grant, BusyBudget::PAST_THE_BUDGET)
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.milliseconds.should be < BusyBudget::PAST_THE_BUDGET * 2
      end
    end
  end
end
