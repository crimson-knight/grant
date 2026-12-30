require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# A `return` or `break` ends the transaction while the block's own `rescue` and
# `ensure` are still active, so they see an error raised by that end. The caller
# still learns that nothing was stored.

private class EarlyExitFailedEndError < Exception
end

private def spoil_commit : Nil
  if CURRENT_ADAPTER == "sqlite"
    EarlyExitDatabase.send_raw("ROLLBACK")
  else
    Grant::Transaction.current_connection?(EarlyExitNote.adapter).try(&.close)
  end
end

# The save before it in the same savepoint was joined, so the block's own
# savepoint has the name *name*.
private def spoil_release(name : String) : Nil
  EarlyExitDatabase.send_raw("RELEASE SAVEPOINT #{name}")
end

{% for way in %w(return break) %}
  {% for end_name, opening in {commit: "EarlyExitNote.transaction", release: "Grant.connection(\"early_exit\").savepoint(\"mark\")"} %}
    {% spoil = end_name == "commit" ? "spoil_commit" : "spoil_release(\"mark\")" %}

    private def {{ end_name.id }}_rescue_{{ way.id }}(seen : Array(Exception)) : Symbol?
      {{ opening.id }} do
        begin
          EarlyExitNote.add("inside")
          {{ spoil.id }}
          {{ way.id }} :left
        rescue error
          seen << error
          :rescued
        end
      end
    end

    private def {{ end_name.id }}_ensure_{{ way.id }}(seen : Array(Bool)) : Symbol?
      {{ opening.id }} do
        begin
          EarlyExitNote.add("inside")
          {{ spoil.id }}
          {{ way.id }} :left
        ensure
          seen << EarlyExitNote.transaction_open?
        end
      end
    end

    private def {{ end_name.id }}_second_{{ way.id }}(seen : Array(Exception)) : Symbol?
      {{ opening.id }} do
        begin
          EarlyExitNote.add("inside")
          {{ spoil.id }}
          {{ way.id }} :left
        rescue error
          seen << error
          {{ way.id }} :rescued
        end
      end
    end

    private def {{ end_name.id }}_raise_{{ way.id }}(other : Exception) : Symbol?
      {{ opening.id }} do
        begin
          EarlyExitNote.add("inside")
          {{ spoil.id }}
          {{ way.id }} :left
        rescue error
          raise other
        end
      end
    end
  {% end %}

  private def save_in_rescue_{{ way.id }} : Symbol?
    EarlyExitNote.transaction do
      begin
        EarlyExitNote.add("inside")
        spoil_commit
        {{ way.id }} :left
      rescue
        EarlyExitNote.add("from rescue")
        :rescued
      end
    end
  end

  private def callback_under_rescue_{{ way.id }}(seen : Array(String)) : Symbol?
    EarlyExitNote.transaction do
      begin
        EarlyExitNote.add("inside")
        EarlyExitNote.current_transaction.after_commit do
          seen << "callback"
          raise EarlyExitFailedEndError.new("callback")
        end
        {{ way.id }} :left
      rescue error : EarlyExitFailedEndError
        seen << "rescue, open: #{EarlyExitNote.transaction_open?}"
        :rescued
      end
    end
  end
{% end %}

# Runs the block inside an open transaction, as a savepoint needs. The value
# differs in type from the inner block's; see early_exit_spec.cr.
private def in_outer_transaction(& : ->) : Nil
  EarlyExitNote.transaction do
    EarlyExitNote.add("outer")
    yield
    nil
  end
end

# The caller gets the error that the block saw. A lost connection is the one
# exception: MySQL's driver raises `IO::Error` inside the block, and outside it
# every lost connection is a `Grant::ConnectionFailed`, early exit or not.
private def should_reach_caller(raised : Exception, seen : Exception) : Nil
  if seen.is_a?(IO::Error)
    raised.should be_a(Grant::ConnectionFailed)
  else
    raised.should be(seen)
  end
end

private def should_have_failed_once(statements : Array(String), end_name : String) : Nil
  commit = end_name == "commit"
  statements.count("RELEASE SAVEPOINT mark").should eq(commit ? 0 : 1)
  statements.count("ROLLBACK TO SAVEPOINT mark").should eq(commit ? 0 : 1)
  statements.count("COMMIT").should eq(commit ? 1 : 0)
  # A failed RELEASE still needs the outer rollback. The spoiled COMMIT has no live transaction.
  statements.count("ROLLBACK").should eq(commit ? 0 : 1)
  EarlyExitDatabase.stored.should be_empty
  EarlyExitNote.adapter.active_checkouts.should eq(0)
  EarlyExitDatabase.should_be_settled
