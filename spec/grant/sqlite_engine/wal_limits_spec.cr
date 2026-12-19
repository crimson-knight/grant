require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"

# The limits of the write-ahead log (walformat.html §1): the header size,
# the page sizes and format version a WAL may name, a frame cut short, the
# checksum's switch to four lanes, and the frame count that starts an
# automatic checkpoint.

# The WAL checksum of walformat.html §1 in its plain serial form, over
# little-endian words: the reference every variant must match.
private def serial_checksum(words : Bytes, seed : {UInt32, UInt32}) : {UInt32, UInt32}
  sum0, sum1 = seed
  index = 0
  while index + 8 <= words.size
    sum0 = sum0 &+ IO::ByteFormat::LittleEndian.decode(UInt32, words[index, 4]) &+ sum1
    sum1 = sum1 &+ IO::ByteFormat::LittleEndian.decode(UInt32, words[index + 4, 4]) &+ sum0
    index += 8
  end
  {sum0, sum1}
end

# A little-endian WAL of *page_size* pages naming *format_version*, with
# one commit frame for page 1 (a database of one page).
private def wal_bytes(page_size : UInt32 = 512_u32, format_version : UInt32 = 3_007_000_u32) : Bytes
  wal = Bytes.new(32 + 24 + page_size)
  IO::ByteFormat::BigEndian.encode(0x377f0682_u32, wal[0, 4])
  IO::ByteFormat::BigEndian.encode(format_version, wal[4, 4])
  IO::ByteFormat::BigEndian.encode(page_size, wal[8, 4])
  IO::ByteFormat::BigEndian.encode(7_u32, wal[16, 4])
  IO::ByteFormat::BigEndian.encode(11_u32, wal[20, 4])
  header_sums = serial_checksum(wal[0, 24], {0_u32, 0_u32})
  IO::ByteFormat::BigEndian.encode(header_sums[0], wal[24, 4])
  IO::ByteFormat::BigEndian.encode(header_sums[1], wal[28, 4])
  frame = wal[32, 24 + page_size]
  IO::ByteFormat::BigEndian.encode(1_u32, frame[0, 4])
  IO::ByteFormat::BigEndian.encode(1_u32, frame[4, 4])
  wal[16, 8].copy_to(frame[8, 8])
  frame[24 + page_size - 1] = 0x5a_u8
  frame_sums = serial_checksum(frame[24, page_size], serial_checksum(frame[0, 8], header_sums))
  IO::ByteFormat::BigEndian.encode(frame_sums[0], frame[16, 4])
  IO::ByteFormat::BigEndian.encode(frame_sums[1], frame[20, 4])
  wal
end

private def read_wal(bytes : Bytes) : Grant::SQLiteEngine::WalReader?
  Grant::SQLiteEngine::WalReader.read?(Grant::SQLiteEngine::MemoryByteSource.new(bytes))
end

describe Grant::SQLiteEngine::WalReader do
  describe ".read?" do
    it "reads a WAL with its whole commit frame and ignores one a byte short, or shorter than the 32-byte header" do
      wal = wal_bytes
      reader = read_wal(wal)
      reader.should_not be_nil
      reader.try(&.committed_frame_count).should eq(1)
      read_wal(wal[0, wal.size - 1]).should be_nil
      read_wal(wal[0, 32]).should be_nil
      read_wal(wal[0, 31]).should be_nil
    end

    it "takes page sizes 512 and 65,536 and ignores a WAL naming 256, 513 or 131,072" do
      read_wal(wal_bytes(512_u32)).try(&.page_size).should eq(512)
      read_wal(wal_bytes(65_536_u32)).try(&.page_size).should eq(65_536)
      {256_u32, 513_u32, 131_072_u32}.each do |page_size|
        read_wal(wal_bytes(page_size)).should be_nil
      end
    end

    it "takes format version 3,007,000 alone and refuses one step either side" do
      read_wal(wal_bytes(format_version: 3_007_000_u32)).should_not be_nil
      {3_006_999_u32, 3_007_001_u32}.each do |version|
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /WAL format version #{version} is not 3007000/) do
          read_wal(wal_bytes(format_version: version))
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::WriteAheadLog do
  describe ".checksum" do
    it "gives the serial checksum one pair below, at and past the four-lane threshold of 64 pairs" do
      minimum = Grant::SQLiteEngine::WriteAheadLog::LANE_MINIMUM_PAIRS
      random = Random.new(42)
      {minimum - 1, minimum, minimum + 1, minimum + 3, 8_192}.each do |pairs|
        words = Bytes.new(pairs * 8) { random.rand(UInt8) }
        seed = {random.rand(UInt32), random.rand(UInt32)}
        Grant::SQLiteEngine::WriteAheadLog.checksum(words, seed).should eq(serial_checksum(words, seed))
      end
    end
  end
