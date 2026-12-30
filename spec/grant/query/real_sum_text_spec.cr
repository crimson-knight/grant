require "../../spec_helper"
require "big"

# The proof of `Grant::Query::RealSumText`. The rule: a total of amounts with
# two decimals that has up to 15 digits is read as exactly that total.
#
# The walk adds every amount to every other and to every pair of others, as
# the 8-byte numbers SQLite keeps, and writes each sum with up to 17 digits, as
# SQLite does since 3.53. The expected total comes from whole cents, without
# any REAL.
module RealSumTextWalk
  # Whole cents: one and two digits, amounts no REAL holds exactly, carries, and
  # the largest amounts whose totals still have 15 digits.
  CENTS = {0_i64, 1_i64, 5_i64, 9_i64, 10_i64, 11_i64, 33_i64, 67_i64, 99_i64, 100_i64, 101_i64, 1010_i64, 1999_i64,
           3000_i64, 6009_i64, 99_999_i64, 100_001_i64, 1_234_567_891_i64, 99_999_999_999_i64, 333_333_333_333_333_i64}

  def self.each_total(& : Array(Int64) ->) : Nil
    CENTS.each do |first|
      CENTS.each do |second|
        yield [first, second]
        yield [-first, -second]
        CENTS.each do |third|
          yield [first, second, third]
          yield [-first, -second, -third]
        end
      end
    end
  end

  # The totals that *reading* gets wrong, and how many were read.
  def self.wrong_totals(reading : String -> String) : {Array(String), UInt16}
    list_of_wrong_totals = [] of String
    count = 0_u16
    each_total do |list_of_cents|
      count += 1
      text = list_of_cents.sum(0.0) { |cents| cents / 100 }.to_s
      expected = BigDecimal.new(BigInt.new(list_of_cents.sum), 2)
      list_of_wrong_totals << "#{text}: #{reading.call(text)}" unless BigDecimal.new(reading.call(text)) == expected
    end
    {list_of_wrong_totals, count}
  end
end

describe Grant::Query::RealSumText do
  describe ".sum_of_decimals?" do
    it "is true for two of the eighteen combinations of cast, column kind and database" do
      list_of_taken = [] of {Symbol, Symbol, Bool}
      {:text, :double, :none}.each do |cast|
        {:integer, :float, :unknown}.each do |kind|
          {true, false}.each do |on_sqlite|
            list_of_taken << {cast, kind, on_sqlite} if Grant::Query::RealSumText.sum_of_decimals?(cast, kind, on_sqlite)
          end
        end
      end
      list_of_taken.should eq([{:text, :integer, true}, {:text, :unknown, true}])
    end

    context "at the boundary: a sum read as text, of no float column, on SQLite" do
      it "is true" do
        Grant::Query::RealSumText.sum_of_decimals?(:text, :unknown, true).should be_true
      end
    end

    context "just past the boundary: one of the three missing" do
      it "is false" do
        Grant::Query::RealSumText.sum_of_decimals?(:none, :unknown, true).should be_false
        Grant::Query::RealSumText.sum_of_decimals?(:text, :float, true).should be_false
        Grant::Query::RealSumText.sum_of_decimals?(:text, :unknown, false).should be_false
      end
    end
  end

  describe ".at_fifteen_digits" do
    it "reads every total of two and three amounts with two decimals as that total" do
      list_of_wrong_totals, count = RealSumTextWalk.wrong_totals(->Grant::Query::RealSumText.at_fifteen_digits(String))
      list_of_wrong_totals.should be_empty
      count.should eq(16_800_u16)
    end

    it "finds wrong totals when the text stays as SQLite writes it" do
      list_of_wrong_totals, _ = RealSumTextWalk.wrong_totals(->(text : String) { text })
      list_of_wrong_totals.should_not be_empty
    end

    context "at the boundary: 1 significant digit, and 0 for a total of zero" do
      it "keeps the text" do
        {"0.1", "-0.1", "0.0"}.each do |text|
          Grant::Query::RealSumText.at_fifteen_digits(text).should eq(text)
        end
      end
    end

    context "at the boundary: 15 significant digits" do
      it "keeps the text" do
        {"1234567890123.45", "-1234567890123.45", "0.000123456789012345", "1.23456789012345e+20", "99999999999999.0"}.each do |text|
          Grant::Query::RealSumText.at_fifteen_digits(text).should eq(text)
        end
      end
    end

    context "just past the boundary: 16 and 17 significant digits" do
      it "rounds to 15, and keeps the form of a REAL" do
        {"60.089999999999996"     => "60.09",
         "-60.089999999999996"    => "-60.09",
         "0.30000000000000004"    => "0.3",
         "12345678901234.56"      => "12345678901234.6",
         "2.9999999999999996"     => "3.0",
         "9999999999999.9995"     => "10000000000000.0",
         "1.2345678901234567e+20" => "1.23456789012346e+20",
         "1.0000000000000002e+20" => "1.0e+20",
         "1.0000000000000002e-07" => "1.0e-07"}.each do |text, expected|
          Grant::Query::RealSumText.at_fifteen_digits(text).should eq(expected)
          (Grant::Query::RealSumText.at_fifteen_digits(text) == text).should be_false
        end
      end
    end

    it "keeps a whole total of 15 digits, whose text has a 16th digit after the point" do
      Grant::Query::RealSumText.at_fifteen_digits("999999999999999.0").should eq("999999999999999.0")
    end

    context "at the boundary: the largest REAL that stays one at 15 digits" do
      it "rounds to 15" do
        {"1.797693134862315e+308"  => "1.79769313486231e+308",
         "-1.797693134862315e+308" => "-1.79769313486231e+308"}.each do |text, expected|
          Grant::Query::RealSumText.at_fifteen_digits(text).should eq(expected)
        end
      end
    end

    context "just past the boundary: the next REAL and the largest, which 15 digits round up past every REAL" do
      it "keeps the text" do
        {"1.7976931348623151e+308", "-1.7976931348623151e+308",
         "1.7976931348623157e+308", "-1.7976931348623157e+308"}.each do |text|
          Grant::Query::RealSumText.at_fifteen_digits(text).should eq(text)
        end
      end
    end

    it "keeps a number too large for a REAL" do
      {"1.2345678901234567e+400", "-1.2345678901234567e+400"}.each do |text|
        Grant::Query::RealSumText.at_fifteen_digits(text).should eq(text)
      end
    end

    it "keeps a text that is no number: empty, or with a point and more than 15 digits" do
      {"", ".", "1234567890.1234567x", "1.2.3456789012345678"}.each do |text|
        Grant::Query::RealSumText.at_fifteen_digits(text).should eq(text)
      end
    end

    it "keeps a value that is no text" do
      {nil, 9_223_372_036_854_775_807_i64, 60.089999999999996}.each do |value|
        Grant::Query::RealSumText.at_fifteen_digits(value).should eq(value)
      end
    end

    it "keeps an integer of any length and an infinity" do
      {"0", "9223372036854775807", "-9223372036854775808", "Inf", "-Inf"}.each do |text|
        Grant::Query::RealSumText.at_fifteen_digits(text).should eq(text)
      end
    end
  end
end
