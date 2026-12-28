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
      Fixture.engine.size.should eq(Fixture::CASES)
      JournalWalk.list_of_faults(Fixture.engine).first(5).should eq([] of String)
    end

    # A rule that is left out has to change an answer, or it proves nothing.
    JournalWalk::RULES.each do |rule|
      it "needs the rule: #{rule.sentence}" do
        first_fault = JournalWalk.list_of_faults(Fixture.engine, broken: rule).first? || "no fault"
        first_fault.should start_with("Without \"#{rule.sentence}\" no journal is expected, but there is one: ")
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
