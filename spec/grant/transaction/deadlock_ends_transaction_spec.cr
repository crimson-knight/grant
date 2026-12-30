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

private FULL_LOCK_TABLE = "SIGNAL SQLSTATE 'HY000' SET MYSQL_ERRNO = 1206, MESSAGE_TEXT = 'no room for locks'"

# Adds a row and then rescues a deadlock inside the open transaction.
private def add_then_rescue_deadlock : Nil
  DeadlockRescueNote.create!(body: "before")
  expect_raises(Grant::Deadlocked, "Deadlock found") { DeadlockRescueDatabase.run_into_deadlock }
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

# Runs the block in a transaction, which crystal-db opens when *by_driver*.
private def in_a_transaction(by_driver : Bool, & : ->) : Nil
  if by_driver
    DeadlockRescueNote.with_connection { |raw| raw.transaction { yield } }
  else
    DeadlockRescueNote.transaction { yield }
  end
end

private def should_have_stored_nothing : Nil
  DeadlockRescueDatabase.added.should be_empty
  DeadlockRescueNote.adapter.active_checkouts.should eq(0)
  EarlyExitDatabase.should_be_settled
end

# Runs the block in a transaction that holds one row and has rescued a deadlock,
# where the block's statement has to be refused, and ends that transaction: once
# in Grant's and once in crystal-db's. Returns the cause that the refusal names.
private def cause_of_refusal(& : ->) : String
  cause = ""
  {false, true}.each do |by_driver|
    DeadlockRescueDatabase.prepare do
      expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
        in_a_transaction(by_driver) do
          add_then_rescue_deadlock
          cause = expect_raises(Grant::StatementInvalid, "already rolled back") { yield }.cause.to_s
        end
      end
      DeadlockRescueNote.list_of_callbacks.should contain("rollback before")
      DeadlockRescueNote.list_of_callbacks.any?(&.starts_with?("commit")).should be_false
      should_have_stored_nothing
    end
  end
  cause
end

# Runs the block in a transaction, where a deadlock at row 2 has to reach a
# rescue outside the block: once in Grant's and once in crystal-db's. Returns the
# message of that error.
private def deadlock_outside(& : ->) : String
  message = ""
  {false, true}.each do |by_driver|
    DeadlockRescueDatabase.prepare do
      expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
        in_a_transaction(by_driver) do
          DeadlockRescueNote.create!(body: "before")
          DeadlockRescueDatabase.with_a_deadlock_at_row_2 do
            message = expect_raises(Grant::Deadlocked, "Deadlock found") { yield }.message.to_s
          end
        end
      end
      DeadlockRescueNote.list_of_callbacks.should contain("rollback before")
      DeadlockRescueNote.list_of_callbacks.any?(&.starts_with?("commit")).should be_false
      should_have_stored_nothing
    end
  end
  message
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

# Runs the block while the database has a stored procedure of this name.
private def with_procedure(name : String, body : String, & : ->) : Nil
  EarlyExitDatabase.with_second_connection do |database|
    database.unprepared("DROP PROCEDURE IF EXISTS #{name}").exec
    database.unprepared("CREATE PROCEDURE #{name}() #{body}").exec
    yield
  ensure
    database.unprepared("DROP PROCEDURE IF EXISTS #{name}").exec
  end
end

# Whether this server rolls back the whole transaction at a lock wait timeout.
private def rolls_back_on_timeout? : Bool
  EarlyExitDatabase.with_second_connection(&.scalar("SELECT @@innodb_rollback_on_timeout")).to_s == "1"
end

