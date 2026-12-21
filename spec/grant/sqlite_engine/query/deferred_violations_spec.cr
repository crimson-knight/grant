require "spec"
require "../../../../src/grant/sqlite_engine"

describe Grant::SQLiteEngine::Query::DeferredViolations do
  describe "#refuse_commit?" do
    it "refuses a count above zero" do
      Grant::SQLiteEngine::Query::DeferredViolations.new(1_i64, 0_i64).refuse_commit?.should be_true
    end

    context "at the boundary: one below zero" do
      it "refuses it" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(0_i64, -1_i64).refuse_commit?.should be_true
      end
    end

    context "just past the boundary: two counts that add up to zero" do
      it "lets the transaction commit" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(1_i64, -1_i64).refuse_commit?.should_not be_true
      end
    end
  end

  describe "#none?" do
    it "finds nothing counted in a new transaction" do
      Grant::SQLiteEngine::Query::DeferredViolations.new.none?.should be_true
    end

    context "at the boundary: one violation of an immediate key" do
      it "finds it" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(0_i64, 1_i64).none?.should be_false
      end
    end

    context "just past the boundary: two counts that add up to zero" do
      it "finds them" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(1_i64, -1_i64).none?.should_not be_true
      end
    end
  end
end
