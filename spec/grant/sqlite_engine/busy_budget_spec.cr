require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/sqlite_engine/sqlite3_shell"
require "../../support/sqlite_engine/file_check"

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
  BUSY_CODE                 =         5
  BUSY_TIMEOUT_MILLISECONDS = 1_000_u16
  # Two 650 ms holds: 1,300 ms of waiting, past one budget.
  PAST_THE_BUDGET = 650_u16
  # Two 300 ms holds: 600 ms of waiting, within one budget.
  WITHIN_THE_BUDGET = 300_u16
  # How far a measured wait may fall short of the timeout it should
  # match, and how far past it a loaded runner may carry it.
  SHORT_BY = 250_u16
  LATE_BY  = 400_u16

  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_busy_budget").tap { |path| Dir.mkdir_p(path) } }

  record Outcome, code : Int32, milliseconds : UInt32

  # How often a step is held again after a disturbed run.
  RERUNS = 3_u8
  # A busy handler's longest sleep between two tries, in milliseconds.
  LONGEST_SLEEP = 100_u16

  # One held step: how long the locks were held after it started, on the
  # helper's own clock readings, and whether it got through while the file
  # was unlocked between the two holds (issue #429).
  record HeldStep, outcome : Outcome, held_milliseconds : Int64, passed_between : Bool do
    # Whether the run says nothing about the engine: the step met the
    # unlocked moment, or a slow machine moved the end of the holds, planned
    # to last *planned* milliseconds, to the other side of busy_timeout.
    def disturbed?(planned : UInt16) : Bool
      return true if passed_between
      return held_milliseconds < BUSY_TIMEOUT_MILLISECONDS + LONGEST_SLEEP if planned > BUSY_TIMEOUT_MILLISECONDS
      held_milliseconds > BUSY_TIMEOUT_MILLISECONDS - LONGEST_SLEEP
    end
  end

  # The outcome of the held step the block runs, run again while it was
  # disturbed. A run that was not counts whatever its outcome.
  def self.undisturbed(planned : UInt16, & : -> HeldStep) : Outcome
    step = yield
    RERUNS.times do
      break unless step.disturbed?(planned)
      step = yield
    end
    step.outcome
  end

  # A lock the `sqlite3` process holds, and the SQL that takes it.
  enum HeldLock
    Shared
    Reserved
    Exclusive

    def taking_sql(row : String) : String
      case self
      in .shared?    then "BEGIN;\nSELECT count(*) FROM t;"
      in .reserved?  then "BEGIN IMMEDIATE;\nINSERT INTO t (v) VALUES ('#{row}');"
      in .exclusive? then "BEGIN EXCLUSIVE;\nINSERT INTO t (v) VALUES ('#{row}');"
      end
    end
  end

  # Steps *sql* (prepared first) on *engine* while a `sqlite3` process
  # holds *first_lock* for the first of *list_of_holds* (milliseconds),
  # then *second_lock* for the second, if any; the result code and how
  # long the step took.
  def self.step_while_held(engine : Symbol, sql : String, list_of_holds : Array(UInt16),
                           first_lock : HeldLock = HeldLock::Exclusive, second_lock : HeldLock = HeldLock::Reserved) : Outcome
    undisturbed(list_of_holds.sum) { held_step(engine, sql, list_of_holds, first_lock, second_lock) }
  end

  # Prints the helper's clock, in milliseconds since 1970.
  PRINT_CLOCK = "SELECT 'clock ' || CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER);"
  # Prints what a step that got through before the second hold left: its
  # row, or WAL mode.
  PRINT_PASSED = "SELECT 'passed' FROM t WHERE v = 'waiter';\nPRAGMA journal_mode;"

  private def self.held_step(engine : Symbol, sql : String, list_of_holds : Array(UInt16), first_lock : HeldLock,
                             second_lock : HeldLock) : HeldStep
    path = File.join(scratch, "#{engine}_#{first_lock}_#{second_lock}_#{list_of_holds.join('_')}.db")
    {path, "#{path}-journal", "#{path}-wal", "#{path}-shm"}.each { |file| File.delete?(file) }
    code, database = Engine.named(engine).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    exec(database, "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); CREATE INDEX i ON t(v); " \
                   "PRAGMA busy_timeout=#{BUSY_TIMEOUT_MILLISECONDS}")
    code, statement = database.prepare(sql)
    raise "prepare #{code} #{database.error_message}" unless code == Engine::OK_CODE
    shell = SQLiteEngineShell.new(path, busy_timeout: 10_000)
    begin
      shell.run(first_lock.taking_sql("first"))
      script = ".system sleep #{list_of_holds[0] / 1000}\n#{PRINT_CLOCK}\nCOMMIT;"
      if second = list_of_holds[1]?
        script += "\n#{second_lock.taking_sql("second")}\n#{PRINT_PASSED}\n.system sleep #{second / 1000}\n#{PRINT_CLOCK}\nCOMMIT;"
      end
      shell.send_without_waiting(script)
      started_at = Time.utc.to_unix_ms
      started = Time.instant
      code = statement.step
      milliseconds = (Time.instant - started).total_milliseconds.to_u32
      statement.finalize_statement
      lines = shell.run("SELECT 1;")
      ended_at = lines.reverse_each.find!(&.starts_with?("clock ")).lchop("clock ").to_i64
      HeldStep.new(Outcome.new(code, milliseconds), ended_at - started_at, lines.includes?("passed") || lines.includes?("wal"))
    ensure
      shell.close
      database.close
      check_file(path)
    end
  end

  # Which rows there are depends on which hold was in time; the file is
  # sound, and its index has them, each time.
  private def self.check_file(path : String) : Nil
    shell = SQLiteEngineShell.new(path)
    list_of_rows = shell.run("SELECT v FROM t NOT INDEXED;")
    shell.close
    SQLiteFileCheck.expect_sound(path, list_of_rows, column: "v")
  end

  INSERT = "INSERT INTO t (v) VALUES ('waiter')"
  SELECT = "SELECT count(*) FROM t"
  WAL    = "PRAGMA journal_mode=WAL"
  # Each of the waits below lasts one busy_timeout of this many
  # milliseconds, or none.
  SHORT_TIMEOUT = 300_u16
  # A wait that ends at once, the busy handler having no call left.
  AT_ONCE = 100_u32

  # Leaves the running example pending in the Coverage job, which sets
  # GRANT_SPECS_UNDER_KCOV: kcov slows the engine and the helper unevenly, so
  # a wait measured on the clock says little there (#429). Every other CI job
  # runs the example.
  private def self.require_steady_clock : Nil
    pending!("kcov slows the clock this example measures (#429)") if ENV["GRANT_SPECS_UNDER_KCOV"]? == "1"
  end

  # The outcome on C and on Grant's engine.
  def self.both(sql : String, list_of_holds : Array(UInt16),
                first_lock : HeldLock = HeldLock::Exclusive, second_lock : HeldLock = HeldLock::Reserved) : {Outcome, Outcome}
    require_steady_clock
    {step_while_held(:libsqlite3, sql, list_of_holds, first_lock, second_lock),
     step_while_held(:grant, sql, list_of_holds, first_lock, second_lock)}
  end

  # Whether *milliseconds* is about *target*: at most SHORT_BY under it
  # and LATE_BY over it.
  def self.about?(milliseconds : UInt32, target : UInt16) : Bool
    milliseconds + SHORT_BY >= target && milliseconds <= target.to_u32 + LATE_BY
  end

  # Yields a new database whose pager's busy handler has *timeout* and
  # every wait of it used up, and closes it after.
  def self.with_used_up_handler(timeout : Time::Span, & : Grant::SQLiteEngine::Database ->) : Nil
    database = Grant::SQLiteEngine::Database.open(File.join(scratch, "pager_#{Random.rand(1_000_000)}.db"), read_write: true)
    begin
      database.pager.busy_timeout = timeout
      while database.pager.busy_handler.waited_for_another_try?
      end
      yield database
    ensure
      database.close
    end
  end

  # A database at *path* holding table `t`, on a rollback journal, made
  # by C.
  def self.create_table_t(path : String) : Nil
    {path, "#{path}-journal", "#{path}-wal", "#{path}-shm"}.each { |file| File.delete?(file) }
    code, database = Engine.named(:libsqlite3).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    exec(database, "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); CREATE INDEX i ON t(v)")
    database.close
  end

  # Prepares *sql* on *database*, and steps it to the end when it
  # prepares: the result code of whichever fails first (or of the last
  # step) and how long it all took.
  def self.prepare_and_step(database : Engine::Database, sql : String) : Outcome
    started = Time.instant
    code, statement = database.prepare(sql)
    if code == Engine::OK_CODE
      loop do
        code = statement.step
        break unless code == Engine::ROW_CODE
      end
      statement.finalize_statement
    end
    Outcome.new(code, (Time.instant - started).total_milliseconds.to_u32)
  end

  # On C and on Grant's engine: the rows a statement reads, stepped once
  # through, reset, then stepped again after *change_sql* runs on the same
  # connection; and the code its last step gave.
  def self.rows_after_change(change_sql : String) : { {Int32, Array(String)}, {Int32, Array(String)} }
    outcome = {:libsqlite3, :grant}.map do |engine|
      path = File.join(scratch, "#{engine}_schema_change.db")
      create_table_t(path)
      code, database = Engine.named(engine).open(path)
      raise "open #{code}" unless code == Engine::OK_CODE
      begin
        exec(database, "INSERT INTO t (v) VALUES ('old')")
        code, statement = database.prepare("SELECT v FROM t ORDER BY id")
        raise "prepare #{code}" unless code == Engine::OK_CODE
        list_of_rows = [] of String
        while statement.step == Engine::ROW_CODE
          list_of_rows << statement.column_text(0)
        end
        statement.reset
        exec(database, change_sql)
        last_code = Engine::ROW_CODE
        while (last_code = statement.step) == Engine::ROW_CODE
          list_of_rows << statement.column_text(0)
        end
        statement.finalize_statement
        {last_code, list_of_rows}
      ensure
        database.close
      end
    end
    {outcome[0], outcome[1]}
  end

  # Opens a new connection with busy_timeout *timeout* (no schema read yet)
  # on a database a `sqlite3` process holds EXCLUSIVE, runs each of
  # *list_of_sql* in turn (prepare, then step), and gives each outcome.
  def self.while_exclusive(engine : Symbol, timeout : UInt16, list_of_sql : Array(String)) : Array(Outcome)
    require_steady_clock
    path = File.join(scratch, "#{engine}_exclusive.db")
    create_table_t(path)
    shell = SQLiteEngineShell.new(path)
    code, database = Engine.named(engine).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    begin
      shell.run("BEGIN EXCLUSIVE; INSERT INTO t (v) VALUES ('held');")
      exec(database, "PRAGMA busy_timeout=#{timeout}")
      list_of_sql.map { |sql| prepare_and_step(database, sql) }
    ensure
      database.close
      shell.run("COMMIT;")
      shell.close
      check_file(path)
    end
  end

  def self.exec(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end
end

Spec.after_suite { FileUtils.rm_rf(BusyBudget.scratch) }

# What the examples below do with a run a slow machine disturbed (#429).
describe BusyBudget do
  describe ".undisturbed" do
    past, within = BusyBudget::PAST_THE_BUDGET * 2, BusyBudget::WITHIN_THE_BUDGET * 2
    busy = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_000_u32)
    done = BusyBudget::Outcome.new(Grant::SQLite3::Engine::DONE_CODE, 650_u32)

    it "runs a step again that got through between the two holds" do
      taken = [BusyBudget::HeldStep.new(done, 1_310_i64, true), BusyBudget::HeldStep.new(busy, 1_310_i64, false)]
      BusyBudget.undisturbed(past) { taken.shift }.should eq(busy)
      taken.should be_empty
    end

    it "runs a step again whose holds ended on the other side of busy_timeout" do
      taken = [BusyBudget::HeldStep.new(busy, 1_200_i64, false), BusyBudget::HeldStep.new(done, 610_i64, false)]
      BusyBudget.undisturbed(within) { taken.shift }.should eq(done)
      taken = [BusyBudget::HeldStep.new(done, 700_i64, false), BusyBudget::HeldStep.new(busy, 1_310_i64, false)]
      BusyBudget.undisturbed(past) { taken.shift }.should eq(busy)
      taken.should be_empty
    end

    it "keeps a wrong code whose holds were on time" do
      taken = [BusyBudget::HeldStep.new(done, 1_310_i64, false), BusyBudget::HeldStep.new(busy, 1_310_i64, false)]
      BusyBudget.undisturbed(past) { taken.shift }.should eq(done)
      taken.size.should eq(1)
    end

    context "at the boundary: the last rerun is on time" do
      it "takes it" do
        taken = [BusyBudget::HeldStep.new(done, 1_310_i64, true)] * 3 + [BusyBudget::HeldStep.new(busy, 1_310_i64, false)]
        BusyBudget.undisturbed(past) { taken.shift }.should eq(busy)
      end
    end

    context "just past the boundary: every rerun is disturbed" do
      it "gives the last outcome, for the example to refuse" do
        taken = [BusyBudget::HeldStep.new(done, 1_310_i64, true)] * 5
        BusyBudget.undisturbed(past) { taken.shift }.should_not eq(busy)
        taken.size.should eq(1)
      end
    end
  end

  describe BusyBudget::HeldStep do
    context "at the boundary: holds that end one sleep from busy_timeout" do
      it "counts the run" do
        outcome = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_000_u32)
        BusyBudget::HeldStep.new(outcome, 1_100_i64, false).disturbed?(1_300_u16).should be_false
        BusyBudget::HeldStep.new(outcome, 900_i64, false).disturbed?(600_u16).should be_false
      end
    end

    context "just past the boundary: holds that end nearer" do
      it "calls the run disturbed" do
        outcome = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_000_u32)
        BusyBudget::HeldStep.new(outcome, 1_099_i64, false).disturbed?(1_300_u16).should_not be_false
        BusyBudget::HeldStep.new(outcome, 901_i64, false).disturbed?(600_u16).should_not be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_transaction" do
    it "refuses a statement whose SHARED and RESERVED waits together pass busy_timeout, after about one timeout, as C does" do
      c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::PAST_THE_BUDGET, BusyBudget::PAST_THE_BUDGET])
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      BusyBudget.about?(c.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      BusyBudget.about?(engine.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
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
        engine.milliseconds.should be < BusyBudget::PAST_THE_BUDGET.to_u32 * 2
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
        BusyBudget.about?(engine.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  # PRAGMA journal_mode=WAL (sqlite3BtreeSetVersion) waits for SHARED to
  # read the header, then from that read transaction takes RESERVED with
  # no busy handler (another connection's write refuses it at once) and
  # waits for EXCLUSIVE while others read: every wait on the one handler
  # OP_JournalMode's step started (#216).
  describe "#enter_wal_mode" do
    it "refuses the switch whose SHARED and EXCLUSIVE waits together pass busy_timeout, after about one timeout, as C does" do
      c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::PAST_THE_BUDGET, BusyBudget::PAST_THE_BUDGET], second_lock: :shared)
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      BusyBudget.about?(c.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      BusyBudget.about?(engine.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
    end

    it "refuses the switch at once while another connection holds RESERVED, as C does" do
      c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::PAST_THE_BUDGET], first_lock: :reserved)
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      engine.milliseconds.should be < BusyBudget::AT_ONCE
    end

    context "at the boundary: two waits whose total stays within busy_timeout" do
      it "switches to WAL on both engines" do
        c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::WITHIN_THE_BUDGET, BusyBudget::WITHIN_THE_BUDGET], second_lock: :shared)
        {c.code, engine.code}.should eq({Grant::SQLite3::Engine::ROW_CODE, Grant::SQLite3::Engine::ROW_CODE})
      end
    end

    context "just past the boundary: two waits whose total passes busy_timeout" do
      it "refuses the switch with SQLITE_BUSY on both engines, before the second hold ends" do
        c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::PAST_THE_BUDGET, BusyBudget::PAST_THE_BUDGET], second_lock: :shared)
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.code.should_not eq(Grant::SQLite3::Engine::ROW_CODE)
        engine.milliseconds.should be < BusyBudget::PAST_THE_BUDGET.to_u32 * 2
      end
    end
  end

  describe "#busy_timeout=" do
    it "starts the busy handler over, as sqlite3_busy_timeout sets nBusy to 0" do
      BusyBudget.with_used_up_handler(5.milliseconds) do |database|
        database.pager.busy_timeout = 5.milliseconds
        database.pager.busy_handler.waited_for_another_try?.should be_true
      end
    end

    context "at the boundary: a 1 ms timeout" do
      it "gives the handler one wait" do
        BusyBudget.with_used_up_handler(1.millisecond) do |database|
          database.pager.busy_timeout = 1.millisecond
          database.pager.busy_handler.waited_for_another_try?.should be_true
        end
      end
    end

    context "just past the boundary: a zero timeout" do
      it "gives the handler no wait" do
        BusyBudget.with_used_up_handler(1.millisecond) do |database|
          database.pager.busy_timeout = Time::Span.zero
          database.pager.busy_handler.waited_for_another_try?.should be_false
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PreparedQuery do
  describe "#step" do
    it "starts the statement's busy handler over, as sqlite3VdbeExec sets nBusy to 0" do
      BusyBudget.with_used_up_handler(5.milliseconds) do |database|
        Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1").step.should be_true
        database.pager.busy_handler.waited_for_another_try?.should be_true
      end
    end

    context "at the boundary: a finished query" do
      it "returns false and leaves the handler as it was" do
        BusyBudget.with_used_up_handler(5.milliseconds) do |database|
          query = Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1")
          query.step.should be_true
          query.step.should be_false
          while database.pager.busy_handler.waited_for_another_try?
          end
          query.step.should be_false
          database.pager.busy_handler.waited_for_another_try?.should be_false
        end
      end
    end

    context "just past the boundary: a query the step does not start" do
      it "leaves a used-up handler used up" do
        BusyBudget.with_used_up_handler(5.milliseconds) do |database|
          Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1")
          database.pager.busy_handler.waited_for_another_try?.should be_false
        end
      end
    end
  end

  describe "#step_on_started_busy_handler" do
    it "steps on the handler as the caller left it" do
      BusyBudget.with_used_up_handler(5.milliseconds) do |database|
        Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1").step_on_started_busy_handler.should be_true
        database.pager.busy_handler.waited_for_another_try?.should be_false
      end
    end

    context "at the boundary: a handler the caller just started" do
      it "keeps its waits for the statement" do
        BusyBudget.with_used_up_handler(5.milliseconds) do |database|
          database.pager.start_busy_handler
          Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1").step_on_started_busy_handler.should be_true
          database.pager.busy_handler.waited_for_another_try?.should be_true
        end
      end
    end

    context "just past the boundary: a finished query" do
      it "returns false" do
        BusyBudget.with_used_up_handler(5.milliseconds) do |database|
          query = Grant::SQLiteEngine::Query::Session.new(database).prepare("SELECT 1")
          query.step_on_started_busy_handler.should be_true
          query.step_on_started_busy_handler.should be_false
        end
      end
    end
  end