if CURRENT_ADAPTER == "mysql"
  describe "A statement after a rescued deadlock" do
    it "is refused when it is a raw statement" do
      cause_of_refusal { DeadlockRescueNote.connection.execute("INSERT INTO early_exit_notes (body) VALUES ('later')") }.should contain("Deadlock found")
    end

    it "is refused when it is a raw statement on the transaction's connection" do
      message = cause_of_refusal do
        connection = EarlyExitDatabase.open_connection
        connection.exec("INSERT INTO early_exit_notes (body) VALUES ('later')")
      end
      message.should contain("Deadlock found")
    end

    it "is refused when it was prepared before the deadlock" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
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
      cause_of_refusal { DeadlockRescueNote.where(body: "before").to_a }.should contain("Deadlock found")
    end

    it "is refused when the query cache held its result" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "before")
            Grant.cache do
              DeadlockRescueDatabase.with_a_deadlock_at_row_2 do
                DeadlockRescueNote.where(body: "before").count.should eq(1)
                expect_raises(Grant::Deadlocked, "Deadlock found") { DeadlockRescueNote.where(id: 2).lock.to_a }
              end
              expect_raises(Grant::StatementInvalid, "already rolled back") { DeadlockRescueNote.where(body: "before").count }
            end
          end
        end
        should_have_stored_nothing
      end
    end

    it "is refused when create! sends it" do
      cause_of_refusal { DeadlockRescueNote.create!(body: "later") }.should contain("Deadlock found")
    end

    it "is refused when save sends it" do
      cause_of_refusal { DeadlockRescueNote.new(body: "later").save }.should contain("Deadlock found")
    end

    it "is refused when destroy sends it" do
      note = DeadlockRescueNote.new(body: "row 3")
      message = cause_of_refusal do
        note.id = 3_i64
        note.new_record = false
        note.destroy
      end
      message.should contain("Deadlock found")
    end

    it "is refused when it opens a requires_new block" do
      ran = false
      cause_of_refusal { DeadlockRescueNote.transaction(requires_new: true) { ran = true } }.should contain("Deadlock found")
      ran.should be_false
    end

    it "is refused when with_lock sends it" do
      ran = false
      cause_of_refusal { DeadlockRescueNote.with_lock(3_i64) { ran = true } }.should contain("Deadlock found")
      ran.should be_false
    end

    it "is refused when it releases the savepoint in which the error was rescued" do
      DeadlockRescueDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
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
          expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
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
          expect_raises(Grant::Transaction::AbortedError, "Deadlock found") { leave_at_the_end }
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
        expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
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
          expect_raises(Grant::Transaction::AbortedError, "Deadlock found") { adapter.disable_referential_integrity { add_then_rescue_deadlock } }
          connection.scalar("SELECT @@foreign_key_checks").to_s.should eq("1")
        end
        should_have_stored_nothing
      end
    end

    it "switches the foreign key checks on again inside raw.transaction" do
      DeadlockRescueDatabase.prepare do
        adapter = DeadlockRescueNote.adapter
        adapter.with_connection do |connection|
          expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
            connection.transaction { adapter.disable_referential_integrity { add_then_rescue_deadlock } }
          end
          connection.scalar("SELECT @@foreign_key_checks").to_s.should eq("1")
        end
        should_have_stored_nothing
      end
    end

    it "switches the foreign key checks on again after a schema load" do
      DeadlockRescueDatabase.prepare do
        adapter = DeadlockRescueNote.adapter
        body = ->(_statements : Grant::Schema::SchemaStatements) { DeadlockRescueDatabase.run_into_deadlock }
        definition = Grant::Schema::Definition.new(1_i64, "deadlock", body)
        adapter.with_connection do |connection|
          expect_raises(Grant::Deadlocked, "Deadlock found") do
            DeadlockRescueNote.transaction { Grant::Schema::Loader.new(adapter).load_definition(definition) }
          end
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
        expect_raises(IO::Error, "Closed stream") { handle.rollback }
        handle.open?.should be_false
      end
    end
  end

  describe "A deadlock that is rescued outside" do
    it "is Grant::Deadlocked from a requires_new block" do
      deadlock_outside { DeadlockRescueNote.transaction(requires_new: true) { DeadlockRescueDatabase.lock_row(2) } }.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked from a savepoint inside a savepoint" do
      message = deadlock_outside do
        DeadlockRescueNote.transaction(requires_new: true) do
          DeadlockRescueNote.create!(body: "inside")
          DeadlockRescueNote.transaction(requires_new: true) { DeadlockRescueDatabase.lock_row(2) }
        end
      end
      message.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked from save" do
      note = nil.as(DeadlockRescueNote?)
      message = deadlock_outside do
        note = with_id_2
        note.save
      end
      message.should contain("Deadlock found")
      note.should_not be_nil
      note.try(&.persisted?).should be_false
    end

    it "is Grant::Deadlocked from save!" do
      deadlock_outside { with_id_2.save! }.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked from create!" do
      message = deadlock_outside do
        DeadlockRescueNote.after_statement = -> { DeadlockRescueDatabase.lock_row(2) }
        DeadlockRescueNote.create!(body: "mine")
      end
      message.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked from update and update!" do
      deadlock_outside { row_2.update(body: "mine") }.should contain("Deadlock found")
      deadlock_outside { row_2.update!(body: "mine") }.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked from destroy and destroy!" do
      deadlock_outside { row_2.destroy }.should contain("Deadlock found")
      deadlock_outside { row_2.destroy! }.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked from a save with nested attributes" do
      message = deadlock_outside do
        parent = DeadlockParentNote.find!(2)
        parent.children_attributes = [{"id" => "2", "body" => "mine"}]
        parent.save
      end
      message.should contain("Deadlock found")
    end

    it "is Grant::Deadlocked although an after_rollback callback sends a statement" do
      count = 0_i64
      message = deadlock_outside do
        DeadlockRescueNote.transaction(requires_new: true) do
          DeadlockRescueNote.current_transaction.after_rollback { count = DeadlockRescueNote.count }
          DeadlockRescueDatabase.lock_row(2)
        end
      end
      message.should contain("Deadlock found")
      count.should eq(DeadlockRescueDatabase::ROWS.size)
    end

    it "lets the whole block run again and store its rows" do
      DeadlockRescueDatabase.prepare do
        attempts = 0
        2.times do
          begin
            DeadlockRescueNote.transaction do
              attempts += 1
              DeadlockRescueNote.create!(body: "attempt #{attempts}")
              DeadlockRescueDatabase.run_into_deadlock if attempts == 1
            end
          rescue Grant::Deadlocked
            attempts.should eq(1)
          end
        end
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback attempt 1", "commit attempt 2"])
        DeadlockRescueDatabase.added.should eq(["attempt 2"])
      end
    end

    it "makes save return false when the transaction was the save's own" do
      DeadlockRescueDatabase.prepare do
        note = DeadlockRescueNote.new(body: "mine")
        DeadlockRescueNote.after_statement = -> { DeadlockRescueDatabase.run_into_deadlock }
        note.save.should be_false
        note.errors.map(&.message).join.should contain("Deadlock found")
        note.persisted?.should be_false
        error = expect_raises(Grant::RecordNotSaved, "Deadlock found") { note.save! }
        error.statement_error.should be_a(Grant::Deadlocked)
        DeadlockRescueNote.after_statement = nil
        should_have_stored_nothing
      end
    end

    it "makes save raise AbortedError when its own callback rescued the error" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.after_statement = -> { expect_raises(Grant::Deadlocked, "Deadlock found") { DeadlockRescueDatabase.run_into_deadlock }; nil }
        expect_raises(Grant::Transaction::AbortedError, "Deadlock found") { DeadlockRescueNote.new(body: "mine").save }
        DeadlockRescueNote.after_statement = nil
        should_have_stored_nothing
      end
    end
  end

  describe MySql::Connection do
    describe "#write_packet" do
      it "sends the statements of a transaction" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.transaction { EarlyExitDatabase.open_connection.scalar("SELECT 1").to_s.should eq("1") }
        end
      end

      context "at the boundary: a statement failed and the server kept the transaction" do
        it "sends the next statement" do
          DeadlockRescueDatabase.prepare do
            DeadlockRescueNote.transaction do
              expect_raises(Grant::RecordNotUnique, "Duplicate entry") { DeadlockRescueNote.connection.execute("INSERT INTO early_exit_notes (id, body) VALUES (3, 'twice')") }
              DeadlockRescueNote.create!(body: "later")
            end
            DeadlockRescueDatabase.added.should eq(["later"])
          end
        end
      end

      context "just past the boundary: the server ended the transaction" do
        it "raises and sends nothing" do
          DeadlockRescueDatabase.prepare do
            handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
            connection = EarlyExitDatabase.open_connection
            add_then_rescue_deadlock
            sent = "INSERT INTO early_exit_notes (body) VALUES ('later')"
            expect_raises(Grant::StatementInvalid, "already rolled back") { connection.unprepared.exec(sent) }
            handle.rollback
            should_have_stored_nothing
          end
        end
      end
    end

    describe "#handle_err_packet" do
      it "leaves a connection without a transaction as it was" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.adapter.with_connection do |connection|
            DeadlockRescueNote.transaction { DeadlockRescueNote.create!(body: "stored") }
            expect_raises(MySql::Connection::PacketError, "Error 1213") { connection.unprepared.exec("SIGNAL SQLSTATE '40001' SET MYSQL_ERRNO = 1213") }
            connection.grant_transaction_ended_by.should be_nil
          end
        end
      end

      it "counts the transaction as over when the server does not answer after a lock wait timeout" do
        DeadlockRescueDatabase.prepare do
          handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
          connection = EarlyExitDatabase.open_connection.as(MySql::Connection)
          connection.@socket.close
          # The driver reads the text up to the NUL; the rest has to go before the ping.
          content = "\xB5\x04#HY000Lock wait timeout exceeded\0rest".to_slice
          packet = IO::Memory.new
          packet.write(Bytes[content.size, 0, 0, 1])
          packet.write(content)
          packet.rewind
          expect_raises(MySql::Connection::PacketError, "1205") { connection.handle_err_packet(MySql::ReadPacket.new(packet, connection)) }
          packet.pos.should eq(packet.size)
          connection.grant_transaction_ended_by.to_s.should contain("Lock wait timeout exceeded")
          expect_raises(IO::Error, "Closed stream") { handle.rollback }
          DeadlockRescueNote.transaction_open?.should be_false
        end
      end

      context "at the boundary: an error that keeps the transaction" do
        it "keeps no error" do
          DeadlockRescueDatabase.prepare do
            DeadlockRescueNote.transaction do
              connection = EarlyExitDatabase.open_connection
              expect_raises(MySql::Connection::PacketError, "early_exit_missing") { connection.unprepared.exec("DELETE FROM early_exit_missing") }
              connection.grant_transaction_ended_by.should be_nil
              DeadlockRescueNote.adapter.transaction_aborted?(connection).should be_false
            end
          end
        end
      end

      context "just past the boundary: a deadlock" do
        it "keeps the error until the transaction ends" do
          DeadlockRescueDatabase.prepare do
            handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
            connection = EarlyExitDatabase.open_connection
            expect_raises(Grant::Deadlocked, "Deadlock found") { DeadlockRescueDatabase.run_into_deadlock }
            connection.grant_transaction_ended_by.to_s.should contain("Deadlock found")
            DeadlockRescueNote.adapter.transaction_aborted?(connection).should be_true
            handle.rollback
            connection.grant_transaction_ended_by.should be_nil
          end
        end
      end
    end
  end

  describe DB::Connection do
    describe "#grant_with_session_statements" do
      it "returns the value of its block" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.adapter.with_connection(&.grant_with_session_statements { 7 }).should eq(7)
        end
      end

      context "at the boundary: inside the block, after the server ended the transaction" do
        it "sends the statement" do
          DeadlockRescueDatabase.prepare do
            handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
            connection = EarlyExitDatabase.open_connection
            add_then_rescue_deadlock
            connection.grant_with_session_statements { connection.scalar("SELECT 1").to_s }.should eq("1")
            handle.rollback
          end
        end
      end

      context "just past the boundary: after the block" do
        it "refuses statements again" do
          DeadlockRescueDatabase.prepare do
            handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
            connection = EarlyExitDatabase.open_connection
            add_then_rescue_deadlock
            connection.grant_with_session_statements { }
            expect_raises(Grant::StatementInvalid, "already rolled back") { connection.scalar("SELECT 1") }
            handle.rollback
          end
        end
      end
    end
  end

  # Whether a lock wait timeout ends the transaction is a server setting,
  # `innodb_rollback_on_timeout`; both kinds of server have to pass.
  describe "A rescued lock wait timeout" do
    {false, true}.each do |by_driver|
      it "ends the transaction only when the server rolled it back, opened by crystal-db = #{by_driver}" do
        DeadlockRescueDatabase.prepare do
          ends = rolls_back_on_timeout?
          block = -> : Nil do
            in_a_transaction(by_driver) do
              DeadlockRescueNote.create!(body: "before")
              DeadlockRescueDatabase.limit_lock_waits(EarlyExitDatabase.open_connection, 1.second)
              DeadlockRescueDatabase.while_row_2_is_locked do
                expect_raises(Grant::LockWaitTimeout, "Lock wait timeout exceeded") { DeadlockRescueDatabase.lock_row(2) }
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
    end

    it "keeps the savepoint around it usable when the server kept the transaction" do
      DeadlockRescueDatabase.prepare do
        ends = rolls_back_on_timeout?
        block = -> : Nil do
          DeadlockRescueNote.transaction do
            DeadlockRescueNote.create!(body: "before")
            DeadlockRescueDatabase.limit_lock_waits(EarlyExitDatabase.open_connection, 1.second)
            DeadlockRescueDatabase.while_row_2_is_locked do
              ends ? expect_raises(Grant::LockWaitTimeout, "Lock wait timeout exceeded") { row_2.update(body: "mine") } : row_2.update(body: "mine").should be_false
            end
          end
        end
        ends ? expect_raises(Grant::Transaction::AbortedError, "Lock wait timeout exceeded", &block) : block.call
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
                expect_raises(Grant::LockWaitTimeout, "Lock wait timeout exceeded") { DeadlockRescueNote.connection.execute("DELETE FROM early_exit_locked") }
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
            expect_raises(Grant::LockWaitTimeout, "NOWAIT") do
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
            expect_raises(Grant::LockWaitTimeout, "Lock wait timeout exceeded") { DeadlockRescueDatabase.lock_row(2) }
          end
          DeadlockRescueNote.create!(body: "later")
        end
        DeadlockRescueDatabase.added.should eq(["later"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end

  # InnoDB raises error 1206 when a transaction holds more locks than its buffer
  # pool has room for. `SIGNAL` raises the same number without them.
  describe "A rescued error 1206, a full lock table" do
    it "leaves the transaction open when the server kept it" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.transaction do
          DeadlockRescueNote.create!(body: "before")
          expect_raises(MySql::Connection::PacketError, "no room for locks") { EarlyExitDatabase.send_raw(FULL_LOCK_TABLE) }
          DeadlockRescueNote.create!(body: "later")
        end
        DeadlockRescueNote.list_of_callbacks.should eq(["commit before", "commit later"])
        DeadlockRescueDatabase.added.should eq(["before", "later"])
        EarlyExitDatabase.should_be_settled
      end
    end

    it "ends the transaction when the server rolled it back" do
      DeadlockRescueDatabase.prepare do
        with_procedure("early_exit_full_lock_table", "BEGIN ROLLBACK; #{FULL_LOCK_TABLE}; END") do
          error = expect_raises(Grant::Transaction::AbortedError, "no room for locks") do
            DeadlockRescueNote.transaction do
              DeadlockRescueNote.create!(body: "before")
              expect_raises(MySql::Connection::PacketError, "no room for locks") { EarlyExitDatabase.send_raw("CALL early_exit_full_lock_table()") }
              expect_raises(Grant::StatementInvalid, "already rolled back") { DeadlockRescueNote.create!(body: "later") }
            end
          end
          error.cause.to_s.should contain("no room for locks")
        end
        DeadlockRescueNote.list_of_callbacks.should eq(["rollback before"])
        should_have_stored_nothing
      end
    end
  end
end

describe Grant::Adapter::Mysql do
  describe ".errno" do
    it "is the code that the driver gives" do
      Grant::Adapter::Mysql.errno(MySql::Connection::PacketError.new("Deadlock found", 1213_u16)).should eq(1213)
    end

    context "at the boundary: no code, but a known message" do
      it "is read from the message" do
        error = MySql::Connection::PacketError.new("Deadlock found when trying to get lock; try restarting transaction")
        Grant::Adapter::Mysql.errno(error).should eq(1213)
      end
    end

    context "just past the boundary: no code and an unknown message" do
      it "is nil" do
        Grant::Adapter::Mysql.errno(MySql::Connection::PacketError.new("unknown")).should be_nil
      end
    end
  end
end

# On PostgreSQL and SQLite no server ends a transaction by itself, so these
# compare a failure that keeps the transaction with, on MySQL, a deadlock.
describe Grant::Transaction do
  describe ".error_that_ended?" do
    it "is nil without a transaction" do
      Grant::Transaction.error_that_ended?(nil, Grant::Deadlocked.new("Deadlock found")).should be_nil
    end

    context "at the boundary: the server kept the transaction" do
      it "is nil" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.transaction do
            state = Grant::Transaction.current_state_for?(DeadlockRescueNote.adapter)
            Grant::Transaction.error_that_ended?(state, Grant::StatementInvalid.new("failed")).should be_nil
          end
        end
      end
    end

    context "just past the boundary: the server ended the transaction" do
      it "is the database error, also behind the error of a save" do
        DeadlockRescueDatabase.prepare do
          handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
          state = Grant::Transaction.current_state_for?(DeadlockRescueNote.adapter)
          deadlock = Grant::Deadlocked.new("Deadlock found")
          EarlyExitDatabase.open_connection.grant_end_transaction_by(deadlock)
          Grant::Transaction.error_that_ended?(state, deadlock).should be(deadlock)
          Grant::Transaction.error_that_ended?(state, Exception.new("save failed", cause: deadlock)).should be(deadlock)
          Grant::Transaction.error_that_ended?(state, Exception.new("other")).should be_nil
          expect_raises(Grant::Transaction::AbortedError, "Deadlock found") { handle.commit }
        end
      end
    end
  end
end

describe Grant::Transactions do
  describe "#save" do
    it "stores a row inside a transaction" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.transaction { DeadlockRescueNote.new(body: "mine").save.should be_true }
        DeadlockRescueDatabase.added.should eq(["mine"])
      end
    end

    context "at the boundary: its statement failed and the transaction goes on" do
      it "returns false" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.transaction do
            note = DeadlockRescueNote.new(body: "twice")
            note.id = 2_i64
            note.save.should be_false
            DeadlockRescueNote.create!(body: "later")
          end
          DeadlockRescueDatabase.added.should eq(["later"])
        end
      end
    end

    context "just past the boundary: the server ended the transaction around it" do
      it "raises the database error" do
        DeadlockRescueDatabase.prepare do
          handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
          connection = EarlyExitDatabase.open_connection
          DeadlockRescueNote.after_statement = -> do
            connection.grant_end_transaction_by(Grant::Deadlocked.new("Deadlock found"))
            raise Grant::Deadlocked.new("Deadlock found")
          end
          expect_raises(Grant::Deadlocked, "Deadlock found") { DeadlockRescueNote.new(body: "mine").save }
          handle.rollback
          should_have_stored_nothing
        end
      end
    end
  end

  describe "#destroy" do
    it "deletes a row inside a transaction" do
      DeadlockRescueDatabase.prepare do
        DeadlockRescueNote.transaction { DeadlockRescueNote.find!(3).destroy.should be_true }
        DeadlockRescueNote.exists?(3).should be_false
      end
    end

    context "at the boundary: it failed and the transaction goes on" do
      it "returns false" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.after_statement = -> { raise Grant::StatementInvalid.new("callback failed") }
          DeadlockRescueNote.transaction { DeadlockRescueNote.find!(3).destroy.should be_false }
        end
      end
    end

    context "just past the boundary: the server ended the transaction around it" do
      it "raises the database error" do
        DeadlockRescueDatabase.prepare do
          handle = Grant::Transaction.begin_manual(DeadlockRescueNote.adapter, Grant::Transaction::Options.new)
          connection = EarlyExitDatabase.open_connection
          note = DeadlockRescueNote.find!(3)
          DeadlockRescueNote.after_statement = -> do
            connection.grant_end_transaction_by(Grant::Deadlocked.new("Deadlock found"))
            raise Grant::Deadlocked.new("Deadlock found")
          end
          expect_raises(Grant::Deadlocked, "Deadlock found") { note.destroy }
          handle.rollback
          should_have_stored_nothing
        end
      end
    end
  end
end

describe Grant::AdvisoryLock do
  describe ".release" do
    it "lets go of the lock" do
      DeadlockRescueDatabase.prepare do
        adapter = DeadlockRescueNote.adapter
        adapter.with_connection do |connection|
          2.times do
            Grant::AdvisoryLock.try_acquire(adapter, connection, "release").should be_true
            Grant::AdvisoryLock.release(adapter, connection, "release")
          end
        end
      end
    end

    context "at the boundary: inside a transaction" do
      it "lets go of the lock and leaves the transaction open" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.transaction do
            Grant.with_advisory_lock("release", DeadlockRescueNote.adapter) { DeadlockRescueNote.create!(body: "inside") }
            DeadlockRescueNote.create!(body: "later")
          end
          DeadlockRescueDatabase.added.should eq(["inside", "later"])
        end
      end
    end

    context "just past the boundary: the server ended the transaction" do
      it "lets go of the lock and leaves the statements refused" do
        DeadlockRescueDatabase.prepare do
          adapter = DeadlockRescueNote.adapter
          handle = Grant::Transaction.begin_manual(adapter, Grant::Transaction::Options.new)
          connection = EarlyExitDatabase.open_connection
          Grant::AdvisoryLock.try_acquire(adapter, connection, "release").should be_true
          connection.grant_end_transaction_by(Grant::Deadlocked.new("Deadlock found"))
          # Only MySQL tells another session whether a lock is free.
          name = Grant::AdvisoryLock.mysql_name("release")
          free = -> { EarlyExitDatabase.with_second_connection(&.scalar("SELECT IS_FREE_LOCK('#{name}')")).to_s }
          free.call.should eq("0") if CURRENT_ADAPTER == "mysql"
          Grant::AdvisoryLock.release(adapter, connection, "release")
          free.call.should eq("1") if CURRENT_ADAPTER == "mysql"
          expect_raises(Grant::Transaction::AbortedError, "Deadlock found") { handle.commit }
          should_have_stored_nothing
        end
      end
    end
  end
end

# On PostgreSQL the switch needs a superuser and ends with the transaction.
if CURRENT_ADAPTER != "pg"
  describe Grant::Adapter::Base do
    describe "#disable_referential_integrity" do
      it "returns after its block ran" do
        DeadlockRescueDatabase.prepare do
          DeadlockRescueNote.adapter.disable_referential_integrity { DeadlockRescueNote.create!(body: "inside") }
          DeadlockRescueDatabase.added.should eq(["inside"])
        end
      end

      context "at the boundary: a statement in the block fails" do
        it "leaves the connection usable" do
          DeadlockRescueDatabase.prepare do
            expect_raises(Grant::StatementInvalid, "early_exit_missing") do
              DeadlockRescueNote.adapter.disable_referential_integrity { DeadlockRescueNote.connection.execute("DELETE FROM early_exit_missing") }
            end
            should_have_stored_nothing
          end
        end
      end

      context "just past the boundary: the server ends the transaction in the block" do
        it "raises AbortedError and leaves the connection usable" do
          DeadlockRescueDatabase.prepare do
            expect_raises(Grant::Transaction::AbortedError, "Deadlock found") do
              DeadlockRescueNote.adapter.disable_referential_integrity do
                DeadlockRescueNote.transaction do
                  EarlyExitDatabase.open_connection.grant_end_transaction_by(Grant::Deadlocked.new("Deadlock found"))
                end
              end
            end
            should_have_stored_nothing
          end
        end
      end
    end
  end
end
