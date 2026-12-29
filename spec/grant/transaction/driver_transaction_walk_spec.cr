require "../../spec_helper"
require "./driver_transaction_walk"

private alias Walk = DriverTransactionWalk

# The most moves in one case, the moves to take them from, and how many cases that
# makes. A server answers over a socket, so it gets fewer.
private WALKS = {
  "every move"        => {5_u8, Walk::Move.values, 9_847_u16},
  "ends and refusals" => CURRENT_ADAPTER == "sqlite" ? {7_u8, Walk::MOVES_OF_HANDLES, 7_496_u16} : {6_u8, Walk::MOVES_OF_HANDLES, 1_456_u16},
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
