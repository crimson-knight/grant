require "spec"
require "../../../support/sqlite_engine/journal_walk"

# Every combination of statement, OR clause, trigger, foreign key and table
# that support/sqlite_engine/journal_walk.cr declares, against its rules.
# The engine only plans the statements here; no row is written.
private module JournalWalkFixture
  # 176 schemas with 74 statements each. A fact that is added or lost
  # changes the number.
  CASES = 13_024

  # Grant's answers, worked out once for all examples.
  class_getter engine : Array({JournalWalk::Case, Bool}) { JournalWalk.answers(JournalFlags::Engine) }
end

private alias Fixture = JournalWalkFixture

describe Grant::SQLiteEngine::Query::JournalCoding do
  describe "#journal?" do
    it "follows the rules in every combination" do
      JournalWalk.list_of_faults(Fixture.engine).first(5).should eq([] of String)
    end

    context "at the boundary: every declared fact is walked" do
      it "answers for all of the combinations" do
        Fixture.engine.size.should eq(Fixture::CASES)
      end
    end

    # A rule that is left out has to change an answer, or it proves nothing.
    context "just past the boundary: one rule is left out" do
      JournalWalk::RULES.each do |rule|
        it "misses the rule: #{rule.sentence}" do
          list_of_faults = JournalWalk.list_of_faults(Fixture.engine, broken: rule)
          list_of_faults.should_not be_empty
          list_of_faults.first.should start_with("Without \"#{rule.sentence}\" no journal is expected, but there is one: ")
        end
      end
    end
  end
end

describe "The rules of the statement journal, next to C" do
  if SQLiteEngineReferenceLibrary.linked?
    it "are C's own in every combination" do
      list_of_answers = JournalWalk.answers(JournalFlags::Reference)
      list_of_answers.size.should eq(Fixture::CASES)
      JournalWalk.list_of_faults(list_of_answers).first(5).should eq([] of String)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("are C's own in every combination")
  end
end
