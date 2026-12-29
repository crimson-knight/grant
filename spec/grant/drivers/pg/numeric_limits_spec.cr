require "spec"
require "../../../../src/grant/drivers/pg/pg"
require "../../../../src/grant/drivers/pg/pg_ext/big_decimal"
require "../../../../src/grant/drivers/pg/pg_ext/big_rational"

private alias Numeric = Grant::PG::Numeric

private NEGATIVE     = 0x4000_u16
private NOT_A_NUMBER = 0xC000_u16

# A numeric as `numeric_send` writes it: the count of base-10,000 digits, the
# weight, the sign, the scale, then the digits.
private def decode(digits : Array(Int16), weight : Int16, scale : Int16 = 0_i16, sign : UInt16 = 0_u16) : Numeric
  io = IO::Memory.new
  io.write_bytes digits.size.to_u16, IO::ByteFormat::NetworkEndian
  io.write_bytes weight, IO::ByteFormat::NetworkEndian
  io.write_bytes sign, IO::ByteFormat::NetworkEndian
  io.write_bytes scale, IO::ByteFormat::NetworkEndian
  digits.each { |digit| io.write_bytes digit, IO::ByteFormat::NetworkEndian }
  io.rewind
  numeric = Grant::PG::Decoders::NumericDecoder.new.decode(io, io.size, 1700)
  io.pos.should eq(io.size)
  numeric
end

