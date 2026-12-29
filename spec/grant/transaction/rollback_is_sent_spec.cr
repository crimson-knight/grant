require "../../spec_helper"
require "../../support/failing_transaction_log"
require "./early_exit_note"

# The rule: work that was rolled back is never stored. A log backend that raises
# at the line of a ROLLBACK does not keep the ROLLBACK from the database. Its error
# reaches the caller once the rollback is complete, unless the app's own error ended
# the transaction.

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

private record Case, level : Level, route : Route, ending : Ending, refused : Refused, failure : Exception do
  def self.each(& : Case ->) : Nil
    Level.each do |level|
      Route.each do |route|
        Ending.each do |ending|
          # A handle has no block that an error could leave.
          next if route.by_hand? && ending.app_error?
          {Refused::None, Refused::Keep, Refused::Undo, Refused::Keep | Refused::Undo}.each do |refused|
            {ArgumentError.new("the log is full"), IO::Error.new("No space left on device")}.each do |failure|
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

  # What the caller gets.
  def error : Exception.class | Nil
    # The app's error came first. After a savepoint, whose transaction goes on, the
    # app hears that its end had an error.
    return AppError if ending.app_error? && level.transaction?
    log_error = refused.undo?
    log_error = refused.keep? if ending.normal?
    return ending.app_error? ? AppError : nil unless log_error
    # An IO::Error that leaves a block with a connection of its own means a lost connection.
    return Grant::ConnectionFailed if failure.is_a?(IO::Error) && level.transaction? && route.block?
    failure.class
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
  property error : Exception?

  # The save has a savepoint of its own, whose lines the log accepts.
  def write(log : FailingTransactionLog) : Nil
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
      Outcome.new.rescue_error { handle.rollback }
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
    EarlyExitNote.add("outer").should be_true
    run(example, outcome)
  end
end

private def check(example : Case) : Nil
  EarlyExitDatabase.prepare do
    outcome = Outcome.new
    if example.route.lent?
      EarlyExitNote.with_connection do
        run_at_level(example, outcome)
        EarlyExitNote.add("next").should be_true
      end
    else
      run_at_level(example, outcome)
      EarlyExitNote.add("next").should be_true
    end

    expected = [] of String
    expected << "outer" if example.level.savepoint?
    expected << "inside" if example.stored?
    EarlyExitDatabase.stored.should eq(expected << "next")
    outcome.error.try(&.class).should eq(example.error)
    outcome.events.should eq([example.stored? ? :commit : :rollback])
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
      FailingTransactionLog.refuse(["ROLLBACK"], ArgumentError.new("the log is full")) do
        expect_raises(ArgumentError, "the log is full") do
          EarlyExitNote.transaction do
            EarlyExitNote.add("undone")
            raise Grant::Transaction::Rollback.new
          end
        end
      end
      EarlyExitNote.add("next save").should be_true
      EarlyExitDatabase.stored.should eq(["next save"])
    end
  end

  it "stores nothing of a transaction whose BEGIN the log refuses" do
    EarlyExitDatabase.prepare do
      FailingTransactionLog.refuse(["BEGIN", "START TRANSACTION"], ArgumentError.new("the log is full")) do
        expect_raises(ArgumentError, "the log is full") { EarlyExitNote.transaction { EarlyExitNote.add("inside") } }
        expect_raises(ArgumentError, "the log is full") { EarlyExitNote.connection.begin_transaction }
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
            FailingTransactionLog.refuse(["ROLLBACK"], ArgumentError.new("the log is full")) do
              expect_raises(ArgumentError, "the log is full") { handle.rollback }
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
  end
{% end %}
