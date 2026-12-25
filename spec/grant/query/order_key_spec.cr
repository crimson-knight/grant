require "../../spec_helper"

describe Grant::Query::OrderKey do
  describe ".decimal" do
    it "keeps every digit and compares as a number" do
      Grant::Query::OrderKey.decimal("9").should be < Grant::Query::OrderKey.decimal("10.00")
      Grant::Query::OrderKey.decimal("-0.02").should be < Grant::Query::OrderKey.decimal("-0.01")
      Grant::Query::OrderKey.decimal("90071992547409931.01").should be < Grant::Query::OrderKey.decimal("90071992547409931.02")
    end

    it "tells apart numbers of 38 digits and, with big loaded, one more" do
      Grant::Query::OrderKey.decimal("9" * 37 + "8").should be < Grant::Query::OrderKey.decimal("9" * 38)
      Grant::Query::OrderKey.decimal("9" * 38).should be < Grant::Query::OrderKey.decimal("1" + "0" * 38)
    end

    it "refuses a value that is not a number" do
      expect_raises(Grant::Query::OrderKey::UnsupportedValueError, "Cannot merge rows ordered by the decimal NaN") do
        Grant::Query::OrderKey.decimal("NaN")
      end
    end
  end
end
