require "../../spec_helper"
require "./deadlock_rescue_note"

# A deadlock on MySQL ends the whole transaction, savepoints included (#627).
# Every example reads the stored rows through a second connection.
class DeadlockOtherNote < Grant::Base
  connection early_exit_other
  table early_exit_notes

  column id : Int64, primary: true
  column body : String
end

# The same table, where the rows with the same body are the children of a row.
class DeadlockParentNote < Grant::Base
  connection early_exit
  table early_exit_notes

  column id : Int64, primary: true
  column body : String

  has_many :children, class_name: DeadlockRescueNote, foreign_key: :body, primary_key: :body
  accepts_nested_attributes_for children : DeadlockRescueNote
  enable_nested_saves
end

# Adds a row and then rescues a deadlock inside the open transaction.
private def add_then_rescue_deadlock : Nil
  DeadlockRescueNote.create!(body: "before")
  expect_raises(Grant::Deadlocked) { DeadlockRescueDatabase.run_into_deadlock }
end

private def leave_with_return : Symbol?
  DeadlockRescueNote.transaction do
    add_then_rescue_deadlock
    return :left
  end
end

private def leave_with_break : Symbol?
  DeadlockRescueNote.transaction do
    add_then_rescue_deadlock
    break :left
  end
end

private def leave_with_next : Symbol?
  DeadlockRescueNote.transaction do
    add_then_rescue_deadlock
    next :left
  end
end

private def leave_at_the_end : Symbol?
  DeadlockRescueNote.transaction do
    add_then_rescue_deadlock
    :left
  end
end

private def commit_by_hand : Nil
  handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
  add_then_rescue_deadlock
  begin
    handle.commit
  ensure
    handle.open?.should be_false
  end
end

private def should_have_stored_nothing : Nil
  DeadlockRescueDatabase.added.should be_empty
  DeadlockRescueNote.adapter.active_checkouts.should eq(0)
  EarlyExitDatabase.should_be_settled
end

# Runs the block in a transaction that holds one row and has rescued a deadlock,
# where the block's statement has to be refused, and ends that transaction.
private def should_refuse(& : ->) : Nil
  DeadlockRescueDatabase.prepare do
    expect_raises(Grant::Transaction::AbortedError) do
      DeadlockRescueNote.transaction do
        add_then_rescue_deadlock
        error = expect_raises(Grant::StatementInvalid, "already rolled back") { yield }
        error.cause.to_s.should contain("Deadlock found")
      end
    end
    DeadlockRescueNote.list_of_callbacks.uniq.should eq(["rollback before"])
    should_have_stored_nothing
  end
end

# Runs the block in a transaction, where a deadlock at row 2 has to reach a
# rescue outside the block as the error that MySQL gave.
private def should_raise_deadlocked(& : ->) : Nil
  DeadlockRescueDatabase.prepare do
    expect_raises(Grant::Transaction::AbortedError) do
      DeadlockRescueNote.transaction do
        DeadlockRescueNote.create!(body: "before")
        DeadlockRescueDatabase.with_a_deadlock_at_row_2 do
          expect_raises(Grant::Deadlocked, "Deadlock found") { yield }
        end
      end
    end
    DeadlockRescueNote.list_of_callbacks.should contain("rollback before")
    DeadlockRescueNote.list_of_callbacks.any?(&.starts_with?("commit")).should be_false
    should_have_stored_nothing
  end
end

private def row_2 : DeadlockRescueNote
  DeadlockRescueNote.find!(2)
end

private def with_id_2 : DeadlockRescueNote
  note = DeadlockRescueNote.new(body: "mine")
  note.id = 2_i64
  note
end

private def with_the_other_connection(& : ->) : Nil
  Grant::ConnectionRegistry.establish_connection(database: "early_exit_other", adapter: EarlyExitDatabase::ADAPTER_CLASS, url: EarlyExitDatabase.url, role: :primary)
  yield
ensure
  DeadlockOtherNote.adapter.database.close
end

# Whether this server rolls back the whole transaction at a lock wait timeout.
private def rolls_back_on_timeout? : Bool
  EarlyExitDatabase.with_second_connection(&.scalar("SELECT @@innodb_rollback_on_timeout")).to_s == "1"
end

