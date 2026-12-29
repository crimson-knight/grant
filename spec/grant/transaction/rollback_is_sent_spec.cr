require "../../spec_helper"
require "../../support/failing_transaction_log"
require "./early_exit_note"

# The rule: work that was rolled back is never stored. A log backend that raises
# at the line of a ROLLBACK does not keep the ROLLBACK from the database. Its error
# reaches the caller once the rollback is complete, unless the app's own error ended
# the transaction. Events, callbacks, records and handle are those of any other rollback.

private class AppError < Exception
end

private enum Level
  Transaction
  Savepoint
end

private enum Route
  Block
  # The block runs inside `with_connection`, and the app rescues inside it.
  Lent
  ByHand
end

private enum Ending
  Normal
  Rollback
  AppError
end

# The lines at which the log raises: the one that keeps the work (COMMIT or RELEASE
# SAVEPOINT), the one that undoes it, both or none.
@[Flags]
private enum Refused
  Keep
  Undo
end

private FULL_LOG  = "the log is full"
private FULL_DISK = "No space left on device"

private record Case, level : Level, route : Route, ending : Ending, refused : Refused, failure : Exception do
  def self.each(& : Case ->) : Nil
    Level.each do |level|
      Route.each do |route|
        Ending.each do |ending|
          # A handle has no block that an error could leave.
          next if route.by_hand? && ending.app_error?
          {Refused::None, Refused::Keep, Refused::Undo, Refused::Keep | Refused::Undo}.each do |refused|
            {ArgumentError.new(FULL_LOG), IO::Error.new(FULL_DISK)}.each do |failure|
              yield new(level, route, ending, refused, failure)
            end
          end
        end
      end
    end
  end

  def stored? : Bool
    ending.normal? && !refused.keep?
  end

  # The class and the message of what the caller gets.
  def error : String?
    # The app's error came first. After a savepoint, whose transaction goes on, the
    # app hears that its end had an error.
    return "AppError: the app failed" if ending.app_error? && level.transaction?
    log_error = ending.normal? ? refused.keep? : refused.undo?
    return ending.app_error? ? "AppError: the app failed" : nil unless log_error
    return "ArgumentError: #{FULL_LOG}" if failure.is_a?(ArgumentError)
    # An IO::Error that leaves a block with a connection of its own means a lost connection.
    return "Grant::ConnectionFailed: Could not connect to the database" if level.transaction? && route.block?
    "IO::Error: #{FULL_DISK}"
  end

  # Whether each savepoint and transaction that ended was one, and how it ended. Every
  # save has a savepoint of its own.
  def ends : Array({Bool, String})
    own = stored? ? "Commit" : "Rollback"
    return [{true, "Commit"}, {false, own}] if level.transaction?
    [{true, "Commit"}, {true, "Commit"}, {true, own}, {false, "Commit"}]
  end

  def refused_statements : Array(String)
    list = [] of String
    list << "COMMIT" << "RELEASE SAVEPOINT" if refused.keep?
    list << "ROLLBACK" if refused.undo?
    list
  end

  def to_s(io : IO) : Nil
    io << level << ", " << route << ", " << ending << ", refused: " << refused << ", " << failure.class
  end
end

# What one case left behind.
private class Outcome
  getter note = EarlyExitNote.new(body: "inside")
  getter events = [] of Symbol
  getter ends = [] of {Bool, String}
  getter error : Exception?

  # Notes how each savepoint and transaction of the block ends.
  def watch(& : ->) : Nil
    note_end = ->(event : Grant::Events::Transaction) : Nil { ends << {event.savepoint?, event.outcome.to_s}; nil }
    Grant::Notifications.subscribed(Grant::Events::Transaction, note_end) { yield }
  end

  # The save has a savepoint of its own, whose lines the log accepts.
  def write(log : FailingTransactionLog) : Nil
    Grant.after_all_transactions_commit { events << :after_all }
    EarlyExitNote.current_transaction.after_commit { events << :commit }
    EarlyExitNote.current_transaction.after_rollback { events << :rollback }
    log.accept { note.save.should be_true }
  end

  def rescue_error(& : ->) : Nil
    yield
  rescue error
    @error = error
  end
