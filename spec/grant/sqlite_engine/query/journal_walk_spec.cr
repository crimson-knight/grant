require "spec"
require "../../../support/sqlite_engine/journal_walk"

# The complete production walk, its early exit and the independent result
# of running each compilable case under the reference length limit.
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

  record Answer, item : JournalWalk::Case, fast : Bool, reasons : Array(JournalWalk::Reason), reference : Bool? do
    def journal? : Bool
      reasons.any?(&.writes_more?) && reasons.any?(&.may_fail?)
    end

    # A witness has exactly one reason for the flag under test.
    def depends_on?(reason : JournalWalk::Reason) : Bool
      return false unless journal? && reasons.includes?(reason)
      reasons.none? { |other| other != reason && other.writes_more? == reason.writes_more? }
    end
  end

  class_getter list_of_answers : Array(Answer) do
    list = [] of Answer
    JournalWalk.each_answer { |item, fast, reasons, reference| list << Answer.new(item, fast, reasons, reference) }
    list
  end

  # Change the actual decision, using the same input that C ran. A broken
  # trigger cannot run in C, so its preparation reasons have only the
  # complete Grant pass as a control.
  def self.fault_matches?(reason : JournalWalk::Reason, drop : Bool) : Bool
    list = list_of_answers
    witness = list.find do |answer|
      next false if SQLiteEngineReferenceLibrary.linked? && answer.reference.nil?
      drop ? answer.depends_on?(reason) : (!answer.journal? && answer.reasons.any? { |other| other.writes_more? != reason.writes_more? })
    end
    if drop && (reason.step_does_not_compile? || reason.late_program_fails?)
      witness ||= list.find(&.depends_on?(reason))
    end
    raise "No witness for #{reason.sentence}" unless witness
    engine = JournalFlags::Engine.new(witness.item.schema.list_of_statements)
    begin
      coding = drop ? FaultyCoding.new(engine.session, dropped: reason) : FaultyCoding.new(engine.session, added: reason)
      found = engine.reasons(witness.item.statement, coding)
      found.includes?(reason).should eq(!drop), reason.sentence
      expected = witness.reference.nil? ? witness.fast : witness.reference
      coding.journal? == expected
    ensure
      engine.close
    end
  end
end

private alias Fixture = JournalWalkFixture

describe Grant::SQLiteEngine::Query::JournalCoding do
  describe "#reasons" do
    it "lists each reason once in declaration order" do
      Fixture.list_of_answers.all? { |answer| answer.reasons == answer.reasons.uniq.sort_by(&.value) }.should be_true
    end

    context "at the boundary: every declared fact is walked" do
      it "answers for all combinations" do
        Fixture.list_of_answers.size.should eq(Fixture::CASES)
      end

      JournalWalk::Reason.each do |reason|
        it "meets cases with and without the reason: #{reason.sentence}" do
          list = Fixture.list_of_answers
          list.any?(&.reasons.includes?(reason)).should be_true
          list.all?(&.reasons.includes?(reason)).should be_false
        end
      end
    end

    context "just past the boundary: the engine has one fault" do
      JournalWalk::Reason.each do |reason|
        it "detects an omitted reason: #{reason.sentence}" do
          Fixture.fault_matches?(reason, drop: true).should be_false, reason.sentence
        end

        it "detects a spurious reason: #{reason.sentence}" do
          Fixture.fault_matches?(reason, drop: false).should be_false, reason.sentence
        end
      end
    end
  end

  describe "#journal?" do
    it "requires both flags on the complete pass" do
      Fixture.list_of_answers.reject { |answer| answer.fast == answer.journal? }.should be_empty
    end

    if SQLiteEngineReferenceLibrary.linked?
      it "matches C's transaction state after the failure" do
        list = Fixture.list_of_answers.reject(&.reference.nil?)
        list.size.should eq(Fixture::CASES_IN_C)
        list.reject { |answer| answer.reference == answer.fast }.first(5).map(&.item.to_s).should eq([] of String)
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("C's transaction state after the failure")
    end

    context "at the boundary: only one flag" do
      it "requires both flags" do
        list = Fixture.list_of_answers.select { |answer| answer.reasons.any?(&.writes_more?) ^ answer.reasons.any?(&.may_fail?) }
        list.should_not be_empty
        list.any?(&.fast).should be_false
      end
    end

    context "just past the boundary: one reason does not count" do
      JournalWalk::Reason.each do |reason|
        it "changes an answer without the reason: #{reason.sentence}" do
          Fixture.list_of_answers.none?(&.depends_on?(reason)).should be_false
        end
      end
    end
  end
end
