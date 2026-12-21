require "spec"
require "../../../../src/grant/sqlite_engine"

private module PatternRangeSpec
  def self.bounds(pattern : String) : Grant::SQLiteEngine::Query::PatternRange?
    Grant::SQLiteEngine::Query::PatternMatch.index_range(pattern, Grant::SQLiteEngine::Query::PatternMatch::LIKE_RULES, 0_u8, true, Grant::SQLiteEngine::TextEncoding::UTF8, false)
  end
end

describe Grant::SQLiteEngine::Query::PatternMatch do
  describe ".index_range" do
    it "folds ASCII endpoints separately" do
      bounds = PatternRangeSpec.bounds("aPp%") || fail "missing prefix"
      bounds.lower.should eq("APP")
      bounds.upper.should eq("apq")
    end

    context "at the boundary" do
      it "carries the last continuation byte" do
        bounds = PatternRangeSpec.bounds("¿%") || fail "missing prefix"
        bounds.upper.should eq("À")
      end
    end

    context "just past the boundary" do
      it "refuses an unsafe successor or a missing prefix" do
        PatternRangeSpec.bounds("/%").should be_nil
        PatternRangeSpec.bounds("").should be_nil
        PatternRangeSpec.bounds("�%").should be_nil
      end
    end
  end
end
