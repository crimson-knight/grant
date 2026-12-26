require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# `Rollback` ends a block quietly only when the block itself raises it. After
# `return` or `break` the end of the transaction runs while the `rescue` around
# the block is still active, so a `Rollback` raised after that end passes there
# too. It is an error like any other then: the caller gets it.

private def raise_rollback_after_commit : Nil
  EarlyExitNote.current_transaction.after_commit { raise Grant::Transaction::Rollback.new("callback") }
end

{% for way, leave in {value: ":left", return: "return :left", break: "break :left"} %}
  private def real_{{ way.id }}(steps : Array(Symbol)) : Symbol?
    EarlyExitNote.transaction do
      EarlyExitNote.add("inside")
      raise_rollback_after_commit
      {{ leave.id }}
    end
    steps << :after_the_block
    :end_of_method
  end

  private def lock_{{ way.id }}(steps : Array(Symbol)) : Symbol?
    EarlyExitNote.first!.with_lock do
      raise_rollback_after_commit
      {{ leave.id }}
    end
    steps << :after_the_block
    :end_of_method
  end

  # Its callbacks are due at the release: the level around it is not joinable.
  private def savepoint_{{ way.id }}(steps : Array(Symbol)) : Symbol?
    EarlyExitNote.transaction do
      EarlyExitNote.add("inside")
      raise_rollback_after_commit
      {{ leave.id }}
    end
    steps << :after_the_block
    :end_of_method
  end
{% end %}

{% for level, options in {joined: "", savepoint: "requires_new: true"} %}
  private def two_levels_{{ level.id }}(steps : Array(Symbol)) : Symbol?
    EarlyExitNote.transaction do
      EarlyExitNote.transaction({{ options.id }}) do
        EarlyExitNote.add("inside")
        raise_rollback_after_commit
        return :left
      end
      steps << :after_the_inner_block
    end
    steps << :after_the_block
    :end_of_method
  end

  # The `ensure` belongs to the outer block, so its `Rollback` undoes that one.
  private def outer_ensure_{{ level.id }}(steps : Array(Symbol)) : Symbol?
    EarlyExitNote.transaction do
      begin
        EarlyExitNote.transaction({{ options.id }}) do
          EarlyExitNote.add("inside")
          return :left
        end
        steps << :after_the_inner_block
      ensure
        raise Grant::Transaction::Rollback.new("ensure")
      end
    end
    steps << :after_the_block
    :end_of_method
  end
{% end %}

private def should_get_the_rollback(steps : Array(Symbol), & : ->) : Nil
  statements = TransactionSqlRecorder.record do
    expect_raises(Grant::Transaction::Rollback, "callback") { yield }
  end
  steps.should be_empty
  statements.count("COMMIT").should eq(1)
  statements.count("ROLLBACK").should eq(0)
  EarlyExitDatabase.stored.should eq(["inside"])
  EarlyExitNote.adapter.active_checkouts.should eq(0)
  EarlyExitDatabase.should_be_settled
end

describe "Rollback raised after the end of a transaction block" do
  {% for way in %w(value return break) %}
    {% for block in %w(real lock) %}
      it "reaches the caller from an after_commit callback of a {{ block.id }} block, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of Symbol
          {% if block == "lock" %}
            EarlyExitNote.add("inside")
          {% end %}
          should_get_the_rollback(steps) { {{ block.id }}_{{ way.id }}(steps) }
        end
      end
    {% end %}

    it "leaves a released savepoint from its callback and undoes the block around it, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        steps = [] of Symbol
        statements = TransactionSqlRecorder.record do
          EarlyExitNote.transaction(joinable: false) do
            savepoint_{{ way.id }}(steps)
            steps << :after_the_call
            nil
          end.should be_nil
        end
        steps.should be_empty
        # The save has a savepoint of its own.
        statements.count(&.starts_with?("RELEASE SAVEPOINT")).should eq(2)
        statements.count(&.starts_with?("ROLLBACK TO")).should eq(0)
        statements.count("ROLLBACK").should eq(1)
        EarlyExitDatabase.stored.should be_empty
        EarlyExitDatabase.should_be_settled
      end
    end
  {% end %}

  {% for level in %w(joined savepoint) %}
    it "reaches the caller from the outer block's callback after return from a {{ level.id }} block" do
      EarlyExitDatabase.prepare do
        steps = [] of Symbol
        should_get_the_rollback(steps) { two_levels_{{ level.id }}(steps) }
      end
    end

    it "undoes the outer block from its ensure after return from a {{ level.id }} block" do
      EarlyExitDatabase.prepare do
        steps = [] of Symbol
        outer_ensure_{{ level.id }}(steps).should eq(:end_of_method)
        steps.should eq([:after_the_block])
        EarlyExitDatabase.stored.should be_empty
        EarlyExitDatabase.should_be_settled
      end
    end
  {% end %}
end
