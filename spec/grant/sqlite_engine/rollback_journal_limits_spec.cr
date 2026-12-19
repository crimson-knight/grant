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
# *list_of_records*. The header's record count is *record_count*, or the
# number of records when nil.
private def journal_file(page_size : UInt32, sector_size : UInt32, initial_page_count : UInt32,
                         list_of_records : Array({UInt32, Bytes}), record_count : UInt32? = nil) : Grant::SQLiteEngine::DatabaseFile
  nonce = 0x01020304_u32
  # A sector smaller than the 28 header bytes still gets all of them; one
  # past 65,536 is never read, so 512 bytes stand in for it.
  header = Bytes.new(sector_size.clamp(28_u32, 65_536_u32))
  Journal::MAGIC.copy_to(header)
  IO::ByteFormat::BigEndian.encode(record_count || list_of_records.size.to_u32, header[8, 4])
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

private def image_of(page_size : UInt32, fill : UInt8) : Bytes
  Bytes.new(page_size, fill)
end

# A writer started on *journal* for 512-byte pages of a 100-page database.
# `Writer#start` declares `page_size : Int32`, so 512 is passed as one.
private def started_writer(journal : Grant::SQLiteEngine::DatabaseFile) : Grant::SQLiteEngine::RollbackJournal::Writer
  writer = Journal::Writer.new
  writer.start(journal, 512, 100_u32, Grant::SQLiteEngine::Synchronous::Full, Grant::SQLiteEngine::SyncMode::Normal, 1_u32)
  writer
end

# The page number of record *index* (from 0) in a journal of 512-byte pages.
private def record_page_number(journal : Grant::SQLiteEngine::DatabaseFile, index : UInt32) : UInt32
  field = Bytes.new(4)
  journal.read_at(Journal::SECTOR_SIZE.to_i64 + index.to_i64 * (512 + 8), field)
  IO::ByteFormat::BigEndian.decode(UInt32, field)
end

# Plays back a one-record journal for page 1 of *page_size*-byte pages
# (filled with 0xab) over a database of one page of zeros, and returns the
# database's bytes afterward.
private def played_back(page_size : UInt32, sector_size : UInt32 = 512_u32) : Bytes
  database_page_size = page_size.clamp(512_u32, 65_536_u32)
  database = memory_file(image_of(database_page_size, 0_u8))
  record_image = image_of(page_size.clamp(1_u32, 65_536_u32), 0xab_u8)
  Journal.play_back(journal_file(page_size, sector_size, 1_u32, [{1_u32, record_image}]), database, nil)
  file_bytes(database)
end

