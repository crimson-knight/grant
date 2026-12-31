require "../../spec_helper"
require "./deadlock_rescue_note"
require "./sql_recorder"

private alias ConflictNote = DeadlockRescueNote
private alias Start = Grant::Bulk::TransactionStart

private RAW_OPEN   = "A crystal-db transaction is already open on this connection. Use Model.transaction for the whole block."
private GRANT_OPEN = "A Grant transaction is already open on this connection. Use Model.transaction for the whole block."

# Check the rolled-back work and the next borrower before passing the original
# error to the caller. Catch it outside the checkout to include pool cleanup.
private def check_conflict(message : String, expected_callbacks : Array(String), & : DB::Connection ->) : Nil
  EarlyExitDatabase.prepare do
    callbacks = ConflictNote.list_of_callbacks
    callbacks.clear
    # Server pools can rotate idle connections. Give the next borrower just
    # this one, and check its identity in case the pool discarded it.
    Grant::ConnectionRegistry.establish_connection(database: "early_exit", adapter: EarlyExitDatabase::ADAPTER_CLASS,
      url: EarlyExitDatabase.url, role: :primary, pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
    first_id = 0_u64
    conflict = nil
    statements = TransactionSqlRecorder.record do
      ConflictNote.with_connection do |raw|
        first_id = raw.object_id
        yield raw
      end
    rescue error : Grant::TransactionConflictError
      conflict = error
    end
    EarlyExitDatabase.stored.should be_empty
    callbacks.should eq(expected_callbacks)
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
    if failure = conflict
      failure.message.should eq(message)
      raise failure
    end
  end
end

describe Grant::Bulk::TransactionStart do
  describe "#conflicts_with?" do
    it "refuses exactly the other manager across all 35 starts and endings" do
      # Expected conflicts in request order. Settlement asks for no new owner.
      requests = {
        {:save, Start::Model}, {:block, Start::Model}, {:manual, Start::Model},
        {:raw_block, Start::Driver}, {:raw_manual, Start::Driver},
        {:commit, Start::None}, {:rollback, Start::None},
      }
      holders = {
        {:free, false, false, {false, false, false, false, false, false, false}},
        {:driver, true, false, {true, true, true, false, false, false, false}},
        {:deferred, false, true, {false, false, false, true, true, false, false}},
        {:open, false, true, {false, false, false, true, true, false, false}},
        {:savepoint, false, true, {false, false, false, true, true, false, false}},
      }
      steps = 0_u8
      before = GC.stats.total_bytes
      holders.each do |holder, driver_open, grant_open, expected|
        index = 0_u8
        requests.each do |request, start|
          fail "Transaction walk exceeded 35 cases" if steps >= 35_u8
          actual = start.conflicts_with?(driver_open, grant_open)
          {holder, request, actual}.should eq({holder, request, expected[index]})
          index += 1_u8
          steps += 1_u8
        end
      end
      steps.should eq(35_u8)
      (GC.stats.total_bytes - before).should be < 65_536_u64
    end

    context "at the boundary of one owner" do
      it "leaves same-manager nesting to the current owner" do
        Start::Model.conflicts_with?(false, true).should be_false
        Start::Driver.conflicts_with?(true, false).should be_false
      end
    end

    context "just past the boundary of one owner" do
      it "refuses a second manager before a Grant block can run" do
        expect_raises(Grant::TransactionConflictError, RAW_OPEN) do
          check_conflict(RAW_OPEN, [] of String) do |raw|
            raw.transaction { ConflictNote.transaction { fail "entered the Grant block" } }
          end
        end
      end

      it "refuses both starts when both flags are set" do
        Start::Model.conflicts_with?(true, true).should be_true
        Start::Driver.conflicts_with?(true, true).should be_true
      end
    end
  end
end

describe DB::Connection do
  describe "#grant_check_transaction!" do
    it "allows either manager on a free connection" do
      EarlyExitDatabase.prepare do
        ConflictNote.with_connection do |raw|
          raw.grant_check_transaction!(:driver)
          raw.grant_check_transaction!(:model)
        end
        ConflictNote.adapter.active_checkouts.should eq(0_u8)
      end
    end

    context "at the boundary of the driver's own transaction" do
      it "preserves crystal-db's own second start error" do
        EarlyExitDatabase.prepare do
          ConflictNote.with_connection do |raw|
            raw.transaction do
              expect_raises(DB::Error, "There is an existing transaction in this connection") { raw.begin_transaction }
            end
            raw.transaction { :ok }.should eq(:ok)
          end
        end
      end
    end

    context "just past the boundary of a raw transaction" do
      it "refuses even a Grant block that would defer all SQL" do
        expect_raises(Grant::TransactionConflictError, RAW_OPEN) do
          check_conflict(RAW_OPEN, [] of String) do |raw|
            raw.transaction do
              ConflictNote.transaction(Grant::Transaction::Options.new(lazy_begin: true)) { :unused }
            end
          end
        end
      end
    end
  end

  describe "#begin_transaction" do
    it "keeps a save and both raw writes out of a failed raw block" do
      expect_raises(Grant::TransactionConflictError, RAW_OPEN) do
        check_conflict(RAW_OPEN, [] of String) do |raw|
          raw.transaction do
            raw.exec("INSERT INTO early_exit_notes (body) VALUES ('before')")
            ConflictNote.create!(body: "saved")
            raw.exec("INSERT INTO early_exit_notes (body) VALUES ('after')")
            raise "stop"
          end
        end
      end
    end

    it "refuses a save before DB::Rollback" do
      expect_raises(Grant::TransactionConflictError, RAW_OPEN) do
        check_conflict(RAW_OPEN, [] of String) do |raw|
          raw.transaction do
            ConflictNote.create!(body: "one")
            raise DB::Rollback.new
          end
        end
      end
    end

    it "refuses a Grant block inside a raw handle" do
      expect_raises(Grant::TransactionConflictError, RAW_OPEN) do
        check_conflict(RAW_OPEN, [] of String) do |raw|
          handle = raw.begin_transaction
          begin
            ConflictNote.transaction { ConflictNote.create!(body: "inside") }
          ensure
            handle.rollback
          end
        end
      end
    end

    it "refuses a manual Grant start inside a raw block" do
      expect_raises(Grant::TransactionConflictError, RAW_OPEN) do
        check_conflict(RAW_OPEN, [] of String) do |raw|
          raw.transaction { ConflictNote.connection.begin_transaction.rollback }
        end
      end
    end

    context "just past the boundary of one transaction manager" do
      it "refuses a raw block before it can commit the outer save" do
        expect_raises(Grant::TransactionConflictError, GRANT_OPEN) do
          check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
            ConflictNote.transaction do
              ConflictNote.create!(body: "outer")
              raw.transaction { raw.exec("INSERT INTO early_exit_notes (body) VALUES ('inner')") }
              raise "stop"
            end
          end
        end
      end

      it "refuses a raw rollback inside a Grant block" do
        expect_raises(Grant::TransactionConflictError, GRANT_OPEN) do
          check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
            ConflictNote.transaction do
              ConflictNote.create!(body: "outer")
              raw.transaction { raise DB::Rollback.new }
            end
          end
        end
      end

      it "protects a deferred Grant block before its first statement" do
        expect_raises(Grant::TransactionConflictError, GRANT_OPEN) do
          check_conflict(GRANT_OPEN, [] of String) do |raw|
            ConflictNote.transaction(Grant::Transaction::Options.new(lazy_begin: true)) do
              raw.begin_transaction.rollback
            end
          end
        end
      end

      it "protects a manual Grant transaction from a raw block" do
        expect_raises(Grant::TransactionConflictError, GRANT_OPEN) do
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
      end

      it "protects a Grant savepoint from a raw handle" do
        expect_raises(Grant::TransactionConflictError, GRANT_OPEN) do
          check_conflict(GRANT_OPEN, ["rollback outer"]) do |raw|
            ConflictNote.transaction do
              ConflictNote.create!(body: "outer")
              ConflictNote.transaction(requires_new: true) { raw.begin_transaction.rollback }
            end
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

      it "keeps the reservation through the first statement and savepoint release" do
        EarlyExitDatabase.prepare do
          ConflictNote.list_of_callbacks.clear
          ConflictNote.with_connection do |raw|
            raw.grant_transaction_reserved?.should be_false
            ConflictNote.transaction(Grant::Transaction::Options.new(lazy_begin: true)) do
              raw.grant_transaction_reserved?.should be_true
              raw.grant_in_transaction?.should be_false
              ConflictNote.create!(body: "first")
              raw.grant_in_transaction?.should be_true
              ConflictNote.transaction(requires_new: true) { raw.grant_transaction_reserved?.should be_true }
              raw.grant_transaction_reserved?.should be_true
              ConflictNote.list_of_callbacks.should be_empty
            end
            raw.grant_transaction_reserved?.should be_false
            raw.grant_in_transaction?.should be_false
            raw.transaction { :ok }.should eq(:ok)
          end
          EarlyExitDatabase.stored.should eq(["first"])
          ConflictNote.list_of_callbacks.should eq(["commit first"])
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
