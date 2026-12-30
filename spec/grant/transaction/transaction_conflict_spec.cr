require "../../spec_helper"
require "./deadlock_rescue_note"
require "./sql_recorder"

private alias ConflictNote = DeadlockRescueNote

private RAW_OPEN   = "Grant::TransactionConflictError: A crystal-db transaction is already open on this connection. Use Model.transaction for the whole block."
private GRANT_OPEN = "Grant::TransactionConflictError: A Grant transaction is already open on this connection. Use Model.transaction for the whole block."

# Collect all three observations before asserting so a failure also shows the
# independently visible rows and callbacks, even when the driver raised.
private def check_conflict(message : String, expected_callbacks : Array(String), & : DB::Connection ->) : Nil
  EarlyExitDatabase.prepare do
    callbacks = ConflictNote.list_of_callbacks
    callbacks.clear
    # Server pools can rotate idle connections. Give the next borrower just
    # this one, and check its identity in case the pool discarded it.
    Grant::ConnectionRegistry.establish_connection(database: "early_exit", adapter: EarlyExitDatabase::ADAPTER_CLASS,
      url: EarlyExitDatabase.url, role: :primary, pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
    first_id = 0_u64
    answer = "returned"
    statements = TransactionSqlRecorder.record do
      ConflictNote.with_connection do |raw|
        first_id = raw.object_id
        yield raw
      end
    rescue error
      answer = "#{error.class}: #{error.message}"
    end
    {answer, EarlyExitDatabase.stored, callbacks.dup}.should eq({message, [] of String, expected_callbacks})
    if message == RAW_OPEN
      statements.should be_empty
    end
    ConflictNote.transaction_open?.should be_false
    ConflictNote.adapter.active_checkouts.should eq(0_u8)
    ConflictNote.with_connection do |next_raw|
      next_raw.object_id.should eq(first_id)
      next_raw.transaction { :ok }.should eq(:ok)
      ConflictNote.create!(body: "next")
    end
    EarlyExitDatabase.stored.should eq(["next"])
    callbacks.should eq(expected_callbacks + ["commit next"])
  end
end

describe DB::Connection do
  describe "#begin_transaction" do
    it "keeps a save and both raw writes out of a failed raw block" do
      check_conflict(RAW_OPEN, [] of String) do |raw|
        raw.transaction do
          raw.exec("INSERT INTO early_exit_notes (body) VALUES ('before')")
          ConflictNote.create!(body: "saved")
          raw.exec("INSERT INTO early_exit_notes (body) VALUES ('after')")
          raise "stop"
        end
      end
    end

    it "refuses a save before DB::Rollback" do
      check_conflict(RAW_OPEN, [] of String) do |raw|
        raw.transaction do
          ConflictNote.create!(body: "one")
          raise DB::Rollback.new
        end
      end
    end

    it "refuses a Grant block inside a raw handle" do
      check_conflict(RAW_OPEN, [] of String) do |raw|
        handle = raw.begin_transaction
        begin
          ConflictNote.transaction { ConflictNote.create!(body: "inside") }
        ensure
          handle.rollback
        end
      end
    end

    it "refuses a manual Grant start inside a raw block" do
      check_conflict(RAW_OPEN, [] of String) do |raw|
        raw.transaction { ConflictNote.connection.begin_transaction.rollback }
      end
    end

    context "just past the boundary of one transaction manager" do
      it "refuses a raw block before it can commit the outer save" do
        check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
          ConflictNote.transaction do
            ConflictNote.create!(body: "outer")
            raw.transaction { raw.exec("INSERT INTO early_exit_notes (body) VALUES ('inner')") }
            raise "stop"
          end
        end
      end

      it "refuses a raw rollback inside a Grant block" do
        check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
          ConflictNote.transaction do
            ConflictNote.create!(body: "outer")
            raw.transaction { raise DB::Rollback.new }
          end
        end
      end

      it "protects a deferred Grant block before its first statement" do
        check_conflict(GRANT_OPEN, [] of String) do |raw|
          ConflictNote.transaction(Grant::Transaction::Options.new(lazy_begin: true)) do
            raw.begin_transaction.rollback
          end
        end
      end

      it "protects a manual Grant transaction from a raw block" do
        check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
          handle = ConflictNote.connection.begin_transaction
          begin
            ConflictNote.create!(body: "outer")
            raw.transaction { :inside }
          ensure
            handle.rollback
          end
        end
      end

      it "protects a Grant savepoint from a raw handle" do
        check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
          ConflictNote.transaction do
            ConflictNote.create!(body: "outer")
            ConflictNote.transaction(requires_new: true) { raw.begin_transaction.rollback }
          end
        end
      end
    end

    context "at the boundary of one manager per connection" do
      it "allows a savepoint and releases the connection after commit" do
        EarlyExitDatabase.prepare do
          ConflictNote.list_of_callbacks.clear
          ConflictNote.with_connection do |raw|
            ConflictNote.transaction do
              ConflictNote.create!(body: "outer")
              ConflictNote.transaction(requires_new: true) do
                ConflictNote.create!(body: "inner")
                raise Grant::Transaction::Rollback.new
              end
            end
            raw.transaction { :ok }.should eq(:ok)
          end
          EarlyExitDatabase.stored.should eq(["outer"])
          ConflictNote.list_of_callbacks.should eq(["rollback inner", "commit outer"])
        end
      end

      it "releases an unused deferred transaction on the same connection" do
        EarlyExitDatabase.prepare do
          ConflictNote.with_connection do |raw|
            statements = TransactionSqlRecorder.record do
              ConflictNote.transaction(Grant::Transaction::Options.new(lazy_begin: true)) { :unused }
            end
            statements.should be_empty
            raw.transaction { :ok }.should eq(:ok)
          end
          EarlyExitDatabase.stored.should be_empty
        end
      end

      it "allows a Grant save on another connection" do
        EarlyExitDatabase.prepare do
          ConflictNote.list_of_callbacks.clear
          ConflictNote.adapter.database.using_connection do |raw|
            raw.transaction do
              ConflictNote.transaction do
                EarlyExitDatabase.open_connection.same?(raw).should be_false
                ConflictNote.create!(body: "separate")
              end
              raise DB::Rollback.new
            end
          end
          EarlyExitDatabase.stored.should eq(["separate"])
          ConflictNote.list_of_callbacks.should eq(["commit separate"])
        end
      end
    end
  end
end