describe Grant::SQLiteEngine::RollbackJournal::Writer do
  describe "#append" do
    it "holds a typical first record with the header until the flush" do
      journal = memory_file
      writer = started_writer(journal)
      writer.append(1_u32, image_of(512_u32, 1_u8))
      journal.size.should eq(0)
      writer.flush
      journal.size.should eq(Journal::SECTOR_SIZE + 512 + 8)
      record_page_number(journal, 0_u32).should eq(1_u32)
    end

    context "at the boundary: an image of exactly the page size, and 64 records held with the header" do
      it "takes an image of 512 bytes for 512-byte pages" do
        journal = memory_file
        writer = started_writer(journal)
        writer.append(1_u32, image_of(512_u32, 1_u8))
        writer.flush
        journal.size.should eq(Journal::SECTOR_SIZE + 512 + 8)
      end

      it "holds 64 records without writing" do
        journal = memory_file
        writer = started_writer(journal)
        Journal::RECORDS_PER_WRITE.times do |index|
          writer.append((index + 1).to_u32, image_of(512_u32, 1_u8))
          journal.size.should eq(0)
        end
      end
    end

    context "just past the boundary: an image one byte short or long or empty, and the 65th record" do
      it "raises ArgumentError for 511, 513 and 0 bytes, and the writer journals the next image as before" do
        journal = memory_file
        writer = started_writer(journal)
        {511_u32, 513_u32, 0_u32}.each do |size|
          expect_raises(ArgumentError, /page image of #{size} bytes for 512-byte pages/) do
            writer.append(1_u32, image_of(size, 1_u8))
          end
        end
        journal.size.should eq(0)
        writer.append(2_u32, image_of(512_u32, 1_u8))
        writer.flush
        journal.size.should eq(Journal::SECTOR_SIZE + 512 + 8)
        record_page_number(journal, 0_u32).should eq(2_u32)
      end

      it "writes the header and 64 records when the 65th arrives, and the 65th at the flush" do
        journal = memory_file
        writer = started_writer(journal)
        Journal::RECORDS_PER_WRITE.times { |index| writer.append((index + 1).to_u32, image_of(512_u32, 1_u8)) }
        writer.append(65_u32, image_of(512_u32, 1_u8))
        journal.size.should eq(Journal::SECTOR_SIZE + Journal::RECORDS_PER_WRITE * (512 + 8))
        writer.flush
        journal.size.should eq(Journal::SECTOR_SIZE + 65 * (512 + 8))
        record_page_number(journal, 63_u32).should eq(64_u32)
        record_page_number(journal, 64_u32).should eq(65_u32)
        record_page_number(journal, 64_u32).should_not eq(0_u32)
      end
    end
  end
end

describe Grant::SQLiteEngine::RollbackJournal do
  describe ".play_back" do
    it "restores a typical page of 4,096 bytes" do
      played_back(4_096_u32).should eq(image_of(4_096_u32, 0xab_u8))
    end

    context "at the boundary: page sizes 512 and 65,536, and sector sizes 32 and 65,536" do
      it "restores pages of 512 and 65,536 bytes" do
        {512_u32, 65_536_u32}.each do |page_size|
          played_back(page_size).should eq(image_of(page_size, 0xab_u8))
        end
      end

      it "restores the page under sector sizes 32 and 65,536" do
        {32_u32, 65_536_u32}.each do |sector_size|
          played_back(512_u32, sector_size).should eq(image_of(512_u32, 0xab_u8))
        end
      end
    end

    context "just past the boundary: page sizes outside 512 to 65,536 or not powers of two, and sector sizes outside 32 to 65,536" do
      it "leaves the database alone for page sizes 256, 511, 513, 65,537, 131,072, 0, 0x80000000 and 0xffffffff" do
        {256_u32, 511_u32, 513_u32, 65_537_u32, 131_072_u32, 0_u32, 0x8000_0000_u32, UInt32::MAX}.each do |page_size|
          played_back(page_size).should_not eq(image_of(page_size.clamp(512_u32, 65_536_u32), 0xab_u8))
          played_back(page_size).should eq(image_of(page_size.clamp(512_u32, 65_536_u32), 0_u8))
        end
      end

      it "leaves the database alone for sector sizes 16, 131,072, 0 and 0xffffffff" do
        {16_u32, 131_072_u32, 0_u32, UInt32::MAX}.each do |sector_size|
          played_back(512_u32, sector_size).should_not eq(image_of(512_u32, 0xab_u8))
        end
      end
    end

    context "at the boundary of the record page number: the last page of the original count" do
      it "restores it" do
        database = memory_file(image_of(1_024_u32, 0_u8))
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, [{2_u32, image_of(512_u32, 0x22_u8)}]), database, nil)
        file_bytes(database)[512, 512].should eq(image_of(512_u32, 0x22_u8))
      end
    end

    context "just past the boundary of the record page number: the page after the original count, page 0 and the lock-byte page" do
      it "skips a record for the page after the original count and plays the records after it" do
        database = memory_file(image_of(1_024_u32, 0_u8))
        list_of_records = [{3_u32, image_of(512_u32, 0x33_u8)}, {1_u32, image_of(512_u32, 0x11_u8)}]
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, list_of_records), database, nil)
        restored = file_bytes(database)
        restored[0, 512].should eq(image_of(512_u32, 0x11_u8))
        restored[512, 512].should eq(image_of(512_u32, 0_u8))
        restored.size.should_not eq(1_536)
      end

      it "stops at a record for page 0 or the lock-byte page, playing nothing after it" do
        lock_byte_page = (Grant::SQLiteEngine::Pager::PENDING_BYTE_OFFSET // 512 + 1).to_u32
        {0_u32, lock_byte_page}.each do |page_number|
          database = memory_file(image_of(1_024_u32, 0_u8))
          list_of_records = [{page_number, image_of(512_u32, 0x33_u8)}, {1_u32, image_of(512_u32, 0x11_u8)}]
          Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, list_of_records), database, nil)
          file_bytes(database).should_not eq(image_of(1_024_u32, 0x11_u8))
          file_bytes(database).should eq(image_of(1_024_u32, 0_u8))
        end
      end
    end

    context "at the boundary of the record count: 0 records, and 0xfffffffe with two records in the file" do
      it "restores nothing for a count of 0" do
        database = memory_file(image_of(512_u32, 0_u8))
        Journal.play_back(journal_file(512_u32, 512_u32, 1_u32, [{1_u32, image_of(512_u32, 0xab_u8)}], 0_u32), database, nil)
        file_bytes(database).should eq(image_of(512_u32, 0_u8))
      end

      it "plays both records of a count of 0xfffffffe and stops at the end of the file" do
        database = memory_file(image_of(1_024_u32, 0_u8))
        list_of_records = [{1_u32, image_of(512_u32, 0x11_u8)}, {2_u32, image_of(512_u32, 0x22_u8)}]
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, list_of_records, 0xffff_fffe_u32), database, nil)
        restored = file_bytes(database)
        restored[0, 512].should eq(image_of(512_u32, 0x11_u8))
        restored[512, 512].should eq(image_of(512_u32, 0x22_u8))
      end
    end

    context "just past the boundary of the record count: 0xffffffff, which takes the count from the file size" do
      it "plays every whole record the file holds" do
        database = memory_file(image_of(1_024_u32, 0_u8))
        list_of_records = [{1_u32, image_of(512_u32, 0x11_u8)}, {2_u32, image_of(512_u32, 0x22_u8)}]
        Journal.play_back(journal_file(512_u32, 512_u32, 2_u32, list_of_records, Journal::RECORD_COUNT_FROM_SIZE), database, nil)
        restored = file_bytes(database)
        restored[0, 512].should eq(image_of(512_u32, 0x11_u8))
        restored[512, 512].should eq(image_of(512_u32, 0x22_u8))
        restored.should_not eq(image_of(1_024_u32, 0_u8))
      end
    end
  end
end
