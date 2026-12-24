require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# The methods that run a caller's block inside a transaction of their own.

private def both_levels_with_return : Symbol?
  EarlyExitNote.transaction do
    EarlyExitNote.add("outer")
    EarlyExitNote.transaction(requires_new: true) do
      EarlyExitNote.add("inner")
      return :left
    end
  end
  :not_left
end

private def lock_with_return(note : EarlyExitNote, requires_new : Bool) : Symbol
  note.with_lock(requires_new: requires_new) do |locked|
    locked.update(body: "locked")
    return :left
  end
end

private def lock_with_break(note : EarlyExitNote) : Symbol
  note.with_lock do |locked|
    locked.update(body: "locked")
    break :left
  end
end

private def pinned_with_return : Symbol
  EarlyExitNote.adapter.with_connection do |_|
    EarlyExitNote.transaction do
      EarlyExitNote.add("pinned")
      return :left
    end
    :not_left
  end
end

private def readonly_with_return : Symbol?
  EarlyExitNote.transaction(readonly: true) do
    EarlyExitNote.count
    return :left
  end
end

private def savepoint_with_return : Symbol?
  Grant.connection("early_exit").savepoint("mark") do
    EarlyExitNote.add("inside")
    return :left
  end
end

private def second_record_with_return : Symbol
  EarlyExitNote.create([{body: "first"}, {body: "second"}]) do |note|
    return :left if note.body == "second"
  end
  :not_left
end

private def seed_with_return : Symbol
  Grant::Seeds.load_once("early exit", EarlyExitNote.adapter) do
    EarlyExitNote.add("seed")
    return :left
  end
  :not_left
end

private def rebuild_with_return : Symbol
  Grant::Schema::AdapterStatements.new(EarlyExitNote.adapter).transaction(rebuilds: true) do |statements|
    statements.execute("INSERT INTO early_exit_notes (body) VALUES ('rebuilt')")
    return :left
  end
  :not_left
end

