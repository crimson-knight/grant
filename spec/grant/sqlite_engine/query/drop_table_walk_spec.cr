require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/drop_table_walk"

# Every combination of foreign key action, trigger, settings and rows that
# support/sqlite_engine/drop_table_walk.cr declares, against its rules: Grant's
# engine always, and C SQLite 3.51.0 where it is linked.
private module DropTableWalkFixture
  # A fact that is added or lost changes the number.
  CASES = 90_048_u32

  # Grant's answers, worked out once for all examples.
  class_getter engine : Array({DropTableWalk::Case, DropTableWalk::Answer}) { DropTableWalk.answers(DropTableWalk::Engine) }
end

private alias Fixture = DropTableWalkFixture

describe Grant::SQLiteEngine::Query::RowWriter do
  describe "#fires_triggers?" do
    it "gives DROP TABLE the rows, the log, the counts and the errors of the rules in every combination" do
      DropTableWalk.list_of_faults(Fixture.engine).should eq([] of String)
    end

    context "at the boundary: every declared fact is walked" do
      it "answers for all of the combinations" do
        Fixture.engine.size.should eq(Fixture::CASES)
      end
    end

    # A rule that is left out has to change an answer, or it proves nothing.
    context "just past the boundary: one rule is left out" do
      DropTableWalk::Rule.each do |rule|
        it "misses the rule: #{rule.sentence}" do
          list_of_faults = DropTableWalk.list_of_faults(Fixture.engine, broken: rule, limit: 1_u8)
          list_of_faults.should_not be_empty
          list_of_faults.first.should start_with("Without \"#{rule.sentence}\" ")
        end
      end
    end
  end
end

describe DropTableWalk do
  describe ".check_limits" do
    it "starts with an empty walk" do
      DropTableWalk.check_limits(0_u8, 0_u64).should be_nil
    end

    context "at the boundary of both budgets" do
      it "allows the last step and the last byte" do
        DropTableWalk.check_limits(64_u8, 2_000_000_000_u64).should be_nil
      end
    end

    context "just past the boundary of either budget" do
      it "stops a cycle on the next step" do
        expect_raises(DropTableWalk::LimitExceeded, "DROP TABLE exceeded 64 steps in one case") do
          DropTableWalk.check_limits(65_u8, 0_u64)
        end
      end

      it "stops on the first excess byte" do
        expect_raises(DropTableWalk::LimitExceeded, "DROP TABLE walk exceeded 2 GB of heap") do
          DropTableWalk.check_limits(0_u8, 2_000_000_001_u64)
        end
      end
    end
  end
end

describe "The rules of DROP TABLE, next to C" do
  if SQLiteEngineReferenceLibrary.linked?
    it "are C's own in every combination" do
      list_of_answers = DropTableWalk.answers(DropTableWalk::Reference)
      list_of_answers.size.should eq(Fixture::CASES)
      DropTableWalk.list_of_faults(list_of_answers).should eq([] of String)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("are C's own in every combination")
  end
end
