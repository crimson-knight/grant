require "../../spec_helper"
require "./driver_transaction_note"
require "./sql_recorder"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase
private alias DriverTransaction = Grant::Transaction::DriverTransaction

# Which connections open a Grant transaction with crystal-db's `begin_transaction`,
# and which keep crystal-db's own.
describe DB::Connection do
  describe "#begin_transaction" do
    it "sends the statements that crystal-db sends" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          statements = TransactionSqlRecorder.record do
            raw.transaction { NoteDatabase.write_raw(raw, "stored") }
            raw.transaction { raise DB::Rollback.new }
          end

          statements.should eq(["BEGIN", "COMMIT", "BEGIN", "ROLLBACK"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    context "at the boundary: the last statement of with_connection" do
      it "opens a Grant transaction, and the pool has its connections back afterward" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            raw.transaction { |transaction| transaction.should be_a(DriverTransaction) }
          end

          NoteDatabase.number_of_held_connections.should eq(0)
        end
      end
    end

    context "just past the boundary: right after with_connection" do
      it "opens crystal-db's own, and a save beside it works by itself" do
        NoteDatabase.prepare do
          lent = Note.with_connection(&.itself)

          expect_raises(DB::Error, "There is an existing transaction in this connection") do
            lent.transaction do |transaction|
              transaction.should be_a(DB::TopLevelTransaction)
              NoteDatabase.write_raw(lent, "undone")
              lent.begin_transaction
            end
          end
          lent.transaction { NoteDatabase.write_raw(lent, "raw") }
          Note.create!(body: "saved")

          NoteDatabase.stored.should eq(["raw", "saved"])
          Note.list_of_committed.should eq(["saved"])
          NoteDatabase.number_of_held_connections.should eq(0)
        end
      end
    end

    it "opens crystal-db's own for a connection of the pool handle, also beside a Grant transaction" do
      NoteDatabase.prepare do
        Note.transaction do
          NoteDatabase.adapter.database.transaction do |transaction|
            transaction.should be_a(DB::TopLevelTransaction)
            transaction.connection.scalar("SELECT 1")
            transaction.transaction { |inner| inner.should be_a(DB::SavePointTransaction) }
          end
          Note.create!(body: "saved")
          Note.list_of_committed.should be_empty
        end

        NoteDatabase.stored.should eq(["saved"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end

    it "opens crystal-db's own for a connection of the pool handle inside with_connection" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          NoteDatabase.adapter.database.using_connection do |other|
            other.should_not be(raw)
            other.transaction { |transaction| transaction.should be_a(DB::TopLevelTransaction) }
          end
          raw.transaction { |transaction| transaction.should be_a(DriverTransaction) }
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "raises crystal-db's error while a transaction of crystal-db's own is open on the lent connection" do
      NoteDatabase.prepare do
        own = Note.with_connection(&.itself).begin_transaction
        Note.with_connection do |raw|
          raw.should be(own.connection)
          expect_raises(DB::Error, "There is an existing transaction in this connection") { raw.begin_transaction }
          Note.transaction_open?.should be_false
          own.rollback
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "raises when the database refuses the BEGIN, and leaves nothing open" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          NoteDatabase.lose_connection(raw, "BEGIN")
          NoteDatabase.expect_lost_connection(on_sqlite: "cannot start a transaction within a transaction") { raw.begin_transaction }
          Note.transaction_open?.should be_false
          raw.exec("ROLLBACK") if CURRENT_ADAPTER == "sqlite"
        end

        NoteDatabase.number_of_held_connections.should eq(0)
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end

    it "opens crystal-db's own for a connection of DB.open" do
      NoteDatabase.prepare do
        NoteDatabase.with_second_connection do |second|
          expect_raises(IndexError, "the block failed") do
            second.using_connection do |connection|
              connection.transaction do |transaction|
                transaction.should be_a(DB::TopLevelTransaction)
                NoteDatabase.write_raw(connection, "undone")
                raise IndexError.new("the block failed")
              end
            end
          end
        end

        NoteDatabase.stored.should be_empty
      end
    end

    it "opens crystal-db's own in a fiber that was not lent the connection" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          answer = Channel(DB::Transaction | Exception | Nil).new
          spawn do
            answer.send(raw.transaction(&.itself))
          rescue error
            answer.send(error)
          end

          answer.receive.should be_a(DB::TopLevelTransaction)
        end
      end
    end

    it "opens a savepoint of the transaction on its connection, also inside one on another connection" do
      NoteDatabase.prepare do
        Note.transaction do
          Note.with_connection do |raw|
            Note.transaction(independent: true) do
              raw.transaction do
                Note.create!(body: "undone")
                raise DB::Rollback.new
              end
              Note.list_of_rolled_back.should eq(["undone"])
              # Work after the savepoint belongs to the independent transaction again.
              Note.with_connection(&.should_not(be(raw)))
            end
            Note.create!(body: "outer")
          end
        end

        NoteDatabase.stored.should eq(["outer"])
        Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
      end
    end

    if CURRENT_ADAPTER == "pg"
      it "opens crystal-db's own for a connection whose variable has the driver's type" do
        NoteDatabase.prepare do
          connection = Grant::PG.connect_with_grant_driver(NoteDatabase.url)
          typeof(connection).should eq(Grant::PG::Connection)
          begin
            transaction = connection.begin_transaction
            transaction.should be_a(DB::TopLevelTransaction)
            transaction.rollback
            connection.transaction { NoteDatabase.write_raw(connection, "saved") }
          ensure
            connection.close
          end

          NoteDatabase.stored.should eq(["saved"])
        end
      end

      it "opens a Grant transaction on the connection of a schema tenant block" do
        NoteDatabase.prepare do
          NoteDatabase.with_tenant_schema do |schema|
            Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
              Note.with_connection do |raw|
                raw.transaction do |transaction|
                  transaction.should be_a(DriverTransaction)
                  Note.create!(body: "undone")
                  raise DB::Rollback.new
                end
                Note.list_of_rolled_back.should eq(["undone"])
                raw.transaction { Note.create!(body: "saved") }
                Note.all.map(&.body).should eq(["saved"])
              end
            end
          end

          NoteDatabase.stored.should be_empty
          Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
        end
      end

      it "opens crystal-db's own on a connection that a schema tenant block hides" do
        NoteDatabase.prepare do
          NoteDatabase.with_tenant_schema do |schema|
            Note.with_connection do |raw|
              Grant::SchemaTenant.with(schema, adapter: NoteDatabase.adapter) do
                raw.transaction { |transaction| transaction.should be_a(DB::TopLevelTransaction) }
              end
              NoteDatabase.should_take_new_work(raw)
            end
          end
        end
      end
    end
  end
end

describe Grant::Adapter::Base do
  describe "#with_connection" do
    it "keeps raw statements, saves and transactions of the block on one connection" do
      NoteDatabase.prepare do
        NoteDatabase.adapter.with_connection do |raw|
          NoteDatabase.adapter.pinned_connection?.should be(raw)
          raw.transaction { Note.create!(body: "saved") }
        end

        NoteDatabase.adapter.pinned_connection?.should be_nil
        NoteDatabase.stored.should eq(["saved"])
      end
    end

    context "at the boundary: one inside another" do
      it "yields the same connection, which stays pinned until the outer block ends" do
        NoteDatabase.prepare do
          NoteDatabase.adapter.with_connection do |raw|
            NoteDatabase.adapter.with_connection(&.should(be(raw)))
            NoteDatabase.adapter.pinned_connection?.should be(raw)
          end
          NoteDatabase.adapter.pinned_connection?.should be_nil
        end
      end
    end

    context "just past the boundary: a block that raises" do
      it "raises its error and unpins the connection" do
        NoteDatabase.prepare do
          expect_raises(IndexError, "the block failed") do
            NoteDatabase.adapter.with_connection { raise IndexError.new("the block failed") }
          end

          NoteDatabase.adapter.pinned_connection?.should be_nil
          NoteDatabase.number_of_held_connections.should eq(0)
        end
      end
    end
  end
end

describe Grant::Transaction do
  describe ".begin_manual" do
    it "opens a transaction on a connection of its own and gives it back at the end" do
      NoteDatabase.prepare do
        handle = Grant::Transaction.begin_manual(NoteDatabase.adapter, Grant::Transaction::Options.new)
        Note.create!(body: "saved")
        NoteDatabase.number_of_held_connections.should eq(1)
        handle.commit

        NoteDatabase.number_of_held_connections.should eq(0)
        NoteDatabase.stored.should eq(["saved"])
      end
    end

    context "at the boundary: a savepoint without an isolation level" do
      it "opens it in the transaction of a lent connection" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            raw.transaction do
              handle = Grant::Transaction.begin_manual(NoteDatabase.adapter, Grant::Transaction::Options.new)
              Note.create!(body: "undone")
              handle.rollback
              Note.create!(body: "saved")
            end

            NoteDatabase.stored.should eq(["saved"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end

    context "just past the boundary: a savepoint with an isolation level" do
      it "raises and leaves the transaction of the lent connection usable" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            raw.transaction do
              options = Grant::Transaction::Options.new(isolation: Grant::Transaction::IsolationLevel::Serializable)
              expect_raises(Grant::TransactionIsolationError, "Cannot set the isolation level of a nested transaction") do
                Grant::Transaction.begin_manual(NoteDatabase.adapter, options)
              end
              Note.create!(body: "saved")
            end

            NoteDatabase.stored.should eq(["saved"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    end
  end
end
