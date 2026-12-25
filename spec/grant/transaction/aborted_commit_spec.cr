require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# A statement in the transaction fails and the app rescues its error (#592).
# PostgreSQL has then given up the transaction and answers COMMIT with a
# rollback, so Grant raises. MySQL and SQLite undo the refused INSERT or DELETE
# alone and commit the rest. Every example reads the rows through a second connection.
class AbortedCommitNote < Grant::Base
  connection early_exit
  table early_exit_notes

  column id : Int64, primary: true
  column body : String

  class_getter list_of_callbacks = [] of String
  class_property? fails_after_create : Bool = false
  class_property body_that_stays : String?

  before_destroy :fail_a_statement_for_the_body_that_stays
  after_create :rescue_a_failed_statement
  after_commit :note_commit
  after_rollback :note_rollback

  def rescue_a_failed_statement : Nil
    AbortedCommitDatabase.rescue_duplicate if AbortedCommitNote.fails_after_create?
  end

  def fail_a_statement_for_the_body_that_stays : Nil
    AbortedCommitNote.connection.execute("DELETE FROM early_exit_missing") if body == AbortedCommitNote.body_that_stays
  end

  def note_commit : Nil
    AbortedCommitNote.list_of_callbacks << "commit #{body}"
  end

  def note_rollback : Nil
    AbortedCommitNote.list_of_callbacks << "rollback #{body}"
  end
end

module AbortedCommitDatabase
  ABORTS = CURRENT_ADAPTER == "pg"

  def self.prepare(& : ->) : Nil
    EarlyExitDatabase.prepare do
      EarlyExitNote.adapter.open(&.exec("CREATE UNIQUE INDEX early_exit_bodies ON early_exit_notes (body)"))
      AbortedCommitNote.list_of_callbacks.clear
      AbortedCommitNote.body_that_stays = nil
      yield
    end
  end

  # Stores "saved" a second time, which the unique index refuses.
  def self.insert_duplicate : Nil
    AbortedCommitNote.connection.execute("INSERT INTO early_exit_notes (body) VALUES ('saved')")
  end

  def self.rescue_duplicate : Nil
    expect_raises(Grant::RecordNotUnique) { insert_duplicate }
  end

  def self.save_then_rescue_duplicate : AbortedCommitNote
    note = AbortedCommitNote.create!(body: "saved")
    rescue_duplicate
    note
  end

  # Runs the block, which ends one transaction that holds *bodies* and a
  # rescued error, and checks how it ended on this database.
  def self.should_end_by_database(bodies : Array(String) = ["saved"], & : ->) : Nil
    statements = TransactionSqlRecorder.record do
      if ABORTS
        error = expect_raises(Grant::Transaction::AbortedError) { yield }
        error.message.to_s.should contain("was rolled back")
        error.message.to_s.should contain("requires_new: true")
      else
        yield
      end
    end

    statements.count("COMMIT").should eq(ABORTS ? 0 : 1)
    statements.count("ROLLBACK").should eq(ABORTS ? 1 : 0)
    ending = ABORTS ? "rollback" : "commit"
    AbortedCommitNote.list_of_callbacks.should eq(bodies.map { |body| "#{ending} #{body}" })
    EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : bodies)
    EarlyExitDatabase.should_be_settled
  end
end

private def leave_with_return : Symbol?
  AbortedCommitNote.transaction do
    AbortedCommitDatabase.save_then_rescue_duplicate
    return :left
  end
end

private def leave_with_break : Symbol?
  AbortedCommitNote.transaction do
    AbortedCommitDatabase.save_then_rescue_duplicate
    break :left
  end
end

private def leave_with_next : Symbol?
  AbortedCommitNote.transaction do
    AbortedCommitDatabase.save_then_rescue_duplicate
    next :left
  end
end

private def begin_by_hand : Grant::Transaction::Handle
  Grant::Transaction.begin_manual(AbortedCommitNote.adapter, Grant::Transaction::Options.new)
end

private def lazy_options : Grant::Transaction::Options
  Grant::Transaction::Options.new(lazy_begin: true)
end

# The connection the open transaction holds.
private def open_connection : DB::Connection
  Grant::Transaction.current_connection?(AbortedCommitNote.adapter) || raise "no open transaction"
end

# An adapter and a connection of it that no Grant transaction uses.
private def with_server_connection(& : Grant::Adapter::Base, DB::Connection ->) : Nil
  adapter = EarlyExitDatabase::ADAPTER_CLASS.new(name: "aborted_commit_server", url: ADAPTER_URL)
  begin
    adapter.database.using_connection { |connection| yield adapter, connection }
  ensure
    adapter.database.close
  end
