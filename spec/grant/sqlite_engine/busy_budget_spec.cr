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

  # Steps *sql* (prepared first) on *engine* while a `sqlite3` process
  # holds EXCLUSIVE for the first of *list_of_holds* (milliseconds), then
  # RESERVED for the second, if any; the result code and how long the step
  # took.
  def self.step_while_held(engine : Symbol, sql : String, list_of_holds : Array(Int32)) : Outcome
    path = File.join(scratch, "#{engine}_#{list_of_holds.join('_')}.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    code, database = Engine.named(engine).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    exec(database, "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); " \
                   "PRAGMA busy_timeout=#{BUSY_TIMEOUT_MILLISECONDS}")
    code, statement = database.prepare(sql)
    raise "prepare #{code} #{database.error_message}" unless code == Engine::OK_CODE
    shell = SQLiteEngineShell.new(path, busy_timeout: 10_000)
    begin
      shell.run("BEGIN EXCLUSIVE; INSERT INTO t (v) VALUES ('first');")
      script = ".system sleep #{list_of_holds[0] / 1000}\nCOMMIT;"
      if second = list_of_holds[1]?
        script += "\nBEGIN IMMEDIATE;\nINSERT INTO t (v) VALUES ('second');\n.system sleep #{second / 1000}\nCOMMIT;"
      end
      shell.send_without_waiting(script)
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

  INSERT = "INSERT INTO t (v) VALUES ('waiter')"
  SELECT = "SELECT count(*) FROM t"

  # The outcome on C and on Grant's engine.
  def self.both(sql : String, list_of_holds : Array(Int32)) : {Outcome, Outcome}
    {step_while_held(:libsqlite3, sql, list_of_holds), step_while_held(:grant, sql, list_of_holds)}
  end

  # A new database whose pager's busy handler has *timeout* and every
  # wait of it used up.
  def self.used_up_handler(timeout : Time::Span) : Grant::SQLiteEngine::Database
    database = Grant::SQLiteEngine::Database.open(File.join(scratch, "pager_#{Random.rand(1_000_000)}.db"), read_write: true)
    database.pager.busy_timeout = timeout
    while database.pager.busy_handler.waited_for_another_try?
    end
    database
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
      c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::PAST_THE_BUDGET, BusyBudget::PAST_THE_BUDGET])
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      c.milliseconds.should be_close(BusyBudget::BUSY_TIMEOUT_MILLISECONDS, 250)
      engine.milliseconds.should be_close(BusyBudget::BUSY_TIMEOUT_MILLISECONDS, 250)
    end

    context "at the boundary: two waits whose total stays within busy_timeout" do
      it "inserts the row on both engines" do
        c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::WITHIN_THE_BUDGET, BusyBudget::WITHIN_THE_BUDGET])
        {c.code, engine.code}.should eq({Grant::SQLite3::Engine::DONE_CODE, Grant::SQLite3::Engine::DONE_CODE})
      end
    end

    context "just past the boundary: two waits whose total passes busy_timeout" do
      it "refuses the INSERT with SQLITE_BUSY on both engines, before the second hold ends" do
        c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::PAST_THE_BUDGET, BusyBudget::PAST_THE_BUDGET])
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.code.should_not eq(Grant::SQLite3::Engine::DONE_CODE)
        engine.milliseconds.should be < BusyBudget::PAST_THE_BUDGET * 2
      end
    end
  end

  describe "#begin_statement_read" do
    it "waits for SHARED and reads the row the other connection committed, as C does" do
      c, engine = BusyBudget.both(BusyBudget::SELECT, [BusyBudget::WITHIN_THE_BUDGET])
      {c.code, engine.code}.should eq({Grant::SQLite3::Engine::ROW_CODE, Grant::SQLite3::Engine::ROW_CODE})
    end

    context "at the boundary: a hold that ends within busy_timeout" do
      it "reads on both engines" do
        c, engine = BusyBudget.both(BusyBudget::SELECT, [BusyBudget::PAST_THE_BUDGET])
        {c.code, engine.code}.should eq({Grant::SQLite3::Engine::ROW_CODE, Grant::SQLite3::Engine::ROW_CODE})
      end
    end

    context "just past the boundary: a hold that outlasts busy_timeout" do
      it "refuses the read with SQLITE_BUSY on both engines, after about one timeout" do
        c, engine = BusyBudget.both(BusyBudget::SELECT, [BusyBudget::PAST_THE_BUDGET * 2])
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.code.should_not eq(Grant::SQLite3::Engine::ROW_CODE)
        engine.milliseconds.should be_close(BusyBudget::BUSY_TIMEOUT_MILLISECONDS, 250)
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#busy_timeout=" do
    it "starts the busy handler over, as sqlite3_busy_timeout sets nBusy to 0" do
      database = BusyBudget.used_up_handler(5.milliseconds)
      database.pager.busy_timeout = 5.milliseconds
      database.pager.busy_handler.waited_for_another_try?.should be_true
    end

    context "at the boundary: a 1 ms timeout" do
      it "gives the handler one wait" do
        database = BusyBudget.used_up_handler(1.millisecond)
        database.pager.busy_timeout = 1.millisecond
        database.pager.busy_handler.waited_for_another_try?.should be_true
      end
    end

    context "just past the boundary: a zero timeout" do
      it "gives the handler no wait" do
        database = BusyBudget.used_up_handler(1.millisecond)
        database.pager.busy_timeout = Time::Span.zero
        database.pager.busy_handler.waited_for_another_try?.should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PreparedQuery do
  describe "#step" do
    it "starts the statement's busy handler over, as sqlite3VdbeExec sets nBusy to 0" do
      database = BusyBudget.used_up_handler(5.milliseconds)
      Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1").step.should be_true
      database.pager.busy_handler.waited_for_another_try?.should be_true
    end

    context "at the boundary: a finished query" do
      it "returns false and leaves the handler as it was" do
        database = BusyBudget.used_up_handler(5.milliseconds)
        query = Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1")
        query.step.should be_true
        query.step.should be_false
        while database.pager.busy_handler.waited_for_another_try?
        end
        query.step.should be_false
        database.pager.busy_handler.waited_for_another_try?.should be_false
      end
    end

    context "just past the boundary: a query the step does not start" do
      it "leaves a used-up handler used up" do
        database = BusyBudget.used_up_handler(5.milliseconds)
        Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1")
        database.pager.busy_handler.waited_for_another_try?.should be_false
      end
    end
  end

  describe "#step_on_started_busy_handler" do
    it "steps on the handler as the caller left it" do
      database = BusyBudget.used_up_handler(5.milliseconds)
      Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1").step_on_started_busy_handler.should be_true
      database.pager.busy_handler.waited_for_another_try?.should be_false
    end

    context "at the boundary: a handler the caller just started" do
      it "keeps its waits for the statement" do
        database = BusyBudget.used_up_handler(5.milliseconds)
        database.pager.start_busy_handler
        Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1").step_on_started_busy_handler.should be_true
        database.pager.busy_handler.waited_for_another_try?.should be_true
      end
    end

    context "just past the boundary: a finished query" do
      it "returns false" do
        database = BusyBudget.used_up_handler(5.milliseconds)
        query = Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1")
        query.step_on_started_busy_handler.should be_true
        query.step_on_started_busy_handler.should be_false
      end
    end
  end
end
