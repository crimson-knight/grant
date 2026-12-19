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
private def database_image(page_count : Int32) : Bytes
  image = Bytes.new(page_count * PAGE_SIZE)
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
  image = database_image(129)
  trunk_page = 129_u32
  IO::ByteFormat::BigEndian.encode(trunk_page, image[32, 4])
  IO::ByteFormat::BigEndian.encode(leaf_count + 1, image[36, 4])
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
  image = database_image(3)
  IO::ByteFormat::BigEndian.encode(3_u32, image[52, 4])
  map = image[PAGE_SIZE, PAGE_SIZE]
  map.fill(0_u8)
  map[0] = code
  map[4] = 2_u8
  image
end

describe Grant::SQLiteEngine::Pager do
  describe "#read_page" do
    it "reads pages 1 to the page count and refuses one past it" do
      pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(database_image(3)))
      pager.read_page(1_u32).size.should eq(PAGE_SIZE)
      pager.read_page(3_u32).size.should eq(PAGE_SIZE)
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page 4: page number 4 is outside 1\.\.3/) do
        pager.read_page(4_u32)
      end
    end

    context "one step below the lower edge: page 0, with pages already cached" do
      it "raises CorruptDatabase" do
        pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(database_image(3)))
        pager.read_page(2_u32)
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page 0: page number 0 is outside 1\.\.3/) do
          pager.read_page(0_u32)
        end
      end
    end
  end

  describe "#check_page_number" do
    it "takes pages 1 to the page count and refuses 0 and one past it" do
      pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(database_image(3)))
      pager.check_page_number(1_u32)
      pager.check_page_number(3_u32)
      {0_u32, 4_u32}.each do |page_number|
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page number #{page_number} is outside 1\.\.3/) do
          pager.check_page_number(page_number)
        end
      end
    end

    it "refuses the lock-byte page and takes the pages either side of it" do
      lock_byte_page = (Grant::SQLiteEngine::Pager::PENDING_BYTE_OFFSET // PAGE_SIZE + 1).to_u32
      pager = long_file_pager(lock_byte_page.to_u64 + 1)
      pager.lock_byte_page.should eq(lock_byte_page)
      pager.check_page_number(lock_byte_page - 1)
      pager.check_page_number(lock_byte_page + 1)
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /the lock-byte page is used for content/) do
        pager.check_page_number(lock_byte_page)
      end
    end
  end

  describe ".new" do
    context "at the upper edge: a file of MAX_PAGE_NUMBER pages" do
      it "counts them" do
        long_file_pager(Grant::SQLiteEngine::Limits::MAX_PAGE_NUMBER.to_u64).page_count.should eq(Grant::SQLiteEngine::Limits::MAX_PAGE_NUMBER)
      end
    end

    context "one step outside: one page more" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /file holds more than 4294967294 pages/) do
          long_file_pager(Grant::SQLiteEngine::Limits::MAX_PAGE_NUMBER.to_u64 + 1)
        end
      end
    end
  end

  describe ".cache_page_count" do
    it "turns a KiB size into pages up to 1,000,000,000 and clamps one step past it, down to PRAGMA cache_size's Int32::MIN, there" do
      Grant::SQLiteEngine::Pager.cache_page_count(-632_812_499_i64, 512_u32).should eq(999_999_998_i64)
      Grant::SQLiteEngine::Pager.cache_page_count(-632_812_500_i64, 512_u32).should eq(1_000_000_000_i64)
      Grant::SQLiteEngine::Pager.cache_page_count(-632_812_501_i64, 512_u32).should eq(1_000_000_000_i64)
      Grant::SQLiteEngine::Pager.cache_page_count(Int32::MIN.to_i64, 512_u32).should eq(1_000_000_000_i64)
    end
  end
end

describe Grant::SQLiteEngine::PageTable do
  describe "#[]=" do
    it "takes page numbers 1 to UInt32::MAX and refuses 0 with ArgumentError" do
      table = Grant::SQLiteEngine::PageTable.new
      table[1_u32] = Bytes[1]
      table[UInt32::MAX] = Bytes[2]
      table[1_u32]?.should eq(Bytes[1])
      table[UInt32::MAX]?.should eq(Bytes[2])
      expect_raises(ArgumentError, /page number 0 names no page/) { table[0_u32] = Bytes[3] }
      table.size.should eq(2)
    end
  end

  describe "#[]?" do
    it "finds no entry for page 0, in an empty table or a full one" do
      table = Grant::SQLiteEngine::PageTable.new
      table[0_u32]?.should be_nil
      table.has_key?(0_u32).should be_false
      (1_u32..12_u32).each { |page_number| table[page_number] = Bytes[1] }
      table[0_u32]?.should be_nil
      table.has_key?(0_u32).should be_false
      table[1_u32]?.should eq(Bytes[1])
      table[UInt32::MAX]?.should be_nil
    end

    it "keeps every entry before, at and after the insert that grows the table past three quarters full" do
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

  describe "#clear" do
    it "empties a table that grew past 1,024 slots and takes entries again" do
      table = Grant::SQLiteEngine::PageTable.new
      (1_u32..769_u32).each { |page_number| table[page_number] = Bytes[1] }
      table.clear
      table.empty?.should be_true
      table[769_u32]?.should be_nil
      (1_u32..13_u32).each { |page_number| table[page_number] = Bytes[2] }
      table.size.should eq(13)
      table[13_u32]?.should eq(Bytes[2])
    end
  end
end

describe Grant::SQLiteEngine::Freelist do
  describe ".read" do
    context "at the upper edge: a trunk listing usable_size / 4 - 2 = 126 leaves" do
      it "lists every leaf" do
        freelist = Grant::SQLiteEngine::Database.from_bytes(freelist_image(126_u32)).freelist
        freelist.list_of_leaf_pages.size.should eq(126)
        freelist.page_count.should eq(127)
      end
    end

    context "one step outside: 127 leaves" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /freelist trunk lists 127 leaves, more than 126/) do
          Grant::SQLiteEngine::Database.from_bytes(freelist_image(127_u32)).freelist
        end
      end
    end
  end
end

private def create_table_on(image : Bytes) : Nil
  path = File.tempname("freelist_write", ".db")
  File.write(path, image)
  database = Grant::SQLiteEngine::Database.open(path, read_write: true)
  begin
    database.create_table("CREATE TABLE u (b)")
  ensure
    database.close
    File.delete?(path)
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#allocate_page" do
    context "at the upper edge: a trunk listing 126 leaves" do
      it "takes a leaf for the new table's root" do
        create_table_on(freelist_image(126_u32))
      end
    end

    context "one step outside: 127 leaves" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /freelist trunk lists 127 leaves/) do
          create_table_on(freelist_image(127_u32))
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::PointerMap do
  describe ".read" do
    it "takes entry types 0 to 5 and refuses 6 and 255" do
      (0_u8..5_u8).each do |code|
        entries = Grant::SQLiteEngine::Database.from_bytes(pointer_map_image(code)).pointer_map_entries
        entries.should eq([Grant::SQLiteEngine::PointerMap::Entry.new(3_u32, Grant::SQLiteEngine::PointerMap::EntryType.new(code), 2_u32)])
      end
      {6_u8, 255_u8}.each do |code|
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /pointer-map entry 0 has type #{code}/) do
          Grant::SQLiteEngine::Database.from_bytes(pointer_map_image(code)).pointer_map_entries
        end
      end
    end
  end
end
