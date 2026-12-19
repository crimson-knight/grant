require "spec"
require "../../../src/grant/sqlite_engine"

# The bounds a b-tree page read from an untrusted file is checked against
# (fileformat2.html §1.6): the page types, the cell pointer array, the
# cell offsets, the child and overflow page numbers, the payload sizes, and
# the depth of a tree.

private alias PageType = Grant::SQLiteEngine::PageType

private USABLE = 512

# A *USABLE*-byte page of *page_type* holding *cell_count* cells, with
# *right_child* in an interior page's header.
private def tree_page(page_type : PageType, cell_count : UInt16 = 0_u16, right_child : UInt32 = 2_u32) : Bytes
  page = Bytes.new(USABLE)
  page[0] = page_type.value
  IO::ByteFormat::BigEndian.encode(cell_count, page[3, 2])
  IO::ByteFormat::BigEndian.encode(USABLE.to_u16, page[5, 2])
  IO::ByteFormat::BigEndian.encode(right_child, page[8, 4]) if page_type.interior?
  page
end

private def parse(page : Bytes, page_count : UInt32 = 2_u32, number : UInt32 = 2_u32, usable_size : Int32 = USABLE) : Grant::SQLiteEngine::BTreePage
  Grant::SQLiteEngine::BTreePage.new(number, page, usable_size, page_count)
end

# A leaf table page whose one cell sits at *offset*: the payload-size
# varint *size_varint*, rowid 1, and (when given) *overflow* as the first
# overflow page right after the *local* bytes kept on the page.
private def leaf_with_cell(offset : Int32, size_varint : Bytes, local : Int32 = 0, overflow : UInt32? = nil) : Bytes
  page = tree_page(PageType::LeafTable, 1_u16)
  IO::ByteFormat::BigEndian.encode(offset.to_u16, page[8, 2])
  size_varint.copy_to(page[offset, size_varint.size])
  page[offset + size_varint.size] = 1_u8
  if overflow
    IO::ByteFormat::BigEndian.encode(overflow, page[offset + size_varint.size + 1 + local, 4])
  end
  page
end

private def varint_of(value : Int64) : Bytes
  bytes = Bytes.new(Grant::SQLiteEngine::Varint.size(value))
  Grant::SQLiteEngine::Varint.encode(value, bytes, 0)
  bytes
end

# A database whose table `t` (root page 2) is a chain of *interior*
# interior table pages linked by their right children, ending in one empty
# leaf: a path of *interior* + 1 pages from the root.
private def database_with_chained_root(interior : Int32) : Grant::SQLiteEngine::Database
  path = File.tempname("btree_depth", ".db")
  begin
    writer = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: 512)
    writer.create_table("CREATE TABLE t (a)")
    writer.close
    first_page = File.read(path).to_slice[0, 512]
  ensure
    File.delete?(path)
  end
  page_count = 2 + interior
  image = Bytes.new(page_count * 512)
  first_page.copy_to(image)
  IO::ByteFormat::BigEndian.encode(page_count.to_u32, image[28, 4])
  image[24, 4].copy_to(image[92, 4])
  interior.times do |index|
    image[(index + 1) * 512, 512].copy_from(tree_page(PageType::InteriorTable, right_child: (index + 3).to_u32).to_unsafe, 512)
  end
  image[(interior + 1) * 512, 512].copy_from(tree_page(PageType::LeafTable).to_unsafe, 512)
  Grant::SQLiteEngine::Database.from_bytes(image)
end

