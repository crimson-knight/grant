require "../../spec_helper"
require "./driver_transaction_walk"

# The most moves in one case, and how many cases that makes. A server answers
# over a socket, so it gets fewer.
private WALK_LIMIT      = CURRENT_ADAPTER == "sqlite" ? 6 : 5
private NUMBER_OF_CASES = CURRENT_ADAPTER == "sqlite" ? 47_926 : 5_305

describe "crystal-db's transaction and Grant's in every order on one connection" do
  it "keeps every rule" do
    DriverTransactionDatabase.prepare(in_memory: true) do
      report = DriverTransactionWalk.walk(WALK_LIMIT)

      report.list_of_failures.should be_empty
      report.number_of_cases.should eq(NUMBER_OF_CASES)
    end
  end

  DriverTransactionWalk::FAULTS.each do |rule, fault|
    it "finds a version that #{fault.to_s.underscore.gsub('_', ' ')}" do
      DriverTransactionDatabase.prepare(in_memory: true) do
        DriverTransactionWalk.first_failure(5, rule).should_not be_nil
      end
    end
  end
end
