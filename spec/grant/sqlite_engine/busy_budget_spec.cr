require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/crystal_compiler"
require "../../support/sqlite_engine/sqlite3_shell"
require "../../support/sqlite_engine/file_check"

# C SQLite gives one statement one busy budget: sqlite3VdbeExec sets
# db->busyHandler.nBusy to 0 as each step starts, and every lock wait of
# that step (the SHARED wait in pager_wait_on_lock, the RESERVED retries
# in sqlite3BtreeBeginTrans, the EXCLUSIVE wait at commit) counts calls on
# that one handler, so busy_timeout bounds the step's total sleep (#216).
#
# Each case prepares a statement in a helper process (so C SQLite's blocking
# sleep never stalls the spec's fibers) while one or two `sqlite3` processes
# hold locks that let go only on a signal from the spec. Every expected wait
# is measured from the moment each lock was in fact taken or released. Both
# engines run every case, on a rollback journal, and must give the same
# result in about the same time.
module BusyBudget
  alias Engine = Grant::SQLite3::Engine

  HELPER_SOURCE = Path[__DIR__] / ".." / ".." / "support" / "sqlite_engine" / "busy_budget_helper.cr"
  # How long the spec waits for the helper process before calling it hung.
  HELPER_TIMEOUT = 30.seconds

  # SQLITE_BUSY.
  BUSY_CODE                 =         5
  BUSY_TIMEOUT_MILLISECONDS = 1_500_u16
  # Two holds that together pass one 1,500 ms budget (2,100 ms in all), while
  # each hold alone stays under 1,500 ms so an engine that gives each wait its
  # own budget would succeed instead of returning SQLITE_BUSY (#216).
  PAST_FIRST_HOLD  =   900_u16
  PAST_SECOND_HOLD = 1_200_u16
  # Two 250 ms holds: 500 ms of waiting, well within one 1,500 ms budget.
  WITHIN_THE_BUDGET = 250_u16
  # A single hold that outlasts one 1,500 ms budget; released as soon as the
  # waiting statement gives up.
  OUTLASTS_THE_BUDGET = 2_500_u16
  # How far a measured wait may fall short of the timeout it should
  # match, and how far past it a loaded runner may carry it.
  SHORT_BY = 200_u16
  LATE_BY  = 700_u16

  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_busy_budget").tap { |path| Dir.mkdir_p(path) } }
  class_property helper_path : String = ""

  # Compiles the waiter helper binary once per suite inside `scratch`.
  def self.ensure_helper_built : String
    return helper_path unless helper_path.empty?
    binary_path = File.join(scratch, "busy_budget_helper")
    arguments = ["build", "--no-color", "-o", binary_path, HELPER_SOURCE.normalize.to_s]
    if link_flags = ENV["SPEC_GROUP_LINK_FLAGS"]?
      arguments << "--link-flags" << link_flags unless link_flags.empty?
    end
    output = IO::Memory.new
    status = Process.run(spec_crystal_compiler, arguments, output: output, error: output, chdir: File.expand_path("../../..", __DIR__))
    raise "building the busy budget helper failed:\n#{output}" unless status.success?
    self.helper_path = binary_path
  end

  # What one held step produced, with every timing measured from the actual
  # moments the locks were taken or released.
  struct Outcome
    getter code : Int32
    getter milliseconds : UInt32
    getter first_hold_milliseconds : UInt32
    getter held_milliseconds : UInt32
    getter wait_after_first_release_milliseconds : UInt32
    getter? finished_before_release : Bool

    def initialize(@code : Int32, @milliseconds : UInt32, @first_hold_milliseconds : UInt32 = 0_u32,
                   @held_milliseconds : UInt32 = 0_u32, @wait_after_first_release_milliseconds : UInt32 = 0_u32,
                   @finished_before_release : Bool = false)
    end
  end

  # Reply read from the waiter helper process's standard output.
  private struct WaiterReply
    getter code : Int32
    getter milliseconds : UInt32
    getter error : String

    def initialize(@code : Int32, @milliseconds : UInt32, @error : String = "")
    end
  end

  # How often a step is held again after a disturbed run.
  RERUNS = 3_u8
  # A busy handler's longest sleep between two tries, in milliseconds.
  LONGEST_SLEEP = 100_u16

  # One held step: how long the locks were in fact held after the step began,
  # whether the step got through while the file was unlocked between the two
  # holds (issue #429), and whether two holds were planned.
  struct HeldStep
    getter outcome : Outcome
    getter held_milliseconds : UInt32
    getter? passed_between : Bool
    getter? expects_two_holds : Bool

    def initialize(@outcome : Outcome, @held_milliseconds : UInt32, @passed_between : Bool,
                   @expects_two_holds : Bool = false)
    end

    # Whether the run says nothing about the engine: the step met the
    # unlocked moment between two holds, the first of two holds itself
    # stretched near busy_timeout before letting go, or a slow machine moved
    # the end of the holds, planned to last *planned* milliseconds, to the
    # other side of busy_timeout.
    def disturbed?(planned : UInt16) : Bool
      return true if @passed_between
      if @expects_two_holds && @outcome.first_hold_milliseconds >= BUSY_TIMEOUT_MILLISECONDS - LONGEST_SLEEP
        return true
      end
      if planned > BUSY_TIMEOUT_MILLISECONDS
        return false if @outcome.finished_before_release?
        @held_milliseconds < BUSY_TIMEOUT_MILLISECONDS + LONGEST_SLEEP
      else
        @held_milliseconds > BUSY_TIMEOUT_MILLISECONDS - LONGEST_SLEEP
      end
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

  # Steps *sql* (prepared first) on *engine* while one or two `sqlite3`
  # processes hold *first_lock* for the first of *list_of_holds*
  # (milliseconds), then *second_lock* for the second, if any; each lock lets
  # go on a signal from the spec.
  def self.step_while_held(engine : Symbol, sql : String, list_of_holds : Array(UInt16),
                           first_lock : HeldLock = HeldLock::Exclusive, second_lock : HeldLock = HeldLock::Reserved) : Outcome
    undisturbed(list_of_holds.sum) { held_step(engine, sql, list_of_holds, first_lock, second_lock) }
  end

  # Prints what a step that got through before the second hold left: its
  # row, or WAL mode.
  PRINT_PASSED = "SELECT 'passed' FROM t WHERE v = 'waiter';\nPRAGMA journal_mode;"

  private def self.elapsed_milliseconds(from : Time::Instant, to : Time::Instant) : UInt32
    milliseconds = (to - from).total_milliseconds
    milliseconds <= 0.0 ? 0_u32 : Math.min(milliseconds, UInt32::MAX.to_f64).to_u32
  end

  # Starts the waiter helper process for *engine*, *path*, and *sql*, waiting
  # up to *ready_timeout* for its `"ready"` line and terminating the helper on
  # any failure.
  def self.start_waiter(engine : Symbol, path : String, sql : String,
                        ready_timeout : Time::Span = HELPER_TIMEOUT) : Process
    helper = Process.new(
      ensure_helper_built,
      [engine.to_s, path, BUSY_TIMEOUT_MILLISECONDS.to_s, sql],
      input: Process::Redirect::Pipe,
      output: Process::Redirect::Pipe,
      error: Process::Redirect::Pipe
    )
    helper.output.read_timeout = ready_timeout
    helper.error.read_timeout = ready_timeout
    waited = false
    begin
      ready_line = helper.output.gets
      unless ready_line == "ready"
        error_text = helper.error.gets_to_end
        helper.wait
        waited = true
        raise "busy_budget_helper failed before ready (#{ready_line.inspect}): #{error_text}"
      end
      helper
    rescue error : Exception
      unless waited
        helper.input.close unless helper.input.closed?
        helper.terminate(graceful: false) unless helper.terminated?
        helper.wait
      end
      raise error
    end
  end

  # The helper's exit code, output and errors for *arguments*, with no signal
  # to step.
  def self.run_helper_arguments(arguments : Array(String)) : {Int32, String, String}
    output, error = IO::Memory.new, IO::Memory.new
    status = Process.run(ensure_helper_built, arguments, output: output, error: error)
    {status.exit_code, output.to_s, error.to_s}
  end

  # The helper's exit code, output and errors for *timeout*, with no signal
  # to step.
  def self.run_helper(timeout : String) : {Int32, String, String}
    path = File.join(scratch, "helper_arguments.db")
    create_table_t(path)
    run_helper_arguments(["grant", path, timeout, SELECT])
  end

  private def self.receive_waiter(helper : Process, done_channel : Channel(WaiterReply)) : WaiterReply
    select
    when received = done_channel.receive
      received
    when timeout(HELPER_TIMEOUT)
      helper.terminate(graceful: false)
      raise "busy_budget_helper did not finish within #{HELPER_TIMEOUT}"
    end
  end

  private def self.held_step(engine : Symbol, sql : String, list_of_holds : Array(UInt16), first_lock : HeldLock,
                             second_lock : HeldLock) : HeldStep
    path = File.join(scratch, "#{engine}_#{first_lock}_#{second_lock}_#{list_of_holds.join('_')}.db")
    create_table_t(path)
    helper = start_waiter(engine, path, sql)
    expects_two_holds = list_of_holds.size > 1
    # When the second lock is SHARED (PRAGMA journal_mode=WAL), hold SHARED on
    # a second `sqlite3` process before the first takes PENDING: rolling back
    # the first releases PENDING with zero unlock gap while SHARED stays held.
    use_pending_handoff = expects_two_holds && second_lock.shared?
    shell : SQLiteEngineShell? = nil
    second_shell : SQLiteEngineShell? = nil
    done_channel = Channel(WaiterReply).new(1)
    started = Time.instant
    first_released = started
    last_released = started
    finished = started
    passed_between = false
    finished_before_release = false
    reply = WaiterReply.new(0, 0_u32, "missing waiter reply")
    begin
      primary_shell = SQLiteEngineShell.new(path, busy_timeout: use_pending_handoff ? 0 : 10_000)
      shell = primary_shell
      if use_pending_handoff
        reader_shell = SQLiteEngineShell.new(path)
        second_shell = reader_shell
        reader_shell.run(second_lock.taking_sql("second"), drain_errors: false)
        primary_shell.run(HeldLock::Reserved.taking_sql("first"), drain_errors: false)
        pending_lines = primary_shell.run("COMMIT;")
        raise "expected PENDING hold while reader holds SHARED, got: #{pending_lines}" unless SQLiteEngineShell.busy?(pending_lines)
      else
        primary_shell.run(first_lock.taking_sql("first"), drain_errors: false)
      end

      spawn do
        begin
          line = helper.output.gets
          if line && line.starts_with?("done ")
            parts = line.split(' ', 3)
            done_channel.send(WaiterReply.new(parts[1].to_i32, parts[2].to_u32))
          else
            done_channel.send(WaiterReply.new(0, 0_u32, "unexpected output #{line.inspect}: #{helper.error.gets_to_end}"))
          end
        rescue error : Exception
          done_channel.send(WaiterReply.new(0, 0_u32, error.message || error.class.name))
        end
      end

      started = Time.instant
      helper.input.puts("step")
      helper.input.flush

      # Hold 1: let the lock go on a signal once Hold 1's time elapses, or at
      # once if the waiting statement already returned.
      select
      when early = done_channel.receive
        finished = Time.instant
        reply = early
        finished_before_release = true
        if use_pending_handoff
          primary_shell.run("ROLLBACK;", drain_errors: false)
          first_released = Time.instant
          last_released = first_released
          if reader_shell = second_shell
            reader_shell.run("COMMIT;", drain_errors: false)
            last_released = Time.instant
          end
        else
          primary_shell.run("COMMIT;", drain_errors: false)
          first_released = Time.instant
          last_released = first_released
        end
      when timeout(list_of_holds[0].milliseconds)
        if second_hold = list_of_holds[1]?
          if use_pending_handoff
            primary_shell.run("ROLLBACK;", drain_errors: false)
            first_released = Time.instant
          else
            lines = primary_shell.run("COMMIT;\n#{second_lock.taking_sql("second")}\n#{PRINT_PASSED}", drain_errors: false)
            first_released = Time.instant
            passed_between = lines.includes?("passed") || lines.includes?("wal")
          end

          # Hold 2: release on a signal once Hold 2's time elapses, or at once
          # if the statement gives up while Lock 2 is still held.
          select
          when during_second = done_channel.receive
            finished = Time.instant
            reply = during_second
            finished_before_release = true
            release_holder = second_shell || primary_shell
            release_holder.run("COMMIT;", drain_errors: false)
            last_released = Time.instant
          when timeout(second_hold.milliseconds)
            release_holder = second_shell || primary_shell
            release_holder.run("COMMIT;", drain_errors: false)
            last_released = Time.instant
            reply = receive_waiter(helper, done_channel)
            finished = Time.instant
          end
        else
          primary_shell.run("COMMIT;", drain_errors: false)
          first_released = Time.instant
          last_released = first_released
          reply = receive_waiter(helper, done_channel)
          finished = Time.instant
        end
      end

      raise "busy_budget_helper failed: #{reply.error}" unless reply.error.empty?
      first_hold_ms = elapsed_milliseconds(started, first_released)
      held_ms = elapsed_milliseconds(started, last_released)
      wait_after_first_ms = elapsed_milliseconds(first_released, finished)
      outcome = Outcome.new(
        code: reply.code,
        milliseconds: reply.milliseconds,
        first_hold_milliseconds: first_hold_ms,
        held_milliseconds: held_ms,
        wait_after_first_release_milliseconds: wait_after_first_ms,
        finished_before_release: finished_before_release
      )
      HeldStep.new(outcome, held_ms, passed_between, expects_two_holds)
    ensure
      if primary_shell = shell
        primary_shell.close
      end
      if reader_shell = second_shell
        reader_shell.close
      end
      helper.input.close unless helper.input.closed?
      status = helper.wait
      check_file(path) if status.success?
    end
  end

  # Which rows there are depends on which hold was in time; the file is
  # sound, and its index has them, each time.
  private def self.check_file(path : String) : Nil
    shell = SQLiteEngineShell.new(path)
    list_of_rows = begin
      shell.run("SELECT v FROM t NOT INDEXED;")
    ensure
      shell.close
    end
    SQLiteFileCheck.expect_sound(path, list_of_rows, column: "v")
  end

  INSERT = "INSERT INTO t (v) VALUES ('waiter')"
  SELECT = "SELECT count(*) FROM t"
  WAL    = "PRAGMA journal_mode=WAL"
  # Each of the waits below lasts one busy_timeout of this many
  # milliseconds, or none.
  SHORT_TIMEOUT = 600_u16
  # A wait that ends at once, the busy handler having no call left.
  AT_ONCE = 250_u32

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
    floor = target > SHORT_BY ? (target - SHORT_BY).to_u32 : 0_u32
    milliseconds >= floor && milliseconds <= target.to_u32 + LATE_BY.to_u32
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
    Outcome.new(code, elapsed_milliseconds(started, Time.instant))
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
    database : Engine::Database? = nil
    lock_held = false
    begin
      code, opened = Engine.named(engine).open(path)
      database = opened
      raise "open #{code}" unless code == Engine::OK_CODE
      shell.run("BEGIN EXCLUSIVE; INSERT INTO t (v) VALUES ('held');", drain_errors: false)
      lock_held = true
      exec(opened, "PRAGMA busy_timeout=#{timeout}")
      list_of_sql.map { |sql| prepare_and_step(opened, sql) }
    ensure
      if opened = database
        opened.close
      end
      shell.run("COMMIT;", drain_errors: false) if lock_held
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

