require "spec"
require "../../../src/grant/sqlite_engine"

# The limits of the record format (fileformat2.html §1.6 and §2.1): the
# varint widths, the serial types, the columns a record header may name,
# the integer widths the encoder picks, and SQLITE_MAX_LENGTH for a whole
# record.

private alias Value = Grant::SQLiteEngine::Value

private UTF8 = Grant::SQLiteEngine::TextEncoding::UTF8

private def record_bytes(*bytes : Int32) : Bytes
  Bytes.new(bytes.size) { |index| bytes[index].to_u8 }
end

# A record of *count* NULL columns: a three-byte header-size varint, then
# one serial type 0 per column.
private def null_record(count : Int32) : Bytes
  header_size = count + 3
  record = Bytes.new(header_size)
  record[0] = (0x80 | (header_size >> 14)).to_u8
  record[1] = (0x80 | ((header_size >> 7) & 0x7f)).to_u8
  record[2] = (header_size & 0x7f).to_u8
  record
end

private def decode(payload : Bytes) : Array(Value)
  Grant::SQLiteEngine::Record.decode(payload, UTF8, 2_u32)
end

describe Grant::SQLiteEngine::Varint do
  describe ".size" do
    it "takes one byte up to 0x7f and two from 0x80" do
      Grant::SQLiteEngine::Varint.size(0x7f_i64).should eq(1)
      Grant::SQLiteEngine::Varint.size(0x80_i64).should eq(2)
    end

    it "takes eight bytes up to 2^56 - 1 and nine from 2^56, and for every negative value" do
      Grant::SQLiteEngine::Varint.size(0x00ff_ffff_ffff_ffff_i64).should eq(8)
      Grant::SQLiteEngine::Varint.size(0x0100_0000_0000_0000_i64).should eq(9)
      Grant::SQLiteEngine::Varint.size(Int64::MAX).should eq(9)
      Grant::SQLiteEngine::Varint.size(-1_i64).should eq(9)
    end
  end

  describe ".encode" do
    it "writes each width edge so that .decode reads the value back in the same bytes" do
      bytes = Bytes.new(9)
      [0_i64, 0x7f_i64, 0x80_i64, 0x00ff_ffff_ffff_ffff_i64, 0x0100_0000_0000_0000_i64, Int64::MAX, Int64::MIN, -1_i64].each do |value|
        written = Grant::SQLiteEngine::Varint.encode(value, bytes, 0)
        written.should eq(Grant::SQLiteEngine::Varint.size(value))
        Grant::SQLiteEngine::Varint.decode(bytes, 0).should eq({value, written})
      end
    end
  end
end

describe Grant::SQLiteEngine::Record do
  describe ".decode" do
    context "at the upper edge: 32,767 columns" do
      it "decodes every column" do
        decode(null_record(32_767)).size.should eq(32_767)
      end
    end

    context "one step outside: 32,768 columns" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record has more than 32767 columns/) do
          decode(null_record(32_768))
        end
      end
    end

    it "takes a header size from the varint's own length to the payload size, and refuses one byte either side" do
      decode(record_bytes(1)).should eq([] of Value)
      decode(record_bytes(3, 0, 0)).should eq([nil, nil] of Value)
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record header size 0 is outside 1\.\.3/) do
        decode(record_bytes(0, 0, 0))
      end
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record header size 4 is outside 1\.\.3/) do
        decode(record_bytes(4, 0, 0))
      end
    end

    it "takes serial types 0 to 9 and 12 and up, and refuses 10, 11 and negative ones" do
      decode(record_bytes(2, 0)).should eq([nil] of Value)
      decode(record_bytes(2, 9)).should eq([1_i64] of Value)
      decode(record_bytes(2, 12)).should eq([Bytes.empty] of Value)
      decode(record_bytes(2, 13)).should eq([""] of Value)
      {10, 11}.each do |serial_type|
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /serial type #{serial_type} is reserved/) do
          decode(record_bytes(2, serial_type))
        end
      end
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /serial type -1 is negative/) do
        decode(record_bytes(10, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff))
      end
    end
  end
end

