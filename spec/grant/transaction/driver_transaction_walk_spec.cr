require "../../spec_helper"
require "./driver_transaction_walk"

private alias Walk = DriverTransactionWalk
private alias Rule = Grant::Transaction::ConnectionRule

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
  it "keeps every rule for each holder, note, move and answer of the server" do
    number_of_questions, broken = Walk.walk_boundaries
    broken.should be_empty
    number_of_questions.should eq(252)
  end

  it "refuses a fiber that was lent nothing, whatever is noted" do
    {Rule::Note::Starting, Rule::Note::Grant, Rule::Note::Driver}.each do |note|
      Rule.decide(Rule::Holder::Nobody, note, Rule::Move::Begin) { raise "asked the server" }.should eq(Rule::Action::Refuse)
    end
  end

  it "refuses to begin while BEGIN is under way on the same fiber" do
    DriverTransactionDatabase.prepare do
      raw = DriverTransactionNote.with_connection(&.itself)
      answers = [] of String
      begin_too = ->(statement : String) do
        # Grant's own block sends START TRANSACTION to MySQL.
        begins = statement.starts_with?("BEGIN") || statement == "START TRANSACTION"
        answers << Walk.answer { raw.begin_transaction } if begins && answers.size < 2
        nil
      end
      RefusedStatement.listen(begin_too) do
        DriverTransactionNote.transaction { DriverTransactionNote.create!(body: "not lent") }
        DriverTransactionNote.with_connection(&.transaction { DriverTransactionNote.create!(body: "lent") })
      end
      answers.should eq(["DB::Error: There is an existing transaction in this connection"] * 2)
      DriverTransactionDatabase.stored.should eq(["lent", "not lent"])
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

  # The class and the whole message of the error that the block raises.
  def self.answer(& : -> _) : String
    yield
    "no error"
  rescue error
    "#{error.class}: #{error.message}"
  end

  # Intercepts exactly one control statement. A refused command exercises a
  # real server error. Only the lost-answer case transmits the requested end.
  class InterruptEnd
    getter? triggered = false

    def initialize(@connection : DB::Connection, @statement : String, @failure : EndFailure)
    end

    def answer(statement : String) : Nil
      return if triggered? || statement != @statement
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
            refusal = Walk.answer { raw.exec("SELECT * FROM driver_missing_for_refusal") }
            transaction = raw.begin_transaction
            DriverTransactionDatabase.write_raw(raw, "before")
            interruption = Walk::InterruptEnd.new(raw, statement, failure)
            RefusedStatement.listen(->interruption.answer(String)) do
              expected = if failure.refused?
                           "Grant::StatementInvalid: #{refusal.partition(": ")[2]}"
                         elsif failure.unsent?
                           "DriverTransactionWalk::AppError: end was never sent"
                         else
                           "DriverTransactionWalk::AppError: answer unavailable"
                         end
              Walk.answer { statement == "COMMIT" ? transaction.commit : transaction.rollback }.should eq(expected)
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
