require "../../spec_helper"

# The key of the one value that *sql* selects, read twice: through a prepared
# statement, then through a plain one where the driver has them. MySQL has a
# result set for each.
private def order_keys(sql : String) : Array(Grant::Columns::Type)
  keys = [] of Grant::Columns::Type
  Parent.adapter.open do |db|
    db.query(sql) { |result| result.each { keys << Grant::Query::OrderKey.read(result) } }
    again = Parent.adapter.sqlite? ? db : db.unprepared
    again.query(sql) { |result| result.each { keys << Grant::Query::OrderKey.read(result) } }
  end
  keys
end

describe Grant::Query::OrderKey do
  describe "reading the key of a row" do
    it "reads a number, a text and NULL as they are" do
      order_keys("SELECT 7").should eq([7, 7])
      order_keys("SELECT 'seven'").should eq(["seven", "seven"])
      order_keys("SELECT NULL").should eq([nil, nil])
    end

    context "at the boundary: the largest and the smallest decimal of 38 digits" do
      it "keeps every digit" do
        # SQLite stores no decimal of its own.
        unless Parent.adapter.sqlite?
          {"9" * 38, "-" + "9" * 38, "90071992547409931.02"}.each do |text|
            scale = text.includes?('.') ? 2 : 0
            order_keys("SELECT CAST('#{text}' AS DECIMAL(38,#{scale}))").should eq([Grant::Query::OrderKey.decimal(text)] * 2)
          end
        end
      end
    end

    context "just past the boundary: a value that no column type of Grant holds" do
      it "refuses a duration, and reads the bytes of SQLite" do
        if Parent.adapter.sqlite?
          order_keys("SELECT x'01'").should eq([Bytes[1], Bytes[1]])
        else
          sql = Parent.adapter.postgres? ? "SELECT INTERVAL '1 hour'" : "SELECT CAST('01:00:00' AS TIME)"
          expect_raises(Grant::Query::OrderKey::UnsupportedValueError, "order by a number, text, time, boolean or UUID column") do
            order_keys(sql)
          end
        end
      end
    end
  end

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
