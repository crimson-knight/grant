require "../../spec_helper"

{% begin %}
  class PgTimeArrayRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table pg_time_array_rows

    column id : Int64, primary: true
    column title : String?
    column seen_at : Array(Time)?
  end
{% end %}

private FIRST  = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 123_456_000)
private SECOND = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 999_999_000)

# The same date and clock at offsets on both sides of UTC, one with seconds,
# late and early enough that the day in UTC is another one.
private def times_at_offsets : Array(Time)
  [
    {23, 0}, {0, 5 * 3600 + 45 * 60}, {23, -9 * 3600 - 30 * 60}, {0, 4 * 3600 + 56 * 60 + 2},
  ].map do |hour, offset|
    location = offset.zero? ? Time::Location::UTC : Time::Location.fixed(offset)
    Time.local(2026, 1, 2, hour, 30, 5, nanosecond: 123_456_000, location: location)
  end
end

# Whether PostgreSQL reads the array bound as one value as the same *type*
# values as its elements bound one by one.
private def same_as_alone?(type : String, list_of_times : Array(Time)) : Bool
  placeholders = (2..list_of_times.size + 1).map { |number| "$#{number}::#{type}" }.join(", ")
  arguments = [list_of_times] of Array(Time) | Time
  list_of_times.each { |time| arguments << time }
  PgTimeArrayRow.adapter.open do |db|
    db.query_one("SELECT $1::#{type}[] = ARRAY[#{placeholders}]", args: arguments, as: Bool)
  end
end

private def text_of(sql : String, value) : String?
  PgTimeArrayRow.adapter.open { |db| db.query_one(sql, args: [value], as: String?) }
end

private def saved_times(row : PgTimeArrayRow) : Array(Time)?
  PgTimeArrayRow.find!(row.id).seen_at
end

describe "A PostgreSQL array of times" do
  if CURRENT_ADAPTER == "pg"
    before_each do
      PgTimeArrayRow.migrator.drop_and_create
    end

    it "keeps the microseconds of a new and of a changed row" do
      row = PgTimeArrayRow.create!(seen_at: [FIRST])
      saved_times(row).should eq([FIRST])

      row.seen_at = [FIRST, SECOND]
      row.save!
      saved_times(row).should eq([FIRST, SECOND])
    end

    it "stores and finds one microsecond, the smallest step, and the largest fraction" do
      list_of_times = {0, 1_000, 999_999_000}.map { |nanosecond| Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: nanosecond) }.to_a
      row = PgTimeArrayRow.create!(title: "a", seen_at: list_of_times)

      saved_times(row).should eq(list_of_times)
      PgTimeArrayRow.create!(title: "b", seen_at: [list_of_times[0]])
      PgTimeArrayRow.where.array_contains(:seen_at, [list_of_times[1]]).select.map(&.title).should eq(["a"])
    end

    it "rounds a nanosecond past a microsecond as for a time bound alone" do
      same_as_alone?("timestamp", {1, 499, 501, 999_999_999}.map { |nanosecond| Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: nanosecond) }.to_a).should be_true
    end

    it "keeps the microseconds through insert_all" do
      PgTimeArrayRow.insert_all([{"title" => "a", "seen_at" => [FIRST, SECOND]}])

      PgTimeArrayRow.find_by!(title: "a").seen_at.should eq([FIRST, SECOND])
    end

    it "finds a row by its exact times with the array operators" do
      PgTimeArrayRow.create!(title: "a", seen_at: [FIRST, SECOND])

      PgTimeArrayRow.where.array_contains(:seen_at, [FIRST]).select.map(&.title).should eq(["a"])
      PgTimeArrayRow.where.array_overlaps(:seen_at, [SECOND]).select.map(&.title).should eq(["a"])
      PgTimeArrayRow.where.array_contained_by(:seen_at, [FIRST, SECOND]).select.map(&.title).should eq(["a"])
      PgTimeArrayRow.where.array_contains(:seen_at, [FIRST - 456.microseconds]).select.should be_empty
    end

    it "does not match a row stored without the fraction by a time that has one" do
      PgTimeArrayRow.create!(seen_at: [FIRST.at_beginning_of_second])

      PgTimeArrayRow.where.array_contains(:seen_at, [FIRST]).select.should be_empty
    end

    it "gives a timestamptz[] the instants of the times bound alone, at offsets from UTC" do
      same_as_alone?("timestamptz", times_at_offsets).should be_true
    end

    it "gives a timestamp[] the values of the times bound alone, at offsets from UTC" do
      same_as_alone?("timestamp", times_at_offsets).should be_true
    end

    it "gives a date[] the days of the times bound alone, at offsets from UTC" do
      same_as_alone?("date", times_at_offsets).should be_true
    end

    it "takes the largest offsets PostgreSQL reads and passes on its error one second further" do
      time_at = ->(offset : Int32) { Time.local(2026, 1, 2, 3, 4, 5, nanosecond: 1_000, location: Time::Location.fixed(offset)) }
      same_as_alone?("timestamptz", [time_at.call(-57_599), time_at.call(57_599)]).should be_true

      {-57_600, 57_600}.each do |offset|
        text = %("2026-01-02T03:04:05.000001000#{offset < 0 ? "-" : "+"}16:00")
        message = "Could not process PgTimeArrayRow: time zone displacement out of range: #{text}"
        expect_raises(Grant::RecordNotSaved, message) { PgTimeArrayRow.create!(seen_at: [time_at.call(offset)]) }
          .message.should eq(message)
        PgTimeArrayRow.count.should eq(0)
      end
    end

    it "keeps NULL elements, the fractions of both dimensions and an empty array" do
      text_of("SELECT ($1::timestamp[])::text", [FIRST, nil] of Time?)
        .should eq(%({"2026-01-02 03:04:05.123456",NULL}))
      text_of("SELECT ($1::timestamp[])::text", [[FIRST], [SECOND]])
        .should eq(%({{"2026-01-02 03:04:05.123456"},{"2026-01-02 03:04:05.999999"}}))
      text_of("SELECT ($1::timestamp[])::text", [] of Time).should eq("{}")
    end
  end
end
