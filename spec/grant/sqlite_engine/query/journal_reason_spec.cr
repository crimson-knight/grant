require "spec"
require "../../../../src/grant/sqlite_engine"

private alias Reason = Grant::SQLiteEngine::Query::JournalReason

describe Grant::SQLiteEngine::Query::JournalReason do
  describe "#writes_more?" do
    it "is true for a statement of several rows" do
      Reason::SeveralRows.writes_more?.should be_true
    end

    context "at the boundary: an index entry computed after a REPLACE" do
      it "is true" do
        Reason::IndexComputedAfterReplace.writes_more?.should be_true
      end
    end

    context "just past the boundary: a function call" do
      it "is false" do
        Reason::FunctionCall.writes_more?.should be_false
      end
    end
  end

  describe "#may_fail?" do
    it "is true for a NOT NULL column" do
      Reason::NotNull.may_fail?.should be_true
    end

    context "at the boundary: a function call" do
      it "is true" do
        Reason::FunctionCall.may_fail?.should be_true
      end
    end

    context "just past the boundary: an index entry computed after a REPLACE" do
      it "is false" do
        Reason::IndexComputedAfterReplace.may_fail?.should be_false
      end
    end
  end

  describe "#sentence" do
    it "says what happens" do
      Reason::Check.sentence.should eq("A CHECK refuses the row.")
    end

    context "at the boundary: the first reason and the last" do
      it "has a sentence for both" do
        Reason.values.first.sentence.should eq("The statement can write several rows.")
        Reason.values.last.sentence.should eq("A program that is compiled when it fires cannot be compiled.")
      end
    end

    context "just past the boundary: every reason beside the others" do
      it "has a sentence of its own, and brings one of the two" do
        Reason.values.map(&.sentence).should_not contain("")
        Reason.values.map(&.sentence).uniq.size.should eq(Reason.values.size)
        Reason.values.each { |reason| (reason.writes_more? ^ reason.may_fail?).should be_true, reason.to_s }
      end
    end
  end
end