describe "Leaving a block that runs in a transaction" do
  it "ends both levels when return leaves a savepoint and its outer block" do
    EarlyExitDatabase.prepare do
      statements = TransactionSqlRecorder.record { both_levels_with_return.should eq(:left) }
      statements.last(2).should eq(["RELEASE SAVEPOINT sp_2", "COMMIT"])
      EarlyExitDatabase.stored.should eq(["outer", "inner"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "commits with_lock and frees the row" do
    EarlyExitDatabase.prepare do
      note = EarlyExitNote.create!(body: "free")
      lock_with_return(note, requires_new: false).should eq(:left)
      EarlyExitDatabase.stored.should eq(["locked"])
      # Waits for the row if its lock is still held.
      EarlyExitDatabase.with_second_connection(&.exec("UPDATE early_exit_notes SET body = 'second'"))
      lock_with_break(note.reload).should eq(:left)
      EarlyExitDatabase.stored.should eq(["locked"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "releases the savepoint of with_lock(requires_new: true)" do
    EarlyExitDatabase.prepare do
      note = EarlyExitNote.create!(body: "free")
      EarlyExitNote.transaction do
        lock_with_return(note, requires_new: true).should eq(:left)
        EarlyExitNote.transaction_open?.should be_true
        EarlyExitDatabase.stored.should eq(["free"])
      end
      EarlyExitDatabase.stored.should eq(["locked"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "commits on a pinned connection and unpins it" do
    EarlyExitDatabase.prepare do
      pinned_with_return.should eq(:left)
      EarlyExitNote.adapter.pinned_connection?.should be_nil
      EarlyExitDatabase.stored.should eq(["pinned"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "ends a read-only transaction, so the next save can write" do
    EarlyExitDatabase.prepare do
      statements = TransactionSqlRecorder.record { readonly_with_return.should eq(:left) }
      statements.count("COMMIT").should eq(1)
      EarlyExitDatabase.should_be_settled
    end
  end

  it "releases a named savepoint" do
    EarlyExitDatabase.prepare do
      statements = TransactionSqlRecorder.record do
        EarlyExitNote.transaction { savepoint_with_return.should eq(:left) }
      end
      statements.count("RELEASE SAVEPOINT mark").should eq(1)
      EarlyExitDatabase.stored.should eq(["inside"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "keeps the records create(list) saved before the block was left" do
    EarlyExitDatabase.prepare do
      second_record_with_return.should eq(:left)
      EarlyExitDatabase.stored.should eq(["first"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "records a seed whose block was left with return" do
    EarlyExitDatabase.prepare do
      begin
        seed_with_return.should eq(:left)
        EarlyExitDatabase.stored.should eq(["seed"])
        Grant::Seeds.applied?("early exit", EarlyExitNote.adapter).should be_true
        EarlyExitDatabase.should_be_settled
      ensure
        Grant::Transaction.clear_fiber_stack
        EarlyExitNote.adapter.database.close
        Grant::Seeds.forget("early exit", EarlyExitNote.adapter)
      end
    end
  end

  if CURRENT_ADAPTER == "sqlite"
    it "commits a SQLite table rebuild and turns foreign keys on again" do
      EarlyExitDatabase.prepare do
        EarlyExitNote.adapter.open(&.exec("PRAGMA foreign_keys = ON"))
        rebuild_with_return.should eq(:left)
        EarlyExitNote.adapter.open(&.scalar("PRAGMA foreign_keys")).should eq(1)
        EarlyExitDatabase.stored.should eq(["rebuilt"])
        EarlyExitDatabase.should_be_settled
      end
    end
  end
end

{% if (env("CURRENT_ADAPTER") || "sqlite") == "pg" %}
  private EARLY_EXIT_SCHEMA = "grant_early_exit_tenant"

  private def tenant_transaction_with_return : Symbol?
    Grant::SchemaTenant.with(EARLY_EXIT_SCHEMA, adapter: EarlyExitNote.adapter) do
      EarlyExitNote.transaction do
        EarlyExitNote.add("tenant")
        return :left
      end
    end
  end

  private def tenant_transaction_with_break : Symbol?
    Grant::SchemaTenant.with(EARLY_EXIT_SCHEMA, adapter: EarlyExitNote.adapter) do
      result = EarlyExitNote.transaction do
        EarlyExitNote.add("tenant")
        break :left
      end
      # Still in the tenant, on its connection, outside a transaction.
      EarlyExitNote.transaction_open?.should be_false
      EarlyExitDatabase.stored("#{EARLY_EXIT_SCHEMA}.early_exit_notes").should eq(["tenant"])
      EarlyExitNote.count.should eq(1)
      result
    end
  end

  private def transaction_tenant_with_return : Symbol?
    EarlyExitNote.transaction do
      Grant::SchemaTenant.with(EARLY_EXIT_SCHEMA, adapter: EarlyExitNote.adapter) do
        EarlyExitNote.add("tenant")
        return :left
      end
    end
  end

  describe "Leaving a transaction block with a schema tenant" do
    {% for way in %w(tenant_transaction_with_return tenant_transaction_with_break transaction_tenant_with_return) %}
      it "commits in the tenant's schema and resets the search path: {{ way.id }}" do
        EarlyExitDatabase.prepare do
          adapter = EarlyExitNote.adapter
          Grant::SchemaTenant.drop_schema(EARLY_EXIT_SCHEMA, adapter: adapter, cascade: true)
          Grant::SchemaTenant.create_schema(EARLY_EXIT_SCHEMA, adapter: adapter)
          begin
            Grant::SchemaTenant.create_tables(EARLY_EXIT_SCHEMA, EarlyExitNote)
            {{ way.id }}.should eq(:left)
            Grant::SchemaTenant.active?.should be_false
            EarlyExitDatabase.stored("#{EARLY_EXIT_SCHEMA}.early_exit_notes").should eq(["tenant"])
            EarlyExitDatabase.stored.should be_empty
            EarlyExitDatabase.should_be_settled
          ensure
            Grant::Transaction.clear_fiber_stack
            adapter.database.close
            EarlyExitDatabase.with_second_connection(&.exec("DROP SCHEMA IF EXISTS #{EARLY_EXIT_SCHEMA} CASCADE"))
          end
        end
      end
    {% end %}
  end
{% end %}

{% for way in %w(value return break) %}
  private def migration_lock_with_{{ way.id }}(context : Grant::Schema::MigrationContext) : Symbol
    context.with_migration_lock do
      EarlyExitNote.add("migrated")
      {{ way == "value" ? ":left".id : "#{way.id} :left".id }}
    end
  end
{% end %}

# Takes the lock once more without waiting, on another fiber and on a
# connection that did not hold it: PostgreSQL and MySQL give a lock to the
# session that has it a second time.
private def should_be_free(tenant : String?) : Nil
  adapter = EarlyExitNote.adapter
  answer = Channel(Exception | Symbol).new
  adapter.with_connection do |_|
    spawn do
      context = Grant::Schema::MigrationContext.new(adapter, lock_timeout: Time::Span.zero, verbose: false, tenant: tenant)
      answer.send(context.with_migration_lock { :taken })
    rescue error
      answer.send(error)
    end
    answer.receive.should eq(:taken)
  end
end

private def leave_migration_lock(tenant : String?, & : Grant::Schema::MigrationContext -> Symbol) : Nil
  adapter = EarlyExitNote.adapter
  context = Grant::Schema::MigrationContext.new(adapter, verbose: false, tenant: tenant)
  yield(context).should eq(:left)
  adapter.active_checkouts.should eq(0)
  adapter.pinned_connection?.should be_nil
  should_be_free(tenant)
  adapter.active_checkouts.should eq(0)
end

describe "Leaving a block that holds the migration lock" do
  {% for way in %w(value return break) %}
    it "frees the lock and the connection, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        leave_migration_lock(nil) { |context| migration_lock_with_{{ way.id }}(context) }
        EarlyExitDatabase.stored.should eq(["migrated"])
        EarlyExitDatabase.should_be_settled
      ensure
        EarlyExitNote.adapter.open("DROP TABLE IF EXISTS schema_migrations", &.exec("DROP TABLE IF EXISTS schema_migrations"))
      end
    end

    if CURRENT_ADAPTER == "pg"
      it "frees them in a tenant's schema and resets the search path, with {{ way.id }}" do
        schema = "early_exit_migration_tenant"
        EarlyExitDatabase.prepare do
          adapter = EarlyExitNote.adapter
          Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true)
          Grant::SchemaTenant.create_schema(schema, adapter: adapter)
          begin
            Grant::SchemaTenant.create_tables(schema, EarlyExitNote)
            leave_migration_lock(schema) { |context| migration_lock_with_{{ way.id }}(context) }
            Grant::SchemaTenant.active?.should be_false
            EarlyExitDatabase.stored("#{schema}.early_exit_notes").should eq(["migrated"])
            EarlyExitDatabase.should_be_settled
          ensure
            EarlyExitDatabase.with_second_connection(&.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE"))
          end
        end
      end
    end
  {% end %}
end
