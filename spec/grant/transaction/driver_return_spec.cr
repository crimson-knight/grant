require "log/spec"
require "../../spec_helper"
require "../../support/failing_transaction_log"
require "../../support/refused_statement"
require "./driver_transaction_note"

private alias Note = DriverTransactionNote
private alias NoteDatabase = DriverTransactionDatabase

# What fails at the outer ROLLBACK. When the database refuses it, the transaction
# stays open there. When a log backend raises, Grant sends it all the same.
private enum Failing
  Database
  Log
end

private def with_failing_rollback(failing : Failing, failure : ::Exception, &block : ->) : Nil
  if failing.log?
    FailingTransactionLog.refuse(["ROLLBACK"], failure) { block.call }
  else
    refuse = ->(statement : String) : Nil { raise failure if statement == "ROLLBACK" }
    RefusedStatement.listen(refuse) { block.call }
  end
end

private def check_next_borrower : Nil
  Grant::Transaction.in_explicit_transaction?.should be_false
  NoteDatabase.number_of_held_connections.should eq(0)
  NoteDatabase.stored.should be_empty
  done = Channel(Exception?).new
  spawn do
    Note.with_connection { |raw| NoteDatabase.write_raw(raw, "plain") }
    done.send(nil)
  rescue error
    done.send(error)
  end
  if error = done.receive
    raise error
  end
  NoteDatabase.stored.should eq(["plain"])
  Note.create!(body: "save")
  NoteDatabase.stored.should eq(["plain", "save"])
end

private def competing_begin(raw : DB::Connection) : Exception?
  done = Channel(Exception?).new
  spawn do
    raw.transaction { NoteDatabase.write_raw(raw, "other") }
    done.send(nil)
  rescue error
    done.send(error)
  end
  done.receive
end

