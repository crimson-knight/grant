require "../../spec_helper"
require "./early_exit_note"

# InnoDB answers a deadlock by rolling back one whole transaction, savepoints
# included, and not only its last statement. The error is therefore rescued
# outside the outermost transaction, which then runs again from its start.
class DeadlockRescueNote < Grant::Base
  connection early_exit
  table early_exit_notes

  column id : Int64, primary: true
  column body : String

  class_getter list_of_callbacks = [] of String

  after_commit :note_commit
  after_rollback :note_rollback

  def note_commit : Nil
    DeadlockRescueNote.list_of_callbacks << "commit #{body}"
  end

  def note_rollback : Nil
    DeadlockRescueNote.list_of_callbacks << "rollback #{body}"
  end
end

module DeadlockRescueDatabase
  # Row 1 is locked by the example's transaction, all the others by a second
  # connection. InnoDB rolls back the transaction that changed fewer rows.
  ROWS = Array.new(20) { |index| "row #{index + 1}" }

  def self.prepare(& : ->) : Nil
    EarlyExitDatabase.prepare do
      ROWS.each { |body| EarlyExitNote.add(body) }
      DeadlockRescueNote.list_of_callbacks.clear
      yield
    end
  end

  # The committed bodies that an example added.
  def self.added : Array(String)
    EarlyExitDatabase.stored - ROWS
  end

  # Makes the open transaction the victim of a deadlock. The error of its last
  # statement reaches the caller, after the second connection has rolled back.
  def self.run_into_deadlock : Nil
    holds_its_rows = Channel(Nil).new(1)
    first_row_is_locked = Channel(Nil).new(1)
    finished = Channel(Exception?).new(1)
    spawn { finished.send(hold_the_other_rows(holds_its_rows, first_row_is_locked)) }

    holds_its_rows.receive
    lock_row(1)
    first_row_is_locked.send(nil)
    begin
      lock_row(2)
    ensure
      finished.receive.try { |error| raise error }
    end
  end

  private def self.lock_row(id : Int64) : Nil
    DeadlockRescueNote.connection.execute("UPDATE early_exit_notes SET body = 'mine' WHERE id = #{id}")
  end

  private def self.hold_the_other_rows(holds_its_rows : Channel(Nil), first_row_is_locked : Channel(Nil)) : Exception?
    EarlyExitDatabase.with_second_connection do |database|
      database.using_connection do |connection|
        connection.unprepared.exec("BEGIN")
        (2..ROWS.size).each { |id| connection.exec("UPDATE early_exit_notes SET body = 'theirs' WHERE id = #{id}") }
        holds_its_rows.send(nil)
        first_row_is_locked.receive
        connection.exec("UPDATE early_exit_notes SET body = 'theirs' WHERE id = 1")
        connection.unprepared.exec("ROLLBACK")
      end
    end
    nil
  rescue error
    holds_its_rows.close
    error
  end
end

if CURRENT_ADAPTER == "mysql"
  describe "Grant::Deadlocked rescued outside the outermost transaction" do
    it "reports the rollback, and the transaction stores everything when it runs again" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Deadlocked) do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "attempt 1")
            DeadlockRescueDatabase.run_into_deadlock
          end
        end
        DeadlockRescueDatabase.added.should be_empty
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback attempt 1"])

        DeadlockRescueNote.transaction { DeadlockRescueNote.create!(body: "attempt 2") }
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback attempt 1", "commit attempt 2"])
        DeadlockRescueDatabase.added.should eq(["attempt 2"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end
end
