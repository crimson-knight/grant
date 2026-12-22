require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/sqlite_engine/busy_clock"
require "../../support/sqlite_engine/reference_library"
require "../../support/sqlite_engine/sqlite3_shell"

# C SQLite gives one statement one busy budget: sqlite3VdbeExec sets
# db->busyHandler.nBusy to 0 as each step starts, and every lock wait of
# that step (the SHARED wait in pager_wait_on_lock, the RESERVED retries
# in sqlite3BtreeBeginTrans, the EXCLUSIVE wait at commit) counts calls on
# that one handler, so busy_timeout bounds the step's total sleep (#216).
#
# Each case prepares an INSERT, then a `sqlite3` process holds EXCLUSIVE
# and after it RESERVED, while the INSERT steps with busy_timeout 1000: the
# INSERT waits for SHARED, then for RESERVED. Both engines run it, on a
# rollback journal, and must give the same result after the same waits.
#
# The holds last until the statement has waited so long (`BusyClock`), not
# for a time on the wall: the process goes from one lock to the next inside
# a wait of the statement, which so never finds the file free between them
# (#429).
module BusyBudget
  alias Engine = Grant::SQLite3::Engine

  # SQLITE_BUSY.
  BUSY_CODE                 =         5
  BUSY_TIMEOUT_MILLISECONDS = 1_000_u16
  # The first of two holds, in milliseconds of waiting.
  FIRST_HOLD = 650_u16
  # The second hold that ends as the statement's budget does, in time for
  # its last try, and the one that ends 1 ms later, too late for it.
  LAST_SECOND_HOLD     = 350_u16
  TOO_LONG_SECOND_HOLD = 351_u16
  # Two of these stay well within one budget. The handler sleeps 1, 2, 5,
  # 10, 15, 20, 25, 25, 25, 50, 50, then 100 ms at a time, so the first try
  # after one hold comes at 328 ms, and after two at 628 ms.
  SHORT_HOLD               = 300_u16
  WAIT_FOR_ONE_SHORT_HOLD  = 328_u16
  WAIT_FOR_TWO_SHORT_HOLDS = 628_u16

  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_busy_budget").tap { |path| Dir.mkdir_p(path) } }

  # A statement's result code, and how long its busy handler asked to wait.
  record Outcome, code : Int32, waited_milliseconds : UInt32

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
  # holds *first_lock* for the first of *list_of_holds* (milliseconds of
  # the statement's waiting), then *second_lock* for the second, if any.
  def self.step_while_held(engine : Symbol, sql : String, list_of_holds : Array(UInt16),
                           first_lock : HeldLock = HeldLock::Exclusive, second_lock : HeldLock = HeldLock::Reserved) : Outcome
    path = File.join(scratch, "#{engine}_#{first_lock}_#{second_lock}_#{list_of_holds.join('_')}.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    code, database = Engine.named(engine).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    exec(database, "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); " \
                   "PRAGMA busy_timeout=#{BUSY_TIMEOUT_MILLISECONDS}")
    code, statement = database.prepare(sql)
    raise "prepare #{code} #{database.error_message}" unless code == Engine::OK_CODE
    shell = SQLiteEngineShell.new(path, busy_timeout: 10_000)
    begin
      hold(shell, first_lock.taking_sql("first"))
      clock = BusyClock.new
      ends_at = list_of_holds[0].to_u32
      if second = list_of_holds[1]?
        clock.at(ends_at) { hold(shell, "COMMIT;\n#{second_lock.taking_sql("second")}") }
        ends_at += second
      end
      clock.at(ends_at) { hold(shell, "COMMIT;") }
      code = clock.run_with_c { statement.step }
      statement.finalize_statement
      outcome = Outcome.new(code, clock.waited_milliseconds)
      clock.finish
      check_holds(shell)
      outcome
    ensure
      shell.close
      database.close
    end
  end

  # Moves the `sqlite3` process to the lock *sql* takes, or to none, and
  # returns once it has: the process makes a file after running *sql*. This
  # runs inside C's busy handler, so it blocks the thread instead of
  # switching fibers (see `BusyClock#at`).
  def self.hold(shell : SQLiteEngineShell, sql : String) : Nil
    done = "#{shell.path}-held"
    File.delete?(done)
    shell.send_without_waiting("#{sql}\n.system touch '#{done}'")
    started = Time.instant
    until File.exists?(done)
      raise "sqlite3 did not answer #{sql.inspect}" if Time.instant - started > 60.seconds
      BusyClock.block_thread(1.millisecond)
    end
  end

  # Raises when the `sqlite3` process printed an error for any hold.
  def self.check_holds(shell : SQLiteEngineShell) : Nil
    errors = shell.run("").select(&.starts_with?("error: "))
    raise "a hold failed: #{errors}" unless errors.empty?
  end

  INSERT = "INSERT INTO t (v) VALUES ('waiter')"
  SELECT = "SELECT count(*) FROM t"
  WAL    = "PRAGMA journal_mode=WAL"
  # Each of the waits below lasts one busy_timeout of this many
  # milliseconds, or none.
  SHORT_TIMEOUT = 300_u16

  # C SQLite and Grant's engine; Grant's alone with the library macOS
  # ships, whose busy handler asks for other sleeps than upstream's (it
  # does not cut the last one short), so counting them says nothing.
  class_getter list_of_engines : Array(Symbol) do
    SQLiteEngineReferenceLibrary.apple_build? ? [:grant] : [:libsqlite3, :grant]
  end

  # The outcome on each engine (see `step_while_held`).
  def self.on_each(sql : String, list_of_holds : Array(UInt16), first_lock : HeldLock = HeldLock::Exclusive,
                   second_lock : HeldLock = HeldLock::Reserved) : Array({Symbol, Outcome})
    list_of_engines.map { |engine| {engine, step_while_held(engine, sql, list_of_holds, first_lock, second_lock)} }
  end

  # Every engine giving *code* after *waited_milliseconds*.
  def self.each_giving(code : Int32, waited_milliseconds : UInt16) : Array({Symbol, Outcome})
    list_of_engines.map { |engine| {engine, Outcome.new(code, waited_milliseconds.to_u32)} }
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
    exec(database, "PRAGMA journal_mode=DELETE; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")
    database.close
  end

  # Prepares *sql* on *database*, and steps it to the end when it
  # prepares: the result code of whichever fails first (or of the last
  # step) and how long the busy handler asked to wait in all.
  def self.prepare_and_step(database : Engine::Database, sql : String) : Outcome
    clock = BusyClock.new
    code = Engine::OK_CODE
    clock.run_with_c do
      code, statement = database.prepare(sql)
      if code == Engine::OK_CODE
        loop do
          code = statement.step
          break unless code == Engine::ROW_CODE
        end
        statement.finalize_statement
      end
    end
    Outcome.new(code, clock.waited_milliseconds)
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
    end
  end

  def self.exec(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end
end

Spec.after_suite { FileUtils.rm_rf(BusyBudget.scratch) }

if SQLiteEngineReferenceLibrary.apple_build?
  describe BusyBudget do
    pending "waits as C SQLite does (macOS's own library sleeps in other steps; link an upstream build to compare)"
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_transaction" do
    it "waits for SHARED and RESERVED on one budget, as C does" do
      list_of_outcomes = BusyBudget.on_each(BusyBudget::INSERT, [BusyBudget::SHORT_HOLD, BusyBudget::SHORT_HOLD])
      list_of_outcomes.should eq(BusyBudget.each_giving(Grant::SQLite3::Engine::DONE_CODE, BusyBudget::WAIT_FOR_TWO_SHORT_HOLDS))
    end

    context "at the boundary: two waits whose total is busy_timeout" do
      it "inserts the row on its last try, on both engines" do
        list_of_outcomes = BusyBudget.on_each(BusyBudget::INSERT, [BusyBudget::FIRST_HOLD, BusyBudget::LAST_SECOND_HOLD])
        list_of_outcomes.should eq(BusyBudget.each_giving(Grant::SQLite3::Engine::DONE_CODE, BusyBudget::BUSY_TIMEOUT_MILLISECONDS))
      end
    end

    context "just past the boundary: two waits whose total is 1 ms past busy_timeout" do
      it "refuses the INSERT with SQLITE_BUSY after one timeout, on both engines" do
        list_of_outcomes = BusyBudget.on_each(BusyBudget::INSERT, [BusyBudget::FIRST_HOLD, BusyBudget::TOO_LONG_SECOND_HOLD])
        list_of_outcomes.should eq(BusyBudget.each_giving(BusyBudget::BUSY_CODE, BusyBudget::BUSY_TIMEOUT_MILLISECONDS))
        list_of_outcomes.map(&.last.code).should_not contain(Grant::SQLite3::Engine::DONE_CODE)
      end
    end
  end

  describe "#begin_statement_read" do
    it "waits for SHARED and reads the row the other connection committed, as C does" do
      list_of_outcomes = BusyBudget.on_each(BusyBudget::SELECT, [BusyBudget::SHORT_HOLD])
      list_of_outcomes.should eq(BusyBudget.each_giving(Grant::SQLite3::Engine::ROW_CODE, BusyBudget::WAIT_FOR_ONE_SHORT_HOLD))
    end

    context "at the boundary: a hold as long as busy_timeout" do
      it "reads on its last try, on both engines" do
        list_of_outcomes = BusyBudget.on_each(BusyBudget::SELECT, [BusyBudget::BUSY_TIMEOUT_MILLISECONDS])
        list_of_outcomes.should eq(BusyBudget.each_giving(Grant::SQLite3::Engine::ROW_CODE, BusyBudget::BUSY_TIMEOUT_MILLISECONDS))
      end
    end

    context "just past the boundary: a hold 1 ms longer than busy_timeout" do
      it "refuses the read with SQLITE_BUSY after one timeout, on both engines" do
        list_of_outcomes = BusyBudget.on_each(BusyBudget::SELECT, [BusyBudget::BUSY_TIMEOUT_MILLISECONDS + 1_u16])
        list_of_outcomes.should eq(BusyBudget.each_giving(BusyBudget::BUSY_CODE, BusyBudget::BUSY_TIMEOUT_MILLISECONDS))
        list_of_outcomes.map(&.last.code).should_not contain(Grant::SQLite3::Engine::ROW_CODE)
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
    it "waits for SHARED and EXCLUSIVE on one budget, as C does" do
      list_of_outcomes = BusyBudget.on_each(BusyBudget::WAL, [BusyBudget::SHORT_HOLD, BusyBudget::SHORT_HOLD], second_lock: :shared)
      list_of_outcomes.should eq(BusyBudget.each_giving(Grant::SQLite3::Engine::ROW_CODE, BusyBudget::WAIT_FOR_TWO_SHORT_HOLDS))
    end

    it "refuses the switch at once while another connection holds RESERVED, as C does" do
      list_of_outcomes = BusyBudget.on_each(BusyBudget::WAL, [BusyBudget::FIRST_HOLD], first_lock: :reserved)
      list_of_outcomes.should eq(BusyBudget.each_giving(BusyBudget::BUSY_CODE, 0))
    end

    context "at the boundary: two waits whose total is busy_timeout" do
      it "switches to WAL on its last try, on both engines" do
        list_of_outcomes = BusyBudget.on_each(BusyBudget::WAL, [BusyBudget::FIRST_HOLD, BusyBudget::LAST_SECOND_HOLD], second_lock: :shared)
        list_of_outcomes.should eq(BusyBudget.each_giving(Grant::SQLite3::Engine::ROW_CODE, BusyBudget::BUSY_TIMEOUT_MILLISECONDS))
      end
    end

    context "just past the boundary: two waits whose total is 1 ms past busy_timeout" do
      it "refuses the switch with SQLITE_BUSY after one timeout, on both engines" do
        list_of_outcomes = BusyBudget.on_each(BusyBudget::WAL, [BusyBudget::FIRST_HOLD, BusyBudget::TOO_LONG_SECOND_HOLD], second_lock: :shared)
        list_of_outcomes.should eq(BusyBudget.each_giving(BusyBudget::BUSY_CODE, BusyBudget::BUSY_TIMEOUT_MILLISECONDS))
        list_of_outcomes.map(&.last.code).should_not contain(Grant::SQLite3::Engine::ROW_CODE)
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
      BusyBudget.list_of_engines.each do |engine|
        used_up, pragma = BusyBudget.while_exclusive(engine, BusyBudget::SHORT_TIMEOUT, list_of_sql)
        {engine, used_up.code, pragma.code}.should eq({engine, BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        {engine, pragma.waited_milliseconds}.should eq({engine, BusyBudget::SHORT_TIMEOUT})
      end
    end

    context "at the boundary: the prepare after one the used-up handler refused" do
      it "waits a full timeout, as sqlite3_prepare's end set nBusy to 0" do
        list_of_sql = ["BEGIN IMMEDIATE", BusyBudget::SELECT, BusyBudget::SELECT]
        BusyBudget.list_of_engines.each do |engine|
          _used_up, _refused, after_a_prepare = BusyBudget.while_exclusive(engine, BusyBudget::SHORT_TIMEOUT, list_of_sql)
          {engine, after_a_prepare.code}.should eq({engine, BusyBudget::BUSY_CODE})
          {engine, after_a_prepare.waited_milliseconds}.should eq({engine, BusyBudget::SHORT_TIMEOUT})
        end
      end
    end

    context "just past the boundary: the first prepare after a step used up the handler" do
      it "refuses the schema read at once, as C's nBusy of -1 does" do
        list_of_sql = ["BEGIN IMMEDIATE", BusyBudget::SELECT]
        BusyBudget.list_of_engines.each do |engine|
          used_up, refused = BusyBudget.while_exclusive(engine, BusyBudget::SHORT_TIMEOUT, list_of_sql)
          {engine, used_up.code, refused.code}.should eq({engine, BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
          {engine, used_up.waited_milliseconds}.should eq({engine, BusyBudget::SHORT_TIMEOUT})
          refused.code.should_not eq(Grant::SQLite3::Engine::OK_CODE)
          {engine, refused.waited_milliseconds}.should eq({engine, 0})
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
