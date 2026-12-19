require "spec"
require "../../../src/grant/sqlite_engine"

# The limits of the rollback journal (fileformat2.html §3): the page image
# a record takes, the records gathered into one write, the page and sector
# sizes a first header may name, and the page numbers a playback restores.

private alias Journal = Grant::SQLiteEngine::RollbackJournal

private def memory_file(bytes : Bytes = Bytes.empty) : Grant::SQLiteEngine::DatabaseFile
  file = Grant::SQLiteEngine::MemoryFileSystem.new.open("file")
  file.write_at(0_i64, bytes) unless bytes.empty?
  file
end

private def file_bytes(file : Grant::SQLiteEngine::DatabaseFile) : Bytes
  bytes = Bytes.new(file.size)
  file.read_at(0_i64, bytes)
  bytes
end

# A hot journal laid out by hand: one header in a *sector_size* sector,
# then a record (page number, image, checksum) for each of
# *list_of_records*.
private def journal_file(page_size : UInt32, sector_size : UInt32, initial_page_count : UInt32,
                         list_of_records : Array({UInt32, Bytes})) : Grant::SQLiteEngine::DatabaseFile
  nonce = 0x01020304_u32
  # A sector smaller than the 28 header bytes still gets all of them.
  header = Bytes.new(Math.max(sector_size, 28_u32))
  Journal::MAGIC.copy_to(header)
  IO::ByteFormat::BigEndian.encode(list_of_records.size.to_u32, header[8, 4])
  IO::ByteFormat::BigEndian.encode(nonce, header[12, 4])
  IO::ByteFormat::BigEndian.encode(initial_page_count, header[16, 4])
  IO::ByteFormat::BigEndian.encode(sector_size, header[20, 4])
  IO::ByteFormat::BigEndian.encode(page_size, header[24, 4])
  journal = memory_file(header)
  offset = header.size.to_i64
  list_of_records.each do |page_number, image|
    record = Bytes.new(image.size + 8)
    IO::ByteFormat::BigEndian.encode(page_number, record[0, 4])
    image.copy_to(record[4, image.size])
    IO::ByteFormat::BigEndian.encode(Journal.checksum(nonce, image), record[4 + image.size, 4])
    journal.write_at(offset, record)
    offset += record.size
  end
  journal
end

private def image_of(page_size : Int32, fill : UInt8) : Bytes
  Bytes.new(page_size, fill)
end

describe Grant::SQLiteEngine::RollbackJournal::Writer do
  describe "#append" do
    it "takes an image of exactly the page size and refuses one byte less or more with ArgumentError" do
      writer = Journal::Writer.new
      writer.start(memory_file, 512, 1_u32, Grant::SQLiteEngine::Synchronous::Full, Grant::SQLiteEngine::SyncMode::Normal, 1_u32)
      writer.append(1_u32, image_of(512, 1_u8))
      {511, 513}.each do |size|
        expect_raises(ArgumentError, /page image of #{size} bytes for 512-byte pages/) do
          writer.append(1_u32, image_of(size, 1_u8))
        end
      end
    end

    it "gathers 64 records with the header and writes them when the 65th arrives" do
      journal = memory_file
      writer = Journal::Writer.new
      writer.start(journal, 512, 100_u32, Grant::SQLiteEngine::Synchronous::Full, Grant::SQLiteEngine::SyncMode::Normal, 1_u32)
      Journal::RECORDS_PER_WRITE.times do |index|
        writer.append((index + 1).to_u32, image_of(512, 1_u8))
        journal.size.should eq(0)
      end
      writer.append(65_u32, image_of(512, 1_u8))
      journal.size.should eq(Journal::SECTOR_SIZE + Journal::RECORDS_PER_WRITE * (512 + 8))
      writer.flush
      journal.size.should eq(Journal::SECTOR_SIZE + 65 * (512 + 8))
    end
  end
end

describe Grant::SQLiteEngine::RollbackJournal do
  describe ".play_back" do
    it "restores pages of 512 and 65,536 bytes and leaves the database alone for 256 or 131,072" do
      {512, 65_536}.each do |page_size|
        database = memory_file(image_of(page_size, 0_u8))
        Journal.play_back(journal_file(page_size.to_u32, 512_u32, 1_u32, [{1_u32, image_of(page_size, 0xab_u8)}]), database, nil)
        file_bytes(database).should eq(image_of(page_size, 0xab_u8))
      end
      {256, 131_072}.each do |page_size|
        database = memory_file(image_of(page_size, 0_u8))
        Journal.play_back(journal_file(page_size.to_u32, 512_u32, 1_u32, [{1_u32, image_of(page_size, 0xab_u8)}]), database, nil)
        file_bytes(database).should eq(image_of(page_size, 0_u8))
      end
    end

    it "takes sector sizes 32 and 65,536 and leaves the database alone for 16 or 131,072" do
      {32_u32, 65_536_u32}.each do |sector_size|
        database = memory_file(image_of(512, 0_u8))
        Journal.play_back(journal_file(512_u32, sector_size, 1_u32, [{1_u32, image_of(512, 0xab_u8)}]), database, nil)
        file_bytes(database).should eq(image_of(512, 0xab_u8))
      end
      {16_u32, 131_072_u32}.each do |sector_size|
        database = memory_file(image_of(512, 0_u8))
        Journal.play_back(journal_file(512_u32, sector_size, 1_u32, [{1_u32, image_of(512, 0xab_u8)}]), database, nil)
        file_bytes(database).should eq(image_of(512, 0_u8))
      end
    end

    context "at the upper edge: a record for the last page of the original count" do
      it "restores it" do
        database = memory_file(image_of(1_024, 0_u8))
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, [{2_u32, image_of(512, 0x22_u8)}]), database, nil)
        file_bytes(database)[512, 512].should eq(image_of(512, 0x22_u8))
      end
    end

    context "one step outside: a record for the page after the original count" do
      it "skips it and plays the records after it" do
        database = memory_file(image_of(1_024, 0_u8))
        list_of_records = [{3_u32, image_of(512, 0x33_u8)}, {1_u32, image_of(512, 0x11_u8)}]
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, list_of_records), database, nil)
        restored = file_bytes(database)
        restored[0, 512].should eq(image_of(512, 0x11_u8))
        restored[512, 512].should eq(image_of(512, 0_u8))
      end
    end

    it "stops at a record for page 0 or the lock-byte page, playing nothing after it" do
      lock_byte_page = (Grant::SQLiteEngine::Pager::PENDING_BYTE_OFFSET // 512 + 1).to_u32
      {0_u32, lock_byte_page}.each do |page_number|
        database = memory_file(image_of(1_024, 0_u8))
        list_of_records = [{page_number, image_of(512, 0x33_u8)}, {1_u32, image_of(512, 0x11_u8)}]
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, list_of_records), database, nil)
        file_bytes(database).should eq(image_of(1_024, 0_u8))
      end
    end
  end
end
