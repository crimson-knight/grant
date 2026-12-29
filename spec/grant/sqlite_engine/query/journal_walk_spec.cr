require "spec"
require "../../../support/sqlite_engine/journal_walk"

# Every combination of statement, OR clause, triggers, foreign key and table
# that support/sqlite_engine/journal_walk.cr declares. The reasons the engine
# finds are held against the walk's own rules, and the rules against C. The
# statements are only planned here; no row is written.
private module JournalWalkFixture
  # The combinations. A fact that is added or lost changes the number.
  CASES = 85_728_u32
  # Those C runs: a trigger that does not compile stops it.
  CASES_IN_C = 80_400_u32

  # An engine with one fault: it overlooks *dropped*, or it finds *added* in
  # every statement.
  class FaultyCoding < JournalFlags::Query::JournalCoding
    def initialize(session : JournalFlags::Query::Session, @dropped : JournalWalk::Reason? = nil, added : JournalWalk::Reason? = nil)
      super(session, lists_every_reason: true)
      record(added) if added
    end

    protected def record(reason : JournalWalk::Reason) : Nil
      super unless reason == @dropped
    end
  end

  # The engine's answer to every case: by the walk that ends early, and all
  # the reasons. Worked out once for all examples.
  class_getter list_of_answers : Array({JournalWalk::Case, Bool, Array(JournalWalk::Reason)}) do
    list = [] of {JournalWalk::Case, Bool, Array(JournalWalk::Reason)}
    JournalWalk.each_engine_case { |engine, item| list << {item, engine.journal?(item.statement), engine.reasons(item.statement)} }
    list
  end

  # What is wrong with the reasons *found* for *item*, one line for each.
  def self.list_of_faults(item : JournalWalk::Case, found : Array(JournalWalk::Reason)) : Array(String)
    expected = JournalWalk.reasons(item)
    (expected - found).map { |reason| "overlooked: #{reason.sentence} #{item}" } +
      (found - expected).map { |reason| "found without cause: #{reason.sentence} #{item}" }
  end

  # The first fault the walk finds in the engine that the block builds.
  def self.first_fault(& : JournalFlags::Query::Session -> JournalFlags::Query::JournalCoding) : String?
    JournalWalk.each_engine_case do |engine, item|
      list = list_of_faults(item, engine.reasons(item.statement, yield engine.session))
      return list.first unless list.empty?
    end
  end
end

private alias Fixture = JournalWalkFixture

describe Grant::SQLiteEngine::Query::JournalCoding do
  describe "#reasons" do
    it "are the walk's own in every combination" do
      Fixture.list_of_answers.flat_map { |item, _, found| Fixture.list_of_faults(item, found) }.first(20).should eq([] of String)
    end

    context "at the boundary: every declared fact is walked" do
      it "answers for all of the combinations" do
        Fixture.list_of_answers.size.should eq(Fixture::CASES)
      end

      # A reason that never holds, or always, is not proved.
      JournalWalk::Reason.each do |reason|
        it "meets cases with and without the reason: #{reason.sentence}" do
          with_it, without_it = Fixture.list_of_answers.partition { |_, _, found| found.includes?(reason) }
          with_it.should_not be_empty
          without_it.should_not be_empty
        end
      end
    end

    context "just past the boundary: the engine has one fault" do
      JournalWalk::Reason.each do |reason|
        it "names the reason it overlooks: #{reason.sentence}" do
          fault = Fixture.first_fault { |session| Fixture::FaultyCoding.new(session, dropped: reason) }
          fault.should_not be_nil
          fault.to_s.should start_with("overlooked: #{reason.sentence} ")
        end

        it "names the reason it finds without cause: #{reason.sentence}" do
          fault = Fixture.first_fault { |session| Fixture::FaultyCoding.new(session, added: reason) }
          fault.should_not be_nil
          fault.to_s.should start_with("found without cause: #{reason.sentence} ")
        end
      end
    end
  end

  describe "#journal?" do
    it "gives the same answer when it ends early" do
      Fixture.list_of_answers.reject { |_, journal, found| journal == JournalWalk.journal?(found) }
        .first(5).map(&.[0].to_s).should eq([] of String)
    end

    context "at the boundary: a statement can write more, or can fail" do
      it "is false with one of the two" do
        list = Fixture.list_of_answers.select { |_, _, found| found.any?(&.writes_more?) ^ found.any?(&.may_fail?) }
        list.should_not be_empty
        list.any?(&.[1]).should be_false
      end
    end

    # Without a reason some statement gets another answer, or it proves
    # nothing about the journal.
    context "just past the boundary: one reason does not count" do
      JournalWalk::Reason.each do |reason|
        it "changes an answer without the reason: #{reason.sentence}" do
          Fixture.list_of_answers.any? { |_, journal, found| journal != JournalWalk.journal?(found - [reason]) }.should be_true
          Fixture.list_of_answers.all? { |_, journal, found| journal == JournalWalk.journal?(found - [reason]) }.should be_false
        end
      end
    end
  end
end

describe "The rules of the statement journal, next to C" do
  if SQLiteEngineReferenceLibrary.linked?
    it "are C's own in every combination" do
      count = 0_u32
      list_of_faults = [] of String
      JournalWalk.each_reference_case do |database, item|
        count += 1
        expected = JournalWalk.journal?(JournalWalk.reasons(item))
        next if database.journal?(item.statement) == expected
        list_of_faults << "#{expected ? "C has no journal" : "C has a journal"}: #{item}"
      end
      list_of_faults.first(20).should eq([] of String)
      count.should eq(Fixture::CASES_IN_C)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("are C's own in every combination")
  end
end