describe "returning a lent connection" do
  {"3a Grant", "3b driver"}.each do |owner|
    it "refuses the second fiber before BEGIN under #{owner}" do
      NoteDatabase.prepare do
        other = nil.as(Exception?)
        seen = [] of String
        expect_raises(IndexError, "the owner failed") do
          Note.with_connection do |raw|
            work = -> do
              Note.create!(body: "owner")
              other = competing_begin(raw)
              seen = NoteDatabase.stored
              raise IndexError.new("the owner failed")
            end
            owner == "3a Grant" ? Note.transaction { work.call } : raw.transaction { work.call }
          end
        end
        other.should be_a(DB::Error)
        other.try(&.message).should eq("There is an existing transaction in this connection")
        seen.should be_empty
        check_next_borrower
      end
    end
  end

  {false, true}.each do |raises|
    it "4a settles a callback transaction after closing, callback raises = #{raises}" do
      NoteDatabase.prepare do
        closed = [] of Bool
        expect_raises(Grant::Transaction::LeftOpenError, "A transaction opened with begin_transaction was still open when the block that lent its connection ended") do
          Note.with_connection do |raw|
            raw.begin_transaction
            Grant::Transaction.current_handle.after_rollback do
              closed << raw.closed?
              raw.begin_transaction
              NoteDatabase.write_raw(raw, "callback")
              Grant::Transaction.current_handle.after_rollback { closed << raw.closed? }
              raise ArgumentError.new("callback failed") if raises
            end
          end
        end
        closed.should eq([false, true])
        check_next_borrower
      end
    end
  end

  Failing.each do |failing|
    {"5e block", "5f lent", "5h manual", "driver"}.each do |route|
      it "stores nothing later when the #{failing.to_s.downcase} fails at ROLLBACK, through #{route}" do
        NoteDatabase.prepare do
          lent = nil.as(DB::Connection?)
          work = -> do
            Note.transaction do
              Note.with_connection { |raw| lent = raw }
              Note.create!(body: "undone")
              raise Grant::Transaction::Rollback.new
            end
          end
          expect_raises(ArgumentError, "it is full") do
            with_failing_rollback(failing, ArgumentError.new("it is full")) do
              case route
              when "5e block"
                work.call
              when "5f lent"
                Note.with_connection { work.call }
              when "5h manual"
                handle = Note.connection.begin_transaction
                Note.with_connection { |raw| lent = raw }
                Note.create!(body: "undone")
                handle.rollback
              else
                Note.with_connection do |raw|
                  lent = raw
                  tx = raw.begin_transaction
                  NoteDatabase.write_raw(raw, "undone")
                  tx.rollback
                end
              end
            end
          end
          lent.should_not(be_nil).closed?.should eq(failing.database?)
          check_next_borrower
        end
      end
    end
  end

  it "5g closes before an app rescues inside the lending block" do
    NoteDatabase.prepare do
      with_failing_rollback(Failing::Database, IO::Error.new("No space left on device")) do
        Note.with_connection do |raw|
          expect_raises(IO::Error, "No space left on device") do
            Note.transaction do
              Note.create!(body: "undone")
              raise Grant::Transaction::Rollback.new
            end
          end
          raw.closed?.should be_true
          expect_raises(DB::Error, "Connection discarded after transaction cleanup") { raw.exec("SELECT 1") }
        end
      end
      check_next_borrower
    end
  end

  it "refuses another fiber while BEGIN is deferred, then lets the owner finish" do
    NoteDatabase.prepare do
      Note.with_connection do |raw|
        Grant::Transaction.run(NoteDatabase.adapter, Grant::Transaction::Options.new(lazy_begin: true)) do
          competing_begin(raw).should_not(be_nil).message.should eq("There is an existing transaction in this connection")
          raw.grant_in_transaction?.should be_false
          Note.create!(body: "owner")
          raw.grant_in_transaction?.should be_true
          raise Grant::Transaction::Rollback.new
        end
        raw.grant_in_transaction?.should be_false
      end
      check_next_borrower
    end
  end

  it "ends a driver block and its last savepoint through Grant.connection" do
    NoteDatabase.prepare do
      manager = Grant.connection("driver_transaction")
      Note.with_connection do |raw|
        raw.transaction do |outer|
          inner = raw.begin_transaction
          NoteDatabase.write_raw(raw, "discard")
          manager.rollback
          inner.closed?.should be_true
          outer.closed?.should be_false
          next_inner = raw.begin_transaction
          NoteDatabase.write_raw(raw, "keep")
          manager.commit
          next_inner.closed?.should be_true
          NoteDatabase.stored.should be_empty
          manager.commit
          outer.closed?.should be_true
          :kept
        end.should eq(:kept)
        raw.transaction do |outer|
          NoteDatabase.write_raw(raw, "discard")
          manager.rollback
          outer.closed?.should be_true
        end
      end
      NoteDatabase.stored.should eq(["keep"])
      NoteDatabase.number_of_held_connections.should eq(0)
    end
  end

  it "discards raw BEGIN at return and preserves the block's own error" do
    NoteDatabase.prepare do
      lent = nil.as(DB::Connection?)
      expect_raises(IndexError, "first") do
        Note.with_connection do |raw|
          lent = raw
          begin_sql(raw)
          NoteDatabase.write_raw(raw, "lost")
          raise IndexError.new("first")
        end
      end
      lent.should_not(be_nil).closed?.should be_true
      expect_raises(Grant::Transaction::LeftOpenError, "still open") do
        Note.with_connection do |raw|
          lent = raw
          begin_sql(raw)
          NoteDatabase.write_raw(raw, "lost")
        end
      end
      lent.should_not(be_nil).closed?.should be_true
      check_next_borrower
    end
  end

  if CURRENT_ADAPTER != "mysql"
    it "discards a connection after a BEGIN sent as a statement of its own" do
      NoteDatabase.prepare do
        lent = Note.with_connection(&.itself)
        expect_raises(Grant::Transaction::LeftOpenError, "still open") { Note.exec("BEGIN") }
        lent.closed?.should be_true
        check_next_borrower
      end
    end
  end

  it "keeps the database's behavior for driver BEGIN after raw BEGIN" do
    NoteDatabase.prepare do
      Note.with_connection do |raw|
        begin_sql(raw)
        if CURRENT_ADAPTER == "sqlite"
          expect_raises(Grant::StatementInvalid, "cannot start a transaction within a transaction") { raw.begin_transaction }
          raw.exec("ROLLBACK")
        else
          raw.begin_transaction.rollback
        end
      end
      check_next_borrower
    end
  end

  if CURRENT_ADAPTER == "pg"
    it "closes an unread query within ten seconds and preserves the first error" do
      NoteDatabase.prepare do
        done = Channel(Exception?).new
        spawn do
          expect_raises(IndexError, "first") do
            Note.with_connection do |raw|
              raw.transaction do
                NoteDatabase.write_raw(raw, "lost")
                raw.query("SELECT 1")
                raise IndexError.new("first")
              end
            end
          end
          done.send(nil)
        rescue error
          done.send(error)
        end
        select
        when result = done.receive
          raise result if result
        when timeout(10.seconds)
          fail "return waited for an unread result"
        end
        check_next_borrower
      end
    end
  end
