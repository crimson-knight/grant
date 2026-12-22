require "spec"
require "../../../../src/grant/drivers/pg/pg"

private alias Numeric = Grant::PG::Numeric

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

private def ones(count : UInt16) : Array(Int16)
  Array(Int16).new(count.to_i32, 1_i16)
end

# PostgreSQL's largest numeric: 131,072 digits before the point and 16,383
# after it. The last group holds three of those digits, so it ends in a zero.
private def longest_digits : Array(Int16)
  digits = ones(36_864_u16)
  digits[-1] = 10_i16
  digits
end

describe Grant::PG::Numeric do
  describe "digit groups" do
    context "at the boundary: 0, 1, 32,767 and 32,768 groups" do
      it "decodes no groups as zero" do
        decode([] of Int16, 0_i16).to_s.should eq("0")
      end

      it "decodes one group" do
        decode([9999_i16], 0_i16).to_s.should eq("9999")
      end

      {32_767_u16, 32_768_u16}.each do |count|
        it "decodes #{count} integer groups" do
          numeric = decode(ones(count), (count - 1).to_i16)
          numeric.digits.size.should eq(count)
          numeric.to_s.should eq("1#{"0001" * (count - 1)}")
        end
      end
    end

    # 131,072 digits before the decimal point and 16,383 after it take 32,768
    # and 4,096 groups.
    # https://www.postgresql.org/docs/current/datatype-numeric.html
    context "at the boundary: PostgreSQL's largest numeric, 36,864 groups" do
      it "decodes every digit on both sides of the point" do
        text = decode(longest_digits, Int16::MAX, 16_383_i16).to_s
        integer, _, fraction = text.partition('.')
        integer.should eq("1#{"0001" * 32_767}")
        fraction.size.should eq(16_383)
        fraction.should eq("#{"0001" * 4_095}001")
      end

      it "decodes it negative" do
        decode(longest_digits, Int16::MAX, 16_383_i16, sign: 0x4000_u16).to_s.should start_with("-10001")
      end
    end

    it "decodes 65,535 groups, the most the count holds" do
      numeric = decode(ones(65_535_u16), Int16::MAX, Int16::MAX)
      numeric.ndigits.should eq(65_535)
      numeric.digits.size.should eq(65_535)
    end
  end

  describe "#to_f64" do
    context "at the boundary: numerics with more digits than 10,000 ** n reaches" do
      {77_u16, 78_u16, 79_u16, 400_u16, 4_096_u16}.each do |count|
        it "converts 1.00010001... with #{count} groups after the point" do
          decode(ones(count + 1), 0_i16, (count * 4).to_i16).to_f64.should be_close(1.0001000100010001, 1e-15)
        end
      end

      it "converts a long negative fraction" do
        decode([3333_i16] * 100, -1_i16, 400_i16, sign: 0x4000_u16).to_f64.should be_close(-1 / 3, 1e-15)
      end
    end

    context "at the boundary: the ends of Float64" do
      it "converts Float64::MAX written out" do
        # 1.7976931348623157e308 is 179769... followed by zeros: 309 digits.
        digits = [1_i16, 7976_i16, 9313_i16, 4862_i16, 3157_i16]
        decode(digits, 77_i16).to_f64.should eq(17976931348623157e292)
      end

      it "converts 1e308" do
        decode([1_i16], 77_i16).to_f64.should eq(1e308)
      end

      it "converts 1e-308" do
        decode([1_i16], -77_i16, 308_i16).to_f64.should eq(1e-308)
      end
    end

    context "just past the boundary: values Float64 cannot hold" do
      it "gives infinity above Float64::MAX, with the value's sign" do
        decode([2_i16], 77_i16).to_f64.should eq(Float64::INFINITY)
        decode([1_i16], 100_i16).to_f64.should eq(Float64::INFINITY)
        decode([1_i16], 100_i16, sign: 0x4000_u16).to_f64.should eq(-Float64::INFINITY)
        decode(longest_digits, Int16::MAX, 16_383_i16).to_f64.should eq(Float64::INFINITY)
      end

      it "gives zero below the smallest Float64" do
        decode([1_i16], -100_i16, 400_i16).to_f64.should eq(0.0)
      end

      it "refuses PostgreSQL's own infinity, which never becomes a Numeric" do
        expect_raises(ArgumentError, /\AUnknown enum Grant::PG::Numeric::Sign value: -12288\z/) { decode([] of Int16, 0_i16, sign: 0xD000_u16).to_f64 }
      end
    end

    it "gives NaN for NaN only" do
      decode([] of Int16, 0_i16, sign: 0xC000_u16).to_f64.nan?.should be_true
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
