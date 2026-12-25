require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# A block whose failed statement was rescued (#592) and that is then left with
# `return` or `break` (#589). On PostgreSQL its end fails at that line, as a
# failed COMMIT does: the block's own `rescue` and `ensure` see the error first,
# the caller gets it, and the caller's method runs its own once. MySQL and SQLite
# undo the failed statement alone, so the block ends as usual.

private ABORTS = CURRENT_ADAPTER == "pg"

# The kinds of block, with what ends each on PostgreSQL.
private record BlockKind, label : String, options : Grant::Transaction::Options, nested : Bool, message : String

private LIST_OF_KINDS = [
  BlockKind.new("a transaction", Grant::Transaction::Options.new, false, "was rolled back"),
  BlockKind.new("a requires_new block", Grant::Transaction::Options.new(requires_new: true), true, "transaction is aborted"),
  BlockKind.new("an independent block", Grant::Transaction::Options.new(independent: true), true, "was rolled back"),
]

# Saves "inside", then rescues a failed statement.
private def save_and_rescue(steps : Array(String), rollback_callback : Proc(Nil)? = nil) : Nil
  EarlyExitNote.add("inside")
  handle = EarlyExitNote.current_transaction
  handle.after_commit { steps << "commit" }
  handle.after_rollback do
    steps << "rollback"
    rollback_callback.try(&.call)
  end
  expect_raises(Grant::StatementInvalid) { EarlyExitNote.connection.execute("DELETE FROM early_exit_missing") }
end

private def raise_rollback(message : String) : NoReturn
  raise Grant::Transaction::Rollback.new(message)
end

{% for way in %w(return break) %}
  private def leave_with_{{ way.id }}(options : Grant::Transaction::Options, steps : Array(String), rollback_callback : Proc(Nil)? = nil) : Symbol?
    EarlyExitNote.transaction(options) do
      save_and_rescue(steps, rollback_callback)
      {{ way.id }} :left
    end
  end

  # The method around the block has a `rescue` and an `ensure`.
  private def guarded_method_{{ way.id }}(options : Grant::Transaction::Options, steps : Array(String), seen : Array(Exception)) : Symbol?
    begin
      EarlyExitNote.transaction(options) do
        save_and_rescue(steps)
        {{ way.id }} :left
      end
    rescue error
      steps << "rescue"
      seen << error
      raise error
    ensure
      steps << "ensure"
    end
  end

  # The block itself takes the error and goes on.
  private def guarded_block_{{ way.id }}(options : Grant::Transaction::Options, steps : Array(String), seen : Array(Exception)) : Symbol?
    EarlyExitNote.transaction(options) do
      begin
        save_and_rescue(steps)
        {{ way.id }} :left
      rescue error
        seen << error
        :rescued
      end
    end
  end

  # `Rollback` before the end: the `ensure` runs ahead of it.
  private def rollback_from_ensure_{{ way.id }}(options : Grant::Transaction::Options, steps : Array(String)) : Symbol?
    EarlyExitNote.transaction(options) do
      begin
        save_and_rescue(steps)
        {{ way.id }} :left
      ensure
        raise_rollback("ensure")
      end
    end
  end

  # `Rollback` after the end, from the block's `rescue` of the failed end.
  private def rollback_from_rescue_{{ way.id }}(options : Grant::Transaction::Options, steps : Array(String)) : Symbol?
    EarlyExitNote.transaction(options) do
      begin
        save_and_rescue(steps)
        {{ way.id }} :left
      rescue Grant::ErrorBase
        raise_rollback("rescue")
      end
    end
  end

  # `Rollback` after the end, from the method around the block.
  private def rollback_from_method_{{ way.id }}(options : Grant::Transaction::Options, steps : Array(String)) : Symbol?
    EarlyExitNote.transaction(options) do
      save_and_rescue(steps)
      {{ way.id }} :left
    end
  ensure
    raise_rollback("method")
  end

  private def locked_{{ way.id }}(note : EarlyExitNote, steps : Array(String)) : Symbol
    note.with_lock do |locked|
      locked.update(body: "locked")
      save_and_rescue(steps)
      {{ way.id }} :left
    end
  end

  private def pinned_{{ way.id }}(steps : Array(String)) : Symbol?
    EarlyExitNote.adapter.with_connection do |_|
      leave_with_{{ way.id }}(Grant::Transaction::Options.new, steps)
    end
  end
{% end %}