end

describe "A failed end of a transaction block left early" do
  {% for way in %w(return break) %}
    {% for end_name in %w(commit release) %}
      {% wrapper = end_name == "commit" ? "begin".id : "in_outer_transaction do".id %}

      it "hands the {{ end_name.upcase.id }} error to the caller when the block rescues it, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          seen = [] of Exception
          statements = TransactionSqlRecorder.record do
            raised = expect_raises(Exception) do
              {{ wrapper }}
                {{ end_name.id }}_rescue_{{ way.id }}(seen)
              end
            end
            seen.size.should eq(1)
            should_reach_caller(raised, seen.first)
          end
          should_have_failed_once(statements, {{ end_name }})
        end
      end

      it "hands the {{ end_name.upcase.id }} error to the caller when the block has an ensure, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          seen = [] of Bool
          statements = TransactionSqlRecorder.record do
            expect_raises(Exception) do
              {{ wrapper }}
                {{ end_name.id }}_ensure_{{ way.id }}(seen)
              end
            end
          end
          # Once before the end, and once more when the failed end raises.
          seen.should eq([true, {{ end_name == "release" }}])
          should_have_failed_once(statements, {{ end_name }})
        end
      end

      it "hands the {{ end_name.upcase.id }} error to the caller after a second {{ way.id }} from the rescue" do
        EarlyExitDatabase.prepare do
          seen = [] of Exception
          statements = TransactionSqlRecorder.record do
            raised = expect_raises(Exception) do
              {{ wrapper }}
                {{ end_name.id }}_second_{{ way.id }}(seen)
              end
            end
            seen.size.should eq(1)
            should_reach_caller(raised, seen.first)
          end
          should_have_failed_once(statements, {{ end_name }})
        end
      end

      it "hands the {{ end_name.upcase.id }} error to the caller when the rescue raises Rollback, with {{ way.id }}" do
        EarlyExitDatabase.prepare do
          statements = TransactionSqlRecorder.record do
            raised = expect_raises(Exception) do
              {{ wrapper }}
                {{ end_name.id }}_raise_{{ way.id }}(Grant::Transaction::Rollback.new)
              end
            end
            raised.should_not be_a(Grant::Transaction::Rollback)
          end
          should_have_failed_once(statements, {{ end_name }})
        end
      end

      {% for error in ["EarlyExitFailedEndError.new(\"own\")", "IO::Error.new(\"own\")"] %}
        it "leaves the rescue's own " + {{ error }} + " as it is after a failed {{ end_name.upcase.id }}, with {{ way.id }}" do
          EarlyExitDatabase.prepare do
            own = {{ error.id }}
            statements = TransactionSqlRecorder.record do
              raised = expect_raises(Exception) do
                {{ wrapper }}
                  {{ end_name.id }}_raise_{{ way.id }}(own)
                end
              end
              raised.should be(own)
            end
            should_have_failed_once(statements, {{ end_name }})
          end
        end
      {% end %}
    {% end %}

    it "runs the block's rescue outside the transaction after a failed COMMIT, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        expect_raises(Exception) { save_in_rescue_{{ way.id }} }
        EarlyExitDatabase.stored.should eq(["from rescue"])
        EarlyExitDatabase.should_be_settled
      end
    end

    # The COMMIT succeeded, so the work is stored and there is no failed end to
    # report: the block's rescue decides what the caller gets.
    it "gives the caller the rescue's value when a callback raises under it, with {{ way.id }}" do
      EarlyExitDatabase.prepare do
        seen = [] of String
        statements = TransactionSqlRecorder.record do
          callback_under_rescue_{{ way.id }}(seen).should eq(:rescued)
        end
        seen.should eq(["callback", "rescue, open: false"])
        statements.count("COMMIT").should eq(1)
        statements.count("ROLLBACK").should eq(0)
        EarlyExitDatabase.stored.should eq(["inside"])
        EarlyExitNote.adapter.active_checkouts.should eq(0)
        EarlyExitDatabase.should_be_settled
      end
    end
  {% end %}
end
