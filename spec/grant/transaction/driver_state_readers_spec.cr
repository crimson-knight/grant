require "../../spec_helper"
require "./driver_transaction_note"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase

# The same table, with a callback that aborts a save and a destroy.
class DriverTransactionRefusingNote < Grant::Base
  connection driver_transaction
  table driver_transaction_notes

  column id : Int64, primary: true
  column body : String

  class_getter list_of_rolled_back = [] of String

  before_save :refuse
  before_destroy :refuse
  after_rollback :note_rollback

  def refuse : Nil
    abort!("the callback refused") if body == "refused"
  end

  def note_rollback : Nil
    DriverTransactionRefusingNote.list_of_rolled_back << body
  end
end

# Each of these asks for the open transaction, and `raw.transaction` is one.
describe "what asks for the open transaction, inside raw.transaction" do
  it "a save that a callback refuses returns false, and the transaction goes on" do
    NoteDatabase.prepare do
      Note.with_connection do |raw|
        raw.transaction do
          note = DriverTransactionRefusingNote.new(body: "refused")
          note.save.should be_false
          note.errors.map(&.message).should eq(["the callback refused"])
          Note.create!(body: "saved")
        end
      end

      NoteDatabase.stored.should eq(["saved"])
    end
  end

  it "a destroy that a callback refuses returns false, and no after_rollback runs while the transaction is open" do
    NoteDatabase.prepare do
      Note.create!(body: "refused")
      note = DriverTransactionRefusingNote.first!
      DriverTransactionRefusingNote.list_of_rolled_back.clear
      Note.with_connection do |raw|
        raw.transaction do
          note.destroy.should be_false
          note.errors.map(&.message).should eq(["the callback refused"])
          DriverTransactionRefusingNote.list_of_rolled_back.should be_empty
          Note.create!(body: "saved")
        end
      end

      NoteDatabase.stored.should eq(["refused", "saved"])
    end
  end

  it "a destroy is undone with the transaction, and the record is stored again" do
    NoteDatabase.prepare do
      note = Note.create!(body: "kept")
      Note.with_connection do |raw|
        raw.transaction do
          note.destroy.should be_true
          Note.count.should eq(0)
          raise DB::Rollback.new
        end
      end

      NoteDatabase.stored.should eq(["kept"])
      note.destroyed?.should be_false
      Note.list_of_rolled_back.should eq(["kept"])
    end
  end

  it "lock! is allowed, and refused again after the block where the adapter takes row locks" do
    NoteDatabase.prepare do
      note = Note.create!(body: "locked")
      Note.with_connection do |raw|
        raw.transaction { note.lock!.same?(note).should be_true }

        if NoteDatabase.adapter.supports_lock_mode?(Grant::Locking::LockMode::Update)
          expect_raises(Grant::Locking::TransactionRequiredError) { note.lock! }
        else
          note.lock!.same?(note).should be_true
        end
      end
    end
  end

  it "a savepoint block, also transaction(independent: true), undoes only its own work" do
    NoteDatabase.prepare do
      Note.with_connection do |raw|
        raw.transaction do
          Note.create!(body: "saved")
          Grant.connection("driver_transaction").savepoint("mark") do
            Note.create!(body: "undone by name")
            raise Grant::Transaction::Rollback.new
          end
          Note.transaction(independent: true) do
            Note.create!(body: "undone")
            raise Grant::Transaction::Rollback.new
          end
        end
      end

      NoteDatabase.stored.should eq(["saved"])
      Note.list_of_rolled_back.should eq(["undone by name", "undone"])
    end
  end

  it "after_all_transactions_commit and the current transaction's after_commit wait for its end" do
    NoteDatabase.prepare do
      list_of_runs = [] of String
      Note.with_connection do |raw|
        raw.transaction do
          Grant::Transaction.after_all_transactions_commit { list_of_runs << "all" }
          Note.current_transaction.after_commit { list_of_runs << "commit" }
          list_of_runs.should be_empty
        end
        list_of_runs.should eq(["commit", "all"])

        raw.transaction do
          Grant::Transaction.after_all_transactions_commit { list_of_runs << "dropped" }
          Note.current_transaction.after_rollback { list_of_runs << "rollback" }
          raise DB::Rollback.new
        end
        list_of_runs.should eq(["commit", "all", "rollback"])
      end
    end
  end

  it "a transaction on another database hands its after_all_transactions_commit on to it" do
    NoteDatabase.prepare do
      list_of_runs = [] of String
      Note.with_connection do |raw|
        raw.transaction do
          Parent.transaction do
            Grant::Transaction.after_all_transactions_commit { list_of_runs << "all" }
          end
          list_of_runs.should be_empty
        end
        list_of_runs.should eq(["all"])
      end
    end
  end

  if CURRENT_ADAPTER == "pg"
    it "a schema tenant block uses its connection, and is undone with it" do
      NoteDatabase.prepare do
        NoteDatabase.with_tenant_schema do |schema|
          Note.with_connection do |raw|
            raw.transaction do
              Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
                Note.create!(body: "undone")
                raw.scalar("SELECT COUNT(*) FROM #{schema}.driver_transaction_notes").should eq(1)
              end
              raw.scalar("SHOW search_path").should eq(%("$user", public))
              raise DB::Rollback.new
            end
            raw.scalar("SELECT COUNT(*) FROM #{schema}.driver_transaction_notes").should eq(0)
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    it "a schema tenant block inside another leaves its path to the ROLLBACK after a failed statement" do
      NoteDatabase.prepare do
        NoteDatabase.with_tenant_schema do |schema|
          Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
            Note.with_connection do |raw|
              expect_raises(Grant::StatementInvalid, %(relation "no_such_table" does not exist)) do
                raw.transaction do
                  Grant::SchemaTenant.with("no_such_tenant", adapter: NoteDatabase.adapter) do
                    raw.scalar("SHOW search_path").should eq("no_such_tenant, public")
                    Note.connection.execute("SELECT * FROM no_such_table")
                  end
                end
              end
              raw.scalar("SHOW search_path").should eq("#{schema}, public")
            end
            Note.create!(body: "saved")
            Note.count.should eq(1)
          end
        end
      end
    end
  end
end
