require "spec"
require "../../../../src/grant/drivers/pg/pg"

private alias Interval = Grant::PG::Interval

describe Grant::PG::Interval, "#to_spans" do
  it "splits an interval into its time and its months" do
    interval = Interval.new(microseconds: 1_500_000, days: 2, months: 14)
    interval.to_spans.should eq({Time::Span.new(days: 2, seconds: 1, nanoseconds: 500_000_000), Time::MonthSpan.new(14)})
  end

  context "at the boundary: the largest and smallest parts PostgreSQL stores" do
    it "splits an empty interval" do
      Interval.new.to_spans.should eq({Time::Span.zero, Time::MonthSpan.new(0)})
    end

    it "splits the largest" do
      interval = Interval.new(microseconds: Int64::MAX, days: Int32::MAX, months: Int32::MAX)
      interval.to_spans.should eq({
        Time::Span.new(days: Int32::MAX, seconds: 9_223_372_036_854, nanoseconds: 775_807_000),
        Time::MonthSpan.new(Int32::MAX),
      })
    end

    it "splits the smallest" do
      interval = Interval.new(microseconds: Int64::MIN, days: Int32::MIN, months: Int32::MIN)
      interval.to_spans.should eq({
        Time::Span.new(days: Int32::MIN, seconds: -9_223_372_036_854, nanoseconds: -775_808_000),
        Time::MonthSpan.new(Int32::MIN),
      })
    end
  end
end

describe Grant::PG::Interval, "#to_span" do
  context "at the boundary: months" do
    it "converts an interval with no months" do
      Interval.new(days: 1).to_span.should eq(1.day)
    end

    it "counts Int32::MAX approximated days" do
      Interval.new(months: Int32::MAX).to_span(approx_months: 1).should eq(Time::Span.new(days: Int32::MAX))
    end
  end

  context "just past the boundary: months" do
    it "refuses one month either way without an approximation" do
      {1, -1}.each do |months|
        expect_raises(Exception, /\ACannot represent a PG::Interval contaning months as Time::Span without approximating months to days\z/) do
          Interval.new(months: months).to_span
        end
      end
    end

    it "refuses approximated days past Int32" do
      expect_raises(OverflowError, /\AArithmetic overflow\z/) { Interval.new(days: 1, months: Int32::MAX).to_span(approx_months: 1) }
    end
  end
end
