require "../../spec_helper"
require "../../support/refused_statement"
require "./driver_transaction_note"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase

private LEFT_OPEN = /begin_transaction was still open .+ commit or rollback before the block ends/

private def innermost_handle : Grant::Transaction::Handle
  Grant::Transaction.innermost_handle_for?(NoteDatabase.adapter).should_not(be_nil)
end

# The savepoints that Grant takes for open, innermost last.
private def should_list(handles : Array(Grant::Transaction::Handle) = [] of Grant::Transaction::Handle) : Nil
  list = Grant::Transaction.current_state_for?(NoteDatabase.adapter).should_not(be_nil).manual_savepoints
  list.size.should eq(handles.size)
  handles.each_with_index { |handle, number| list[number].should be(handle) }
  handles.each(&.open?.should(be_true))
end

private def should_have_ended(handle : Grant::Transaction::Handle) : Nil
  handle.open?.should be_false
  handle.state.should_not(be_nil).manual_savepoints.should_not contain(handle)
  expect_raises(Grant::Transaction::NotOpenError, "No open transaction") { handle.commit }
  expect_raises(Grant::Transaction::NotOpenError, "No open transaction") { handle.rollback }
end

private def should_have_ended(transaction : DB::Transaction) : Nil
  transaction.closed?.should be_true
  expect_raises(DB::Error, "Transaction already closed") { transaction.commit }
  expect_raises(DB::Error, "Transaction already closed") { transaction.rollback }
end

private def should_refuse(statement : String, name : String, & : ->) : Nil
  error = expect_raises(Grant::StatementInvalid, NoteDatabase.no_savepoint(name)) { yield }
  error.sql.should eq("#{statement} #{name}")
end

# Ends the transaction around a savepoint that the database refused to end. The
# rows of the savepoint belong to it now. PostgreSQL has given it up at the first
# refusal; the others go on with it.
private def should_end_the_outer(transaction : DB::Transaction | Grant::Transaction::Handle, bodies : Array(String)) : Nil
  if CURRENT_ADAPTER == "pg"
    expect_raises(Grant::Transaction::AbortedError, "The transaction was rolled back") { transaction.commit }
    NoteDatabase.stored.should be_empty
    Note.list_of_committed.should be_empty
    Note.list_of_rolled_back.should eq(bodies)
  else
    transaction.commit
    NoteDatabase.stored.should eq(bodies.sort)
    Note.list_of_committed.should eq(bodies)
    Note.list_of_rolled_back.should be_empty
  end
  Grant::Transaction.current_state_for?(NoteDatabase.adapter).should be_nil
end

# After the loss of a connection with a transaction open: the save in it is undone,
# and the pool lends a connection that works.
private def should_have_undone_everything : Nil
  Grant::Transaction.current_state_for?(NoteDatabase.adapter).should be_nil
  Note.list_of_rolled_back.should eq(["undone"])
  NoteDatabase.stored.should be_empty
  NoteDatabase.number_of_held_connections.should eq(0)
  Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
end