private def leave_both_levels(options : Grant::Transaction::Options, steps : Array(String)) : Symbol?
  EarlyExitNote.transaction do
    EarlyExitNote.add("outer")
    EarlyExitNote.transaction(options) do
      save_and_rescue(steps)
      return :left
    end
  end
  :not_left
end

# Runs the block in an outer transaction when *kind* is a nested one. The outer
# block saves after it, so its row shows that the outer transaction goes on.
private def at_level(kind : BlockKind, & : ->) : Nil
  return yield unless kind.nested

  EarlyExitNote.transaction do
    yield
    EarlyExitNote.add("outer")
    nil
  end
end

private def expect_failed_end(kind : BlockKind, & : ->) : Exception
  if kind.options.requires_new
    expect_raises(Grant::StatementInvalid, kind.message) { yield }
  else
    expect_raises(Grant::Transaction::AbortedError, kind.message) { yield }
  end
end

# The rows and the statements after a block of *kind* that ended by itself:
# undone on PostgreSQL, stored elsewhere, and the outer block committed.
private def should_have_ended(kind : BlockKind, statements : Array(String), undone : Bool = ABORTS) : Nil
  outer = kind.nested ? ["outer"] : [] of String
  EarlyExitDatabase.stored.should eq((undone ? [] of String : ["inside"]) + outer)

  ended_by_itself = !kind.options.requires_new
  commits = (kind.nested ? 1 : 0) + (ended_by_itself && !undone ? 1 : 0)
  statements.count("COMMIT").should eq(commits)
  statements.count("ROLLBACK").should eq(ended_by_itself && undone ? 1 : 0)
  EarlyExitNote.adapter.active_checkouts.should eq(0)
  EarlyExitDatabase.should_be_settled
end

