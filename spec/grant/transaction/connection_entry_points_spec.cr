require "../../spec_helper"
require "./early_exit_note"

# The methods besides `transaction` that hold one connection for a block and put
# it back in order at the end: each with an early exit, at its last allowed use
# and one step past it.
private def adapter : Grant::Adapter::Base
  EarlyExitNote.adapter
end

private def leave_lock_early(key : String) : Symbol
  Grant::AdvisoryLock.synchronize(adapter, key) do
    EarlyExitNote.add("inside")
    return :left
  end
end

describe Grant::AdvisoryLock do
  describe ".synchronize" do
    it "lets go of the lock and the connection when the block returns early" do
      EarlyExitDatabase.prepare do
        key = "entry point #{Random::Secure.hex(4)}"
        leave_lock_early(key).should eq(:left)
        adapter.active_checkouts.should eq(0)
        EarlyExitDatabase.stored.should eq(["inside"])

        # Another session gets the key at once.
        Grant::AdvisoryLock.synchronize(adapter, key, Time::Span.zero) { :taken }.should eq(:taken)
      end
    end

    context "at the boundary: a timeout of zero for a free key" do
      it "takes the lock with its one attempt" do
        EarlyExitDatabase.prepare do
          key = "entry point #{Random::Secure.hex(4)}"
          Grant::AdvisoryLock.synchronize(adapter, key, Time::Span.zero) { :taken }.should eq(:taken)
          adapter.active_checkouts.should eq(0)
        end
      end
    end

    context "just past the boundary: a timeout of zero for a key someone holds" do
      it "raises without running the block" do
        EarlyExitDatabase.prepare do
          key = "entry point #{Random::Secure.hex(4)}"
          refused = Channel(Exception?).new
          entered = false
          Grant::AdvisoryLock.synchronize(adapter, key) do
            spawn do
              Grant::AdvisoryLock.synchronize(adapter, key, Time::Span.zero) { entered = true }
              refused.send(nil)
            rescue error
              refused.send(error)
            end
            expect_raises(Grant::AdvisoryLockTimeout) { refused.receive.try { |error| raise error } }
          end
          entered.should be_false
          adapter.active_checkouts.should eq(0)
        end
      end
    end
  end
end

private def leave_schema_change_early : Symbol
  Grant::Schema::AdapterStatements.new(adapter).transaction(rebuilds: true) do |_|
    EarlyExitNote.add("inside")
    return :left
  end
  :not_left
end

if CURRENT_ADAPTER != "mysql"
  describe Grant::Schema::AdapterStatements do
    describe "#transaction" do
      it "commits once when the block returns early" do
        EarlyExitDatabase.prepare do
          leave_schema_change_early.should eq(:left)
          adapter.active_checkouts.should eq(0)
          EarlyExitDatabase.stored.should eq(["inside"])
          EarlyExitDatabase.should_be_settled
        end
      end

      context "at the boundary: a last statement that the database accepts" do
        it "stores everything before it" do
          EarlyExitDatabase.prepare do
            Grant::Schema::AdapterStatements.new(adapter).transaction(rebuilds: true) do |_|
              EarlyExitNote.add("first")
              adapter.open(&.exec("INSERT INTO early_exit_notes (body) VALUES ('last')"))
            end
            EarlyExitDatabase.stored.should eq(["first", "last"])
          end
        end
      end

      context "just past the boundary: a last statement that the database refuses" do
        it "raises and stores nothing" do
          EarlyExitDatabase.prepare do
            expect_raises(Grant::StatementInvalid) do
              Grant::Schema::AdapterStatements.new(adapter).transaction(rebuilds: true) do |_|
                EarlyExitNote.add("first")
                adapter.open(&.exec("INSERT INTO early_exit_missing (body) VALUES ('last')"))
              end
            end
            EarlyExitDatabase.stored.should be_empty
            adapter.active_checkouts.should eq(0)
            EarlyExitDatabase.should_be_settled
          end
        end
      end
    end
  end
end

# PostgreSQL keeps 63 bytes of a name.
private LONGEST_SCHEMA = "grant_early_exit_".ljust(63, 'a')

private def leave_tenant_early : Symbol
  Grant::SchemaTenant.with(LONGEST_SCHEMA, adapter: adapter) do
    return :left
  end
end

private def with_longest_schema(& : ->) : Nil
  EarlyExitDatabase.prepare do
    begin
      Grant::SchemaTenant.create_schema(LONGEST_SCHEMA, adapter: adapter)
      yield
    ensure
      Grant::SchemaTenant.drop_schema(LONGEST_SCHEMA, adapter: adapter, cascade: true)
    end
  end
end

private def search_path : String
  adapter.open(&.query_one("SHOW search_path", as: String))
end

if CURRENT_ADAPTER == "pg"
  describe Grant::SchemaTenant do
    describe ".with" do
      it "puts the search path back when the block returns early" do
        with_longest_schema do
          before = search_path
          leave_tenant_early.should eq(:left)
          search_path.should eq(before)
          Grant::SchemaTenant.active?.should be_false
          adapter.active_checkouts.should eq(0)
        end
      end

      context "at the boundary: a schema name of 63 bytes" do
        it "runs the block in that schema" do
          with_longest_schema do
            Grant::SchemaTenant.with(LONGEST_SCHEMA, adapter: adapter) { search_path }.should contain(LONGEST_SCHEMA)
          end
        end
      end

      context "just past the boundary: a schema name of 64 bytes" do
        it "raises before a connection is taken" do
          EarlyExitDatabase.prepare do
            entered = false
            expect_raises(Grant::InvalidSchemaNameError) do
              Grant::SchemaTenant.with(LONGEST_SCHEMA + "a", adapter: adapter) { entered = true }
            end
            entered.should be_false
            adapter.active_checkouts.should eq(0)
          end
        end
      end
    end
  end
end
