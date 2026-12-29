require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# An error is never taken for an early exit. The blocks below contain a
# `return` or `break` that an exception overtakes.

private class EarlyExitError < Exception
end

private def return_unless_raised(error : Exception, requires_new : Bool = false) : Symbol?
  EarlyExitNote.transaction(requires_new: requires_new) do
    EarlyExitNote.add("inside")
    raise error if EarlyExitNote.transaction_open?
    return :left
  end
end

private def return_with_own_ensure(error : Exception, steps : Array(String)) : Symbol?
  EarlyExitNote.transaction do
    begin
      EarlyExitNote.add("inside")
      raise error if EarlyExitNote.transaction_open?
      return :left
    ensure
      steps << "ensure"
      EarlyExitNote.add("from ensure")
    end
  end
end

private def raise_after_return(error : Exception, requires_new : Bool = false) : Symbol?
  EarlyExitNote.transaction(requires_new: requires_new) do
    begin
      EarlyExitNote.add("inside")
      return :left
    ensure
      raise error if EarlyExitNote.transaction_open?
    end
  end
end

private def raise_after_break(error : Exception, requires_new : Bool = false) : Symbol?
  EarlyExitNote.transaction(requires_new: requires_new) do
    begin
      EarlyExitNote.add("inside")
      break :left
    ensure
      raise error if EarlyExitNote.transaction_open?
    end
  end
end

private def return_with_missing_parent : Symbol?
  EarlyExitNote.transaction do
    EarlyExitDatabase.send_raw("INSERT INTO early_exit_children (note_id) VALUES (999)")
    return :left
  end
end

# Runs the block and returns the exception it raised.
private def error_from(& : ->) : Exception
  yield
  raise "nothing was raised"
rescue ex : EarlyExitError
  ex
end

describe "An error in a transaction block that also has an early exit" do
  it "rolls back and hands the caller the same exception" do
    EarlyExitDatabase.prepare do
      error = EarlyExitError.new("stop")
      statements = TransactionSqlRecorder.record do
        error_from { return_unless_raised(error) }.should be(error)
      end
      statements.count("ROLLBACK").should eq(1)
      statements.count("COMMIT").should eq(0)
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  it "does the same when the block has an ensure of its own" do
    EarlyExitDatabase.prepare do
      error = EarlyExitError.new("stop")
      steps = [] of String
      error_from { return_with_own_ensure(error, steps) }.should be(error)
      steps.should eq(["ensure"])
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  it "undoes only a requires_new block when the outer block rescues its exception" do
    EarlyExitDatabase.prepare do
      error = EarlyExitError.new("stop")
      EarlyExitNote.transaction do
        EarlyExitNote.add("outer before")
        error_from { return_unless_raised(error, requires_new: true) }.should be(error)
        EarlyExitNote.transaction_open?.should be_true
        EarlyExitNote.add("outer after")
        EarlyExitDatabase.stored.should be_empty
      end
      EarlyExitDatabase.stored.should eq(["outer before", "outer after"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "stores only the later save when the caller rescues outside and saves again" do
    EarlyExitDatabase.prepare do
      begin
        return_unless_raised(EarlyExitError.new("stop"))
      rescue EarlyExitError
        EarlyExitNote.transaction_open?.should be_false
        EarlyExitNote.add("again").should be_true
      end
      EarlyExitDatabase.stored.should eq(["again"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "rolls back for Rollback and returns nil" do
    EarlyExitDatabase.prepare do
      return_unless_raised(Grant::Transaction::Rollback.new).should be_nil
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  {% for way_out in %w(return break) %}
    it "rolls back when an ensure in the block raises after {{ way_out.id }} has started" do
      EarlyExitDatabase.prepare do
        error = EarlyExitError.new("late")
        statements = TransactionSqlRecorder.record do
          error_from { raise_after_{{ way_out.id }}(error) }.should be(error)
        end
        statements.count("ROLLBACK").should eq(1)
        statements.count("COMMIT").should eq(0)
        EarlyExitDatabase.stored.should be_empty
        EarlyExitDatabase.should_be_settled
      end
    end

    it "rolls back for a Rollback raised after {{ way_out.id }} has started" do
      EarlyExitDatabase.prepare do
        raise_after_{{ way_out.id }}(Grant::Transaction::Rollback.new).should be_nil
        EarlyExitDatabase.stored.should be_empty
        EarlyExitDatabase.should_be_settled
      end
    end

    it "undoes only the savepoint when its ensure raises after {{ way_out.id }} has started" do
      EarlyExitDatabase.prepare do
        error = EarlyExitError.new("late")
        EarlyExitNote.transaction do
          EarlyExitNote.add("outer")
          error_from { raise_after_{{ way_out.id }}(error, requires_new: true) }.should be(error)
        end
        EarlyExitDatabase.stored.should eq(["outer"])
        EarlyExitDatabase.should_be_settled
      end
    end
  {% end %}

  # MySQL has no constraint that is checked at COMMIT.
  unless CURRENT_ADAPTER == "mysql"
    it "hands a constraint that fails in COMMIT to the caller and rolls back" do
      EarlyExitDatabase.prepare do
        adapter = EarlyExitNote.adapter
        adapter.open(&.exec("PRAGMA foreign_keys = ON")) if CURRENT_ADAPTER == "sqlite"
        adapter.open(&.exec("CREATE TABLE early_exit_children (note_id BIGINT REFERENCES early_exit_notes (id) DEFERRABLE INITIALLY DEFERRED)"))
        begin
          statements = TransactionSqlRecorder.record do
            message = CURRENT_ADAPTER == "pg" ? %(violates foreign key constraint "early_exit_children_note_id_fkey") : "FOREIGN KEY constraint failed"
            expect_raises(Grant::InvalidForeignKey, message) { return_with_missing_parent }
          end
          statements.count("COMMIT").should eq(1)
          # PostgreSQL rolls back as part of the refused COMMIT. SQLite
          # keeps the transaction open for an explicit rollback.
          statements.count("ROLLBACK").should eq(CURRENT_ADAPTER == "pg" ? 0 : 1)
          adapter.open { |raw| adapter.server_transaction_state(raw).none?.should be_true }
          EarlyExitNote.transaction_open?.should be_false
          EarlyExitDatabase.with_second_connection(&.scalar("SELECT COUNT(*) FROM early_exit_children")).should eq(0)
          EarlyExitDatabase.should_be_settled
        ensure
          Grant::Transaction.clear_fiber_stack
          adapter.database.close
          EarlyExitDatabase.with_second_connection(&.exec("DROP TABLE early_exit_children"))
        end
      end
    end
  end
end