describe Grant::SQLiteEngine::RecordEncoder do
  describe ".integer_serial_type" do
    it "stores 0 and 1 in the header alone from schema format 4, and in one byte before it" do
      Grant::SQLiteEngine::RecordEncoder.integer_serial_type(0_i64, 4_u32).should eq(8_i64)
      Grant::SQLiteEngine::RecordEncoder.integer_serial_type(1_i64, 4_u32).should eq(9_i64)
      Grant::SQLiteEngine::RecordEncoder.integer_serial_type(0_i64, 3_u32).should eq(1_i64)
      Grant::SQLiteEngine::RecordEncoder.integer_serial_type(1_i64, 3_u32).should eq(1_i64)
      Grant::SQLiteEngine::RecordEncoder.integer_serial_type(2_i64, 4_u32).should eq(1_i64)
    end

    it "takes the fewest bytes at each width's edges and one more one step past them, for both signs" do
      six_byte_maximum = Grant::SQLiteEngine::StoredValue::SIX_BYTE_INTEGER_MAXIMUM
      {
        {127_i64, 1_i64}, {128_i64, 2_i64}, {-128_i64, 1_i64}, {-129_i64, 2_i64},
        {32_767_i64, 2_i64}, {32_768_i64, 3_i64}, {-32_768_i64, 2_i64}, {-32_769_i64, 3_i64},
        {8_388_607_i64, 3_i64}, {8_388_608_i64, 4_i64}, {-8_388_608_i64, 3_i64}, {-8_388_609_i64, 4_i64},
        {2_147_483_647_i64, 4_i64}, {2_147_483_648_i64, 5_i64}, {-2_147_483_648_i64, 4_i64}, {-2_147_483_649_i64, 5_i64},
        {six_byte_maximum, 5_i64}, {six_byte_maximum + 1, 6_i64}, {-six_byte_maximum - 1, 5_i64}, {-six_byte_maximum - 2, 6_i64},
        {Int64::MAX, 6_i64}, {Int64::MIN, 6_i64},
      }.each do |value, serial_type|
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(value, 4_u32).should eq(serial_type)
        record = Grant::SQLiteEngine::RecordEncoder.encode(([value] of Value), UTF8)
        record[1].should eq(serial_type.to_u8)
        decode(record).should eq([value] of Value)
      end
    end
  end

  describe ".encode" do
    # 1,000 blobs of 999,990 bytes (three-byte serial types) and one tail
    # blob (a two-byte serial type) behind a 3,004-byte header.
    blob = Bytes.new(999_990)

    context "at the upper edge: a record of exactly 1,000,000,000 bytes" do
      it "builds it" do
        tail = Bytes.new(6_996)
        record = Grant::SQLiteEngine::RecordEncoder.encode(1_001, UTF8, 4_u32) { |index| (index < 1_000 ? blob : tail).as(Value) }
        record.size.should eq(Grant::SQLiteEngine::Limits::MAX_RECORD_BYTES)
        Grant::SQLiteEngine::Varint.decode(record, 0).should eq({3_004_i64, 2})
      end
    end

    context "one step outside: 1,000,000,001 bytes" do
      it "raises LimitExceeded naming SQLITE_MAX_LENGTH" do
        tail = Bytes.new(6_997)
        error = expect_raises(Grant::SQLiteEngine::LimitExceeded, /SQLITE_MAX_LENGTH exceeded: a record of 1000000001 bytes is larger than 1000000000/) do
          Grant::SQLiteEngine::RecordEncoder.encode(1_001, UTF8, 4_u32) { |index| (index < 1_000 ? blob : tail).as(Value) }
        end
        error.limit.should eq("SQLITE_MAX_LENGTH")
      end
    end
  end
end

describe Grant::SQLiteEngine::StoredValue do
  describe ".real" do
    it "keeps an integer inside the six-byte range and makes a REAL of one step past either end" do
      six_byte_maximum = Grant::SQLiteEngine::StoredValue::SIX_BYTE_INTEGER_MAXIMUM
      Grant::SQLiteEngine::StoredValue.real(six_byte_maximum).should eq(six_byte_maximum)
      Grant::SQLiteEngine::StoredValue.real(-six_byte_maximum - 1).should eq(-six_byte_maximum - 1)
      Grant::SQLiteEngine::StoredValue.real(six_byte_maximum + 1).should eq((six_byte_maximum + 1).to_f64)
      Grant::SQLiteEngine::StoredValue.real(-six_byte_maximum - 2).should eq((-six_byte_maximum - 2).to_f64)
    end
  end

  describe ".whole_number" do
    it "makes an INTEGER of a whole REAL inside -2^63 to 2^63, exclusive, and keeps the REAL at either end" do
      largest_below = Grant::SQLiteEngine::StoredValue::TWO_TO_THE_63.prev_float
      Grant::SQLiteEngine::StoredValue.whole_number(largest_below).should eq(largest_below.to_i64)
      Grant::SQLiteEngine::StoredValue.whole_number(-largest_below).should eq(-largest_below.to_i64)
      Grant::SQLiteEngine::StoredValue.whole_number(Grant::SQLiteEngine::StoredValue::TWO_TO_THE_63).should eq(9.223372036854775808e18)
      Grant::SQLiteEngine::StoredValue.whole_number(-Grant::SQLiteEngine::StoredValue::TWO_TO_THE_63).should eq(-9.223372036854775808e18)
    end
  end
end