end

# The WAL frames and the main file's size right after the first table of a
# new WAL database with *wal_autocheckpoint*; a checkpoint copies the
# frames into the main file.
private def first_table_in_wal(wal_autocheckpoint : Int32) : {UInt32, Int64}
  directory = File.tempname("wal_autocheckpoint")
  Dir.mkdir_p(directory)
  path = File.join(directory, "wal.db")
  database = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: 512,
    journal_mode: Grant::SQLiteEngine::JournalMode::Wal, wal_autocheckpoint: wal_autocheckpoint)
  begin
    database.create_table("CREATE TABLE t (a)")
    log = database.pager.write_ahead_log
    raise "the database is not in WAL mode" unless log
    {log.frame_count, File.size(path)}
  ensure
    database.close
    FileUtils.rm_rf(directory)
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#wal_autocheckpoint=" do
    it "checkpoints once the WAL holds the set number of frames, and not one frame short or at 0 or below" do
      frames, unchecked_size = first_table_in_wal(0)
      frames.should be > 1
      first_table_in_wal(-1)[1].should eq(unchecked_size)
      first_table_in_wal(frames.to_i32 + 1)[1].should eq(unchecked_size)
      first_table_in_wal(frames.to_i32)[1].should be > unchecked_size
      first_table_in_wal(1)[1].should be > unchecked_size
    end
  end
end

# Yields a copy of a WAL database taken while its connection still had
# table `u` in the WAL (as a crash leaves it), its WAL header naming
# *format_version*; opening it recovers the wal-index from the WAL.
private def with_crashed_copy(format_version : UInt32, & : Grant::SQLiteEngine::Database ->) : Nil
  directory = File.tempname("wal_recovery")
  Dir.mkdir_p(directory)
  begin
    path = File.join(directory, "live.db")
    live = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: 512)
    live.create_table("CREATE TABLE t (a)")
    live.journal_mode = Grant::SQLiteEngine::JournalMode::Wal
    live.pager.wal_autocheckpoint = 0
    live.create_table("CREATE TABLE u (b)")
    copy = File.join(directory, "copy.db")
    FileUtils.cp(path, copy)
    wal = File.read("#{path}-wal").to_slice.dup
    live.close
    set_wal_format_version(wal, format_version)
    File.write("#{copy}-wal", wal)
    database = Grant::SQLiteEngine::Database.open(copy, read_write: true)
    begin
      yield database
    ensure
      database.close
    end
  ensure
    FileUtils.rm_rf(directory)
  end
end

private def set_wal_format_version(wal : Bytes, version : UInt32) : Nil
  IO::ByteFormat::BigEndian.encode(version, wal[4, 4])
  big_endian = IO::ByteFormat::BigEndian.decode(UInt32, wal[0, 4]) & 1 == 1
  sums = Grant::SQLiteEngine::WriteAheadLog.checksum(wal[0, 24], {0_u32, 0_u32}, big_endian)
  IO::ByteFormat::BigEndian.encode(sums[0], wal[24, 4])
  IO::ByteFormat::BigEndian.encode(sums[1], wal[28, 4])
end

describe Grant::SQLiteEngine::WriteAheadLog do
  describe "#begin_read" do
    context "at the edge: a WAL of format version 3,007,000 left by a crash" do
      it "recovers the committed table" do
        with_crashed_copy(3_007_000_u32) { |database| database.rows("u").should be_empty }
      end
    end

    context "one step outside: format version 3,007,001" do
      it "raises Error naming the version" do
        expect_raises(Grant::SQLiteEngine::Error, /unable to open database file \(WAL format version 3007001\)/) do
          with_crashed_copy(3_007_001_u32) { |database| database.rows("u") }
        end
      end
    end
  end
end
