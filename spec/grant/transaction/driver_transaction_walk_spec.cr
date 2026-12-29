require "../../spec_helper"
require "./driver_transaction_walk"

private alias Walk = DriverTransactionWalk

# The most moves in one case, the moves to take them from, and how many cases that
# makes. A server answers over a socket, so it gets fewer.
private WALKS = {
  "every move"        => {5_u8, Walk::Move.values, 10_301_u16},
  "ends and refusals" => CURRENT_ADAPTER == "sqlite" ? {7_u8, Walk::MOVES_OF_HANDLES, 7_770_u16} : {6_u8, Walk::MOVES_OF_HANDLES, 1_515_u16},
}
WALKS["blocks and errors"] = {6_u8, Walk::MOVES_OF_BLOCKS, 47_926_u16} if CURRENT_ADAPTER == "sqlite"

describe "crystal-db's transaction and Grant's in every order on one connection" do
  WALKS.each do |name, (limit, list_of_moves, number_of_cases)|
    it "keeps every rule in #{limit} moves: #{name}" do
      DriverTransactionDatabase.prepare(in_memory: true) do
        report = Walk.walk(limit, list_of_moves)

        report.list_of_failures.should be_empty
        report.number_of_cases.should eq(number_of_cases)
      end
    end
  end

  Walk::FAULTS.each do |rule, fault|
    it "finds a version that #{fault.to_s.underscore.gsub('_', ' ')}" do
      DriverTransactionDatabase.prepare(in_memory: true) do
        Walk.first_failure(5_u8, rule).should_not be_nil
      end
    end
  end
end

describe "the decisions at a transaction boundary" do
  it "checks every holder, note, server answer and move" do
    cases, broken = Walk.walk_returns
    cases.should eq(90)
    broken.should be_empty
  end

  Walk::RETURN_RULES.each do |fault, rule|
    it "detects #{fault} by the #{rule} rule" do
      Walk.walk_returns(fault)[1].should contain(rule)
    end
  end

  it "fails the free rule when the note is cleared and no ROLLBACK is sent" do
    DriverTransactionDatabase.prepare do
      database = DriverTransactionDatabase.adapter.database
      database.using_connection do |raw|
        CURRENT_ADAPTER == "mysql" ? raw.unprepared.exec("BEGIN") : raw.exec("BEGIN")
        raw.grant_enter_transaction
        DriverTransactionDatabase.write_raw(raw, "lost")
        raw.grant_leave_transaction
        Walk.clean_session?(raw).should be_false, Walk::RULES[:free]
        raw.close
      end
      DriverTransactionDatabase.stored.should be_empty
      DriverTransactionDatabase.number_of_held_connections.should eq(0)
    end
  end
end

module DriverTransactionWalk
  enum EndFailure : UInt8
    Refused
    Unsent
    LostAnswer
    Disconnected
  end

  # Intercepts exactly one control statement. A refused command exercises a
  # real server error. Only the lost-answer case transmits the requested end.
  class InterruptEnd < Log::Backend
    getter? triggered = false

    def initialize(@connection : DB::Connection, @statement : String, @failure : EndFailure)
      super(:direct)
    end

    def write(entry : Log::Entry) : Nil
      return if triggered? || entry.message != @statement
      @triggered = true
      case @failure
      in .refused?
        @connection.exec("SELECT * FROM driver_missing_for_refusal")
      in .lost_answer?
        CURRENT_ADAPTER == "mysql" ? @connection.unprepared.exec(@statement) : @connection.exec(@statement)
      in .disconnected?
        @connection.close
      in .unsent?
        raise AppError.new("end was never sent")
      end
      raise AppError.new("answer unavailable")
    end
  end
end

describe "each way an end can fail" do
  {"COMMIT", "ROLLBACK"}.each do |statement|
    Walk::EndFailure.each do |failure|
      it "observes the server and subsequent borrower after #{statement} #{failure}" do
        DriverTransactionDatabase.prepare do
          DriverTransactionNote.with_connection do |raw|
            transaction = raw.begin_transaction
            DriverTransactionDatabase.write_raw(raw, "before")
            interruption = Walk::InterruptEnd.new(raw, statement, failure)
            Log.builder.bind("grant.transaction", Log::Severity::Debug, interruption)
            begin
              message = if failure.refused?
                          "driver_missing_for_refusal"
                        elsif failure.unsent?
                          "end was never sent"
                        else
                          "answer unavailable"
                        end
              expect_raises(Exception, message) do
                statement == "COMMIT" ? transaction.commit : transaction.rollback
              end
            ensure
              Log.builder.unbind("grant.transaction", Log::Severity::Debug, interruption)
            end
            interruption.triggered?.should be_true
            transaction.closed?.should be_true
            raw.grant_in_transaction?.should be_false
            raw.grant_transaction_owner.should be_nil
            closed = failure.disconnected? || (statement == "ROLLBACK" && !failure.lost_answer?)
            raw.closed?.should eq(closed)
            Walk.clean_session?(raw).should be_true unless closed
          end
          expected = failure.lost_answer? && statement == "COMMIT" ? ["before"] : [] of String
          DriverTransactionDatabase.stored.should eq(expected)
          DriverTransactionNote.with_connection { |raw| DriverTransactionDatabase.write_raw(raw, "next") }
          DriverTransactionDatabase.stored.should eq(expected + ["next"])
          DriverTransactionDatabase.number_of_held_connections.should eq(0)
        end
      end
    end
  end
end
