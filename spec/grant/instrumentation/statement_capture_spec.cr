require "../../spec_helper"
require "../../support/association_query_counter"
require "../../support/relation_sql_capture"

# Logs one finished statement that took *duration*, as Grant's executors do.
private def log_statement(duration : Time::Span) : Nil
  executor = Grant::Query::Executor::List(Teacher).new("SELECT 1", [] of Grant::Columns::Type)
  executor.log_query_with_timing("SELECT 1", [] of Grant::Columns::Type, duration, 1, "Teacher")
end

describe "The spec helpers that count SQL statements" do
  {"at the slow-query limit"        => 100.milliseconds,
   "just past the slow-query limit" => 100.milliseconds + 1.nanosecond,
  }.each do |name, duration|
    it "capture_sql gives a statement #{name}" do
      capture_sql { log_statement(duration) }.should eq(["SELECT 1"])
    end

    it "AssociationQueryCounter counts a statement #{name}" do
      AssociationQueryCounter.selects { log_statement(duration) }.should eq(1)
    end
  end
end
