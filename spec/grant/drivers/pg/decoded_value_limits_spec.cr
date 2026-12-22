require "spec"
require "../../../../src/grant/drivers/pg/pg"

private alias Decoders = Grant::PG::Decoders
private DATE_OID        = 1082
private TIMESTAMP_OID   = 1114
private TIMESTAMPTZ_OID = 1184
private INT4_OID        =   23

private record DecodingConnection, time_zone : Time::Location

# A column's bytes, with the connection a `timestamptz` asks for its zone.
private class ColumnValue < IO::Memory
  getter connection = DecodingConnection.new(Time::Location::UTC)
end

private def column(*parts) : ColumnValue
  io = ColumnValue.new
  parts.each do |part|
    part.is_a?(Bytes) ? io.write(part) : io.write_bytes(part, IO::ByteFormat::NetworkEndian)
  end
  io.rewind
  io
end

private def time_from(number : Int32 | Int64, oid : Int32) : Time
  Decoders::TimeDecoder.new.decode(column(number), sizeof(typeof(number)), oid)
end

private def int4_array(*header)
  decoder = Decoders::ArrayDecoder(Grant::PG::Int32Array, Decoders::Int32Decoder).new(1007)
  decoder.decode(column(*header), 0, 1007)
end

describe Grant::PG::Decoders do
  describe "integers" do
    context "at the boundary: the ends of int2, int4, int8, oid and pg_lsn" do
      it "reads both ends" do
        {Int16::MIN, Int16::MAX}.each { |number| Decoders::Int16Decoder.new.decode(column(number), 2, 21).should eq(number) }
        {Int32::MIN, Int32::MAX}.each { |number| Decoders::Int32Decoder.new.decode(column(number), 4, INT4_OID).should eq(number) }
        {Int64::MIN, Int64::MAX}.each { |number| Decoders::Int64Decoder.new.decode(column(number), 8, 20).should eq(number) }
        {UInt32::MIN, UInt32::MAX}.each { |number| Decoders::UIntDecoder.new.decode(column(number), 4, 26).should eq(number) }
        {UInt64::MIN, UInt64::MAX}.each { |number| Decoders::UInt64Decoder.new.decode(column(number), 8, 3220).should eq(number) }
      end
    end

    context "just past the boundary: a value one byte short" do
      it "reports the end of the value" do
        expect_raises(IO::EOFError, /\AEnd of file reached\z/) { Decoders::Int32Decoder.new.decode(column(Bytes.new(3)), 3, INT4_OID) }
      end
    end
  end

  describe "bool" do
    it "reads 0 and 1" do
      Decoders::BoolDecoder.new.decode(column(Bytes[0]), 1, 16).should be_false
      Decoders::BoolDecoder.new.decode(column(Bytes[1]), 1, 16).should be_true
    end

    it "refuses 2, 255 and an empty value" do
      {Bytes[2] => "2", Bytes[255] => "255", Bytes.empty => ""}.each do |bytes, shown|
        expect_raises(Exception, /\Abad boolean decode: #{shown}\z/) { Decoders::BoolDecoder.new.decode(column(bytes), bytes.size, 16) }
      end
    end
  end

  describe "text, bytea and uuid sizes" do
    context "at the boundary: empty values and 16 uuid bytes" do
      it "reads them" do
        Decoders::StringDecoder.new.decode(column(Bytes.empty), 0, 25).should eq("")
        Decoders::ByteaDecoder.new.decode(column(Bytes.empty), 0, 17).should eq(Bytes.empty)
        Decoders::UUIDDecoder.new.decode(column(Bytes.new(16, 0xff_u8)), 16, 2950).should eq(UUID.new("ffffffff-ffff-ffff-ffff-ffffffffffff"))
      end
    end

    context "just past the boundary: 15 uuid bytes" do
      it "reports the end of the value" do
        expect_raises(IO::EOFError, /\AEnd of file reached\z/) { Decoders::UUIDDecoder.new.decode(column(Bytes.new(15)), 15, 2950) }
      end
    end
  end

  # PostgreSQL's dates run from 4713 BC to 5874897 AD and its timestamps to
  # 294276 AD, and both have infinities. A `Time` holds years 1 to 9999.
  describe "dates" do
    context "at the boundary: 0001-01-01 and 9999-12-31" do
      it "reads both" do
        time_from(-730_119, DATE_OID).should eq(Time.utc(1, 1, 1))
        time_from(2_921_939, DATE_OID).should eq(Time.utc(9999, 12, 31))
      end
    end

    context "just past the boundary: one day either way, and the infinities" do
      it "refuses them" do
        {-730_120, 2_921_940, Int32::MIN, Int32::MAX}.each do |days|
          expect_raises(ArgumentError, /\AInvalid time: seconds out of range\z/) { time_from(days, DATE_OID) }
        end
      end
    end
  end

  describe "timestamps" do
    context "at the boundary: the first and last microsecond of years 1 to 9999" do
      it "reads both, with and without a time zone" do
        {TIMESTAMP_OID, TIMESTAMPTZ_OID}.each do |oid|
          time_from(-63_082_281_600_000_000_i64, oid).should eq(Time.utc(1, 1, 1))
          time_from(252_455_615_999_999_999_i64, oid).should eq(Time.utc(9999, 12, 31, 23, 59, 59, nanosecond: 999_999_000))
        end
      end

      it "reads one microsecond either side of 2000-01-01" do
        time_from(1_i64, TIMESTAMP_OID).should eq(Time.utc(2000, 1, 1, nanosecond: 1_000))
        time_from(-1_i64, TIMESTAMP_OID).should eq(Time.utc(1999, 12, 31, 23, 59, 59, nanosecond: 999_999_000))
      end
    end

    context "just past the boundary: one microsecond either way, and the infinities" do
      it "refuses them" do
        {-63_082_281_600_000_001_i64, 252_455_616_000_000_000_i64, Int64::MIN, Int64::MAX}.each do |microseconds|
          expect_raises(ArgumentError, /\AInvalid time: seconds out of range\z/) { time_from(microseconds, TIMESTAMP_OID) }
        end
      end
    end
  end

  describe "arrays" do
    context "at the boundary: 0, 1 and 6 dimensions, and an empty dimension" do
      it "reads them" do
        int4_array(0, 0, INT4_OID).should eq([] of Int32)
        int4_array(1, 0, INT4_OID, 1, 1, 4, 7).should eq([7])
        int4_array(1, 0, INT4_OID, 0, 1).should eq([] of Int32)
        int4_array(6, 0, INT4_OID, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 4, 7).should eq([[[[[[7]]]]]])
      end

      it "fills a lower bound of 2 with one nil" do
        int4_array(1, 0, INT4_OID, 1, 2, 4, 7).should eq([nil, 7])
      end
    end

    context "just past the boundary: -1 dimensions, -1 elements and a lower bound of 0" do
      it "refuses them" do
        expect_raises(ArgumentError, /\ANegative array size: -1\z/) { int4_array(-1, 0, INT4_OID) }
        expect_raises(ArgumentError, /\ANegative array size: -1\z/) { int4_array(1, 0, INT4_OID, -1, 1) }
        expect_raises(Grant::PG::RuntimeError, /\AOnly lower-bounds >= 1 are supported\z/) { int4_array(1, 0, INT4_OID, 1, 0, 4, 7) }
      end

      it "refuses a lower bound whose size passes Int32" do
        expect_raises(OverflowError, /\AArithmetic overflow\z/) { int4_array(1, 0, INT4_OID, 2, Int32::MAX, 4, 7) }
      end
    end

    it "refuses a NULL element read as a type without nil" do
      expect_raises(Grant::PG::RuntimeError, /\Aunexpected NULL\z/) do
        Decoders.decode_array(column(1, 1, INT4_OID, 1, 1, -1), 24, Array(Int32))
      end
    end
  end
end
