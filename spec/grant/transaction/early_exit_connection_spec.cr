require "../../spec_helper"
require "./early_exit_note"

# A connection goes back to its pool once. After `return` or `break` an error
# raised on the way out passes the block's methods a second time, when another
# fiber may already use the connection.

private class EarlyExitConnectionError < Exception
end

# The same database behind another adapter instance, for a transaction that sits
# between two transactions of `EarlyExitNote`.
private OTHER_DATABASE = "#{CURRENT_ADAPTER}_with_replica"

private def adapter : Grant::Adapter::Base
  EarlyExitNote.adapter
end

private def should_have_every_connection_back(idle_before : Int32) : Nil
  adapter.active_checkouts.should eq(0)
  adapter.pool_stat.busy.should eq(0)
  adapter.pool_stat.idle.should eq(idle_before)
end

{% for way, code in {value: ":left", return: "return :left", break: "break :left"} %}
  private def callback_{{ way.id }}(&callback : -> Nil) : Symbol?
    EarlyExitNote.transaction do
      EarlyExitNote.add("inside")
      EarlyExitNote.current_transaction.after_commit(&callback)
      {{ code.id }}
    end
  end

  private def transaction_ensure_{{ way.id }}(error : Exception?) : Symbol?
    begin
      EarlyExitNote.transaction do
        EarlyExitNote.add("inside")
        {{ code.id }}
      end
    ensure
      raise error if error
    end
  end

  private def checkout_ensure_{{ way.id }}(error : Exception?) : Symbol
    begin
      adapter.open_pool_connection do |_|
        {{ code.id }}
      end
    ensure
      raise error if error
    end
  end

  private def pin_ensure_{{ way.id }}(error : Exception?) : Symbol
    begin
      adapter.with_connection do |_|
        {{ code.id }}
      end
    ensure
      raise error if error
    end
  end

  private def lock_ensure_{{ way.id }}(key : String, error : Exception?) : Symbol
    begin
      Grant::AdvisoryLock.synchronize(adapter, key) do
        {{ code.id }}
      end
    ensure
      raise error if error
    end
  end

  {% if way != "break" %}
    # Leaves a transaction on another database, and the block in it that went back
    # to the transaction of `EarlyExitNote`. The other database's callback raises.
    private def other_database_{{ way.id }}(error : Exception) : Symbol?
      Grant.transaction(OTHER_DATABASE) do
        Grant::Transaction.current_handle.after_commit { raise error }
        EarlyExitNote.transaction do
          begin
            EarlyExitNote.add("inside")
            {{ code.id }}
          rescue EarlyExitConnectionError
            :rescued
          end
        end
        "a value of another type"
      end
      :ended
    end
  {% end %}
{% end %}

describe "The connection of a block left early" do
  {% for way in %w(value return break) %}
    it "goes back once when an after_commit callback raises, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        EarlyExitNote.count
        idle = adapter.pool_stat.idle
        error = EarlyExitConnectionError.new("callback")
        raised = expect_raises(EarlyExitConnectionError) { callback_{{ way.id }} { raise error } }
        raised.should be(error)
        should_have_every_connection_back(idle)
        EarlyExitDatabase.stored.should eq(["inside"])
        EarlyExitDatabase.should_be_settled
      end
    end

    {% for block in %w(transaction checkout pin) %}
      it "goes back once when an ensure around the {{ block.id }} block raises, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          EarlyExitNote.count
          idle = adapter.pool_stat.idle
          error = EarlyExitConnectionError.new("ensure")
          raised = expect_raises(EarlyExitConnectionError) { {{ block.id }}_ensure_{{ way.id }}(error) }
          raised.should be(error)
          adapter.pinned_connection?.should be_nil
          should_have_every_connection_back(idle)
          EarlyExitDatabase.should_be_settled
        end
      end

      # Inside the block an IO::Error means a lost connection. This one is the
      # caller's own, raised after the connection went back.
      it "leaves an IO::Error from an ensure around the {{ block.id }} block as it is, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          error = IO::Error.new("the caller's file")
          raised = expect_raises(IO::Error) { {{ block.id }}_ensure_{{ way.id }}(error) }
          raised.should be(error)
          adapter.active_checkouts.should eq(0)
        end
      end
    {% end %}

    it "leaves an IO::Error from an after_commit callback as it is, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        error = IO::Error.new("mail server")
        expect_raises(IO::Error) { callback_{{ way.id }} { raise error } }.should be(error)
        EarlyExitDatabase.stored.should eq(["inside"])
      end
    end

    it "serves one fiber at a time while a callback waits and then raises, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        callback_waits = Channel(Nil).new
        callback_may_raise = Channel(Nil).new
        first_done = Channel(Exception?).new
        second_is_open = Channel(Nil).new
        second_may_end = Channel(Nil).new
        second_done = Channel(Exception?).new

        # Leaves early; its connection is back in the pool when the callback runs.
        spawn do
          callback_{{ way.id }} do
            callback_waits.send(nil)
            callback_may_raise.receive
            raise EarlyExitConnectionError.new("callback")
          end
          first_done.send(nil)
        rescue error
          first_done.send(error)
        end
        callback_waits.receive

        # Takes that connection, and rolls back at the end.
        spawn do
          EarlyExitNote.transaction do
            EarlyExitNote.count
            second_is_open.send(nil)
            second_may_end.receive
            raise Grant::Transaction::Rollback.new if EarlyExitNote.transaction_open?
          end
          second_done.send(nil)
        rescue error
          second_done.send(error)
        end
        second_is_open.receive

        callback_may_raise.send(nil)
        first_done.receive.should be_a(EarlyExitConnectionError)
        adapter.active_checkouts.should eq(1)

        # One statement of a third fiber, outside any transaction.
        Grant.connection("early_exit").execute("INSERT INTO early_exit_notes (body) VALUES ('fiber 3')")
        second_may_end.send(nil)
        second_done.receive.should be_nil

        EarlyExitDatabase.stored.should eq(["inside", "fiber 3"])
        adapter.active_checkouts.should eq(0)
        EarlyExitDatabase.should_be_settled
      end
    end

    it "keeps an outer advisory lock when the inner one is left with an error, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        key = "early exit #{Random::Secure.hex(4)}"
        others_get_it = Channel(Bool).new
        Grant::AdvisoryLock.synchronize(adapter, key) do
          expect_raises(EarlyExitConnectionError) { lock_ensure_{{ way.id }}(key, EarlyExitConnectionError.new("ensure")) }
          spawn do
            others_get_it.send(adapter.with_connection { |connection| adapter.try_advisory_lock(connection, key) })
          end
          others_get_it.receive.should be_false
          nil
        end
        adapter.active_checkouts.should eq(0)
      end
    end

    {% if way != "break" %}
      it "keeps the outer transaction open when another database's callback raises, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          EarlyExitNote.transaction do
            begin
              other_database_{{ way.id }}(EarlyExitConnectionError.new("callback"))
            rescue EarlyExitConnectionError
            end
            EarlyExitNote.transaction_open?.should be_true
            EarlyExitNote.add("outer")
            EarlyExitDatabase.stored.should be_empty
            raise Grant::Transaction::Rollback.new if EarlyExitNote.transaction_open?
          end
          EarlyExitDatabase.stored.should be_empty
          EarlyExitDatabase.should_be_settled
        end
      end
    {% end %}
  {% end %}