if CURRENT_ADAPTER == "mysql"
  describe "A statement after a rescued deadlock" do
    it "is refused when it is a raw statement" do
      should_refuse { DeadlockRescueNote.connection.execute("INSERT INTO early_exit_notes (body) VALUES ('later')") }
    end

    it "is refused when it is a raw statement on the transaction's connection" do
      should_refuse do
        connection = EarlyExitDatabase.open_connection
        connection.exec("INSERT INTO early_exit_notes (body) VALUES ('later')")
      end
    end

    it "is refused when it was prepared before the deadlock" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError) do
          DeadlockRescueNote.transaction do
            statement = EarlyExitDatabase.open_connection.prepared("INSERT INTO early_exit_notes (body) VALUES (?)")
            statement.exec("before")
            add_then_rescue_deadlock
            expect_raises(Grant::StatementInvalid, "already rolled back") { statement.exec("later") }
          end
        end
        should_have_stored_nothing
      end
    end

    it "is refused when it is a query" do
      should_refuse { DeadlockRescueNote.where(body: "before").to_a }
    end

    it "is refused when the query cache held its result" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError) do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "before")
            Grant.cache do
              DeadlockRescueDatabase.with_a_deadlock_at_row_2 do
                DeadlockRescueNote.where(body: "before").count.should eq(1)
                expect_raises(Grant::Deadlocked) { DeadlockRescueNote.where(id: 2).lock.to_a }
              end
              expect_raises(Grant::StatementInvalid, "already rolled back") { DeadlockRescueNote.where(body: "before").count }
            end
          end
        end
        should_have_stored_nothing
      end
    end

    it "is refused when create! sends it" do
      should_refuse { DeadlockRescueNote.create!(body: "later") }
    end

    it "is refused when save sends it" do
      should_refuse { DeadlockRescueNote.new(body: "later").save }
    end

    it "is refused when destroy sends it" do
      note = DeadlockRescueNote.new
      should_refuse do
        note.id = 3_i64
        note.new_record = false
        note.destroy
      end
    end

    it "is refused when it opens a requires_new block" do
      ran = false
      should_refuse { DeadlockRescueNote.transaction(requires_new: true) { ran = true } }
      ran.should be_false
    end

    it "is refused when with_lock sends it" do
      ran = false
      should_refuse { DeadlockRescueNote.with_lock(3_i64) { ran = true } }
      ran.should be_false
    end

    it "is refused when it releases the savepoint in which the error was rescued" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError) do
          DeadlockRescueNote.transaction do
            expect_raises(Grant::StatementInvalid, "already rolled back") do
              DeadlockRescueNote.transaction(requires_new: true) { add_then_rescue_deadlock }
            end
          end
        end
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback before"])
        should_have_stored_nothing
      end
    end

    it "is sent on another connection, to another database and in an independent transaction" do
      DeadlockRescueDatabase.prepare do
        with_the_other_connection do
          expect_raises(Grant::Transaction::AbortedError) do
            DeadlockRescueNote.transaction do
              add_then_rescue_deadlock
              EarlyExitDatabase.with_second_connection(&.exec("INSERT INTO early_exit_notes (body) VALUES ('second connection')"))
              DeadlockOtherNote.create!(body: "other database")
              DeadlockOtherNote.where(body: "other database").count.should eq(1)
              DeadlockRescueNote.transaction(independent: true) { DeadlockRescueNote.create!(body: "independent") }
              expect_raises(Grant::StatementInvalid, "already rolled back") { DeadlockRescueNote.create!(body: "later") }
            end
          end
        end
        DeadlockRescueDatabase.added.should eq(["second connection", "other database", "independent"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end

  describe "The end of a transaction that rescued a deadlock" do
    {% for way_out in %w(leave_at_the_end leave_with_return leave_with_break leave_with_next commit_by_hand) %}
      it "raises AbortedError and runs the after_rollback callbacks: {{ way_out.id }}" do
        DeadlockRescueDatabase.prepare do
          error = expect_raises(Grant::Transaction::AbortedError, "run the whole block again") { {{ way_out.id }} }
          error.cause.to_s.should contain("Deadlock found")
          DeadlockRescueNote.list_of_callbacks.should eq(["rollback before"])
          should_have_stored_nothing
        end
      end
    {% end %}

    it "is quiet for a Rollback and stores nothing" do
      DeadlockRescueDatabase.prepare do
        value = DeadlockRescueNote.transaction do
          add_then_rescue_deadlock
          raise Grant::Transaction::Rollback.new
        end
        value.should be_nil
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback before"])
        should_have_stored_nothing
      end
    end

    it "leaves the same pooled connection to the next caller" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.adapter.with_connection do |connection|
          expect_raises(Grant::Transaction::AbortedError) { leave_at_the_end }
          DeadlockRescueNote.create!(body: "next statement")
          DeadlockRescueNote.transaction do
            EarlyExitDatabase.open_connection.should be(connection)
            DeadlockRescueNote.create!(body: "next transaction")
          end
        end
        DeadlockRescueDatabase.added.should eq(["next statement", "next transaction"])
        EarlyExitDatabase.should_be_settled
      end
    end

    it "gives back an advisory lock that was taken in the transaction" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError) do
          DeadlockRescueNote.transaction do
            Grant.with_advisory_lock("deadlock", DeadlockRescueNote.adapter) { add_then_rescue_deadlock }
          end
        end
        name = Grant::AdvisoryLock.mysql_name("deadlock")
        EarlyExitDatabase.with_second_connection(&.scalar("SELECT IS_FREE_LOCK('#{name}')")).to_s.should eq("1")
        should_have_stored_nothing
      end
    end

    it "switches the foreign key checks of its connection on again" do
      DeadlockRescueDatabase.prepare do
        adapter = DeadlockRescueNote.adapter
        adapter.with_connection do |connection|
          expect_raises(Grant::Transaction::AbortedError) { adapter.disable_referential_integrity { add_then_rescue_deadlock } }
          connection.scalar("SELECT @@foreign_key_checks").to_s.should eq("1")
        end
        should_have_stored_nothing
      end
    end

    it "closes the session when the connection is closed before the end" do
      DeadlockRescueDatabase.prepare do
        handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
        connection = EarlyExitDatabase.open_connection
        session = connection.scalar("SELECT CONNECTION_ID()").to_s
        add_then_rescue_deadlock
        connection.close
        still_open = true
        50.times do
          count = EarlyExitDatabase.with_second_connection(&.scalar("SELECT COUNT(*) FROM information_schema.processlist WHERE id = #{session}"))
          still_open = count.to_s != "0"
          break unless still_open
          sleep 100.milliseconds
        end
        still_open.should be_false
        expect_raises(Exception) { handle.rollback }
        handle.open?.should be_false
      end
    end
  end

  describe "A deadlock that is rescued outside" do
    it "is Grant::Deadlocked from a requires_new block" do
      should_raise_deadlocked { DeadlockRescueNote.transaction(requires_new: true) { DeadlockRescueDatabase.lock_row(2) } }
    end

    it "is Grant::Deadlocked from a savepoint inside a savepoint" do
      should_raise_deadlocked do
        DeadlockRescueNote.transaction(requires_new: true) do
          DeadlockRescueNote.create!(body: "inside")
          DeadlockRescueNote.transaction(requires_new: true) { DeadlockRescueDatabase.lock_row(2) }
        end
      end
    end

    it "is Grant::Deadlocked from save" do
      note = nil.as(DeadlockRescueNote?)
      should_raise_deadlocked do
        note = with_id_2
        note.save
      end
      note.should_not be_nil
      note.try(&.persisted?).should be_false
    end

    it "is Grant::Deadlocked from save!" do
      should_raise_deadlocked { with_id_2.save! }
    end

    it "is Grant::Deadlocked from create!" do
      should_raise_deadlocked do
        DeadlockRescueNote.after_statement = -> { DeadlockRescueDatabase.lock_row(2) }
        DeadlockRescueNote.create!(body: "mine")
      end
    end

    it "is Grant::Deadlocked from update and update!" do
      should_raise_deadlocked { row_2.update(body: "mine") }
      should_raise_deadlocked { row_2.update!(body: "mine") }
    end

    it "is Grant::Deadlocked from destroy and destroy!" do
      should_raise_deadlocked { row_2.destroy }
      should_raise_deadlocked { row_2.destroy! }
    end

    it "is Grant::Deadlocked from a save with nested attributes" do
      should_raise_deadlocked do
        parent = DeadlockParentNote.find!(2)
        parent.children_attributes = [{"id" => "2", "body" => "mine"}]
        parent.save
      end
    end

    it "is Grant::Deadlocked although an after_rollback callback sends a statement" do
      count = 0_i64
      should_raise_deadlocked do
        DeadlockRescueNote.transaction(requires_new: true) do
          DeadlockRescueNote.current_transaction.after_rollback { count = DeadlockRescueNote.count }
          DeadlockRescueDatabase.lock_row(2)
        end
      end
      count.should eq(DeadlockRescueDatabase::ROWS.size)
    end

    it "makes save return false when the transaction was the save's own" do
      DeadlockRescueDatabase.prepare do
        note = DeadlockRescueNote.new(body: "mine")
        DeadlockRescueNote.after_statement = -> { DeadlockRescueDatabase.run_into_deadlock }
        note.save.should be_false
        note.errors.map(&.message).join.should contain("Deadlock found")
        note.persisted?.should be_false
        error = expect_raises(Grant::RecordNotSaved) { note.save! }
        error.statement_error.should be_a(Grant::Deadlocked)
        DeadlockRescueNote.after_statement = nil
        should_have_stored_nothing
      end
    end

    it "makes save raise AbortedError when its own callback rescued the error" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.after_statement = -> { expect_raises(Grant::Deadlocked) { DeadlockRescueDatabase.run_into_deadlock }; nil }
        expect_raises(Grant::Transaction::AbortedError) { DeadlockRescueNote.new(body: "mine").save }
        DeadlockRescueNote.after_statement = nil
        should_have_stored_nothing
      end
    end
  end

  # Whether a lock wait timeout ends the transaction is a server setting,
  # `innodb_rollback_on_timeout`; both kinds of server have to pass.
  describe "A rescued lock wait timeout" do
    it "ends the transaction only when the server rolled it back" do
      DeadlockRescueDatabase.prepare do
        ends = rolls_back_on_timeout?
        block = -> : Nil do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "before")
            DeadlockRescueDatabase.limit_lock_waits(EarlyExitDatabase.open_connection, 1.second)
            DeadlockRescueDatabase.while_row_2_is_locked do
              expect_raises(Grant::LockWaitTimeout) { DeadlockRescueDatabase.lock_row(2) }
            end
            if ends
              expect_raises(Grant::StatementInvalid, "already rolled back") { DeadlockRescueNote.create!(body: "later") }
            else
              DeadlockRescueNote.create!(body: "later")
            end
          end
        end
        ends ? expect_raises(Grant::Transaction::AbortedError, "Lock wait timeout exceeded", &block) : block.call
        DeadlockRescueNote.list_of_callbacks.should eq(ends ? ["rollback before"] : ["commit before", "commit later"])
        DeadlockRescueDatabase.added.should eq(ends ? [] of String : ["before", "later"])
        EarlyExitDatabase.should_be_settled
      end
    end

    it "keeps the savepoint around it usable when the server kept the transaction" do
      DeadlockRescueDatabase.prepare do
        ends = rolls_back_on_timeout?
        block = -> : Nil do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "before")
            DeadlockRescueDatabase.limit_lock_waits(EarlyExitDatabase.open_connection, 1.second)
            DeadlockRescueDatabase.while_row_2_is_locked do
              ends ? expect_raises(Grant::LockWaitTimeout) { row_2.update(body: "mine") } : row_2.update(body: "mine").should be_false
            end
          end
        end
        ends ? expect_raises(Grant::Transaction::AbortedError, &block) : block.call
        DeadlockRescueDatabase.added.should eq(ends ? [] of String : ["before"])
        EarlyExitDatabase.should_be_settled
      end
    end

    it "keeps the transaction when the wait was for a table's metadata" do
      DeadlockRescueDatabase.prepare do
        EarlyExitDatabase.with_second_connection do |database|
          database.using_connection do |other|
            DeadlockRescueNote.transaction do
              DeadlockRescueNote.create!(body: "before")
              DeadlockRescueDatabase.limit_lock_waits(EarlyExitDatabase.open_connection, 1.second)
              other.unprepared.exec("CREATE TABLE early_exit_locked (id INT)")
              other.unprepared.exec("LOCK TABLES early_exit_locked WRITE")
              begin
                expect_raises(Grant::LockWaitTimeout) { DeadlockRescueNote.connection.execute("DELETE FROM early_exit_locked") }
              ensure
                other.unprepared.exec("UNLOCK TABLES")
                other.unprepared.exec("DROP TABLE early_exit_locked")
              end
              DeadlockRescueNote.create!(body: "later")
            end
          end
        end
        DeadlockRescueDatabase.added.should eq(["before", "later"])
        EarlyExitDatabase.should_be_settled
      end
    end

    it "keeps the transaction when NOWAIT refused the lock" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.transaction do
          DeadlockRescueNote.create!(body: "before")
          DeadlockRescueDatabase.while_row_2_is_locked do
            expect_raises(Grant::LockWaitTimeout) do
              DeadlockRescueNote.connection.execute("SELECT id FROM early_exit_notes WHERE id = 2 FOR UPDATE NOWAIT")
            end
          end
          DeadlockRescueNote.create!(body: "later")
        end
        DeadlockRescueDatabase.added.should eq(["before", "later"])
        EarlyExitDatabase.should_be_settled
      end
    end

    it "leaves a connection without a transaction usable" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.adapter.with_connection do |connection|
          DeadlockRescueDatabase.limit_lock_waits(connection, 1.second)
          DeadlockRescueDatabase.while_row_2_is_locked do
            expect_raises(Grant::LockWaitTimeout) { DeadlockRescueDatabase.lock_row(2) }
          end
          DeadlockRescueNote.create!(body: "later")
        end
        DeadlockRescueDatabase.added.should eq(["later"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end
end
