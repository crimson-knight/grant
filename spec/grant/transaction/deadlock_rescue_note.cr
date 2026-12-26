require "./early_exit_note"

class DeadlockRescueNote < Grant::Base
  connection early_exit
  table early_exit_notes

  column id : Int64, primary: true
  column body : String

  class_getter list_of_callbacks = [] of String

  # Runs inside each save and destroy, after its own statement.
  class_property after_statement : Proc(Nil)?

  after_save :run_after_statement
  after_destroy :run_after_statement
  after_commit :note_commit
  after_rollback :note_rollback

  def run_after_statement : Nil
    if work = DeadlockRescueNote.after_statement
      work.call
    end
  end

  def note_commit : Nil
    DeadlockRescueNote.list_of_callbacks << "commit #{body}"
  end

  def note_rollback : Nil
    DeadlockRescueNote.list_of_callbacks << "rollback #{body}"
  end
end

# Makes deadlocks in a fixed order. The example's transaction locks row 1 and a
# second connection all the others; then each asks for a row of the other. InnoDB
# rolls back the transaction that changed fewer rows, which is the example's.
module DeadlockRescueDatabase
  ROWS = Array.new(20) { |index| "row #{index + 1}" }

  # Every wait ends after this time: the row locks on the server and the
  # channels between the two fibers.
  TIME_LIMIT = 20.seconds

  def self.prepare(& : ->) : Nil
    EarlyExitDatabase.prepare do
      ROWS.each { |body| EarlyExitNote.add(body) }
      DeadlockRescueNote.list_of_callbacks.clear
      yield
    ensure
      DeadlockRescueNote.after_statement = nil
    end
  end

  # The committed bodies that an example added.
  def self.added : Array(String)
    EarlyExitDatabase.stored - ROWS
  end

  # Makes the open transaction the victim of a deadlock. The error of its last
  # statement reaches the caller, after the second connection has rolled back.
  def self.run_into_deadlock : Nil
    with_a_deadlock_at_row_2 { lock_row(2) }
  end

  # Runs the block, in which the first statement that needs row 2 makes the open
  # transaction the victim of a deadlock.
  def self.with_a_deadlock_at_row_2(& : ->) : Nil
    holds_its_rows = Channel(Nil).new(1)
    first_row_is_locked = Channel(Nil).new(1)
    finished = Channel(Exception?).new(1)
    spawn { finished.send(hold_the_other_rows(holds_its_rows, first_row_is_locked)) }

    receive(holds_its_rows)
    limit_lock_waits(EarlyExitDatabase.open_connection, TIME_LIMIT)
    lock_row(1)
    first_row_is_locked.send(nil)
    begin
      yield
    ensure
      if error = receive(finished)
        raise error
      end
    end
  end

  # Runs the block while a second connection holds the lock on row 2.
  def self.while_row_2_is_locked(& : ->) : Nil
    EarlyExitDatabase.with_second_connection do |database|
      database.transaction do |transaction|
        transaction.connection.exec("UPDATE early_exit_notes SET body = 'theirs' WHERE id = 2")
        yield
        transaction.rollback
      end
    end
  end

  def self.lock_row(id : Int64) : Nil
    DeadlockRescueNote.connection.execute("UPDATE early_exit_notes SET body = 'mine' WHERE id = #{id}")
  end

  def self.limit_lock_waits(connection : DB::Connection, limit : Time::Span) : Nil
    seconds = limit.total_seconds.to_i
    connection.unprepared.exec("SET SESSION innodb_lock_wait_timeout = #{seconds}, SESSION lock_wait_timeout = #{seconds}")
  end

  private def self.receive(channel : Channel(T)) : T forall T
    select
    when value = channel.receive
      value
    when timeout(TIME_LIMIT)
      raise "The other connection did not answer within #{TIME_LIMIT}"
    end
  end

  private def self.hold_the_other_rows(holds_its_rows : Channel(Nil), first_row_is_locked : Channel(Nil)) : Exception?
    EarlyExitDatabase.with_second_connection do |database|
      database.using_connection do |connection|
        limit_lock_waits(connection, TIME_LIMIT)
        connection.unprepared.exec("BEGIN")
        (2..ROWS.size).each { |id| connection.exec("UPDATE early_exit_notes SET body = 'theirs' WHERE id = #{id}") }
        holds_its_rows.send(nil)
        receive(first_row_is_locked)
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