# What the examples below do with a run a slow machine disturbed (#362, #429).
describe BusyBudget do
  describe ".undisturbed" do
    past = BusyBudget::PAST_FIRST_HOLD + BusyBudget::PAST_SECOND_HOLD
    within = BusyBudget::WITHIN_THE_BUDGET * 2
    busy = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_500_u32, first_hold_milliseconds: 900_u32,
      held_milliseconds: 1_510_u32, wait_after_first_release_milliseconds: 600_u32, finished_before_release: true)
    done = BusyBudget::Outcome.new(Grant::SQLite3::Engine::DONE_CODE, 500_u32, first_hold_milliseconds: 250_u32,
      held_milliseconds: 510_u32, wait_after_first_release_milliseconds: 250_u32, finished_before_release: false)

    it "runs a step again that got through between the two holds" do
      taken = [BusyBudget::HeldStep.new(done, 2_110_u32, true, true), BusyBudget::HeldStep.new(busy, 1_510_u32, false, true)]
      BusyBudget.undisturbed(past) { taken.shift }.should eq(busy)
      taken.should be_empty
    end

    it "runs a step again whose holds ended on the other side of busy_timeout" do
      taken = [BusyBudget::HeldStep.new(busy, 1_650_u32, false), BusyBudget::HeldStep.new(done, 510_u32, false)]
      BusyBudget.undisturbed(within) { taken.shift }.should eq(done)
      taken = [BusyBudget::HeldStep.new(done, 1_200_u32, false), BusyBudget::HeldStep.new(busy, 1_650_u32, false)]
      BusyBudget.undisturbed(past) { taken.shift }.should eq(busy)
      taken.should be_empty
    end

    it "keeps a wrong code whose holds were on time" do
      taken = [BusyBudget::HeldStep.new(done, 2_110_u32, false, true), BusyBudget::HeldStep.new(busy, 1_510_u32, false, true)]
      BusyBudget.undisturbed(past) { taken.shift }.should eq(done)
      taken.size.should eq(1)
    end

    context "at the boundary: the last rerun is on time" do
      it "takes it" do
        taken = [BusyBudget::HeldStep.new(done, 2_110_u32, true, true)] * 3 + [BusyBudget::HeldStep.new(busy, 1_510_u32, false, true)]
        BusyBudget.undisturbed(past) { taken.shift }.should eq(busy)
      end
    end

    context "just past the boundary: every rerun is disturbed" do
      it "gives the last outcome, for the example to refuse" do
        taken = [BusyBudget::HeldStep.new(done, 2_110_u32, true, true)] * 5
        BusyBudget.undisturbed(past) { taken.shift }.should_not eq(busy)
        taken.size.should eq(1)
      end
    end
  end

  # What busy_budget_helper.cr does with its arguments.
  describe ".run_helper" do
    it "prepares the statement with the busy_timeout of these specs" do
      BusyBudget.run_helper(BusyBudget::BUSY_TIMEOUT_MILLISECONDS.to_s).should eq({0, "ready\n", ""})
    end

    context "at the boundary: the smallest and the largest busy_timeout" do
      it "prepares the statement" do
        {"0", "65535"}.each { |timeout| BusyBudget.run_helper(timeout).should eq({0, "ready\n", ""}) }
      end
    end

    context "just past the boundary: missing or extra arguments, empty, below 0, above 65535, no number, or unknown engine" do
      it "exits with 2 and prints usage when an argument is missing or extra" do
        path = File.join(BusyBudget.scratch, "helper_usage.db")
        BusyBudget.create_table_t(path)
        expected_usage = "usage: busy_budget_helper ENGINE PATH BUSY_TIMEOUT_MS SQL\n"
        [
          [] of String,
          ["grant", path, "0"],
          ["grant", path, "0", BusyBudget::SELECT, "extra"],
        ].each do |arguments|
          BusyBudget.run_helper_arguments(arguments).should eq({2, "", expected_usage})
        end
      end

      it "exits with 2 and names the argument for an empty or out-of-range busy_timeout" do
        {"", "-1", "65536", "soon"}.each do |timeout|
          answer = BusyBudget.run_helper(timeout)
          answer.should eq({2, "", "invalid busy_timeout_ms: #{timeout}\n"})
          answer.should_not eq({0, "ready\n", ""})
        end
      end

      it "exits with 1 and names an unknown engine" do
        path = File.join(BusyBudget.scratch, "helper_engine.db")
        BusyBudget.create_table_t(path)
        BusyBudget.run_helper_arguments(["other", path, "0", BusyBudget::SELECT]).should eq({1, "", "unknown engine: other\n"})
      end
    end
  end

  describe ".start_waiter" do
    it "starts the helper with a read timeout and closes cleanly without stepping" do
      path = File.join(BusyBudget.scratch, "start_waiter.db")
      BusyBudget.create_table_t(path)
      helper = BusyBudget.start_waiter(:grant, path, BusyBudget::SELECT)
      helper.output.read_timeout.should eq(BusyBudget::HELPER_TIMEOUT)
      helper.input.close
      helper.wait.success?.should be_true
    end

    context "at the boundary: an explicit ready timeout" do
      it "applies the given timeout to the helper pipes and closes cleanly" do
        path = File.join(BusyBudget.scratch, "start_waiter_timeout.db")
        BusyBudget.create_table_t(path)
        helper = BusyBudget.start_waiter(:grant, path, BusyBudget::SELECT, ready_timeout: 5.seconds)
        helper.output.read_timeout.should eq(5.seconds)
        helper.error.read_timeout.should eq(5.seconds)
        helper.input.close
        helper.wait.success?.should be_true
      end
    end

    context "just past the boundary: the helper cannot open the database" do
      it "terminates the helper and raises with the exact failure message" do
        missing_path = File.join(BusyBudget.scratch, "missing_folder", "helper.db")
        expect_raises(Exception, "busy_budget_helper failed before ready (nil): open 14: ") do
          BusyBudget.start_waiter(:grant, missing_path, BusyBudget::SELECT)
        end
      end
    end
  end

  describe BusyBudget::HeldStep do
    context "at the boundary: 0 ms, holds that end one sleep from busy_timeout, and UInt32::MAX" do
      it "counts the run" do
        zero = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 0_u32, first_hold_milliseconds: 0_u32)
        BusyBudget::HeldStep.new(zero, 0_u32, false, false).disturbed?(500_u16).should be_false
        BusyBudget::HeldStep.new(zero, 0_u32, false, true).disturbed?(500_u16).should be_false
        BusyBudget::HeldStep.new(zero, 1_600_u32, false, true).disturbed?(2_100_u16).should be_false
        outcome = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_500_u32, first_hold_milliseconds: 1_399_u32)
        BusyBudget::HeldStep.new(outcome, 1_600_u32, false, true).disturbed?(2_100_u16).should be_false
        BusyBudget::HeldStep.new(outcome, 1_400_u32, false, true).disturbed?(500_u16).should be_false
        BusyBudget::HeldStep.new(outcome, UInt32::MAX, false, true).disturbed?(2_100_u16).should be_false
        BusyBudget::HeldStep.new(outcome, UInt32::MAX, false, false).disturbed?(2_100_u16).should be_false
      end
    end

    context "just past the boundary: holds that end nearer or overflow the within-budget edge" do
      it "calls the run disturbed" do
        outcome = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_500_u32, first_hold_milliseconds: 900_u32)
        BusyBudget::HeldStep.new(outcome, 1_599_u32, false, true).disturbed?(2_100_u16).should be_true
        BusyBudget::HeldStep.new(outcome, 1_401_u32, false, true).disturbed?(500_u16).should be_true
        BusyBudget::HeldStep.new(outcome, UInt32::MAX, false, false).disturbed?(500_u16).should be_true
        long_first = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_500_u32, first_hold_milliseconds: 1_400_u32,
          finished_before_release: true)
        BusyBudget::HeldStep.new(long_first, 1_650_u32, false, true).disturbed?(2_100_u16).should be_true
        max_first = BusyBudget::Outcome.new(BusyBudget::BUSY_CODE, 1_500_u32, first_hold_milliseconds: UInt32::MAX,
          finished_before_release: true)
        BusyBudget::HeldStep.new(max_first, UInt32::MAX, false, true).disturbed?(2_100_u16).should be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_transaction" do
    it "refuses a statement whose SHARED and RESERVED waits together pass busy_timeout, after about one timeout, as C does" do
      c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::PAST_FIRST_HOLD, BusyBudget::PAST_SECOND_HOLD])
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      BusyBudget.about?(c.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      BusyBudget.about?(engine.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      c.wait_after_first_release_milliseconds.should be < BusyBudget::BUSY_TIMEOUT_MILLISECONDS
      engine.wait_after_first_release_milliseconds.should be < BusyBudget::BUSY_TIMEOUT_MILLISECONDS
    end

    context "at the boundary: two waits whose total stays within busy_timeout" do
      it "inserts the row on both engines" do
        c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::WITHIN_THE_BUDGET, BusyBudget::WITHIN_THE_BUDGET])
        {c.code, engine.code}.should eq({Grant::SQLite3::Engine::DONE_CODE, Grant::SQLite3::Engine::DONE_CODE})
      end
    end

    context "just past the boundary: two waits whose total passes busy_timeout" do
      it "refuses the INSERT with SQLITE_BUSY on both engines, before the second hold ends" do
        c, engine = BusyBudget.both(BusyBudget::INSERT, [BusyBudget::PAST_FIRST_HOLD, BusyBudget::PAST_SECOND_HOLD])
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.code.should_not eq(Grant::SQLite3::Engine::DONE_CODE)
        engine.finished_before_release?.should be_true
        engine.milliseconds.should be <= engine.held_milliseconds
        engine.wait_after_first_release_milliseconds.should be < BusyBudget::BUSY_TIMEOUT_MILLISECONDS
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
        c, engine = BusyBudget.both(BusyBudget::SELECT, [BusyBudget::PAST_FIRST_HOLD])
        {c.code, engine.code}.should eq({Grant::SQLite3::Engine::ROW_CODE, Grant::SQLite3::Engine::ROW_CODE})
      end
    end

    context "just past the boundary: a hold that outlasts busy_timeout" do
      it "refuses the read with SQLITE_BUSY on both engines, after about one timeout" do
        c, engine = BusyBudget.both(BusyBudget::SELECT, [BusyBudget::OUTLASTS_THE_BUDGET])
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.code.should_not eq(Grant::SQLite3::Engine::ROW_CODE)
        engine.finished_before_release?.should be_true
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
      c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::PAST_FIRST_HOLD, BusyBudget::PAST_SECOND_HOLD], second_lock: :shared)
      {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
      BusyBudget.about?(c.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      BusyBudget.about?(engine.milliseconds, BusyBudget::BUSY_TIMEOUT_MILLISECONDS).should be_true
      c.wait_after_first_release_milliseconds.should be < BusyBudget::BUSY_TIMEOUT_MILLISECONDS
      engine.wait_after_first_release_milliseconds.should be < BusyBudget::BUSY_TIMEOUT_MILLISECONDS
    end

    it "refuses the switch at once while another connection holds RESERVED, as C does" do
      c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::PAST_FIRST_HOLD], first_lock: :reserved)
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
        c, engine = BusyBudget.both(BusyBudget::WAL, [BusyBudget::PAST_FIRST_HOLD, BusyBudget::PAST_SECOND_HOLD], second_lock: :shared)
        {c.code, engine.code}.should eq({BusyBudget::BUSY_CODE, BusyBudget::BUSY_CODE})
        engine.code.should_not eq(Grant::SQLite3::Engine::ROW_CODE)
        engine.finished_before_release?.should be_true
        engine.milliseconds.should be <= engine.held_milliseconds
        engine.wait_after_first_release_milliseconds.should be < BusyBudget::BUSY_TIMEOUT_MILLISECONDS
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
