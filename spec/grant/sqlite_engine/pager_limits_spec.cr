require "spec"
require "../../../src/grant/sqlite_engine"

# The pager's limits: the page numbers it reads, the most pages a file may
# hold, the lock-byte page, the cache size it turns into pages, the page
# table's keys and growth, the leaves one freelist trunk may list, and the
# pointer-map entry types.

private PAGE_SIZE = 512

# Page 1 of a new 512-byte-page database the engine wrote, holding table
# `t` (root page 2).
private def first_page : Bytes
  path = File.tempname("pager_limits", ".db")
  begin
    writer = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: PAGE_SIZE)
    writer.create_table("CREATE TABLE t (a)")
    writer.close
    File.read(path).to_slice[0, PAGE_SIZE].dup
  ensure
    File.delete?(path)
  end
end

# A *page_count*-page image whose page 1 is `first_page`, with the header's
# page count set and trusted; page 2 is an empty table leaf.
private def database_image(page_count : UInt8) : Bytes
  image = Bytes.new(page_count.to_u32 * PAGE_SIZE)
  first_page.copy_to(image)
  IO::ByteFormat::BigEndian.encode(page_count.to_u32, image[28, 4])
  image[24, 4].copy_to(image[92, 4])
  image[PAGE_SIZE] = Grant::SQLiteEngine::PageType::LeafTable.value
  image
end

# A database file *page_count* pages long whose header page count is not
# trusted (the change counter differs from version-valid-for), so the
# pager counts the file's pages; every page after the first reads as zeros.
private class LongFileSource < Grant::SQLiteEngine::ByteSource
  getter size : Int64

  def initialize(@first_page : Bytes, page_count : UInt64)
    @size = (page_count * PAGE_SIZE).to_i64
  end

  def read_at(offset : Int64, buffer : Bytes) : Int32
    return 0 if offset >= @size
    count = Math.min(buffer.size.to_i64, @size - offset).to_i32
    buffer[0, count].fill(0_u8)
    if offset < PAGE_SIZE
      head = Math.min(count.to_i64, PAGE_SIZE - offset).to_i32
      buffer.copy_from((@first_page + offset).to_unsafe, head)
    end
    count
  end

  def close : Nil
  end
end

private def long_file_pager(page_count : UInt64) : Grant::SQLiteEngine::Pager
  page = first_page
  IO::ByteFormat::BigEndian.encode(1_u32, page[24, 4])
  IO::ByteFormat::BigEndian.encode(0_u32, page[92, 4])
  Grant::SQLiteEngine::Pager.new(LongFileSource.new(page, page_count))
end

# A 129-page database whose last page is the one freelist trunk, listing
# *leaf_count* leaves from page 3 on (table `t` keeps its root on page 2).
private def freelist_image(leaf_count : UInt32) : Bytes
  image = database_image(129_u8)
  trunk_page = 129_u32
  IO::ByteFormat::BigEndian.encode(trunk_page, image[32, 4])
  # The header counts the trunk and the leaves it lists; past 127 leaves the
  # trunk is refused before that count is read.
  IO::ByteFormat::BigEndian.encode(Math.min(leaf_count, 127_u32) + 1, image[36, 4])
  trunk = image[(trunk_page - 1) * PAGE_SIZE, PAGE_SIZE]
  trunk.fill(0_u8)
  IO::ByteFormat::BigEndian.encode(leaf_count, trunk[4, 4])
  Math.min(leaf_count, 126_u32).times do |index|
    IO::ByteFormat::BigEndian.encode(index + 3, trunk[8 + index * 4, 4])
  end
  image
end

# A three-page auto-vacuum database whose pointer map (page 2) gives page 3
# the entry type *code*.
private def pointer_map_image(code : UInt8) : Bytes
  image = database_image(3_u8)
  IO::ByteFormat::BigEndian.encode(3_u32, image[52, 4])
  map = image[PAGE_SIZE, PAGE_SIZE]
  map.fill(0_u8)
  map[0] = code
  map[4] = 2_u8
  image
end