end

# sqlite3_prepare sets nBusy to 0 when it ends, and a PRAGMA starts it over
# before it compiles (the SQLITE_FCNTL_PRAGMA file control); between them a
# prepare's schema read waits on the handler as the last step left it.
# Each case runs on a new connection (its schema not yet read) while a
# `sqlite3` process holds EXCLUSIVE: `BEGIN IMMEDIATE` (which compiles
# without the schema) uses up the handler in its step, then each later
# statement's prepare reads the schema.
describe Grant::SQLite3::Engine::GrantEngine::Database do
  describe "#prepare" do
    it "starts the handler over for a PRAGMA that reads the schema, as C's SQLITE_FCNTL_PRAGMA does" do
      list_of_sql = ["BEGIN IMMEDIATE", "PRAGMA table_info(t)"]
      {:libsqlite3, :grant}.each do |engine|
        used_up, pragma = BusyBudget.while_exclusive(engine, BusyBudget::SHORT_TIMEOUT, list_of_sql)
        {engine, used_up.code, pragma.code}.should eq({engine, BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        {engine, BusyBudget.about?(pragma.milliseconds, BusyBudget::SHORT_TIMEOUT)}.should eq({engine, true})
      end
    end

    context "at the boundary: the prepare after one the used-up handler refused" do
      it "waits a full timeout, as sqlite3_prepare's end set nBusy to 0" do
        list_of_sql = ["BEGIN IMMEDIATE", BusyBudget::SELECT, BusyBudget::SELECT]
        {:libsqlite3, :grant}.each do |engine|
          _used_up, _refused, after_a_prepare = BusyBudget.while_exclusive(engine, BusyBudget::SHORT_TIMEOUT, list_of_sql)
          {engine, after_a_prepare.code}.should eq({engine, BusyBudget::BUSY_CODE})
          {engine, BusyBudget.about?(after_a_prepare.milliseconds, BusyBudget::SHORT_TIMEOUT)}.should eq({engine, true})
        end
      end
    end

    context "just past the boundary: the first prepare after a step used up the handler" do
      it "refuses the schema read at once, as C's nBusy of -1 does" do
        list_of_sql = ["BEGIN IMMEDIATE", BusyBudget::SELECT]
        {:libsqlite3, :grant}.each do |engine|
          used_up, refused = BusyBudget.while_exclusive(engine, BusyBudget::SHORT_TIMEOUT, list_of_sql)
          {engine, used_up.code, refused.code}.should eq({engine, BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
          {engine, BusyBudget.about?(used_up.milliseconds, BusyBudget::SHORT_TIMEOUT)}.should eq({engine, true})
          refused.code.should_not eq(Grant::SQLite3::Engine::OK_CODE)
          {engine, refused.milliseconds < BusyBudget::AT_ONCE}.should eq({engine, true})
        end
      end
    end
  end
end

# A statement prepared before another statement on the same connection
# drops and creates its table again (the root page moves) compiles again
# when it next steps, as sqlite3_step re-prepares on SQLITE_SCHEMA; the
# driver's step must reach that recompile too.
describe Grant::SQLite3::Engine::GrantEngine::PreparedStatement do
  describe "#step" do
    it "reads the new table after a schema change, as C does" do
      c, engine = BusyBudget.rows_after_change("DROP TABLE t; CREATE TABLE filler(x); INSERT INTO filler VALUES (zeroblob(5000)); " \
                                               "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t (v) VALUES ('new 1'), ('new 2')")
      engine.should eq(c)
      c.should eq({Grant::SQLite3::Engine::DONE_CODE, ["old", "new 1", "new 2"]})
    end

    context "at the boundary: a change that leaves the schema as it was" do
      it "reads the table's new rows on the same plan, as C does" do
        c, engine = BusyBudget.rows_after_change("INSERT INTO t (v) VALUES ('new')")
        engine.should eq(c)
        c.should eq({Grant::SQLite3::Engine::DONE_CODE, ["old", "old", "new"]})
      end
    end

    context "just past the boundary: the table is dropped" do
      it "fails the step as C does" do
        c, engine = BusyBudget.rows_after_change("DROP TABLE t")
        engine.should eq(c)
        engine[0].should_not eq(Grant::SQLite3::Engine::DONE_CODE)
      end
    end
  end
end
