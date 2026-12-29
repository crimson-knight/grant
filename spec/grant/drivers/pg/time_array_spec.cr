require "spec"
require "../../../../src/grant/drivers/pg/pg"

private def encoded_text(value) : String
  String.new(Grant::PQ::Param.encode(value).slice)
end

private def moment(nanosecond : UInt32, offset_seconds : Int32 = 0) : Time
  location = offset_seconds.zero? ? Time::Location::UTC : Time::Location.fixed(offset_seconds)
  Time.local(2026, 1, 2, 3, 4, 5, nanosecond: nanosecond.to_i32, location: location)
end

# A `Time` bound alone and a `Time` inside an array take the same text.
describe Grant::PQ::Param do
  describe ".encode" do
    it "writes each time of an array as the same time bound alone" do
      list_of_times = [moment(123_456_789), moment(123_456_000, -5 * 3600)]
      alone = list_of_times.map { |time| %("#{encoded_text(time)}") }

      encoded_text(list_of_times).should eq("{#{alone.join(',')}}")
    end

    context "at the boundary: fractions of a second" do
      it "keeps the smallest and the largest fraction a Time holds" do
        encoded_text([moment(1), moment(999_999_999)]).should eq(%({"2026-01-02T03:04:05.000000001Z","2026-01-02T03:04:05.999999999Z"}))
      end

      it "keeps one microsecond, the smallest step PostgreSQL stores" do
        encoded_text([moment(1_000)]).should eq(%({"2026-01-02T03:04:05.000001000Z"}))
      end

      it "writes a whole second with a zero fraction" do
        encoded_text([moment(0)]).should eq(%({"2026-01-02T03:04:05.000000000Z"}))
      end
    end

    context "at the boundary: offsets from UTC" do
      it "keeps an offset of hours and minutes, on both sides of UTC" do
        encoded_text([moment(6_000, 5 * 3600 + 45 * 60), moment(6_000, -9 * 3600 - 30 * 60)])
          .should eq(%({"2026-01-02T03:04:05.000006000+05:45","2026-01-02T03:04:05.000006000-09:30"}))
      end

      it "keeps the seconds of an offset" do
        encoded_text([moment(6_000, -(4 * 3600 + 56 * 60 + 2))]).should eq(%({"2026-01-02T03:04:05.000006000-04:56:02"}))
      end

      it "writes the smallest offset and both of the largest ones a location takes" do
        encoded_text([moment(0, 1), moment(0, -89_999), moment(0, 93_599)])
          .should eq(%({"2026-01-02T03:04:05.000000000+00:00:01","2026-01-02T03:04:05.000000000-24:59:59","2026-01-02T03:04:05.000000000+25:59:59"}))
      end
    end

    context "at the boundary: the first and last instant a Time holds" do
      it "writes both ends" do
        last = Time.utc(9999, 12, 31, 23, 59, 59, nanosecond: 999_999_999)
        encoded_text([Time.utc(1, 1, 1), last]).should eq(%({"0001-01-01T00:00:00.000000000Z","9999-12-31T23:59:59.999999999Z"}))
      end
    end

    context "just past the boundary: an array without a time in it" do
      it "writes an empty array of times" do
        encoded_text([] of Time).should eq("{}")
        encoded_text([] of Time).should_not contain("NULL")
      end

      it "writes an array of nil elements alone" do
        encoded_text([nil, nil] of Time?).should eq("{NULL,NULL}")
      end
    end
  end

  describe ".encode_array" do
    it "writes an array of times with its fractions" do
      Grant::PQ::Param.encode_array([moment(6_000)]).should eq(%({"2026-01-02T03:04:05.000006000Z"}))
    end

    context "at the boundary: nil elements and nested arrays" do
      it "keeps NULL between times in an Array(Time?)" do
        encoded_text([moment(6_000), nil, moment(7_000)] of Time?)
          .should eq(%({"2026-01-02T03:04:05.000006000Z",NULL,"2026-01-02T03:04:05.000007000Z"}))
      end

      it "keeps the fractions in every dimension" do
        time = moment(6_000)
        encoded_text([[time, nil], [nil, time]])
          .should eq(%({{"2026-01-02T03:04:05.000006000Z",NULL},{NULL,"2026-01-02T03:04:05.000006000Z"}}))
      end
    end

    context "just past the boundary: an array that mixes times with other values" do
      it "writes each time with its fraction and each other value as before" do
        encoded_text([moment(6_000), 7, "a"]).should eq(%({"2026-01-02T03:04:05.000006000Z",7,"a"}))
        encoded_text([moment(6_000), 7, "a"]).should_not contain(" UTC")
      end
    end
  end
end