end

private def innermost_handle : Grant::Transaction::Handle?
  Grant::Transaction.innermost_handle_for?(EarlyExitNote.adapter)
end

private def run_in_block(example : Case, outcome : Outcome, log : FailingTransactionLog) : Nil
  EarlyExitNote.transaction(requires_new: true) do
    outcome.write(log)
    case example.ending
    in .normal?    then nil
    in .rollback?  then raise Grant::Transaction::Rollback.new
    in .app_error? then raise AppError.new("the app failed")
    end
  end
end

private def run_by_hand(example : Case, outcome : Outcome, log : FailingTransactionLog) : Nil
  handle = EarlyExitNote.connection.begin_transaction
  outcome.write(log)
  return handle.rollback unless example.ending.normal?

  begin
    handle.commit
  rescue error
    # A savepoint that could not be released is still open, and the app undoes it.
    if example.level.savepoint?
      handle.open?.should be_true
      undo = Outcome.new
      undo.rescue_error { handle.rollback }
      undo.error.should be(example.refused.undo? ? example.failure : nil)
    end
    raise error
  ensure
    handle.open?.should be_false
  end
end

private def run(example : Case, outcome : Outcome) : Nil
  FailingTransactionLog.refuse(example.refused_statements, example.failure) do |log|
    outcome.rescue_error do
      example.route.by_hand? ? run_by_hand(example, outcome, log) : run_in_block(example, outcome, log)
    end
  end
end

private def run_at_level(example : Case, outcome : Outcome) : Nil
  return run(example, outcome) if example.level.transaction?

  EarlyExitNote.transaction do
    outer = innermost_handle
    EarlyExitNote.add("outer").should be_true
    run(example, outcome)
    innermost_handle.should be(outer)
  end
end

private def check(example : Case) : Nil
  EarlyExitDatabase.prepare do
    outcome = Outcome.new
    if example.route.lent?
      EarlyExitNote.with_connection do
        outcome.watch { run_at_level(example, outcome) }
        EarlyExitNote.add("next").should be_true
      end
    else
      outcome.watch { run_at_level(example, outcome) }
      EarlyExitNote.add("next").should be_true
    end

    expected = [] of String
    expected << "outer" if example.level.savepoint?
    expected << "inside" if example.stored?
    EarlyExitDatabase.stored.should eq(expected << "next")
    error = outcome.error
    error.try { |raised| "#{raised.class}: #{raised.message}" }.should eq(example.error)
    error.cause.should be_a(DB::ConnectionLost) if error.is_a?(Grant::ConnectionFailed)
    outcome.ends.should eq(example.ends)
    outcome.events.should eq(example.stored? ? [:commit, :after_all] : [:rollback])
    outcome.note.new_record?.should eq(!example.stored?)
    EarlyExitDatabase.should_be_settled
  end
end

