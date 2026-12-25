require "../../spec_helper"

describe Grant::Query::OrderKey do
  describe ".decimal" do
    it "keeps every digit and compares as a number" do
      Grant::Query::OrderKey.decimal("9").should be < Grant::Query::OrderKey.decimal("10.00")
      Grant::Query::OrderKey.decimal("-0.02").should be < Grant::Query::OrderKey.decimal("-0.01")
      Grant::Query::OrderKey.decimal("90071992547409931.01").should be < Grant::Query::OrderKey.decimal("90071992547409931.02")
    end

    context "at the boundary: 38 digits, the most a build without big holds" do
      it "tells apart the two largest and the two smallest" do
        Grant::Query::OrderKey.decimal("9" * 37 + "8").should be < Grant::Query::OrderKey.decimal("9" * 38)
        Grant::Query::OrderKey.decimal("-" + "9" * 38).should be < Grant::Query::OrderKey.decimal("-" + "9" * 37 + "8")
      end
    end

    context "just past the boundary: 39 digits, and a value that is not a number" do
      {% if Grant::BIG_DECIMAL_SUPPORT %}
        it "holds 39 digits with big" do
          Grant::Query::OrderKey.decimal("9" * 38).should be < Grant::Query::OrderKey.decimal("1" + "0" * 38)
        end
      {% else %}
        it "refuses 39 digits without big" do
          expect_raises(Grant::Query::OrderKey::UnsupportedValueError, "it holds up to 38 digits") do
            Grant::Query::OrderKey.decimal("1" + "0" * 38)
          end
        end
      {% end %}

      it "refuses NaN" do
        expect_raises(Grant::Query::OrderKey::UnsupportedValueError, "Cannot merge rows ordered by the decimal NaN") do
          Grant::Query::OrderKey.decimal("NaN")
        end
      end
    end
  end
end