end

{% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
  private def rebuild_ensure(& : ->) : Symbol
    begin
      Grant::Schema::AdapterStatements.new(adapter).transaction(rebuilds: true) do |_|
        return :left
      end
    ensure
      yield
    end
    :not_left
  end

  describe "A SQLite table rebuild left early" do
    it "sets foreign keys on its own connection only, once" do
      EarlyExitDatabase.prepare do
        adapter.open(&.exec("PRAGMA foreign_keys = ON"))
        expect_raises(EarlyExitConnectionError) do
          rebuild_ensure do
            # The connection is free again; its next user switches the checks off.
            adapter.open(&.exec("PRAGMA foreign_keys = OFF"))
            raise EarlyExitConnectionError.new("ensure")
          end
        end
        adapter.open(&.scalar("PRAGMA foreign_keys")).should eq(0)
        adapter.active_checkouts.should eq(0)
      end
    end
  end
{% end %}

{% if (env("CURRENT_ADAPTER") || "sqlite") == "pg" %}
  private FIRST_TENANT  = "grant_early_exit_first"
  private SECOND_TENANT = "grant_early_exit_second"

  private def with_two_tenants(& : ->) : Nil
    EarlyExitDatabase.prepare do
      begin
        [FIRST_TENANT, SECOND_TENANT].each do |schema|
          Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true)
          Grant::SchemaTenant.create_schema(schema, adapter: adapter)
          Grant::SchemaTenant.create_tables(schema, EarlyExitNote)
        end
        yield
      ensure
        Grant::Transaction.clear_fiber_stack
        adapter.database.close
        EarlyExitDatabase.with_second_connection do |database|
          [FIRST_TENANT, SECOND_TENANT].each { |schema| database.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE") }
        end
      end
    end
  end

  # Crystal runs this ensure again for the error it raises, so the block runs
  # the first time only.
  private def tenant_ensure(& : ->) : Symbol
    yielded = false
    begin
      Grant::SchemaTenant.with(FIRST_TENANT, adapter: adapter) do
        EarlyExitNote.add("first tenant")
        return :left
      end
    ensure
      unless yielded
        yielded = true
        yield
      end
    end
  end

  private def tenant_with_lost_reset(rescued : Array(Exception)) : Symbol
    Grant::SchemaTenant.with(FIRST_TENANT, adapter: adapter) do
      begin
        Grant::SchemaTenant.current_connection?(adapter).try(&.close)
        return :left
      rescue error
        rescued << error
        :rescued
      end
    end
  end

  describe "A schema tenant block left early" do
    it "resets the search path once, so the next tenant on the connection keeps its own" do
      with_two_tenants do
        second_is_open = Channel(Nil).new
        second_may_write = Channel(Nil).new
        second_done = Channel(Exception?).new
        expect_raises(EarlyExitConnectionError) do
          tenant_ensure do
            spawn do
              Grant::SchemaTenant.with(SECOND_TENANT, adapter: adapter) do
                second_is_open.send(nil)
                second_may_write.receive
                EarlyExitNote.add("second tenant")
              end
              second_done.send(nil)
            rescue error
              second_done.send(error)
            end
            second_is_open.receive
            raise EarlyExitConnectionError.new("ensure")
          end
        end
        second_may_write.send(nil)
        second_done.receive.should be_nil

        EarlyExitDatabase.stored("#{FIRST_TENANT}.early_exit_notes").should eq(["first tenant"])
        EarlyExitDatabase.stored("#{SECOND_TENANT}.early_exit_notes").should eq(["second tenant"])
        EarlyExitDatabase.stored.should be_empty
        adapter.active_checkouts.should eq(0)
      end
    end

    it "hands a failed reset to the caller, also when the block rescues it" do
      with_two_tenants do
        rescued = [] of Exception
        raised = expect_raises(Grant::SchemaTenantResetError) { tenant_with_lost_reset(rescued) }
        rescued.size.should eq(1)
        raised.should be(rescued.first)
        Grant::SchemaTenant.active?.should be_false
        adapter.active_checkouts.should eq(0)
      end
    end
  end
{% end %}