end

private def begin_sql(raw : DB::Connection) : Nil
  CURRENT_ADAPTER == "mysql" ? raw.unprepared.exec("BEGIN") : raw.exec("BEGIN")
end

describe Grant::Transaction::ConnectionRule do
  it "accepts both boundaries of an Array mark and refuses the first unrepresentable size" do
    Grant::Transaction::ConnectionRule.handle_mark(0_u32).should eq(0_u32)
    Grant::Transaction::ConnectionRule.handle_mark(2_147_483_647_u32).should eq(2_147_483_647_u32)
    expect_raises(ArgumentError, "Savepoint mark exceeds Int32::MAX") do
      Grant::Transaction::ConnectionRule.handle_mark(2_147_483_648_u32)
    end
  end
end

# Counts the driver's COM_PING calls on this session only, including calls
# made by the return path after the app's block.
class MySql::Connection
  property probe_count : UInt8? = nil

  def grant_transaction_open_on_server? : Bool?
    if count = @probe_count
      @probe_count = count + 1_u8
    end
    previous_def
  end
end

if CURRENT_ADAPTER == "mysql"
  describe "MySQL status requests" do
    it "asks only after a statement on a loan or a failed end" do
      NoteDatabase.prepare do
        raw = Note.with_connection(&.itself)
        raise "Expected a MySQL connection" unless raw.is_a?(MySql::Connection)
        raw.probe_count = 0_u8
        NoteDatabase.adapter.open("SELECT 1", &.scalar("SELECT 1"))
        Note.with_connection { |session| session.transaction { session.scalar("SELECT 1") } }
        Note.with_connection { |session| session.transaction { raise DB::Rollback.new } }
        raw.probe_count.should eq(0)
        Note.with_connection(&.scalar("SELECT 1"))
        raw.probe_count.should eq(1)
        expect_raises(ArgumentError, "it is full") do
          with_failing_rollback(Failing::Database, ArgumentError.new("it is full")) do
            Note.with_connection(&.begin_transaction.rollback)
          end
        end
        raw.probe_count.should eq(2)
        raw.closed?.should be_true
        check_next_borrower
      end
    end

    it "asks after a statement of its own that can begin a transaction" do
      NoteDatabase.prepare do
        NoteDatabase.with_second_connection do |second|
          second.using_connection(&.unprepared.exec("DROP PROCEDURE IF EXISTS driver_transaction_begins"))
          second.using_connection(&.unprepared.exec("CREATE PROCEDURE driver_transaction_begins() BEGIN START TRANSACTION; INSERT INTO driver_transaction_notes (body) VALUES ('lost'); END"))
        end
        begin
          raw = Note.with_connection(&.itself)
          raise "Expected a MySQL connection" unless raw.is_a?(MySql::Connection)
          raw.probe_count = 0_u8
          Note.create!(body: "kept").update!(body: "changed")
          Note.where(body: "changed").delete_all
          raw.probe_count.should eq(0)
          expect_raises(Grant::Transaction::LeftOpenError, "still open") do
            Note.exec("CALL driver_transaction_begins()")
          end
          raw.probe_count.should eq(1)
          raw.closed?.should be_true
          expect_raises(Grant::StatementInvalid, "prepared statement protocol") { Note.exec("BEGIN") }
          check_next_borrower

          # A list of schema statements is judged by all of them, not by its first.
          raw = Note.with_connection(&.itself)
          expect_raises(Grant::Transaction::LeftOpenError, "still open") do
            Grant::Schema::AdapterStatements.new(Note.adapter).execute_batch(["DELETE FROM driver_transaction_notes", "CALL driver_transaction_begins()"])
          end
          raw.closed?.should be_true
          check_next_borrower
        ensure
          NoteDatabase.with_second_connection(&.using_connection(&.unprepared.exec("DROP PROCEDURE driver_transaction_begins")))
        end
      end
    end
  end
