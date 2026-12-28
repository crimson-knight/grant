require "spec"
require "../../../src/grant/sqlite_engine"

# The limits of the record format (fileformat2.html §1.6 and §2.1): the
# varint widths, the serial types, the columns a record header may name,
# the integer widths the encoder picks, and SQLITE_MAX_LENGTH for a whole
# record.

private alias Value = Grant::SQLiteEngine::Value

private UTF8 = Grant::SQLiteEngine::TextEncoding::UTF8

# A record of *count* NULL columns: a three-byte header-size varint, then
# one serial type 0 per column.
private def null_record(count : UInt16) : Bytes
  header_size = count.to_u32 + 3_u32
  record = Bytes.new(header_size)
  record[0] = (0x80_u32 | (header_size >> 14)).to_u8
  record[1] = (0x80_u32 | ((header_size >> 7) & 0x7f_u32)).to_u8
  record[2] = (header_size & 0x7f_u32).to_u8
  record
end

private def decode(payload : Bytes) : Array(Value)
  Grant::SQLiteEngine::Record.decode(payload, UTF8, 2_u32)
end

# `Varint.size` and `Varint.encode` declare `value : Int64` and return
# Int32, so the specs pass and compare those types.
describe Grant::SQLiteEngine::Varint do
  describe ".size" do
    it "takes two bytes for a typical 300" do
      Grant::SQLiteEngine::Varint.size(300_i64).should eq(2)
    end

    context "at the boundary: 0 and 0x7f in one byte, 2^56 - 1 in eight bytes" do
      it "returns 1 for 0 and 0x7f" do
        Grant::SQLiteEngine::Varint.size(0_i64).should eq(1)
        Grant::SQLiteEngine::Varint.size(0x7f_i64).should eq(1)
      end

      it "returns 8 for 2^56 - 1" do
        Grant::SQLiteEngine::Varint.size(0x00ff_ffff_ffff_ffff_i64).should eq(8)
      end
    end

    context "just past the boundary: 0x80, 2^56, Int64::MAX and every negative value" do
      it "takes two bytes from 0x80" do
        Grant::SQLiteEngine::Varint.size(0x80_i64).should_not eq(1)
        Grant::SQLiteEngine::Varint.size(0x80_i64).should eq(2)
      end

      it "takes the nine-byte cap from 2^56, at Int64::MAX, and for -1 and Int64::MIN" do
        {0x0100_0000_0000_0000_i64, Int64::MAX, -1_i64, Int64::MIN}.each do |value|
          Grant::SQLiteEngine::Varint.size(value).should_not eq(8)
          Grant::SQLiteEngine::Varint.size(value).should eq(Grant::SQLiteEngine::Limits::MAX_VARINT_BYTES)
        end
      end
    end
  end

  describe ".encode" do
    it "writes a typical 300 in two bytes that .decode reads back" do
      bytes = Bytes.new(9)
      Grant::SQLiteEngine::Varint.encode(300_i64, bytes, 0).should eq(2)
      Grant::SQLiteEngine::Varint.decode(bytes, 0).should eq({300_i64, 2})
    end

    context "at the boundary: each width edge, from 0 to Int64::MIN" do
      it "writes each value in .size bytes so that .decode reads it back" do
        bytes = Bytes.new(9)
        [0_i64, 0x7f_i64, 0x80_i64, 0x00ff_ffff_ffff_ffff_i64, 0x0100_0000_0000_0000_i64, Int64::MAX, Int64::MIN, -1_i64].each do |value|
          written = Grant::SQLiteEngine::Varint.encode(value, bytes, 0)
          written.should eq(Grant::SQLiteEngine::Varint.size(value))
          Grant::SQLiteEngine::Varint.decode(bytes, 0).should eq({value, written})
        end
      end
    end

    context "just past the boundary: a buffer one byte shorter than the varint" do
      it "raises IndexError for a two-byte value in one byte and a nine-byte value in eight" do
        expect_raises(IndexError, /Index out of bounds/) do
          Grant::SQLiteEngine::Varint.encode(0x80_i64, Bytes.new(1), 0)
        end
        expect_raises(IndexError, /Index out of bounds/) do
          Grant::SQLiteEngine::Varint.encode(-1_i64, Bytes.new(8), 0)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Record do
  describe ".decode" do
    it "decodes a typical record of a NULL, an integer and a text" do
      decode(Bytes[4, 0, 1, 15, 7, 0x61]).should eq([nil, 7_i64, "a"] of Value)
    end

    context "at the boundary of the column count: 32,767 columns" do
      it "decodes every column" do
        decode(null_record(32_767_u16)).size.should eq(32_767)
      end
    end

    context "just past the boundary of the column count: 32,768 columns" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record has more than 32767 columns/) do
          decode(null_record(32_768_u16))
        end
      end
    end

    context "at the boundary of the header size: the varint's own length (1) and the payload size" do
      it "decodes a header of one byte as no columns" do
        decode(Bytes[1]).should eq([] of Value)
      end

      it "decodes a header as long as the payload" do
        decode(Bytes[3, 0, 0]).should eq([nil, nil] of Value)
      end
    end

    context "just past the boundary of the header size: 0, one byte past the payload, and an empty payload" do
      it "raises CorruptDatabase for a header size of 0" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record header size 0 is outside 1\.\.3/) do
          decode(Bytes[0, 0, 0])
        end
      end

      it "raises CorruptDatabase for a header size one byte past the payload" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record header size 4 is outside 1\.\.3/) do
          decode(Bytes[4, 0, 0])
        end
      end

      it "raises CorruptDatabase for an empty payload" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /record header varint is truncated/) do
          decode(Bytes.empty)
        end
      end
    end

    context "at the boundary of the serial types: 0 and 9, then 12 and 13" do
      it "decodes each" do
        decode(Bytes[2, 0]).should eq([nil] of Value)
        decode(Bytes[2, 9]).should eq([1_i64] of Value)
        decode(Bytes[2, 12]).should eq([Bytes.empty] of Value)
        decode(Bytes[2, 13]).should eq([""] of Value)
      end
    end

    context "just past the boundary of the serial types: 10, 11 and -1" do
      it "raises CorruptDatabase for the reserved 10 and 11" do
        {10_u8, 11_u8}.each do |serial_type|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /serial type #{serial_type} is reserved/) do
            decode(Bytes[2, serial_type])
          end
        end
      end

      it "raises CorruptDatabase for a nine-byte varint that reads as -1" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /serial type -1 is negative/) do
          decode(Bytes[10, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
        end
      end
    end
  end
end

# `RecordEncoder.integer_serial_type` declares `value : Int64` and returns
# Int64, so the specs pass and compare Int64 values.
describe Grant::SQLiteEngine::RecordEncoder do
  describe ".integer_serial_type" do
    it "stores a typical 1,000 in two bytes" do
      Grant::SQLiteEngine::RecordEncoder.integer_serial_type(1_000_i64, 4_u32).should eq(2_i64)
    end

    context "at the boundary: 0 and 1 from schema format 4, and each width's edges for both signs" do
      it "stores 0 and 1 in the header alone from schema format 4, and in one byte before it" do
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(0_i64, 4_u32).should eq(8_i64)
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(1_i64, 4_u32).should eq(9_i64)
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(0_i64, 3_u32).should eq(1_i64)
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(1_i64, 3_u32).should eq(1_i64)
      end

      it "takes the fewest bytes at each width's edges, and the record round-trips" do
        six_byte_maximum = Grant::SQLiteEngine::StoredValue::SIX_BYTE_INTEGER_MAXIMUM
        {
          {127_i64, 1_i64}, {-128_i64, 1_i64}, {32_767_i64, 2_i64}, {-32_768_i64, 2_i64},
          {8_388_607_i64, 3_i64}, {-8_388_608_i64, 3_i64}, {2_147_483_647_i64, 4_i64}, {-2_147_483_648_i64, 4_i64},
          {six_byte_maximum, 5_i64}, {-six_byte_maximum - 1, 5_i64}, {Int64::MAX, 6_i64}, {Int64::MIN, 6_i64},
        }.each do |value, serial_type|
          Grant::SQLiteEngine::RecordEncoder.integer_serial_type(value, 4_u32).should eq(serial_type)
          record = Grant::SQLiteEngine::RecordEncoder.encode(([value] of Value), UTF8)
          record[1].should eq(serial_type.to_u8)
          decode(record).should eq([value] of Value)
        end
      end
    end

    context "just past the boundary: 2 at schema format 4, and one step past each width's edges for both signs" do
      it "stores 2 in one byte rather than the header" do
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(2_i64, 4_u32).should_not eq(10_i64)
        Grant::SQLiteEngine::RecordEncoder.integer_serial_type(2_i64, 4_u32).should eq(1_i64)
      end

      it "takes one more width one step past each edge, and the record round-trips" do
        six_byte_maximum = Grant::SQLiteEngine::StoredValue::SIX_BYTE_INTEGER_MAXIMUM
        {
          {128_i64, 2_i64}, {-129_i64, 2_i64}, {32_768_i64, 3_i64}, {-32_769_i64, 3_i64},
          {8_388_608_i64, 4_i64}, {-8_388_609_i64, 4_i64}, {2_147_483_648_i64, 5_i64}, {-2_147_483_649_i64, 5_i64},
          {six_byte_maximum + 1, 6_i64}, {-six_byte_maximum - 2, 6_i64},
        }.each do |value, serial_type|
          Grant::SQLiteEngine::RecordEncoder.integer_serial_type(value, 4_u32).should_not eq(serial_type - 1)
          Grant::SQLiteEngine::RecordEncoder.integer_serial_type(value, 4_u32).should eq(serial_type)
          record = Grant::SQLiteEngine::RecordEncoder.encode(([value] of Value), UTF8)
          decode(record).should eq([value] of Value)
        end
      end
    end
  end

  describe ".encode" do
    # 1,000 blobs of 999,990 bytes (three-byte serial types) and one tail
    # blob (a two-byte serial type) behind a 3,004-byte header.
    blob = Bytes.new(999_990)

    it "encodes a typical record of a NULL, an integer and a text" do
      Grant::SQLiteEngine::RecordEncoder.encode(([nil, 7_i64, "a"] of Value), UTF8).should eq(Bytes[4, 0, 1, 15, 7, 0x61])
    end

    context "at the boundary: no values, and a record of exactly 1,000,000,000 bytes" do
      it "encodes no values as a one-byte header" do
        Grant::SQLiteEngine::RecordEncoder.encode(([] of Value), UTF8).should eq(Bytes[1])
      end

      it "builds a record of exactly 1,000,000,000 bytes" do
        tail = Bytes.new(6_996)
        record = Grant::SQLiteEngine::RecordEncoder.encode(1_001, UTF8, 4_u32) { |index| (index < 1_000 ? blob : tail).as(Value) }
        record.size.should eq(Grant::SQLiteEngine::Limits::MAX_RECORD_BYTES)
        Grant::SQLiteEngine::Varint.decode(record, 0).should eq({3_004_i64, 2})
      end
    end

    context "just past the boundary: 1,000,000,001 bytes" do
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
    it "keeps a typical 1,000 as an INTEGER" do
      Grant::SQLiteEngine::StoredValue.real(1_000_i64).should eq(1_000_i64)
    end

    context "at the boundary: -2^47 and 2^47 - 1" do
      it "keeps each as an INTEGER" do
        six_byte_maximum = Grant::SQLiteEngine::StoredValue::SIX_BYTE_INTEGER_MAXIMUM
        Grant::SQLiteEngine::StoredValue.real(six_byte_maximum).should eq(six_byte_maximum)
        Grant::SQLiteEngine::StoredValue.real(-six_byte_maximum - 1).should eq(-six_byte_maximum - 1)
      end
    end

    context "just past the boundary: 2^47 and -2^47 - 1" do
      it "makes a REAL of each" do
        six_byte_maximum = Grant::SQLiteEngine::StoredValue::SIX_BYTE_INTEGER_MAXIMUM
        {six_byte_maximum + 1, -six_byte_maximum - 2}.each do |value|
          stored = Grant::SQLiteEngine::StoredValue.real(value)
          stored.should_not be_a(Int64)
          stored.should eq(value.to_f64)
        end
      end
    end
  end

  describe ".whole_number" do
    it "makes an INTEGER of a typical 3.0" do
      Grant::SQLiteEngine::StoredValue.whole_number(3.0).should eq(3_i64)
    end

    context "at the boundary: the largest double below 2^63 and its negative" do
      it "makes an INTEGER of each" do
        largest_below = Grant::SQLiteEngine::StoredValue::TWO_TO_THE_63.prev_float
        Grant::SQLiteEngine::StoredValue.whole_number(largest_below).should eq(largest_below.to_i64)
        Grant::SQLiteEngine::StoredValue.whole_number(-largest_below).should eq(-largest_below.to_i64)
      end
    end

    # Issue 522: C 3.55.0 makes an INTEGER of the REAL -2^63 too, as Int64 holds
    # it. Text that reads as -2^63 stays a REAL.
    context "at the boundary: -2^63" do
      it "makes an INTEGER of the number, and keeps the REAL when it came from text" do
        lowest = -Grant::SQLiteEngine::StoredValue::TWO_TO_THE_63
        Grant::SQLiteEngine::StoredValue.whole_number(lowest).should eq(Int64::MIN)
        stored = Grant::SQLiteEngine::StoredValue.whole_number(lowest, from_text: true)
        stored.should_not be_a(Int64)
        stored.should eq(lowest)
      end
    end

    context "just past the boundary: 2^63, the next double below -2^63, ±infinity, NaN and a fraction" do
      it "keeps the REAL for 2^63, the next double below -2^63 and ±infinity" do
        two_to_the_63 = Grant::SQLiteEngine::StoredValue::TWO_TO_THE_63
        {two_to_the_63, (-two_to_the_63).prev_float, Float64::INFINITY, -Float64::INFINITY}.each do |real|
          stored = Grant::SQLiteEngine::StoredValue.whole_number(real)
          stored.should_not be_a(Int64)
          stored.should eq(real)
        end
      end

      it "keeps NaN as NaN" do
        stored = Grant::SQLiteEngine::StoredValue.whole_number(Float64::NAN)
        stored.should_not be_a(Int64)
        stored.as?(Float64).try(&.nan?).should be_true
      end

      it "keeps 2.5 as a REAL" do
        stored = Grant::SQLiteEngine::StoredValue.whole_number(2.5)
        stored.should_not be_a(Int64)
        stored.should eq(2.5)
      end
    end
  end
end