private def three_page_pager : Grant::SQLiteEngine::Pager
  Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(database_image(3_u8)))
end

describe Grant::SQLiteEngine::Pager do
  describe "#read_page" do
    it "reads a typical page 2" do
      three_page_pager.read_page(2_u32).size.should eq(PAGE_SIZE)
    end

    context "at the boundary: pages 1 and the page count" do
      it "reads each" do
        pager = three_page_pager
        pager.read_page(1_u32).size.should eq(PAGE_SIZE)
        pager.read_page(3_u32).size.should eq(PAGE_SIZE)
      end
    end

    context "just past the boundary: the page count + 1 and UInt32::MAX, and page 0" do
      it "raises CorruptDatabase for each" do
        pager = three_page_pager
        {4_u32, UInt32::MAX}.each do |page_number|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page #{page_number}: page number #{page_number} is outside 1\.\.3/) do
            pager.read_page(page_number)
          end
        end
      end

      it "raises CorruptDatabase for page 0, with pages already cached" do
        pager = three_page_pager
        pager.read_page(2_u32)
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page 0: page number 0 is outside 1\.\.3/) do
          pager.read_page(0_u32)
        end
      end
    end
  end

  describe "#check_page_number" do
    it "takes a typical page 2" do
      three_page_pager.check_page_number(2_u32).should be_nil
    end

    context "at the boundary: pages 1 and the page count, and the pages either side of the lock-byte page" do
      it "takes pages 1 and 3 of 3" do
        pager = three_page_pager
        pager.check_page_number(1_u32).should be_nil
        pager.check_page_number(3_u32).should be_nil
      end

      it "takes the pages either side of the lock-byte page" do
        lock_byte_page = (Grant::SQLiteEngine::Pager::PENDING_BYTE_OFFSET // PAGE_SIZE + 1).to_u32
        pager = long_file_pager(lock_byte_page.to_u64 + 1)
        pager.lock_byte_page.should eq(lock_byte_page)
        pager.check_page_number(lock_byte_page - 1).should be_nil
        pager.check_page_number(lock_byte_page + 1).should be_nil
      end
    end

    context "just past the boundary: 0, the page count + 1, and the lock-byte page" do
      it "raises CorruptDatabase for 0 and 4 of 3 pages" do
        pager = three_page_pager
        {0_u32, 4_u32}.each do |page_number|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page number #{page_number} is outside 1\.\.3/) do
            pager.check_page_number(page_number)
          end
        end
      end

      it "raises CorruptDatabase for the lock-byte page" do
        lock_byte_page = (Grant::SQLiteEngine::Pager::PENDING_BYTE_OFFSET // PAGE_SIZE + 1).to_u32
        pager = long_file_pager(lock_byte_page.to_u64 + 1)
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /the lock-byte page is used for content/) do
          pager.check_page_number(lock_byte_page)
        end
      end
    end
  end

  describe ".new" do
    it "counts the pages of a typical 3-page file whose header count is not trusted" do
      long_file_pager(3_u64).page_count.should eq(3_u32)
    end

    context "at the boundary: a file of MAX_PAGE_NUMBER pages" do
      it "counts them" do
        long_file_pager(Grant::SQLiteEngine::Limits::MAX_PAGE_NUMBER.to_u64).page_count.should eq(Grant::SQLiteEngine::Limits::MAX_PAGE_NUMBER)
      end
    end

    context "just past the boundary: one page more" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /file holds more than 4294967294 pages/) do
          long_file_pager(Grant::SQLiteEngine::Limits::MAX_PAGE_NUMBER.to_u64 + 1)
        end
      end
    end
  end

  # `Pager.cache_page_count` declares `size : Int64` and returns Int64, so
  # the specs pass and compare Int64 values.
  describe ".cache_page_count" do
    it "keeps a typical positive size of 2,000 as a page count" do
      Grant::SQLiteEngine::Pager.cache_page_count(2_000_i64, 512_u32).should eq(2_000_i64)
    end

    context "at the boundary: 0 and Int64::MAX pages, -1 KiB, and the KiB that give exactly 1,000,000,000 pages" do
      it "keeps 0 and Int64::MAX as page counts" do
        Grant::SQLiteEngine::Pager.cache_page_count(0_i64, 512_u32).should eq(0_i64)
        Grant::SQLiteEngine::Pager.cache_page_count(Int64::MAX, 512_u32).should eq(Int64::MAX)
      end

      it "turns -1 KiB into 1 page of 512 bytes" do
        Grant::SQLiteEngine::Pager.cache_page_count(-1_i64, 512_u32).should eq(1_i64)
      end

      it "turns -632,812,499 and -632,812,500 KiB into pages up to 1,000,000,000" do
        Grant::SQLiteEngine::Pager.cache_page_count(-632_812_499_i64, 512_u32).should eq(999_999_998_i64)
        Grant::SQLiteEngine::Pager.cache_page_count(-632_812_500_i64, 512_u32).should eq(Grant::SQLiteEngine::Pager::MAX_CACHE_PAGES)
      end
    end

    context "just past the boundary: -632,812,501 KiB, Int32::MIN, the first size whose KiB overflow Int64, and Int64::MIN" do
      it "clamps each to 1,000,000,000 pages" do
        {-632_812_501_i64, Int32::MIN.to_i64, -(Int64::MAX // 1024) - 1, Int64::MIN}.each do |size|
          pages = Grant::SQLiteEngine::Pager.cache_page_count(size, 512_u32)
          pages.should_not eq(1_000_000_001_i64)
          pages.should eq(1_000_000_000_i64)
        end
      end

      it "takes the largest size whose KiB still fit Int64, at the largest page size" do
        Grant::SQLiteEngine::Pager.cache_page_count(-(Int64::MAX // 1024), 65_536_u32).should eq(1_000_000_000_i64)
      end
    end
  end
end

describe Grant::SQLiteEngine::PageTable do
  describe "#[]=" do
    it "keeps a typical entry for page 5" do
      table = Grant::SQLiteEngine::PageTable.new
      table[5_u32] = Bytes[5]
      table[5_u32]?.should eq(Bytes[5])
    end

    context "at the boundary: page numbers 1 and UInt32::MAX" do
      it "keeps each" do
        table = Grant::SQLiteEngine::PageTable.new
        table[1_u32] = Bytes[1]
        table[UInt32::MAX] = Bytes[2]
        table[1_u32]?.should eq(Bytes[1])
        table[UInt32::MAX]?.should eq(Bytes[2])
      end
    end

    context "just past the boundary: page number 0" do
      it "raises ArgumentError and keeps the entries the table held" do
        table = Grant::SQLiteEngine::PageTable.new
        table[1_u32] = Bytes[1]
        table[UInt32::MAX] = Bytes[2]
        expect_raises(ArgumentError, /page number 0 names no page/) { table[0_u32] = Bytes[3] }
        table.size.should eq(2)
        table[1_u32]?.should eq(Bytes[1])
        table[UInt32::MAX]?.should eq(Bytes[2])
      end
    end

    context "at the boundary of the load: 12 entries in 16 slots" do
      it "keeps every entry" do
        table = Grant::SQLiteEngine::PageTable.new
        list_of_page_numbers = (1_u32..12_u32).map { |index| index * 7_919_u32 }
        list_of_page_numbers.each_with_index { |page_number, index| table[page_number] = Bytes[index.to_u8] }
        table.size.should eq(12)
        list_of_page_numbers.each_with_index { |page_number, index| table[page_number]?.should eq(Bytes[index.to_u8]) }
      end
    end

    context "just past the boundary of the load: the 13th entry, which doubles the slots" do
      it "keeps every entry before, at and after the insert that grows the table" do
        table = Grant::SQLiteEngine::PageTable.new
        list_of_page_numbers = (1_u32..13_u32).map { |index| index * 7_919_u32 }
        list_of_page_numbers.each_with_index do |page_number, index|
          table[page_number] = Bytes[index.to_u8]
          table.size.should eq(index + 1)
          list_of_page_numbers[0..index].each_with_index do |kept, kept_index|
            table[kept]?.should eq(Bytes[kept_index.to_u8])
          end
        end
      end
    end
  end

  describe "#[]?" do
    it "finds a typical entry for page 5" do
      table = Grant::SQLiteEngine::PageTable.new
      table[5_u32] = Bytes[5]
      table[5_u32]?.should eq(Bytes[5])
      table.has_key?(5_u32).should be_true
    end

    context "at the boundary: page numbers 1 and UInt32::MAX" do
      it "finds each" do
        table = Grant::SQLiteEngine::PageTable.new
        table[1_u32] = Bytes[1]
        table[UInt32::MAX] = Bytes[2]
        table[1_u32]?.should eq(Bytes[1])
        table[UInt32::MAX]?.should eq(Bytes[2])
      end
    end

    context "just past the boundary: page 0, in an empty table or a full one" do
      it "finds no entry" do
        table = Grant::SQLiteEngine::PageTable.new
        table[0_u32]?.should be_nil
        table.has_key?(0_u32).should be_false
        (1_u32..12_u32).each { |page_number| table[page_number] = Bytes[1] }
        table[0_u32]?.should be_nil
        table.has_key?(0_u32).should be_false
        table[1_u32]?.should eq(Bytes[1])
        table[UInt32::MAX]?.should be_nil
      end
    end
  end

  describe "#clear" do
    it "empties a typical table of 3 entries" do
      table = Grant::SQLiteEngine::PageTable.new
      (1_u32..3_u32).each { |page_number| table[page_number] = Bytes[1] }
      table.clear
      table.empty?.should be_true
    end

    context "at the boundary: 0 entries, and 768 entries in 1,024 slots, the largest table #clear keeps whole" do
      it "leaves an empty table empty" do
        table = Grant::SQLiteEngine::PageTable.new
        table.clear
        table.size.should eq(0)
      end

      it "empties 768 entries, then takes entries again" do
        table = Grant::SQLiteEngine::PageTable.new
        (1_u32..768_u32).each { |page_number| table[page_number] = Bytes[1] }
        table.size.should eq(768)
        table[768_u32]?.should eq(Bytes[1])
        table.clear
        table.empty?.should be_true
        table.size.should eq(0)
        table[1_u32]?.should be_nil
        table[768_u32]?.should be_nil
        (1_u32..13_u32).each { |page_number| table[page_number] = Bytes[2] }
        table.size.should eq(13)
        table[13_u32]?.should eq(Bytes[2])
        table[768_u32]?.should be_nil
      end
    end

    context "just past the boundary: 769 entries, which grew the table to 2,048 slots" do
      it "empties it back to the smallest table, then takes entries again" do
        table = Grant::SQLiteEngine::PageTable.new
        (1_u32..769_u32).each { |page_number| table[page_number] = Bytes[1] }
        table.size.should eq(769)
        table.clear
        table.empty?.should be_true
        table[1_u32]?.should be_nil
        table[769_u32]?.should be_nil
        (1_u32..13_u32).each { |page_number| table[page_number] = Bytes[2] }
        table.size.should eq(13)
        table[13_u32]?.should eq(Bytes[2])
      end
    end
  end
end

describe Grant::SQLiteEngine::Freelist do
  describe ".read" do
    it "lists a typical trunk of 10 leaves" do
      Grant::SQLiteEngine::Database.from_bytes(freelist_image(10_u32)).freelist.list_of_leaf_pages.size.should eq(10)
    end

    context "at the boundary: a trunk listing 0 leaves, and usable_size / 4 - 2 = 126 leaves" do
      it "lists no leaf for a trunk of 0" do
        freelist = Grant::SQLiteEngine::Database.from_bytes(freelist_image(0_u32)).freelist
        freelist.list_of_leaf_pages.should be_empty
        freelist.page_count.should eq(1)
      end

      it "lists every leaf of a trunk of 126" do
        freelist = Grant::SQLiteEngine::Database.from_bytes(freelist_image(126_u32)).freelist
        freelist.list_of_leaf_pages.size.should eq(126)
        freelist.page_count.should eq(127)
      end
    end

    context "just past the boundary: 127 leaves, and UInt32::MAX" do
      it "raises CorruptDatabase for each" do
        {127_u32, UInt32::MAX}.each do |leaf_count|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /freelist trunk lists #{leaf_count} leaves, more than 126/) do
            Grant::SQLiteEngine::Database.from_bytes(freelist_image(leaf_count)).freelist
          end
        end
      end
    end
  end
end

# Writes *image* to a file, creates table `u` in it, and returns the bytes
# of the file afterward.
private def file_after_create_table(image : Bytes) : Bytes
  path = File.tempname("freelist_write", ".db")
  File.write(path, image)
  begin
    database = Grant::SQLiteEngine::Database.open(path, read_write: true)
    begin
      database.create_table("CREATE TABLE u (b)")
    ensure
      database.close
    end
    File.read(path).to_slice
  ensure
    File.delete?(path)
    File.delete?("#{path}-journal")
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#allocate_page" do
    it "takes a leaf of a typical trunk of 10 for the new table's root" do
      database = Grant::SQLiteEngine::Database.from_bytes(file_after_create_table(freelist_image(10_u32)))
      database.page_count.should eq(129_u32)
      database.freelist.list_of_leaf_pages.size.should eq(9)
    end

    context "at the boundary: a trunk listing 0 leaves, and 126 leaves" do
      it "takes the trunk itself when it lists no leaf" do
        database = Grant::SQLiteEngine::Database.from_bytes(file_after_create_table(freelist_image(0_u32)))
        database.page_count.should eq(129_u32)
        database.freelist.page_count.should eq(0)
        database.schema.entry("u").root_page.should eq(129_u32)
      end

      it "takes one of 126 leaves for the new table's root" do
        database = Grant::SQLiteEngine::Database.from_bytes(file_after_create_table(freelist_image(126_u32)))
        database.page_count.should eq(129_u32)
        database.freelist.list_of_leaf_pages.size.should eq(125)
        database.freelist.list_of_trunk_pages.should eq([129_u32])
        (3_u32..128_u32).should contain(database.schema.entry("u").root_page)
      end
    end

    context "just past the boundary: 127 leaves" do
      it "raises CorruptDatabase and leaves the file as it was" do
        image = freelist_image(127_u32)
        path = File.tempname("freelist_write", ".db")
        File.write(path, image)
        begin
          database = Grant::SQLiteEngine::Database.open(path, read_write: true)
          begin
            expect_raises(Grant::SQLiteEngine::CorruptDatabase, /freelist trunk lists 127 leaves/) do
              database.create_table("CREATE TABLE u (b)")
            end
          ensure
            database.close
          end
          File.read(path).to_slice.should eq(image)
        ensure
          File.delete?(path)
          File.delete?("#{path}-journal")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::PointerMap do
  describe ".read" do
    it "reads a typical root-page entry" do
      entries = Grant::SQLiteEngine::Database.from_bytes(pointer_map_image(1_u8)).pointer_map_entries
      entries.should eq([Grant::SQLiteEngine::PointerMap::Entry.new(3_u32, Grant::SQLiteEngine::PointerMap::EntryType::RootPage, 2_u32)])
    end

    context "at the boundary: entry types 0 and 5" do
      it "reads each" do
        {0_u8, 5_u8}.each do |code|
          entries = Grant::SQLiteEngine::Database.from_bytes(pointer_map_image(code)).pointer_map_entries
          entries.should eq([Grant::SQLiteEngine::PointerMap::Entry.new(3_u32, Grant::SQLiteEngine::PointerMap::EntryType.new(code), 2_u32)])
        end
      end
    end

    context "just past the boundary: entry types 6 and 255" do
      it "raises CorruptDatabase for each" do
        {6_u8, 255_u8}.each do |code|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /pointer-map entry 0 has type #{code}/) do
            Grant::SQLiteEngine::Database.from_bytes(pointer_map_image(code)).pointer_map_entries
          end
        end
      end
    end
  end
end
