require "../../spec_helper"

private alias Shape = Grant::Query::DecimalReading::Declaration

# The table of types has one representative per numeric bind type and per
# exact column type. Expected coefficients are independent of the converter.
private def amount_forms : Array(Grant::Columns::Type)
  [-1_i8, -1_i16, -1_i32, -1_i64, -1_f32, -1.0, "-1.00", BigDecimal.new("-1"),
   Grant::Decimal128.parse("-1"), Grant::Money.new("-1", "USD")] of Grant::Columns::Type
end

describe Grant::Query::DecimalReading::Declaration do
  describe "#coefficient_scale" do
    it "scales only a fixed decimal stored as an integer on SQLite" do
      Shape.new(:fixed, 12_u8, 2_u8).coefficient_scale(true).should eq(2_u8)
      Shape.new(:fixed, 12_u8, 2_u8).coefficient_scale(false).should be_nil
      Shape.new(:big).coefficient_scale(true).should be_nil
      Shape.new.coefficient_scale(true).should be_nil
    end

    context "at the boundary of integer storage" do
      it "distinguishes scale zero from a missing coefficient" do
        Shape.new(:fixed, 1_u8, 0_u8).coefficient_scale(true).should eq(0_u8)
        Shape.new(:fixed, 18_u8, 18_u8).coefficient_scale(true).should eq(18_u8)
      end
    end

    context "just past the boundary of integer storage" do
      it "keeps text in amount units and refuses invalid declarations" do
        Shape.new(:fixed, 19_u8, 4_u8).coefficient_scale(true).should be_nil
        {0, 39}.each do |precision|
          expect_raises(Grant::Schema::InvalidDefinition, "precision: #{precision} is outside 1..38") do
            Grant::Schema::TableDefinition.check_exact_decimal_shape(precision, 0)
          end
        end
        {-1, 19}.each do |scale|
          expect_raises(Grant::Schema::InvalidDefinition, "scale: #{scale} is outside 0..18") do
            Grant::Schema::TableDefinition.check_exact_decimal_shape(18, scale)
          end
        end
      end
    end
  end

  describe "#average" do
    it "divides the stored average by the column factor exactly once" do
      shape = Shape.new(:fixed, 18_u8, 4_u8)
      shape.average(433300.0, true).should eq(43.33)
      shape.average(43.33, false).should eq(43.33)
    end

    it "omits NULL from the count and preserves nil when the count is zero" do
      shape = Shape.new(:fixed, 18_u8, 4_u8)
      {[] of Float64?, [nil] of Float64?, [-10000.0] of Float64?, [nil, -10000.0, 10001.0]}.each_with_index do |rows, index|
        amounts = rows.compact
        mean = amounts.empty? ? nil : amounts.sum / amounts.size
        result = shape.average(mean, true)
        result.should eq({nil, nil, -1.0, 0.00005}[index])
        {0, 2, 4}.each { |places| result.try(&.round(places)).should eq({nil, nil, -1.0, 0.00005}[index].try(&.round(places))) }
      end
    end

    context "at the boundary of each declaration" do
      it "reads the least unit and both signed extremes at every legal scale" do
        start = GC.stats.total_bytes
        steps = 0_u16
        (1_u8..38_u8).each do |precision|
          (0_u8..precision).each do |scale|
            shape = Shape.new(:fixed, precision, scale)
            maximum = "9" * precision
            {"0", "1", "-1", maximum, "-#{maximum}"}.each do |digits|
              text = "#{digits}e-#{scale}"
              amount = text.to_f64
              {true, false}.each do |sqlite|
                steps += 1_u16
                fail "decimal walk exceeded 7790 cases" if steps > 7790
                stored = sqlite && precision <= 18 ? digits.to_f64 : amount
                actual = shape.average(stored, sqlite) || fail "missing average for #{text}"
                (actual - amount).abs.should be <= amount.abs * 5e-16
                if sqlite && precision <= 18
                  expected = digits.to_i64
                  shape.comparison(text, true).should eq(expected)
                  shape.comparison(Grant::Decimal128.parse(text), true).should eq(expected)
                  shape.comparison(Grant::Money.new(text, "USD"), true).should eq(expected)
                  shape.comparison(BigDecimal.new(text), true).should eq(expected)
                end
              end
            end
            fail "decimal walk exceeded 2 GB" if GC.stats.total_bytes - start > 2_000_000_000_u64
          end
        end
        steps.should eq(7790_u16)
      end
    end

    context "just past the boundary of the stored scale" do
      it "retains fractions of a unit and leaves a 19-digit column alone" do
        Shape.new(:fixed, 18_u8, 2_u8).average(nil, true).should be_nil
        Shape.new(:fixed, 18_u8, 2_u8).average(0.5, true).should eq(0.005)
        Shape.new(:fixed, 19_u8, 2_u8).average(0.5, true).should eq(0.5)
      end
    end
  end

  describe "#comparison" do
    it "converts form text and every numeric kind into the same signed coefficient" do
      {0_u8, 1_u8, 2_u8, 4_u8, 17_u8}.each do |scale|
        shape = Shape.new(:fixed, 18_u8, scale)
        expected = ("-1" + "0" * scale).to_i64
        amount_forms.each do |amount|
          shape.comparison(amount, true).should eq(expected)
          shape.comparison(amount, false).to_s.to_f64.should eq(-1.0)
        end
      end
    end

    context "at the boundary of two places" do
      it "uses the shortest float spelling, accepts trailing zeros and preserves NULL" do
        shape = Shape.new(:fixed, 18_u8, 2_u8)
        {19.99, 19.99_f32, "19.990"}.each { |value| shape.comparison(value, true).should eq(1999_i64) }
        shape.comparison(nil, true).should be_nil
        Shape.new(:fixed, 19_u8, 2_u8).comparison("19.990", true).should eq("19.990")
      end
    end

    context "just past the boundary of two places" do
      it "refuses to discard a nonzero digit" do
        shape = Shape.new(:fixed, 18_u8, 2_u8)
        {"19.995", "-19.995"}.each do |value|
          expect_raises(Grant::Decimal128::InexactError, "rounding would drop a nonzero digit") { shape.comparison(value, true) }
        end
      end
    end
  end
end
