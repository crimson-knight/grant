require "../../spec_helper"
require "./early_exit_note"
require "./sql_recorder"

# How each kind of transaction is opened.
{% begin %}
  {% openers = {
       plain:              "EarlyExitNote.transaction",
       connection_level:   "Grant.connection(\"early_exit\").transaction",
       instance_level:     "EarlyExitNote.new(body: \"unsaved\").transaction",
       with_isolation:     "EarlyExitNote.transaction(isolation: Grant::Transaction::IsolationLevel::ReadCommitted)",
       independent_level:  "EarlyExitNote.transaction(independent: true)",
       requires_new_level: "EarlyExitNote.transaction(requires_new: true)",
       lazy_begin_level:   "EarlyExitNote.transaction(Grant::Transaction::Options.new(lazy_begin: true))",
     } %}
  {% ways_out = {value: ":left", next: "next :left", return: "return :left", break: "break :left"} %}

  {% for opener, call in openers %}
    {% for way_out, code in ways_out %}
      private def {{ opener.id }}_{{ way_out.id }}(& : ->) : Symbol?
        {{ call.id }} do
          yield
          {{ code.id }}
        end
      end
    {% end %}
  {% end %}

  describe "Leaving a transaction block" do
    {% for opener, call in openers %}
      describe {{ call }} do
        {% for way_out, code in ways_out %}
          it "commits once with {{ way_out.id }}" do
            EarlyExitDatabase.prepare do
              EarlyExitNote.transaction_open?.should be_false
              handle = nil.as(Grant::Transaction::Handle?)
              result = nil.as(Symbol?)

              statements = TransactionSqlRecorder.record do
                result = {{ opener.id }}_{{ way_out.id }} do
                  handle = EarlyExitNote.current_transaction
                  EarlyExitNote.transaction_open?.should be_true
                  EarlyExitNote.add("inside").should be_true
                  EarlyExitDatabase.stored.should be_empty
                end
              end

              result.should eq(:left)
              TransactionSqlRecorder.begins(statements).size.should eq(1)
              statements.count("COMMIT").should eq(1)
              statements.count("ROLLBACK").should eq(0)
              handle.try(&.open?).should be_false
              EarlyExitDatabase.stored.should eq(["inside"])
              EarlyExitDatabase.should_be_settled
            end
          end
        {% end %}

        it "rolls back once with Rollback" do
          EarlyExitDatabase.prepare do
            statements = TransactionSqlRecorder.record do
              {{ opener.id }}_return do
                EarlyExitNote.add("inside")
                raise Grant::Transaction::Rollback.new
              end.should be_nil
            end
            statements.count("COMMIT").should eq(0)
            statements.count("ROLLBACK").should eq(1)
            EarlyExitDatabase.stored.should be_empty
            EarlyExitDatabase.should_be_settled
          end
        end

        it "rolls back once with an exception" do
          EarlyExitDatabase.prepare do
            statements = TransactionSqlRecorder.record do
              expect_raises(ArgumentError, "stop") do
                {{ opener.id }}_return do
                  EarlyExitNote.add("inside")
                  raise ArgumentError.new("stop")
                end
              end
            end
            statements.count("COMMIT").should eq(0)
            statements.count("ROLLBACK").should eq(1)
            EarlyExitDatabase.stored.should be_empty
            EarlyExitDatabase.should_be_settled
          end
        end
      end
    {% end %}

    # The outer blocks here have another type than the inner ones on purpose.
    # Crystal 1.22.3 skips every `ensure` of an inner call left with `break`, or
    # with `return` from a method that yields, when the enclosing call of the
    # same method has a block of the same type. A block that ends in `raise` has
    # the type of one that ends in `return`, hence the condition on `raise`.
    describe "inside an open transaction" do
      {% for way_out, code in ways_out %}
        it "joins with {{ way_out.id }} and leaves the end to the outer block" do
          EarlyExitDatabase.prepare do
            statements = TransactionSqlRecorder.record do
              EarlyExitNote.transaction do
                plain_{{ way_out.id }} { EarlyExitNote.add("inside") }.should eq(:left)
                EarlyExitNote.transaction_open?.should be_true
                EarlyExitNote.add("outer")
                EarlyExitDatabase.stored.should be_empty
              end
            end
            statements.count("COMMIT").should eq(1)
            EarlyExitDatabase.stored.should eq(["inside", "outer"])
            EarlyExitDatabase.should_be_settled
          end
        end

        it "releases a savepoint once with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            statements = TransactionSqlRecorder.record do
              EarlyExitNote.transaction do
                requires_new_level_{{ way_out.id }} { EarlyExitNote.add("inside") }.should eq(:left)
                Grant::Transaction.current_state?.try(&.joinable?).should be_true
                EarlyExitNote.transaction_open?.should be_true
                EarlyExitDatabase.stored.should be_empty
              end
            end
            statements.count("RELEASE SAVEPOINT sp_1").should eq(1)
            statements.count("ROLLBACK TO SAVEPOINT sp_1").should eq(0)
            statements.count("COMMIT").should eq(1)
            EarlyExitDatabase.stored.should eq(["inside"])
            EarlyExitDatabase.should_be_settled
          end
        end

        it "undoes a savepoint left with {{ way_out.id }} when the outer block rolls back" do
          EarlyExitDatabase.prepare do
            EarlyExitNote.transaction do
              requires_new_level_{{ way_out.id }} { EarlyExitNote.add("inside") }
              raise Grant::Transaction::Rollback.new if EarlyExitNote.transaction_open?
            end
            EarlyExitDatabase.stored.should be_empty
            EarlyExitDatabase.should_be_settled
          end
        end

        it "commits an independent transaction on its own with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            EarlyExitNote.transaction do
              outer = EarlyExitNote.current_transaction
              independent_level_{{ way_out.id }} { EarlyExitNote.add("inside") }.should eq(:left)
              EarlyExitNote.current_transaction.should be(outer)
              EarlyExitDatabase.stored.should eq(["inside"])
              raise Grant::Transaction::Rollback.new if EarlyExitNote.transaction_open?
            end
            EarlyExitDatabase.stored.should eq(["inside"])
            EarlyExitDatabase.should_be_settled
          end
        end

        it "sends nothing for a lazy transaction without a statement, with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            statements = TransactionSqlRecorder.record do
              lazy_begin_level_{{ way_out.id }} { }.should eq(:left)
            end
            statements.should be_empty
            EarlyExitDatabase.should_be_settled
          end
        end
      {% end %}
    end

    describe "nested in a method with an ensure of its own" do
      {% for level in %w(independent requires_new) %}
        it "runs that ensure once, after an outer block that rolls back around {{ level.id }}" do
          EarlyExitDatabase.prepare do
            steps = [] of Symbol
            begin
              EarlyExitNote.transaction do
                EarlyExitNote.transaction({{ level.id }}: true) { steps << :inner; nil }
                steps << :outer
                raise Grant::Transaction::Rollback.new if EarlyExitNote.transaction_open?
              end
              steps << :after
            ensure
              steps << :ensure
            end
            steps.should eq([:inner, :outer, :after, :ensure])
          end
        end
      {% end %}
    end

    describe "callbacks" do
      {% for way_out, code in ways_out %}
        it "run once after the commit with {{ way_out.id }}, off the stack" do
          EarlyExitDatabase.prepare do
            events = [] of {Symbol, Bool, Array(String)}
            note = ->(event : Symbol) { events << {event, EarlyExitNote.transaction_open?, EarlyExitDatabase.stored}; nil }
            plain_{{ way_out.id }} do
              EarlyExitNote.add("inside")
              EarlyExitNote.current_transaction.after_commit { note.call(:commit) }
              EarlyExitNote.current_transaction.after_rollback { note.call(:rollback) }
              EarlyExitNote.after_all_transactions_commit { note.call(:after_all) }
              events.should be_empty
            end
            events.should eq([{:commit, false, ["inside"]}, {:after_all, false, ["inside"]}])
          end
        end

        it "run at the release under a level that is not joinable, with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            events = [] of Symbol
            EarlyExitNote.transaction(joinable: false) do
              plain_{{ way_out.id }} { EarlyExitNote.current_transaction.after_commit { events << :commit } }
              events.should eq([:commit])
              Grant::Transaction.current_state?.try(&.joinable?).should be_false
            end
            events.should eq([:commit])
          end
        end

        it "hand their own exception to the caller with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            calls = 0_u8
            expect_raises(ArgumentError, "callback") do
              plain_{{ way_out.id }} do
                EarlyExitNote.add("inside")
                EarlyExitNote.current_transaction.after_commit do
                  calls += 1
                  raise ArgumentError.new("callback")
                end
              end
            end
            calls.should eq(1)
            EarlyExitDatabase.stored.should eq(["inside"])
            EarlyExitDatabase.should_be_settled
          end
        end
      {% end %}
    end

    describe "when the end itself fails" do
      {% for way_out, code in ways_out %}
        # The database already rolled back or the session is gone. Neither takes a second end.
        it "hands the COMMIT error to the caller with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            events = [] of Symbol
            statements = TransactionSqlRecorder.record do
              expect_raises(Exception) do
                plain_{{ way_out.id }} do
                  EarlyExitNote.current_transaction.after_commit { events << :commit }
                  EarlyExitNote.current_transaction.after_rollback { events << :rollback }
                  if CURRENT_ADAPTER == "sqlite"
                    EarlyExitDatabase.send_raw("ROLLBACK")
                  else
                    Grant::Transaction.current_connection?(EarlyExitNote.adapter).try(&.close)
                  end
                end
              end
            end
            statements.count("COMMIT").should eq(1)
            statements.count("ROLLBACK").should eq(0)
            events.should eq([:rollback])
            EarlyExitDatabase.stored.should be_empty
            EarlyExitDatabase.should_be_settled
          end
        end

        it "hands a failed RELEASE to the outer transaction, which rolls back, with {{ way_out.id }}" do
          EarlyExitDatabase.prepare do
            statements = TransactionSqlRecorder.record do
              error = expect_raises(Exception) do
                EarlyExitNote.transaction do
                  EarlyExitNote.add("outer")
                  requires_new_level_{{ way_out.id }} do
                    EarlyExitNote.add("inside")
                    # The outer save used sp_1.
                    EarlyExitDatabase.send_raw("RELEASE SAVEPOINT sp_2")
                  end
                end
              end
              error.message.to_s.should contain("sp_2")
            end
            statements.count("RELEASE SAVEPOINT sp_2").should eq(1)
            statements.count("ROLLBACK TO SAVEPOINT sp_2").should eq(1)
            statements.count("COMMIT").should eq(0)
            statements.count("ROLLBACK").should eq(1)
            EarlyExitDatabase.stored.should be_empty
            EarlyExitDatabase.should_be_settled
          end
        end
      {% end %}
    end
  end
{% end %}