end

private def fail_a_statement(connection : DB::Connection) : Nil
  expect_raises(Grant::PQ::PQError, "division by zero") { connection.exec("SELECT 1 / 0") }
end

describe "A transaction in which a statement failed and its error was rescued" do
  aborts = AbortedCommitDatabase::ABORTS

  it "raises at the end of the block on PostgreSQL and commits elsewhere" do
    AbortedCommitDatabase.prepare do
      note = AbortedCommitNote.new(body: "saved")
      list_of_outcomes = [] of String
      note_outcome = ->(event : Grant::Events::Transaction) : Nil { list_of_outcomes << event.outcome.to_s if event.savepoint_name.nil? }
      ran_after_all = false

      AbortedCommitDatabase.should_end_by_database do
        Grant::Notifications.subscribed(Grant::Events::Transaction, note_outcome) do
          AbortedCommitNote.transaction do
            note.save!
            AbortedCommitNote.after_all_transactions_commit { ran_after_all = true }
            AbortedCommitDatabase.rescue_duplicate
          end
        end
      end

      list_of_outcomes.should eq([aborts ? "Rollback" : "Commit"])
      ran_after_all.should eq(!aborts)
      note.persisted?.should eq(!aborts)
      note.new_record?.should eq(aborts)
      note.id.nil?.should eq(aborts)
    end
  end

  {% for way_out in %w(return break next) %}
    it "ends the same way after {{ way_out.id }}" do
      AbortedCommitDatabase.prepare do
        AbortedCommitDatabase.should_end_by_database { leave_with_{{ way_out.id }}.should eq(:left) }
      end
    end
  {% end %}

  it "ends the same way when a joined block rescued the error" do
    AbortedCommitDatabase.prepare do
      AbortedCommitDatabase.should_end_by_database do
        AbortedCommitNote.transaction do
          AbortedCommitNote.transaction { AbortedCommitDatabase.save_then_rescue_duplicate }
        end
      end
      AbortedCommitNote.list_of_callbacks.size.should eq(1)
    end
  end

  it "ends the same way for a manual commit, which closes the handle" do
    AbortedCommitDatabase.prepare do
      handle = begin_by_hand
      AbortedCommitDatabase.save_then_rescue_duplicate
      AbortedCommitDatabase.should_end_by_database { handle.commit }
      handle.open?.should be_false
    end
  end

  it "ends the same way for a lazy transaction" do
    AbortedCommitDatabase.prepare do
      AbortedCommitDatabase.should_end_by_database do
        Grant::Transaction.run(AbortedCommitNote.adapter, lazy_options) { AbortedCommitDatabase.save_then_rescue_duplicate }
      end
      AbortedCommitNote.list_of_callbacks.size.should eq(1)
    end
  end

  it "sends nothing for a lazy transaction without a statement" do
    AbortedCommitDatabase.prepare do
      statements = TransactionSqlRecorder.record do
        Grant::Transaction.run(AbortedCommitNote.adapter, lazy_options) { }
      end
      statements.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  it "ends the same way for a save whose callback rescued the error" do
    AbortedCommitDatabase.prepare do
      note = AbortedCommitNote.new(body: "saved")
      AbortedCommitNote.fails_after_create = true
      begin
        AbortedCommitDatabase.should_end_by_database { note.save }
        note.persisted?.should eq(!aborts)
      ensure
        AbortedCommitNote.fails_after_create = false
      end
    end
  end

  it "raises after a destroy that returned false for a failed statement" do
    AbortedCommitDatabase.prepare do
      saved = AbortedCommitNote.create!(body: "saved")
      AbortedCommitNote.body_that_stays = "saved"
      block = -> { AbortedCommitNote.transaction { AbortedCommitNote.create!(body: "other"); saved.destroy.should be_false }; nil }
      aborts ? expect_raises(Grant::Transaction::AbortedError, "`destroy`", &block) : block.call
      saved.destroyed?.should be_false
      EarlyExitDatabase.stored.should eq(aborts ? ["saved"] : ["saved", "other"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "raises for a destroy_all in which a statement failed, and keeps its rows" do
    AbortedCommitDatabase.prepare do
      %w(first second).each { |body| AbortedCommitNote.create!(body: body) }
      AbortedCommitNote.body_that_stays = "second"
      if aborts
        expect_raises(Grant::Transaction::AbortedError) { AbortedCommitNote.where(body: %w(first second)).destroy_all }
      else
        AbortedCommitNote.where(body: %w(first second)).destroy_all.should eq(1)
      end
      EarlyExitDatabase.stored.should eq(aborts ? %w(first second) : ["second"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "ends the same way when the rescued statement was the only one" do
    AbortedCommitDatabase.prepare do
      AbortedCommitDatabase.should_end_by_database([] of String) do
        AbortedCommitNote.transaction do
          expect_raises(Grant::StatementInvalid) { AbortedCommitNote.connection.execute("DELETE FROM early_exit_missing") }
        end
      end
      AbortedCommitNote.transaction_open?.should be_false
    end
  end

  it "leaves the same connection usable for the next transaction" do
    AbortedCommitDatabase.prepare do
      AbortedCommitNote.adapter.with_connection do |_|
        AbortedCommitDatabase.should_end_by_database do
          AbortedCommitNote.transaction { AbortedCommitDatabase.save_then_rescue_duplicate }
        end
        AbortedCommitNote.transaction { AbortedCommitNote.create!(body: "same connection") }
      end
      EarlyExitDatabase.stored.last.should eq("same connection")
    end
  end

  it "returns nil for a Rollback" do
    AbortedCommitDatabase.prepare do
      value = AbortedCommitNote.transaction do
        AbortedCommitDatabase.save_then_rescue_duplicate
        raise Grant::Transaction::Rollback.new
      end
      value.should be_nil
      AbortedCommitNote.list_of_callbacks.should eq(["rollback saved"])
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  it "hands the caller a later exception of the block unchanged" do
    AbortedCommitDatabase.prepare do
      later = ArgumentError.new("later")
      raised = expect_raises(ArgumentError) do
        AbortedCommitNote.transaction do
          AbortedCommitDatabase.save_then_rescue_duplicate
          raise later
        end
      end
      raised.should be(later)
      EarlyExitDatabase.stored.should be_empty
      EarlyExitDatabase.should_be_settled
    end
  end

  it "aborts an independent transaction alone" do
    AbortedCommitDatabase.prepare do
      AbortedCommitNote.transaction do
        independent = -> { AbortedCommitNote.transaction(independent: true) { AbortedCommitDatabase.save_then_rescue_duplicate }; nil }
        aborts ? expect_raises(Grant::Transaction::AbortedError, &independent) : independent.call
        AbortedCommitNote.create!(body: "outer")
      end
      EarlyExitDatabase.stored.should eq(aborts ? ["outer"] : ["saved", "outer"])
      EarlyExitDatabase.should_be_settled
    end
  end
end

describe "A failed statement in a savepoint" do
  aborts = AbortedCommitDatabase::ABORTS

  it "leaves the outer rows stored when the error is rescued outside requires_new" do
    AbortedCommitDatabase.prepare do
      AbortedCommitNote.transaction do
        AbortedCommitNote.create!(body: "saved")
        expect_raises(Grant::RecordNotUnique) do
          AbortedCommitNote.transaction(requires_new: true) { AbortedCommitDatabase.insert_duplicate }
        end
      end
      AbortedCommitNote.list_of_callbacks.should eq(["commit saved"])
      EarlyExitDatabase.stored.should eq(["saved"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "leaves the outer rows stored when a create! is rescued" do
    AbortedCommitDatabase.prepare do
      AbortedCommitNote.transaction do
        AbortedCommitNote.create!(body: "saved")
        expect_raises(Grant::RecordNotSaved) { AbortedCommitNote.create!(body: "saved") }
      end
      AbortedCommitNote.list_of_callbacks.count("commit saved").should eq(1)
      EarlyExitDatabase.stored.should eq(["saved"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "leaves the outer rows stored when a destroy! in requires_new is rescued" do
    AbortedCommitDatabase.prepare do
      saved = AbortedCommitNote.create!(body: "saved")
      AbortedCommitNote.body_that_stays = "saved"
      AbortedCommitNote.transaction do
        AbortedCommitNote.create!(body: "outer")
        expect_raises(Grant::RecordNotDestroyed) { AbortedCommitNote.transaction(requires_new: true) { saved.destroy! } }
      end
      EarlyExitDatabase.stored.should eq(["saved", "outer"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "undoes only the savepoint on PostgreSQL when the error is rescued inside requires_new" do
    AbortedCommitDatabase.prepare do
      AbortedCommitNote.transaction do
        AbortedCommitNote.create!(body: "outer")
        inner = -> { AbortedCommitNote.transaction(requires_new: true) { AbortedCommitDatabase.save_then_rescue_duplicate }; nil }
        aborts ? expect_raises(Grant::StatementInvalid, "transaction is aborted", &inner) : inner.call
      end
      AbortedCommitNote.list_of_callbacks.sort.should eq(aborts ? ["commit outer", "rollback saved"] : ["commit outer", "commit saved"])
      EarlyExitDatabase.stored.should eq(aborts ? ["outer"] : ["outer", "saved"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "keeps a requires_new block from starting in an aborted transaction" do
    AbortedCommitDatabase.prepare do
      entered = false
      AbortedCommitDatabase.should_end_by_database do
        AbortedCommitNote.transaction do
          AbortedCommitDatabase.save_then_rescue_duplicate
          savepoint = -> { AbortedCommitNote.transaction(requires_new: true) { entered = true }; nil }
          aborts ? expect_raises(Grant::StatementInvalid, "transaction is aborted", &savepoint) : savepoint.call
        end
      end
      entered.should eq(!aborts)
    end
  end

  it "leaves a manual savepoint open when its commit fails, for the outer handle to end" do
    AbortedCommitDatabase.prepare do
      outer = begin_by_hand
      inner = begin_by_hand
      AbortedCommitDatabase.save_then_rescue_duplicate
      aborts ? expect_raises(Grant::StatementInvalid, "transaction is aborted") { inner.commit } : inner.commit
      inner.open?.should eq(aborts)
      AbortedCommitDatabase.should_end_by_database { outer.commit }
      inner.open?.should be_false
    end
  end
end

if AbortedCommitDatabase::ABORTS
  describe Grant::Adapter::Pg do
    describe "#transaction_aborted?" do
      it "is false outside a transaction, also after a failed statement" do
        with_server_connection do |adapter, connection|
          adapter.transaction_aborted?(connection).should be_false
          fail_a_statement(connection)
          adapter.transaction_aborted?(connection).should be_false
        end
      end

      context "at the boundary: every statement of the transaction succeeded" do
        it "is false" do
          with_server_connection do |adapter, connection|
            connection.exec("BEGIN")
            connection.scalar("SELECT 1")
            adapter.transaction_aborted?(connection).should be_false
            connection.exec("ROLLBACK")
          end
        end
      end

      context "just past the boundary: one statement of the transaction failed" do
        it "is true until a rollback, to a savepoint or to the start" do
          with_server_connection do |adapter, connection|
            connection.exec("BEGIN")
            connection.exec("SAVEPOINT before_failure")
            fail_a_statement(connection)
            adapter.transaction_aborted?(connection).should be_true
            expect_raises(Grant::PQ::PQError, "transaction is aborted") { connection.exec("SELECT 1") }

            connection.exec("ROLLBACK TO SAVEPOINT before_failure")
            adapter.transaction_aborted?(connection).should be_false

            fail_a_statement(connection)
            adapter.transaction_aborted?(connection).should be_true
            connection.exec("ROLLBACK")
            adapter.transaction_aborted?(connection).should be_false
          end
        end
      end
    end
  end

  describe "An aborted transaction whose connection is gone" do
    it "still raises AbortedError, and the pool replaces the connection" do
      AbortedCommitDatabase.prepare do
        expect_raises(Grant::Transaction::AbortedError) do
          AbortedCommitNote.transaction do
            pid = open_connection.scalar("SELECT pg_backend_pid()")
            AbortedCommitDatabase.save_then_rescue_duplicate
            EarlyExitDatabase.with_second_connection(&.scalar("SELECT pg_terminate_backend(#{pid}, 10000)")).should be_true
          end
        end
        AbortedCommitNote.list_of_callbacks.should eq(["rollback saved"])
        EarlyExitDatabase.stored.should be_empty
        EarlyExitDatabase.should_be_settled
      end
    end
  end
end

describe Grant::Adapter::Base do
  describe "#transaction_aborted?" do
    it "is false on a connection without a transaction" do
      AbortedCommitDatabase.prepare do
        adapter = AbortedCommitNote.adapter
        adapter.open { |connection| adapter.transaction_aborted?(connection) }.should be_false
      end
    end

    context "at the boundary: every statement of the transaction succeeded" do
      it "is false" do
        AbortedCommitDatabase.prepare do
          AbortedCommitNote.transaction do
            AbortedCommitNote.create!(body: "saved")
            AbortedCommitNote.adapter.transaction_aborted?(open_connection).should be_false
          end
        end
      end
    end

    context "just past the boundary: one statement of the transaction failed" do
      it "is true on PostgreSQL only" do
        AbortedCommitDatabase.prepare do
          handle = begin_by_hand
          expect_raises(Grant::StatementInvalid) { AbortedCommitNote.connection.execute("DELETE FROM early_exit_missing") }
          AbortedCommitNote.adapter.transaction_aborted?(open_connection).should eq(AbortedCommitDatabase::ABORTS)
          handle.rollback
        end
      end
    end
  end
end
