require "../../spec_helper"
require "./driver_transaction_walk"

# The most moves in one case, and how many cases that makes. A server answers
# over a socket, so it gets fewer.
private WALK_LIMIT      = CURRENT_ADAPTER == "sqlite" ? 6 : 5
private NUMBER_OF_CASES = CURRENT_ADAPTER == "sqlite" ? 19_394 : 2_422

describe "crystal-db's transaction and Grant's in every order on one connection" do
  it "keeps every rule" do
    DriverTransactionDatabase.prepare(in_memory: true) do
      DriverTransactionNote.with_connection do |raw|
        report = DriverTransactionWalk.walk(raw, WALK_LIMIT)

        report.list_of_failures.should be_empty
        report.number_of_cases.should eq(NUMBER_OF_CASES)
      end
    end
  end

  DriverTransactionWalk::FAULTS.each do |rule, fault|
    it "finds a version that #{fault.to_s.underscore.gsub('_', ' ')}" do
      DriverTransactionDatabase.prepare(in_memory: true) do
        DriverTransactionNote.with_connection do |raw|
          DriverTransactionWalk.first_failure(raw, 5, rule).should_not be_nil
        end
      end
    end
  end
end