describe "Leaving a block early after a failed statement in it was rescued" do
  ending = ABORTS ? "rollback" : "commit"

  LIST_OF_KINDS.each do |kind|
    {% for way in %w(return break) %}
      it "ends #{kind.label} once and tells the caller, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          statements = TransactionSqlRecorder.record do
            at_level(kind) do
              if ABORTS
                expect_failed_end(kind) { leave_with_{{ way.id }}(kind.options, steps) }
              else
                leave_with_{{ way.id }}(kind.options, steps).should eq(:left)
              end
            end
          end
          steps.should eq([ending])
          should_have_ended(kind, statements)
        end
      end

      it "runs the rescue and the ensure of the method around #{kind.label} once, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          seen = [] of Exception
          statements = TransactionSqlRecorder.record do
            at_level(kind) do
              if ABORTS
                expect_failed_end(kind) { guarded_method_{{ way.id }}(kind.options, steps, seen) }.should be(seen.first)
              else
                guarded_method_{{ way.id }}(kind.options, steps, seen).should eq(:left)
              end
            end
          end
          steps.sort.should eq(ABORTS ? %w(ensure rescue rollback) : %w(commit ensure))
          should_have_ended(kind, statements)
        end
      end

      it "tells the caller also when #{kind.label} rescues the error itself, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          seen = [] of Exception
          statements = TransactionSqlRecorder.record do
            at_level(kind) do
              if ABORTS
                expect_failed_end(kind) { guarded_block_{{ way.id }}(kind.options, steps, seen) }.should be(seen.first)
              else
                guarded_block_{{ way.id }}(kind.options, steps, seen).should eq(:left)
              end
            end
          end
          seen.size.should eq(ABORTS ? 1 : 0)
          steps.should eq([ending])
          should_have_ended(kind, statements)
        end
      end

      it "undoes #{kind.label} quietly for a Rollback before its end, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          statements = TransactionSqlRecorder.record do
            at_level(kind) { rollback_from_ensure_{{ way.id }}(kind.options, steps).should be_nil }
          end
          steps.should eq(["rollback"])
          should_have_ended(kind, statements, undone: true)
        end
      end

      it "tells the caller when the rescue in #{kind.label} raises Rollback, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          statements = TransactionSqlRecorder.record do
            at_level(kind) do
              if ABORTS
                expect_failed_end(kind) { rollback_from_rescue_{{ way.id }}(kind.options, steps) }
              else
                rollback_from_rescue_{{ way.id }}(kind.options, steps).should eq(:left)
              end
            end
          end
          steps.should eq([ending])
          should_have_ended(kind, statements)
        end
      end

      it "hands on a Rollback that the method around #{kind.label} raises, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          at_level(kind) do
            expect_raises(Grant::Transaction::Rollback, "method") { rollback_from_method_{{ way.id }}(kind.options, steps) }
          end
          steps.should eq([ending])
          EarlyExitDatabase.stored.should eq((ABORTS ? [] of String : ["inside"]) + (kind.nested ? ["outer"] : [] of String))
          EarlyExitNote.adapter.active_checkouts.should eq(0)
          EarlyExitDatabase.should_be_settled
        end
      end

      # A savepoint's callback runs before the failed RELEASE is raised, so that
      # error wins. The callback of a transaction runs last, as after any end.
      it "hands on a Rollback from an after_rollback callback of #{kind.label} as after any failed end, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          steps = [] of String
          callback = -> : Nil { raise_rollback("callback") }
          statements = TransactionSqlRecorder.record do
            at_level(kind) do
              if !ABORTS
                leave_with_{{ way.id }}(kind.options, steps, callback).should eq(:left)
              elsif kind.options.requires_new
                expect_failed_end(kind) { leave_with_{{ way.id }}(kind.options, steps, callback) }
              else
                expect_raises(Grant::Transaction::Rollback, "callback") { leave_with_{{ way.id }}(kind.options, steps, callback) }
              end
            end
          end
          steps.should eq([ending])
          should_have_ended(kind, statements)
        end
      end
    {% end %}
  end

  it "undoes both levels when return leaves a joined block and the block around it" do
    EarlyExitDatabase.prepare do
      steps = [] of String
      statements = TransactionSqlRecorder.record do
        block = -> { leave_both_levels(Grant::Transaction::Options.new, steps) }
        ABORTS ? expect_raises(Grant::Transaction::AbortedError) { block.call } : block.call.should eq(:left)
      end
      steps.should eq([ending])
      statements.count("COMMIT").should eq(ABORTS ? 0 : 1)
      statements.count("ROLLBACK").should eq(ABORTS ? 1 : 0)
      EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : ["outer", "inside"])
      EarlyExitDatabase.should_be_settled
    end
  end

  it "undoes both levels when return leaves a requires_new block and the block around it" do
    EarlyExitDatabase.prepare do
      steps = [] of String
      statements = TransactionSqlRecorder.record do
        block = -> { leave_both_levels(Grant::Transaction::Options.new(requires_new: true), steps) }
        ABORTS ? expect_raises(Grant::StatementInvalid, "transaction is aborted") { block.call } : block.call.should eq(:left)
      end
      steps.should eq([ending])
      statements.count("COMMIT").should eq(ABORTS ? 0 : 1)
      statements.count("ROLLBACK").should eq(ABORTS ? 1 : 0)
      EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : ["outer", "inside"])
      EarlyExitDatabase.should_be_settled
    end
  end

  {% for way in %w(return break) %}
    it "ends with_lock and frees the row, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        note = EarlyExitNote.create!(body: "free")
        steps = [] of String
        block = -> { locked_{{ way.id }}(note, steps) }
        ABORTS ? expect_raises(Grant::Transaction::AbortedError) { block.call } : block.call.should eq(:left)
        steps.should eq([ending])
        EarlyExitDatabase.stored.should eq(ABORTS ? ["free"] : ["locked", "inside"])
        # Waits for the row if its lock is still held.
        EarlyExitDatabase.with_second_connection(&.exec("UPDATE early_exit_notes SET body = 'second' WHERE id = #{note.id}"))
        EarlyExitDatabase.should_be_settled
      end
    end

    it "ends a transaction on a pinned connection and unpins it, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        steps = [] of String
        block = -> { pinned_{{ way.id }}(steps) }
        ABORTS ? expect_raises(Grant::Transaction::AbortedError) { block.call } : block.call.should eq(:left)
        steps.should eq([ending])
        EarlyExitNote.adapter.pinned_connection?.should be_nil
        EarlyExitNote.adapter.active_checkouts.should eq(0)
        EarlyExitDatabase.stored.should eq(ABORTS ? [] of String : ["inside"])
        EarlyExitDatabase.should_be_settled
      end
    end
  {% end %}
end
