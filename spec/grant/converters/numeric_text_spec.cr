require "../../spec_helper"
require "../../../src/adapter/pg"

{% begin %}
  class NumericTextRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table numeric_text_rows

    column id : Int64, primary: true
    column rate : Grant::Decimal128?, precision: 20, scale: 6
    column share : BigDecimal?
  end
{% end %}

# PostgreSQL sends a NUMERIC as groups of four digits: *weight* is the place of
# the first group (0 for the ones, -1 for the first four decimals), and groups
# of zeros at the end are left out.
private def numeric_text(weight : Int16, scale : Int16, groups : Array(Int16), sign : Int16 = 0_i16) : String
  Grant::PG::Numeric.new(groups.size.to_i16, weight, sign, scale, groups).to_s
end

describe "The text of a PostgreSQL NUMERIC" do
  context "at the boundary: a last group that the scale cuts, fills or passes" do
    it "keeps every digit at each scale around the end of a group" do
      {1 => "0.1", 2 => "0.12", 3 => "0.123", 4 => "0.1234", 5 => "0.12340", 6 => "0.123400", 7 => "0.1234000", 8 => "0.12340000", 9 => "0.123400000"}.each do |scale, text|
        group = text.lchop("0.")[0, 4].ljust(4, '0').to_i16
        numeric_text(-1_i16, scale.to_i16, [group]).should eq(text)
      end
      {4 => "-12.5678", 5 => "-12.56780", 6 => "-12.567800", 7 => "-12.5678000", 8 => "-12.56780000"}.each do |scale, text|
        numeric_text(0_i16, scale.to_i16, [12_i16, 5678_i16], 0x4000_i16).should eq(text)
      end
    end

    it "keeps the zeros in front of and behind the last group" do
      numeric_text(-1_i16, 6_i16, [7_i16]).should eq("0.000700")
      numeric_text(-2_i16, 6_i16, [1200_i16]).should eq("0.000012")
      numeric_text(-2_i16, 11_i16, [1234_i16]).should eq("0.00001234000")
      numeric_text(0_i16, 7_i16, [5_i16]).should eq("5.0000000")
      numeric_text(-1_i16, 9_i16, [1234_i16, 5678_i16]).should eq("0.123456780")
    end

    it "keeps every digit at the largest scale" do
      numeric_text(-1_i16, 16383_i16, [1234_i16]).should eq("0.1234" + "0" * 16379)
    end
  end

  if NumericTextRow.adapter.postgres?
    it "is the text that PostgreSQL itself writes, for each scale from 0 to 13" do
      values = {"0", "0.1234", "-0.1211", "12.5678", "0.0007", "0.00001234", "1.00010002", "120000.5", "99999999.99999999", "0.0000000000012"}
      14.times do |scale|
        values.each do |value|
          NumericTextRow.adapter.open do |db|
            db.query("SELECT v, v::text FROM (SELECT CAST('#{value}' AS NUMERIC(40,#{scale})) AS v) AS t") do |result|
              result.each { result.read(Grant::PG::Numeric).to_s.should eq(result.read(String)) }
            end
          end
        end
      end
    end
  end
end

describe "A decimal column with six decimal places" do
  before_each do
    NumericTextRow.adapter.open do |db|
      db.exec("DROP TABLE IF EXISTS numeric_text_rows")
      db.exec("CREATE TABLE numeric_text_rows (id BIGINT PRIMARY KEY, rate #{NumericTextRow.adapter.sqlite? ? "TEXT" : "NUMERIC(20,6)"}, share #{NumericTextRow.adapter.sqlite? ? "TEXT" : "NUMERIC(20,6)"})")
    end
  end

  after_all do
    NumericTextRow.adapter.open(&.exec("DROP TABLE IF EXISTS numeric_text_rows"))
  end

  it "reads back the number that was saved, as Decimal128 and as BigDecimal" do
    ["0.1234", "-0.1211", "12.5678", "0.125", "0.000001", "99999999999999.999999", "0"].each_with_index do |text, index|
      NumericTextRow.create!(id: index.to_i64 + 1, rate: Grant::Decimal128.parse(text), share: BigDecimal.new(text))
      row = NumericTextRow.find!(index.to_i64 + 1)
      row.rate.should eq(Grant::Decimal128.parse(text))
      row.share.should eq(BigDecimal.new(text))
    end
  end
end
