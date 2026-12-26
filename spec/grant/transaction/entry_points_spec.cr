require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# The methods every transaction goes through, each at its last allowed use and
# one step past it. Every example reads the stored rows through a second
# connection.
private def isolated_options : Grant::Transaction::Options
  Grant::Transaction::Options.new(isolation: Grant::Transaction::IsolationLevel::ReadCommitted)
end

private def begin_by_hand : Grant::Transaction::Handle
  Grant::Transaction.begin_manual(EarlyExitNote.adapter, Grant::Transaction::Options.new)
end

private def leave_run_early : Symbol?
  Grant::Transaction.run(EarlyExitNote.adapter, Grant::Transaction::Options.new) do
    EarlyExitNote.add("inside")
    return :left
  end
end

private def leave_savepoint_early : Symbol?
  Grant::Transaction.with_savepoint(EarlyExitNote.adapter, "entry_point") do
    EarlyExitNote.add("in savepoint")
    return :left
  end
end

describe Grant::Transaction do
  describe ".run" do
    it "commits once when the block returns early and hands back its value" do
      EarlyExitDatabase.prepare do
        statements = TransactionSqlRecorder.record { leave_run_early.should eq(:left) }

        statements.count("COMMIT").should eq(1)
        statements.count("ROLLBACK").should eq(0)
        EarlyExitDatabase.stored.should eq(["inside"])
        EarlyExitDatabase.should_be_settled
      end
    end

    context "at the boundary: an isolation level on the outermost block" do
      it "opens the transaction with it and commits" do
        EarlyExitDatabase.prepare do
          Grant::Transaction.run(EarlyExitNote.adapter, isolated_options) { EarlyExitNote.add("outer") }

          EarlyExitDatabase.stored.should eq(["outer"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end

    context "just past the boundary: an isolation level on a block one level down" do
      it "raises before the inner block runs and leaves the outer one usable" do
        EarlyExitDatabase.prepare do
          entered = false
          Grant::Transaction.run(EarlyExitNote.adapter, Grant::Transaction::Options.new) do
            EarlyExitNote.add("before")
            expect_raises(Grant::TransactionIsolationError) do
              Grant::Transaction.run(EarlyExitNote.adapter, isolated_options) { entered = true }
            end
            EarlyExitNote.add("after the refusal")
          end

          entered.should be_false
          EarlyExitDatabase.stored.should eq(["before", "after the refusal"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end
  end

  describe ".with_savepoint" do
    it "releases the savepoint once when the block returns early" do
      EarlyExitDatabase.prepare do
        statements = TransactionSqlRecorder.record do
          EarlyExitNote.transaction { leave_savepoint_early.should eq(:left) }
        end

        statements.count("RELEASE SAVEPOINT entry_point").should eq(1)
        statements.count("COMMIT").should eq(1)
        EarlyExitDatabase.stored.should eq(["in savepoint"])
        EarlyExitDatabase.should_be_settled
      end
    end

    context "at the boundary: as the last thing in an open transaction" do
      it "undoes its own rows only" do
        EarlyExitDatabase.prepare do
          EarlyExitNote.transaction do
            EarlyExitNote.add("kept")
            Grant::Transaction.with_savepoint(EarlyExitNote.adapter, nil) do
              EarlyExitNote.add("undone")
              raise Grant::Transaction::Rollback.new
            end
          end

          EarlyExitDatabase.stored.should eq(["kept"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end

    context "just past the boundary: right after the transaction ended" do
      it "raises NotOpenError without running the block" do
        EarlyExitDatabase.prepare do
          entered = false
          EarlyExitNote.transaction { EarlyExitNote.add("kept") }

          expect_raises(Grant::Transaction::NotOpenError) do
            Grant::Transaction.with_savepoint(EarlyExitNote.adapter, nil) { entered = true }
          end

          entered.should be_false
          EarlyExitDatabase.stored.should eq(["kept"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end
  end

  describe ".commit_manual" do
    it "stores the rows and closes the handle" do
      EarlyExitDatabase.prepare do
        handle = begin_by_hand
        EarlyExitNote.add("by hand")
        EarlyExitDatabase.stored.should be_empty

        Grant::Transaction.commit_manual(handle)

        handle.open?.should be_false
        EarlyExitDatabase.stored.should eq(["by hand"])
        EarlyExitDatabase.should_be_settled
      end
    end

    context "at the boundary: the first commit, with a savepoint committed before it" do
      it "releases the savepoint, then commits once" do
        EarlyExitDatabase.prepare do
          outer = begin_by_hand
          inner = begin_by_hand
          EarlyExitNote.add("in savepoint")

          statements = TransactionSqlRecorder.record do
            Grant::Transaction.commit_manual(inner)
            outer.open?.should be_true
            Grant::Transaction.commit_manual(outer)
          end

          statements.size.should eq(2)
          statements.first.should start_with("RELEASE SAVEPOINT")
          statements.last.should eq("COMMIT")
          EarlyExitDatabase.stored.should eq(["in savepoint"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end

    context "just past the boundary: a second commit of the same handle" do
      it "raises NotOpenError and sends nothing" do
        EarlyExitDatabase.prepare do
          handle = begin_by_hand
          EarlyExitNote.add("once")
          Grant::Transaction.commit_manual(handle)

          statements = TransactionSqlRecorder.record do
            expect_raises(Grant::Transaction::NotOpenError) { Grant::Transaction.commit_manual(handle) }
          end

          statements.should be_empty
          EarlyExitDatabase.stored.should eq(["once"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end
  end

  describe ".rollback_manual" do
    it "undoes the rows and closes the handle" do
      EarlyExitDatabase.prepare do
        handle = begin_by_hand
        EarlyExitNote.add("by hand")

        Grant::Transaction.rollback_manual(handle)

        handle.open?.should be_false
        EarlyExitDatabase.stored.should be_empty
        EarlyExitDatabase.should_be_settled
      end
    end

    context "at the boundary: the first rollback, of a savepoint" do
      it "undoes the savepoint's rows and leaves the transaction open" do
        EarlyExitDatabase.prepare do
          outer = begin_by_hand
          EarlyExitNote.add("kept")
          inner = begin_by_hand
          EarlyExitNote.add("undone")

          Grant::Transaction.rollback_manual(inner)

          outer.open?.should be_true
          Grant::Transaction.commit_manual(outer)
          EarlyExitDatabase.stored.should eq(["kept"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end

    context "just past the boundary: a rollback after the commit" do
      it "raises NotOpenError, sends nothing and keeps the rows" do
        EarlyExitDatabase.prepare do
          handle = begin_by_hand
          EarlyExitNote.add("committed")
          Grant::Transaction.commit_manual(handle)

          statements = TransactionSqlRecorder.record do
            expect_raises(Grant::Transaction::NotOpenError) { Grant::Transaction.rollback_manual(handle) }
          end

          statements.should be_empty
          EarlyExitDatabase.stored.should eq(["committed"])
          EarlyExitDatabase.should_be_settled
        end
      end
    end
  end
end

describe Grant::Adapter::Base do
  describe "#open_pool_connection" do
    it "hands the block a connection outside the open transaction" do
      EarlyExitDatabase.prepare do
        EarlyExitNote.transaction do
          held = Grant::Transaction.current_connection?(EarlyExitNote.adapter)
          EarlyExitNote.adapter.open_pool_connection { |other| other.same?(held).should be_false }
        end
      end
    end

    context "at the boundary: a read that loses its connection once" do
      it "runs the block again on another connection" do
        EarlyExitDatabase.prepare do
          attempts = 0
          value = EarlyExitNote.adapter.open_pool_connection("SELECT 1") do |connection|
            attempts += 1
            raise DB::ConnectionLost.new(connection) if attempts == 1
            connection.scalar("SELECT 1")
          end

          attempts.should eq(2)
          value.to_s.should eq("1")
        end
      end
    end

    context "just past the boundary: a read that loses its connection twice" do
      it "raises ConnectionFailed after the second attempt" do
        EarlyExitDatabase.prepare do
          attempts = 0
          expect_raises(Grant::ConnectionFailed) do
            EarlyExitNote.adapter.open_pool_connection("SELECT 1") do |connection|
              attempts += 1
              raise DB::ConnectionLost.new(connection)
            end
          end

          attempts.should eq(2)
          EarlyExitDatabase.should_be_settled
        end
      end
    end
  end
end