# The numeric PostgreSQL sends for *text*, a decimal number without an exponent:
# groups of four digits, the groups of zeros at both ends left out.
private def decode_text(text : String) : Numeric
  integer, _, fraction = text.lchop('-').partition('.')
  integer = integer.rjust((integer.size + 3) // 4 * 4, '0')
  padded = fraction.ljust((fraction.size + 3) // 4 * 4, '0')
  groups = (integer + padded).each_char.in_slices_of(4).map(&.join.to_i16).to_a
  weight = integer.size // 4 - 1
  while groups.first? == 0_i16
    groups.shift
    weight -= 1
  end
  while groups.last? == 0_i16
    groups.pop
  end
  decode(groups, weight.to_i16, fraction.size.to_i16, text.starts_with?('-') ? NEGATIVE : 0_u16)
end

private def ones(count : UInt16) : Array(Int16)
  Array(Int16).new(count.to_i32, 1_i16)
end

# PostgreSQL's largest numeric has 131,072 digits before the point and 16,383
# after it, 36,864 groups. The last group holds three of those digits, so it
# ends in a zero.
# https://www.postgresql.org/docs/current/datatype-numeric.html
private def longest_digits : Array(Int16)
  digits = ones(36_864_u16)
  digits[-1] = 10_i16
  digits
end

# 1 + 2 ** -53, halfway between 1.0 and the next Float64.
private HALFWAY = "1.00000000000000011102230246251565404236316680908203125"

describe Grant::PG::Decoders::NumericDecoder do
  describe "#decode" do
    it "reads one group" do
      decode([9999_i16], 0_i16).to_s.should eq("9999")
    end

    context "at the boundary: 0, 32,767, 32,768 and 65,535 digit groups" do
      it "reads no groups as zero" do
        decode([] of Int16, 0_i16).to_s.should eq("0")
      end

      {32_767_u16, 32_768_u16}.each do |count|
        it "reads all of #{count} integer groups" do
          numeric = decode(ones(count), (count - 1).to_i16)
          numeric.ndigits.should eq(count)
          numeric.digits.size.should eq(count)
          numeric.to_s.should eq("1#{"0001" * (count - 1)}")
        end
      end

      it "reads all of 65,535 groups, the most the count holds" do
        numeric = decode(ones(65_535_u16), Int16::MAX, Int16::MAX)
        numeric.ndigits.should eq(65_535)
        numeric.to_s.should eq("1#{"0001" * 32_767}.#{"0001" * 8_191}000")
      end
    end

    context "at the boundary: PostgreSQL's largest numeric" do
      it "reads every digit on both sides of the point" do
        integer, _, fraction = decode(longest_digits, Int16::MAX, 16_383_i16).to_s.partition('.')
        integer.should eq("1#{"0001" * 32_767}")
        fraction.should eq("#{"0001" * 4_095}001")
      end

      it "reads it negative" do
        decode(longest_digits, Int16::MAX, 16_383_i16, sign: NEGATIVE).to_s.should start_with("-10001")
      end
    end

    context "just past the boundary: signs other than positive, negative and NaN" do
      it "refuses infinity, -infinity and an unknown sign" do
        {0xD000_u16, 0xF000_u16, 0x0001_u16}.each do |sign|
          expect_raises(ArgumentError, /\AUnknown enum Grant::PG::Numeric::Sign value: -?\d+\z/) do
            decode([] of Int16, 0_i16, sign: sign)
          end
        end
      end
    end
  end
end

describe Numeric do
  describe "#ndigits" do
    it "counts the groups sent" do
      decode_text("12345.6789").ndigits.should eq(3_u16)
    end

    context "at the boundary: no groups" do
      it "is zero for zero" do
        decode([] of Int16, 0_i16).ndigits.should eq(0_u16)
      end
    end

    context "just past the boundary: a result below zero in its unsigned type" do
      it "raises on a difference below zero, which to_i32 allows" do
        numeric = decode_text("10000")
        expect_raises(OverflowError, "Arithmetic overflow") { numeric.ndigits - 1 - numeric.weight }
        (numeric.ndigits.to_i32 - 1 - numeric.weight).should eq(-1)
      end
    end
  end

  describe "#to_f64" do
    it "gives the Float64 nearest to a short number" do
      {"1.3", "12345.6789123", "0.000300003", "123456789.123456789", "-50093.60754417"}.each do |text|
        decode_text(text).to_f64.should eq(text.to_f64)
      end
    end

    it "gives zero for zero and NaN for NaN only" do
      decode([] of Int16, 0_i16).to_f64.should eq(0.0)
      decode([] of Int16, 0_i16, sign: NOT_A_NUMBER).to_f64.nan?.should be_true
      decode([] of Int16, 0_i16, sign: NOT_A_NUMBER).to_f.nan?.should be_true
    end

    context "at the boundary: halfway between two Float64" do
      it "rounds the halfway value to the even one and anything above it up" do
        decode_text(HALFWAY).to_f64.should eq(1.0)
        decode_text("#{HALFWAY}#{"0" * 2_000}1").to_f64.should eq(1.0.next_float)
        decode_text("-#{HALFWAY}#{"0" * 2_000}1").to_f64.should eq(-(1.0.next_float))
      end
    end

    context "at the boundary: more groups than a power of 10,000 reaches" do
      {77_u16, 78_u16, 4_096_u16}.each do |count|
        it "converts 1.00010001 with #{count} groups after the point" do
          decode(ones(count + 1), 0_i16, (count * 4).to_i16).to_f64.should eq(1.0001000100010001)
        end
      end

      it "converts a long negative fraction" do
        decode([3333_i16] * 100, -1_i16, 400_i16, sign: NEGATIVE).to_f64.should eq(-1.0 / 3)
      end
    end

    context "at the boundary: the ends of Float64" do
      it "converts Float64::MAX and what rounds down to it" do
        decode_text("17976931348623157#{"0" * 292}").to_f64.should eq(Float64::MAX)
        decode_text("17976931348623158#{"0" * 292}").to_f64.should eq(Float64::MAX)
      end

      it "converts the smallest Float64 and the largest power of ten" do
        decode_text("0.#{"0" * 323}5").to_f64.should eq(5.0e-324)
        decode_text("1#{"0" * 308}").to_f64.should eq(1.0e308)
      end
    end

    context "just past the boundary: values Float64 cannot hold" do
      it "gives infinity above Float64::MAX, with the value's sign" do
        decode_text("17976931348623159#{"0" * 292}").to_f64.should eq(Float64::INFINITY)
        decode([1_i16], 100_i16, sign: NEGATIVE).to_f64.should eq(-Float64::INFINITY)
        decode([1_i16], Int16::MAX).to_f64.should eq(Float64::INFINITY)
        decode(longest_digits, Int16::MAX, 16_383_i16).to_f64.should eq(Float64::INFINITY)
        decode_text("17976931348623159#{"0" * 292}").to_f64.finite?.should be_false
      end

      it "gives zero below the smallest Float64, with the value's sign" do
        decode([1_i16], -100_i16, 400_i16).to_f64.should eq(0.0)
        below = decode([1_i16], Int16::MIN, Int16::MAX, sign: NEGATIVE).to_f64
        below.should eq(0.0)
        (1.0 / below).should eq(-Float64::INFINITY)
      end
    end
  end

  describe "#to_big_d" do
    it "converts a number with digits on both sides of the point" do
      decode_text("12345.6789").to_big_d.should eq(BigDecimal.new("12345.6789"))
    end

    context "at the boundary: a point right after the last group or past it" do
      it "converts whole numbers that end in groups of zeros to BigDecimal" do
        {"9999", "10000", "-123000000", "1#{"0" * 40_000}"}.each do |text|
          decode_text(text).to_big_d.should eq(BigDecimal.new(text))
        end
      end
    end

    context "just past the boundary: more than 32,767 groups" do
      it "converts every digit to BigDecimal" do
        numeric = decode(longest_digits, Int16::MAX, 16_383_i16)
        numeric.to_big_d.should eq(BigDecimal.new(numeric.to_s))
        numeric.to_big_d.should_not eq(BigDecimal.new(0, 0))
      end
    end
  end

  describe "#to_big_r" do
    it "converts a number with digits on both sides of the point" do
      decode_text("-1.3").to_big_r.should eq(BigRational.new(-13, 10))
    end

    context "at the boundary: a point right after the last group or past it" do
      it "converts whole numbers that end in groups of zeros to BigRational" do
        {"9999", "10000", "-123000000", "1#{"0" * 40_000}"}.each do |text|
          decode_text(text).to_big_r.should eq(BigRational.new(BigInt.new(text), 1))
        end
      end
    end

    context "just past the boundary: more than 32,767 groups" do
      it "converts every digit to BigRational" do
        value = BigInt.new("1#{"0001" * 32_767}")
        decode(ones(32_768_u16), Int16::MAX).to_big_r.should eq(BigRational.new(value, 1))
        decode(ones(32_768_u16), Int16::MAX).to_big_r.should_not eq(BigRational.new(0, 1))
      end
    end
  end
end
