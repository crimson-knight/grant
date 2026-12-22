require "spec"
require "../../../../src/grant/drivers/pg/pg"

private def encoded_text(value) : String
  String.new(Grant::PQ::Param.encode(value).slice)
end

# A `Time` bound alone and a `Time` inside an array take the same text, so a
# `timestamptz[]` column stores what a `timestamptz` column does.
describe Grant::PQ::Param, "times in an array" do
  context "at the boundary: fractions of a second" do
    it "keeps the smallest and the largest fraction a Time holds" do
      first = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 1)
      last = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 999_999_999)

      encoded_text([first, last]).should eq(%({"2026-01-02T03:04:05.000000001Z","2026-01-02T03:04:05.999999999Z"}))
    end

    it "keeps one microsecond, the smallest step PostgreSQL stores" do
      encoded_text([Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 1_000)]).should eq(%({"2026-01-02T03:04:05.000001000Z"}))
    end

    it "writes a whole second with a zero fraction" do
      encoded_text([Time.utc(2026, 1, 2, 3, 4, 5)]).should eq(%({"2026-01-02T03:04:05.000000000Z"}))
    end
  end

  context "at the boundary: the first and last instant a Time holds" do
    it "writes both ends" do
      last = Time.utc(9999, 12, 31, 23, 59, 59, nanosecond: 999_999_999)
      encoded_text([Time.utc(1, 1, 1), last]).should eq(%({"0001-01-01T00:00:00.000000000Z","9999-12-31T23:59:59.999999999Z"}))
    end
  end

  it "writes each element as the same time bound alone" do
    list_of_times = [
      Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 123_456_789),
      Time.local(2026, 1, 2, 3, 4, 5, nanosecond: 123_456_000, location: Time::Location.fixed(-5 * 3600)),
    ]
    alone = list_of_times.map { |time| %("#{encoded_text(time)}") }

    encoded_text(list_of_times).should eq("{#{alone.join(',')}}")
  end

  it "keeps NULL elements and nested arrays" do
    time = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 6_000)
    encoded_text([time, nil]).should eq(%({"2026-01-02T03:04:05.000006000Z",NULL}))
    encoded_text([[time], [time]]).should eq(%({{"2026-01-02T03:04:05.000006000Z"},{"2026-01-02T03:04:05.000006000Z"}}))
  end
end