describe Grant::SQLiteEngine::BTreePage do
  describe ".new" do
    it "takes the page types 2, 5, 10 and 13 and refuses the values next to them" do
      PageType.values.each { |page_type| parse(tree_page(page_type)).page_type.should eq(page_type) }
      {0_u8, 1_u8, 3_u8, 4_u8, 6_u8, 9_u8, 11_u8, 12_u8, 14_u8, 255_u8}.each do |code|
        page = tree_page(PageType::LeafTable)
        page[0] = code
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page type #{code} is not 2, 5, 10 or 13/) { parse(page) }
      end
    end

    context "at the upper edge: a cell pointer array that ends at the usable size" do
      it "takes 252 cells on a leaf page, 250 on an interior page and 202 on page 1" do
        parse(tree_page(PageType::LeafTable, 252_u16)).cell_count.should eq(252)
        parse(tree_page(PageType::InteriorTable, 250_u16)).cell_count.should eq(250)
        page_one = Bytes.new(USABLE)
        page_one[100, 12].copy_from(tree_page(PageType::LeafTable, 202_u16).to_unsafe, 12)
        parse(page_one, number: 1_u32).cell_count.should eq(202)
      end
    end

    context "one step outside: one cell more" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /253 cell pointers run past the usable size/) do
          parse(tree_page(PageType::LeafTable, 253_u16))
        end
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /251 cell pointers run past the usable size/) do
          parse(tree_page(PageType::InteriorTable, 251_u16))
        end
        page_one = Bytes.new(USABLE)
        page_one[100, 12].copy_from(tree_page(PageType::LeafTable, 203_u16).to_unsafe, 12)
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /203 cell pointers run past the usable size/) do
          parse(page_one, number: 1_u32)
        end
      end
    end

    it "takes page 1's header when the usable size just holds it and refuses one byte less" do
      page_one = Bytes.new(USABLE)
      page_one[100] = PageType::LeafTable.value
      parse(page_one, number: 1_u32, usable_size: 108).cell_count.should eq(0)
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page header runs past the usable size/) do
        parse(page_one, number: 1_u32, usable_size: 107)
      end
      page_one[100] = PageType::InteriorTable.value
      page_one[111] = 1_u8
      parse(page_one, number: 1_u32, usable_size: 112).right_child.should eq(1_u32)
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page header runs past the usable size/) do
        parse(page_one, number: 1_u32, usable_size: 111)
      end
    end

    it "takes a right child from 1 to the page count and refuses 0 and one past it" do
      parse(tree_page(PageType::InteriorTable, right_child: 1_u32), page_count: 3_u32).right_child.should eq(1_u32)
      parse(tree_page(PageType::InteriorTable, right_child: 3_u32), page_count: 3_u32).right_child.should eq(3_u32)
      {0_u32, 4_u32}.each do |child|
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /child page #{child} is outside 1\.\.3/) do
          parse(tree_page(PageType::InteriorTable, right_child: child), page_count: 3_u32)
        end
      end
    end
  end

  describe "#cell_offset" do
    it "takes a pointer from the end of the pointer array to the last usable byte and refuses one step past either" do
      {10 => true, 511 => true, 9 => false, 512 => false}.each do |pointer, accepted|
        page = tree_page(PageType::LeafTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(pointer.to_u16, page[8, 2])
        if accepted
          parse(page).cell_offset(0).should eq(pointer)
        else
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 pointer #{pointer} is outside 10\.\.\.512/) do
            parse(page).cell_offset(0)
          end
        end
      end
    end
  end

  describe "#left_child" do
    it "takes a child pointer that ends at the usable size and refuses one byte later" do
      page = tree_page(PageType::InteriorTable, 1_u16)
      IO::ByteFormat::BigEndian.encode(508_u16, page[12, 2])
      page[511] = 2_u8
      parse(page).left_child(0).should eq(2_u32)
      IO::ByteFormat::BigEndian.encode(509_u16, page[12, 2])
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 child pointer runs past the usable size/) do
        parse(page).left_child(0)
      end
    end

    it "takes a child from 1 to the page count and refuses 0 and one past it" do
      {1_u32 => true, 2_u32 => true, 0_u32 => false, 3_u32 => false}.each do |child, accepted|
        page = tree_page(PageType::InteriorTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(400_u16, page[12, 2])
        IO::ByteFormat::BigEndian.encode(child, page[400, 4])
        if accepted
          parse(page).left_child(0).should eq(child)
        else
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /child page #{child} is outside 1\.\.2/) do
            parse(page).left_child(0)
          end
        end
      end
    end
  end

  describe "#payload" do
    context "at the upper edge of the local size: 477 bytes (usable size - 35) on a table leaf" do
      it "keeps the payload on the page" do
        location = parse(leaf_with_cell(20, varint_of(477_i64))).payload(0)
        location.spills?.should be_false
        location.local_size.should eq(477)
      end
    end

    context "one step outside: 478 bytes" do
      it "keeps the least local part (39 bytes) and spills the rest" do
        location = parse(leaf_with_cell(20, varint_of(478_i64), local: 39, overflow: 2_u32)).payload(0)
        location.spills?.should be_true
        location.local_size.should eq(39)
      end
    end

    it "takes a payload up to what the file can hold and refuses one byte more or a negative size" do
      # 2 pages of 508 overflow bytes each plus one page: 1,528 bytes.
      parse(leaf_with_cell(20, varint_of(1_528_i64), local: 39, overflow: 2_u32)).payload(0).total_size.should eq(1_528)
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload size 1529 exceeds what the file can hold/) do
        parse(leaf_with_cell(20, varint_of(1_529_i64), local: 39, overflow: 2_u32)).payload(0)
      end
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload size -1 is negative/) do
        parse(leaf_with_cell(20, varint_of(-1_i64))).payload(0)
      end
    end

    it "takes a first overflow page from 1 to the page count and refuses 0 and one past it" do
      {1_u32 => true, 2_u32 => true, 0_u32 => false, 3_u32 => false}.each do |overflow, accepted|
        page = leaf_with_cell(20, varint_of(478_i64), local: 39, overflow: overflow)
        if accepted
          parse(page).payload(0).first_overflow_page.should eq(overflow)
        else
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 first overflow page #{overflow} is outside 1\.\.2/) do
            parse(page).payload(0)
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  depth = Grant::SQLiteEngine::Limits::MAX_BTREE_DEPTH

  describe "#find_row" do
    context "at the upper edge: a path of MAX_BTREE_DEPTH pages from the root to the leaf" do
      it "descends to the leaf" do
        database_with_chained_root(depth - 1).find_row("t", 1_i64).should be_nil
      end
    end

    context "one step outside: a path of MAX_BTREE_DEPTH + 1 pages" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /b-tree is deeper than #{depth} pages/) do
          database_with_chained_root(depth).find_row("t", 1_i64)
        end
      end
    end
  end

  describe "#rows" do
    context "at the upper edge: a path of MAX_BTREE_DEPTH pages from the root to the leaf" do
      it "walks the tree" do
        database_with_chained_root(depth - 1).rows("t").should be_empty
      end
    end

    context "one step outside: a path of MAX_BTREE_DEPTH + 1 pages" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /b-tree is deeper than #{depth} pages/) do
          database_with_chained_root(depth).rows("t")
        end
      end
    end
  end
end