# On every road on which a transaction ends, its handle, Grant's list of open
# savepoints and crystal-db's transaction object say the same afterward.
describe "an end that the database refuses" do
  it "is logged when it is the ROLLBACK after an error of the block, which reaches the caller" do
    NoteDatabase.prepare do
      error = IndexError.new("the block failed")
      refusal = DB::Error.new("the database refused ROLLBACK")
      refuse = ->(statement : String) { raise refusal if statement == "ROLLBACK" }
      Log.capture("grant") do |logs|
        expect_raises(IndexError, "the block failed") do
          RefusedStatement.listen(refuse) do
            Note.transaction do
              Note.create!(body: "undone")
              raise error
            end
          end
        end.should be(error)

        logs.check(:warn, "Preserving the block's own error after its rollback failed")
        cause = logs.entry.exception
        cause.should be_a(Grant::StatementInvalid)
        cause.try(&.cause).should be(refusal)
      end

      should_have_undone_everything
    end
  end

  describe "a savepoint of crystal-db's transaction" do
    it "has ended after a commit when neither RELEASE nor ROLLBACK TO works, and the caller gets the error of RELEASE" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          outer = raw.begin_transaction
          Note.create!(body: "outer")
          inner = outer.begin_transaction
          handle = innermost_handle
          Note.create!(body: "inner")
          should_list([handle])
          name = NoteDatabase.take_savepoint_away(raw, handle)

          should_refuse("RELEASE SAVEPOINT", name) { inner.commit }

          should_have_ended(inner)
          should_have_ended(handle)
          should_list
          outer.closed?.should be_false
          should_end_the_outer(outer, ["outer", "inner"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "gives the caller of a block the error of RELEASE, and the transaction around it goes on" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          outer = raw.begin_transaction
          name = ""
          handle = nil.as(Grant::Transaction::Handle?)

          error = expect_raises(Grant::StatementInvalid, /savepoint/i) do
            outer.transaction do
              handle = innermost_handle
              Note.create!(body: "inner")
              name = NoteDatabase.take_savepoint_away(raw, innermost_handle)
            end
          end

          error.message.to_s.should contain(NoteDatabase.no_savepoint(name))
          error.sql.should eq("RELEASE SAVEPOINT #{name}")
          should_have_ended(handle.should_not(be_nil))
          should_list
          should_end_the_outer(outer, ["inner"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    {% for way_out in %w(rollback close) %}
      it "has ended after a {{ way_out.id }} when ROLLBACK TO does not work" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            outer = raw.begin_transaction
            inner = outer.begin_transaction
            handle = innermost_handle
            Note.create!(body: "inner")
            name = NoteDatabase.take_savepoint_away(raw, handle)

            should_refuse("ROLLBACK TO SAVEPOINT", name) { inner.{{ way_out.id }} }

            should_have_ended(inner)
            should_have_ended(handle)
            should_list
            inner.close
            should_end_the_outer(outer, ["inner"])
            NoteDatabase.should_take_new_work(raw)
          end
        end
      end
    {% end %}
  end

  describe "a savepoint of Grant's begin_transaction" do
    it "stays open after a refused commit, and a rollback ends it also when that is refused" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          outer = Note.connection.begin_transaction
          inner = Note.connection.begin_transaction
          Note.create!(body: "inner")
          name = NoteDatabase.take_savepoint_away(raw, inner)

          should_refuse("RELEASE SAVEPOINT", name) { inner.commit }
          inner.open?.should be_true
          should_list([inner])

          should_refuse("ROLLBACK TO SAVEPOINT", name) { inner.rollback }
          should_have_ended(inner)
          should_list

          should_end_the_outer(outer, ["inner"])
          should_have_ended(outer)
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "has ended after a rollback whose after_rollback callback raises" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          outer = Note.connection.begin_transaction
          inner = Note.connection.begin_transaction
          Note.create!(body: "inner")
          Note.current_transaction.after_rollback { raise ArgumentError.new("the callback failed") }

          expect_raises(ArgumentError, "the callback failed") { inner.rollback }
          should_have_ended(inner)
          should_list

          outer.commit
          NoteDatabase.stored.should be_empty
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end
  end

  # The first statement after the loss shows which error that is. A second one gets
  # whatever is left of the socket, so each example ends one transaction itself.
  describe "a connection that is lost" do
    it "ends the savepoint at its commit, and the transaction with the block that lent the connection" do
      NoteDatabase.prepare do
        list_of_transactions = [] of DB::Transaction
        list_of_handles = [] of Grant::Transaction::Handle
        expect_raises(Grant::Transaction::LeftOpenError, LEFT_OPEN) do
          Note.with_connection do |raw|
            outer = raw.begin_transaction
            list_of_handles << innermost_handle
            Note.create!(body: "undone")
            inner = outer.begin_transaction
            savepoint = innermost_handle
            list_of_handles << savepoint
            list_of_transactions << outer << inner
            NoteDatabase.lose_connection(raw, "ROLLBACK")

            name = savepoint.savepoint?.should_not(be_nil).name
            NoteDatabase.expect_lost_connection(on_sqlite: NoteDatabase.no_savepoint(name)) { inner.commit }
            should_have_ended(inner)
            should_have_ended(savepoint)
            should_list
            outer.closed?.should be_false
          end
        end

        list_of_transactions.each { |transaction| should_have_ended(transaction) }
        list_of_handles.each { |handle| should_have_ended(handle) }
        should_have_undone_everything
      end
    end

    {% for way_out in %w(commit rollback) %}
      it "ends the transaction at its {{ way_out.id }}, with the savepoint in it" do
        NoteDatabase.prepare do
          Note.with_connection do |raw|
            outer = raw.begin_transaction
            whole = innermost_handle
            Note.create!(body: "undone")
            inner = outer.begin_transaction
            savepoint = innermost_handle
            NoteDatabase.lose_connection(raw, "ROLLBACK")

            NoteDatabase.expect_lost_connection(on_sqlite: "cannot {{ way_out.id }} - no transaction is active") { outer.{{ way_out.id }} }

            should_have_ended(outer)
            should_have_ended(whole)
            should_have_ended(inner)
            should_have_ended(savepoint)
          end

          should_have_undone_everything
        end
      end
    {% end %}
  end

  if CURRENT_ADAPTER != "mysql"
    describe "a COMMIT" do
      it "ends the transaction and each savepoint in it" do
        NoteDatabase.prepare do
          NoteDatabase.with_deferred_key do
            Note.with_connection do |raw|
              outer = raw.begin_transaction
              whole = innermost_handle
              NoteDatabase.write_row_without_owner(raw)
              inner = outer.begin_transaction
              savepoint = innermost_handle

              expect_raises(Grant::InvalidForeignKey, NoteDatabase::BROKEN_KEY) { outer.commit }

              should_have_ended(outer)
              should_have_ended(whole)
              should_have_ended(inner)
              should_have_ended(savepoint)
              NoteDatabase.should_take_new_work(raw)
            end
          end
        end
      end
    end
  end
end

# A savepoint ends in the database with the one around it, and so do its handles.
describe "a savepoint that is open when the one around it ends" do
  {% for way_out in %w(commit rollback) %}
    it "has ended after a {{ way_out.id }} of the one around it, of crystal-db's" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          outer = raw.begin_transaction
          middle = outer.begin_transaction
          inner = middle.begin_transaction
          handle = innermost_handle

          middle.{{ way_out.id }}

          should_have_ended(middle)
          should_have_ended(inner)
          should_have_ended(handle)
          should_list
          Note.create!(body: "outer")
          outer.commit
          NoteDatabase.stored.should eq(["outer"])
          NoteDatabase.should_take_new_work(raw)
        end
      end
    end

    it "has ended after a {{ way_out.id }} of the one around it, of Grant's" do
      NoteDatabase.prepare do
        outer = Note.connection.begin_transaction
        first = Note.connection.begin_transaction
        middle = Note.connection.begin_transaction
        inner = Note.connection.begin_transaction
        should_list([first, middle, inner])

        middle.{{ way_out.id }}

        should_have_ended(middle)
        should_have_ended(inner)
        should_list([first])
        outer.rollback
        should_have_ended(first)
        NoteDatabase.number_of_held_connections.should eq(0)
      end
    end
  {% end %}

  it "has ended after a Grant block of its own, which stores its rows" do
    NoteDatabase.prepare do
      outer = Note.connection.begin_transaction
      inner = nil.as(Grant::Transaction::Handle?)
      Note.transaction(requires_new: true) do
        inner = Note.connection.begin_transaction
        Note.create!(body: "inner")
      end

      should_have_ended(inner.should_not(be_nil))
      should_list
      outer.commit
      NoteDatabase.stored.should eq(["inner"])
    end
  end

  it "has ended after a Grant block that fails" do
    NoteDatabase.prepare do
      outer = Note.connection.begin_transaction
      inner = nil.as(Grant::Transaction::Handle?)
      expect_raises(IndexError, "the block failed") do
        Note.transaction(requires_new: true) do
          inner = Note.connection.begin_transaction
          Note.create!(body: "undone")
          raise IndexError.new("the block failed")
        end
      end

      should_have_ended(inner.should_not(be_nil))
      should_list
      outer.commit
      NoteDatabase.stored.should be_empty
      Note.list_of_rolled_back.should eq(["undone"])
    end
  end

  it "has ended after the block of with_connection" do
    NoteDatabase.prepare do
      list_of_transactions = [] of DB::Transaction
      list_of_handles = [] of Grant::Transaction::Handle
      expect_raises(Grant::Transaction::LeftOpenError, LEFT_OPEN) do
        Note.with_connection do |raw|
          3.times do
            list_of_transactions << raw.begin_transaction
            list_of_handles << innermost_handle
          end
        end
      end

      list_of_transactions.each { |transaction| should_have_ended(transaction) }
      list_of_handles.each { |handle| should_have_ended(handle) }
      Note.with_connection { |raw| NoteDatabase.should_take_new_work(raw) }
    end
  end
end