describe "A ROLLBACK whose line the transaction log refuses" do
  it "undoes the work in every combination of level, route, ending, refused line and error" do
    count = 0_u8
    Case.each do |example|
      count += 1
      begin
        check(example)
      rescue error
        fail "#{example}: #{error.message}"
      end
    end
    count.should eq(128)
  end

  it "stores only the next save after a refused ROLLBACK" do
    EarlyExitDatabase.prepare do
      FailingTransactionLog.refuse(["ROLLBACK"], ArgumentError.new(FULL_LOG)) do
        refusal = expect_raises(ArgumentError, FULL_LOG) do
          EarlyExitNote.transaction do
            EarlyExitNote.add("undone")
            raise Grant::Transaction::Rollback.new
          end
        end
        refusal.message.should eq(FULL_LOG)
      end
      EarlyExitNote.add("next save").should be_true
      EarlyExitDatabase.stored.should eq(["next save"])
    end
  end

  # MySQL ends a transaction at a deadlock, and its savepoints are gone with it. The
  # mark that a deadlock leaves on the connection is set here on every database.
  it "completes the rollback of a savepoint without a line or a statement after the server ended the transaction" do
    EarlyExitDatabase.prepare do
      outcome = Outcome.new
      FailingTransactionLog.refuse(["ROLLBACK TO SAVEPOINT"], ArgumentError.new(FULL_LOG)) do |log|
        outcome.watch do
          EarlyExitNote.transaction do
            outer = innermost_handle
            handle = EarlyExitNote.connection.begin_transaction
            outcome.write(log)
            EarlyExitDatabase.open_connection.grant_end_transaction_by(Grant::Deadlocked.new("Deadlock found"))
            handle.rollback
            handle.open?.should be_false
            innermost_handle.should be(outer)
            outcome.note.new_record?.should be_true
            outcome.events.should be_empty
            raise Grant::Transaction::Rollback.new
          end
        end
      end
      outcome.ends.should eq([{true, "Commit"}, {true, "Rollback"}, {false, "Rollback"}])
      outcome.events.should eq([:rollback])
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  it "stores nothing of a transaction whose BEGIN the log refuses" do
    EarlyExitDatabase.prepare do
      FailingTransactionLog.refuse(["BEGIN", "START TRANSACTION"], ArgumentError.new(FULL_LOG)) do
        expect_raises(ArgumentError, FULL_LOG) { EarlyExitNote.transaction { EarlyExitNote.add("inside") } }.message.should eq(FULL_LOG)
        expect_raises(ArgumentError, FULL_LOG) { EarlyExitNote.connection.begin_transaction }.message.should eq(FULL_LOG)
      end
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end
end

{% if env("CURRENT_ADAPTER") == "pg" %}
  require "../../support/tenant_pool"

  describe "A ROLLBACK in a tenant's block whose line the transaction log refuses" do
    before_all { TenantPool.create_tenants }
    after_all { TenantPool.drop_tenants }

    # PostgreSQL's ROLLBACK brings back the path of the time of BEGIN, here the outer block's.
    it "leaves the path of the inner block in place" do
      TenantPool.open do |pool|
        pool.in_tenant(TenantPool::ACME) do
          handle = pool.begin_transaction
          pool.in_tenant(TenantPool::BETA) do
            pool.store("undone")
            FailingTransactionLog.refuse(["ROLLBACK"], ArgumentError.new(FULL_LOG)) do
              expect_raises(ArgumentError, FULL_LOG) { handle.rollback }.message.should eq(FULL_LOG)
            end
            pool.current_schema.should eq(TenantPool::BETA)
            pool.store("kept")
          end
          pool.current_schema.should eq(TenantPool::ACME)
        end
        pool.stored(TenantPool::BETA).should eq(["kept"])
        pool.should_have_default_paths
      end
    end

    # A ROLLBACK TO SAVEPOINT brings back the path of the time of the savepoint.
    it "leaves the path of the inner block in place after the rollback of a savepoint" do
      TenantPool.open do |pool|
        pool.in_tenant(TenantPool::ACME) do
          outer = pool.begin_transaction
          savepoint = pool.begin_transaction
          pool.in_tenant(TenantPool::BETA) do
            pool.store("undone")
            FailingTransactionLog.refuse(["ROLLBACK"], ArgumentError.new(FULL_LOG)) do
              expect_raises(ArgumentError, FULL_LOG) { savepoint.rollback }.message.should eq(FULL_LOG)
            end
            pool.current_schema.should eq(TenantPool::BETA)
            pool.store("kept")
          end
          pool.current_schema.should eq(TenantPool::ACME)
          outer.commit
        end
        pool.stored(TenantPool::BETA).should eq(["kept"])
        pool.stored(TenantPool::ACME).should be_empty
        pool.should_have_default_paths
      end
    end
  end
{% end %}
