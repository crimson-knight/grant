require "log/spec"
require "../../spec_helper"
require "./driver_transaction_note"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase
private alias LeftOpenError = Grant::Transaction::LeftOpenError

private LEFT_OPEN = /begin_transaction was still open .+ commit or rollback before the block ends/

# Both ways to begin a transaction by hand on the connection that a block lent.
private WAYS_TO_BEGIN = {
  "raw.begin_transaction"              => ->(raw : DB::Connection) { raw.begin_transaction.as(DB::Transaction | Grant::Transaction::Handle) },
  "Grant.connection.begin_transaction" => ->(_raw : DB::Connection) { Grant.connection("driver_transaction").begin_transaction.as(DB::Transaction | Grant::Transaction::Handle) },
}

private def return_from_lender : Symbol
  Note.with_connection do |raw|
    raw.begin_transaction
    Note.create!(body: "undone")
    return :left
  rescue LeftOpenError
    :rescued
  end
  :ended
end

# The fiber and the pool are as they were, and the connection *lent* serves
# another fiber, whose rows are stored at once.
private def should_be_as_before(lent : DB::Connection) : Nil
  Grant::Transaction.in_explicit_transaction?.should be_false
  NoteDatabase.adapter.pinned_connection?.should be_nil
  NoteDatabase.number_of_held_connections.should eq(0)

  answer = Channel(DB::Connection | Exception).new
  spawn do
    answer.send(Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw); raw })
  rescue error
    answer.send(error)
  end

  served = answer.receive
  raise served if served.is_a?(Exception)
  # `should be` would print the whole connection.
  served.same?(lent).should be_true, "another connection served the fiber"
end