end

describe Grant::Adapter::PoolSupport do
  describe ".leaves_no_transaction?" do
    it "tells an INSERT from a CALL" do
      Grant::Adapter::PoolSupport.leaves_no_transaction?("INSERT INTO a VALUES (1)").should be_true
      Grant::Adapter::PoolSupport.leaves_no_transaction?("CALL a()").should be_false
    end

    context "at the boundary, a statement that ends with its own work" do
      it "asks nothing" do
        {"SELECT 1", " \n\tselect 1", "INSERT INTO a VALUES (1)", "UPDATE a SET b = 1", "delete from a", "REPLACE INTO a VALUES (1)", "WITH a AS (SELECT 1) SELECT * FROM a", "SHOW TABLES", "EXPLAIN SELECT 1", "SELECT(1)", "SELECT", "\v\fselect 1"}.each do |sql|
          Grant::Adapter::PoolSupport.leaves_no_transaction?(sql).should be_true, sql
        end
      end
    end

    context "just past the boundary, any other text" do
      it "asks" do
        {"", " ", "BEGIN", "START TRANSACTION", "CALL a()", "SET autocommit = 0", "SELECTED", "SELECT_1", "SELECT1", "SELECTé", "/* a */ SELECT 1"}.each do |sql|
          Grant::Adapter::PoolSupport.leaves_no_transaction?(sql).should be_false, sql
        end
      end
    end
  end
end

describe "the owner and the last server answer" do
  {true, false}.each do |commit|
    it "lets a second fiber end the owner's handle, commit = #{commit}" do
      NoteDatabase.prepare do
        Note.with_connection do |raw|
          transaction = raw.begin_transaction
          NoteDatabase.write_raw(raw, "owner")
          done = Channel(Exception?).new
          spawn do
            commit ? transaction.commit : transaction.rollback
            done.send(nil)
          rescue error
            done.send(error)
          end
          if error = done.receive
            raise error
          end
          transaction.closed?.should be_true
          raw.grant_transaction_owner.should be_nil
          Grant::Transaction.in_explicit_transaction?.should be_false
        end
        NoteDatabase.stored.should eq(commit ? ["owner"] : [] of String)
        NoteDatabase.number_of_held_connections.should eq(0)
      end
    end
  end

  # A SQLite connection has no answer under way, so it goes back as it is.
  it "lends a working connection after a read of its own left its rows unread" do
    NoteDatabase.prepare do
      Log.capture("grant") do |logs|
        connection = NoteDatabase.adapter.open("SELECT 1") do |raw|
          raw.query("SELECT 1")
          raw
        end
        if CURRENT_ADAPTER == "sqlite"
          connection.closed?.should be_false
        else
          connection.closed?.should be_true
          logs.check(:warn, /transaction state was unknown/)
        end
        logs.empty
      end
      check_next_borrower
    end
  end

  if CURRENT_ADAPTER != "sqlite"
    it "warns once and closes a session with an unread result and no note" do
      NoteDatabase.prepare do
        Log.capture("grant") do |logs|
          connection = Note.with_connection do |raw|
            raw.query("SELECT 1")
            raw
          end
          connection.closed?.should be_true
          logs.check(:warn, /transaction state was unknown/)
        end
        check_next_borrower
      end
    end

    it "settles a forgotten handle with unread rows only after closing" do
      NoteDatabase.prepare do
        closed = [] of Bool
        expect_raises(Grant::Transaction::LeftOpenError, "still open") do
          Note.with_connection do |raw|
            raw.begin_transaction
            Grant::Transaction.current_handle.after_rollback { closed << raw.closed? }
            raw.query("SELECT 1")
          end
        end
        closed.should eq([true])
        check_next_borrower
      end
    end
  end
end

describe "transaction decision storage" do
  it "keeps holder, note, move, server state and action to one byte each" do
    sizeof(Grant::Transaction::ConnectionRule::Holder).should eq(1)
    sizeof(Grant::Transaction::ConnectionRule::Note).should eq(1)
    sizeof(Grant::Transaction::ConnectionRule::Move).should eq(1)
    sizeof(Grant::Transaction::ServerState).should eq(1)
    sizeof(Grant::Transaction::ConnectionRule::Action).should eq(1)
  end
end
