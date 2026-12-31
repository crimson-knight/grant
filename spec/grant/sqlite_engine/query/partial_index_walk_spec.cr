require "spec"
require "../../../support/sqlite_engine/partial_index_walk"

# Every statement and index support/sqlite_engine/partial_index_walk.cr
# declares, against its rules. The statements are planned and never run.
private module PartialIndexWalkFixture
  class_getter list_of_statements : Array(PartialIndexWalk::Statement) { PartialIndexWalk.reached }

  # Grant's answers, worked out once for all examples.
  class_getter grant : Array({PartialIndexWalk::Statement, Bool}) { PartialIndexWalk.runs_of_grant(list_of_statements) }
end

private alias Fixture = PartialIndexWalkFixture

describe Grant::SQLiteEngine::Query::PartialIndexUse do
  describe ".never_usable?" do
    it "follows the rules for every statement the moves reach" do
      PartialIndexWalk.first_faults(Fixture.grant, open_runs: true).should eq([] of String)
    end

    context "at the boundary: every declared fact is walked" do
      # A fact that is added or lost changes the number.
      it "answers for all of the statements" do
        Fixture.grant.size.should eq(210_834_u32)
      end
    end

    # A rule that is left out has to change an answer, or it proves nothing.
    context "just past the boundary: one rule is left out" do
      PartialIndexWalk::Rule.each do |rule|
        it "misses the rule: #{rule.sentence}" do
          PartialIndexWalk.first_faults(Fixture.grant, open_runs: true, broken: rule, limit: 1).should_not be_empty
        end
      end
    end
  end
end

describe "The rules of a partial index hint, next to C" do
  if SQLiteEngineReferenceLibrary.linked?
    it "refuse only what C refuses, and prove only what C runs" do
      list_of_runs = PartialIndexWalk.runs_of_c(Fixture.list_of_statements)
      PartialIndexWalk.first_faults(list_of_runs, open_runs: false).should eq([] of String)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("refuse only what C refuses, and prove only what C runs")
  end
end