# A transaction begun by hand on a lent connection ends before the block does.
describe Grant::Transaction::LeftOpenError do
  describe "a transaction left open at the end of with_connection" do
    WAYS_TO_BEGIN.each do |way, begin_on|
      it "is rolled back and raises, after #{way}" do
        NoteDatabase.prepare do
          lent = nil.as(DB::Connection?)
          record = Note.new(body: "saved")
          expect_raises(LeftOpenError, LEFT_OPEN) do
            Note.with_connection do |raw|
              lent = raw
              begin_on.call(raw)
              NoteDatabase.write_raw(raw, "raw")
              record.save!
            end
          end.cause.should be_nil

          NoteDatabase.stored.should be_empty
          record.new_record?.should be_true
          Note.list_of_committed.should be_empty
          Note.list_of_rolled_back.should eq(["saved"])
          should_be_as_before(lent.should_not(be_nil))
        end
      end

      it "is rolled back with the savepoints on top of it, after #{way}" do
        NoteDatabase.prepare do
          lent = nil.as(DB::Connection?)
          savepoint = nil.as(DB::Transaction?)
          expect_raises(LeftOpenError, LEFT_OPEN) do
            Note.with_connection do |raw|
              lent = raw
              begin_on.call(raw)
              Note.create!(body: "outer")
              savepoint = raw.begin_transaction
              Note.create!(body: "inner")
              Grant.connection("driver_transaction").begin_transaction
              Note.create!(body: "innermost")
            end
          end

          savepoint.should_not(be_nil).closed?.should be_true
          NoteDatabase.stored.should be_empty
          Note.list_of_rolled_back.should eq(["outer", "inner", "innermost"])
          should_be_as_before(lent.should_not(be_nil))
        end
      end

      it "is rolled back and logged when the block raises, whose error stays, after #{way}" do
        NoteDatabase.prepare do
          lent = nil.as(DB::Connection?)
          error = IndexError.new("the block failed")
          Log.capture("grant") do |logs|
            expect_raises(IndexError, "the block failed") do
              Note.with_connection do |raw|
                lent = raw
                begin_on.call(raw)
                Note.create!(body: "undone")
                raise error
              end
            end.should be(error)

            logs.check(:warn, /IndexError after its open transaction was rolled back/)
            logs.entry.exception.should be_a(LeftOpenError)
          end

          NoteDatabase.stored.should be_empty
          Note.list_of_rolled_back.should eq(["undone"])
          should_be_as_before(lent.should_not(be_nil))
        end
      end
    end

    context "at the boundary: one that ends with the last statement of the block" do
      it "is stored without an error" do
        NoteDatabase.prepare do
          lent = Note.with_connection do |raw|
            transaction = raw.begin_transaction
            Note.create!(body: "saved")
            transaction.commit
            raw
          end

          NoteDatabase.stored.should eq(["saved"])
          should_be_as_before(lent)
        end
      end
    end

    context "just past the boundary: one whose savepoint ended, but not the transaction" do
      it "is rolled back and raises" do
        NoteDatabase.prepare do
          lent = nil.as(DB::Connection?)
          expect_raises(LeftOpenError, LEFT_OPEN) do
            Note.with_connection do |raw|
              lent = raw
              raw.begin_transaction
              raw.transaction { Note.create!(body: "undone") }
            end
          end

          NoteDatabase.stored.should be_empty
          Note.list_of_committed.should be_empty
          should_be_as_before(lent.should_not(be_nil))
        end
      end
    end

    it "is ended and raises when nothing was done in it" do
      NoteDatabase.prepare do
        lent = nil.as(DB::Connection?)
        expect_raises(LeftOpenError, LEFT_OPEN) do
          Note.with_connection { |raw| (lent = raw).begin_transaction }
        end

        Note.list_of_rolled_back.should be_empty
        should_be_as_before(lent.should_not(be_nil))
      end
    end

    {DB::Rollback.new("crystal-db's own"), Grant::Transaction::Rollback.new("Grant's own")}.each do |signal|
      it "is rolled back when the block raises #{signal.class}, which reaches the caller" do
        NoteDatabase.prepare do
          lent = nil.as(DB::Connection?)
          raised = begin
            Note.with_connection do |raw|
              lent = raw
              raw.begin_transaction
              Note.create!(body: "undone")
              raise signal
            end
          rescue error
            error
          end

          raised.should be(signal)
          NoteDatabase.stored.should be_empty
          Note.list_of_rolled_back.should eq(["undone"])
          should_be_as_before(lent.should_not(be_nil))
        end
      end
    end

    it "is rolled back when the block raises an IO::Error, for which the pool gives up the connection" do
      NoteDatabase.prepare do
        expect_raises(Grant::ConnectionFailed, "Could not connect to the database") do
          Note.with_connection do |raw|
            raw.begin_transaction
            Note.create!(body: "undone")
            raise IO::Error.new("the socket of the app")
          end
        end

        NoteDatabase.stored.should be_empty
        Note.list_of_rolled_back.should eq(["undone"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
        NoteDatabase.number_of_held_connections.should eq(0)
      end
    end

    it "is rolled back and raises when a break leaves the block" do
      NoteDatabase.prepare do
        lent = nil.as(DB::Connection?)
        expect_raises(LeftOpenError, LEFT_OPEN) do
          Note.with_connection do |raw|
            lent = raw
            raw.begin_transaction
            Note.create!(body: "undone")
            break
          end
        end

        NoteDatabase.stored.should be_empty
        Note.list_of_rolled_back.should eq(["undone"])
        should_be_as_before(lent.should_not(be_nil))
      end
    end

    it "raises again when the block returns and rescues the error" do
      NoteDatabase.prepare do
        expect_raises(LeftOpenError, LEFT_OPEN) { return_from_lender }

        NoteDatabase.stored.should be_empty
        Note.list_of_rolled_back.should eq(["undone"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end

    it "keeps the error of an after_rollback callback as the cause" do
      NoteDatabase.prepare do
        lent = nil.as(DB::Connection?)
        error = expect_raises(LeftOpenError, LEFT_OPEN) do
          Note.with_connection do |raw|
            lent = raw
            raw.begin_transaction
            Grant::Transaction.current_handle.after_rollback { raise IndexError.new("the callback failed") }
          end
        end

        error.cause.should be_a(IndexError)
        should_be_as_before(lent.should_not(be_nil))
      end
    end

    it "reuses only a session confirmed idle after the server already rolled back" do
      NoteDatabase.prepare do
        lent = nil.as(DB::Connection?)
        error = expect_raises(LeftOpenError, LEFT_OPEN) do
          Note.with_connection do |raw|
            lent = raw
            raw.begin_transaction
            Note.create!(body: "undone")
            NoteDatabase.lose_connection(raw, "ROLLBACK")
          end
        end

        error.cause.should_not be_nil
        # SQLite ran ROLLBACK itself. The server drivers lost the session.
        lent.should_not(be_nil).closed?.should eq(CURRENT_ADAPTER != "sqlite")
        Note.list_of_rolled_back.should eq(["undone"])
        Note.with_connection do |raw|
          raw.same?(lent).should eq(CURRENT_ADAPTER == "sqlite")
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  describe "a transaction left open at the end of a with_connection inside" do
    it "stays open until the outer with_connection ends" do
      NoteDatabase.prepare do
        lent = nil.as(DB::Connection?)
        expect_raises(LeftOpenError, LEFT_OPEN) do
          Note.with_connection do |raw|
            lent = raw
            transaction = Note.with_connection(&.begin_transaction)
            transaction.closed?.should be_false
            Note.create!(body: "saved")
            transaction.commit
            NoteDatabase.stored.should eq(["saved"])

            Note.with_connection(&.begin_transaction)
            Note.create!(body: "undone")
          end
        end

        NoteDatabase.stored.should eq(["saved"])
        Note.list_of_rolled_back.should eq(["undone"])
        should_be_as_before(lent.should_not(be_nil))
      end
    end

    it "stays open in the Grant transaction that holds the connection, and ends with it" do
      NoteDatabase.prepare do
        Note.transaction do
          savepoint = Note.with_connection(&.begin_transaction)
          savepoint.closed?.should be_false
          Note.create!(body: "saved")
        end

        NoteDatabase.stored.should eq(["saved"])
        Note.list_of_committed.should eq(["saved"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end
  end

  if CURRENT_ADAPTER == "pg"
    describe "a transaction left open at the end of a schema tenant block" do
      it "is rolled back and raises, and the search_path is the default again" do
        NoteDatabase.prepare do
          NoteDatabase.with_tenant_schema do |schema|
            lent = nil.as(DB::Connection?)
            expect_raises(LeftOpenError, LEFT_OPEN) do
              Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
                Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
                  Note.with_connection do |raw|
                    lent = raw
                    raw.begin_transaction
                  end
                end
                Note.transaction_open?.should be_true
                Note.create!(body: "undone")
              end
            end

            Note.list_of_rolled_back.should eq(["undone"])
            Note.with_connection(&.scalar("SELECT COUNT(*) FROM #{schema}.driver_transaction_notes")).should eq(0)
            Note.with_connection(&.scalar("SHOW search_path")).should eq(%("$user", public))
            should_be_as_before(lent.should_not(be_nil))
          end
        end
      end

      it "leaves the block's own error as it is" do
        NoteDatabase.prepare do
          NoteDatabase.with_tenant_schema do |schema|
            expect_raises(IndexError, "the block failed") do
              Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
                Grant.connection("driver_transaction").begin_transaction
                Note.create!(body: "undone")
                raise IndexError.new("the block failed")
              end
            end

            Note.with_connection(&.scalar("SELECT COUNT(*) FROM #{schema}.driver_transaction_notes")).should eq(0)
            Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
          end
        end
      end
    end
  end
end
