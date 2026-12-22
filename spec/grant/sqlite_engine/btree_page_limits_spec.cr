require "spec"
require "../../../src/grant/sqlite_engine"

# The bounds a b-tree page read from an untrusted file is checked against
# (fileformat2.html §1.6): the page types, the cell pointer array, the
# cell offsets, the child and overflow page numbers, the payload sizes, and
# the depth of a tree.

private alias PageType = Grant::SQLiteEngine::PageType

# `BTreePage.new` declares `usable_size : Int32`, so the page size the specs
# pass is an Int32.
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
private def leaf_with_cell(offset : UInt16, size_varint : Bytes, local : UInt16 = 0_u16, overflow : UInt32? = nil) : Bytes
  page = tree_page(PageType::LeafTable, 1_u16)
  IO::ByteFormat::BigEndian.encode(offset, page[8, 2])
  size_varint.copy_to(page[offset, size_varint.size])
  page[offset + size_varint.size] = 1_u8
  if overflow
    IO::ByteFormat::BigEndian.encode(overflow, page[offset + size_varint.size + 1 + local, 4])
  end
  page
end

# A leaf index page whose one cell sits at offset 20: the payload-size
# varint *size_varint* and (when given) *overflow* as the first overflow
# page right after the *local* bytes kept on the page.
private def index_leaf_with_cell(size_varint : Bytes, local : UInt16 = 0_u16, overflow : UInt32? = nil) : Bytes
  page = tree_page(PageType::LeafIndex, 1_u16)
  IO::ByteFormat::BigEndian.encode(20_u16, page[8, 2])
  size_varint.copy_to(page[20, size_varint.size])
  if overflow
    IO::ByteFormat::BigEndian.encode(overflow, page[20 + size_varint.size + local, 4])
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
private def database_with_chained_root(interior : UInt8) : Grant::SQLiteEngine::Database
  path = File.tempname("btree_depth", ".db")
  writer = nil
  begin
    opened = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: 512)
    writer = opened
    opened.create_table("CREATE TABLE t (a)")
    opened.close
    writer = nil
    first_page = File.read(path).to_slice[0, 512]
  ensure
    writer.try(&.close)
    File.delete?(path)
  end
  page_count = 2_u32 + interior
  image = Bytes.new(page_count * 512)
  first_page.copy_to(image)
  IO::ByteFormat::BigEndian.encode(page_count, image[28, 4])
  image[24, 4].copy_to(image[92, 4])
  interior.times do |index|
    image[(index.to_u32 + 1) * 512, 512].copy_from(tree_page(PageType::InteriorTable, right_child: index.to_u32 + 3).to_unsafe, 512)
  end
  image[(interior.to_u32 + 1) * 512, 512].copy_from(tree_page(PageType::LeafTable).to_unsafe, 512)
  Grant::SQLiteEngine::Database.from_bytes(image)
end

# Page 1 of *USABLE* bytes whose b-tree header (after the 100-byte database
# header) is of *page_type* with *cell_count* cells.
private def page_one(page_type : PageType, cell_count : UInt16 = 0_u16) : Bytes
  page = Bytes.new(USABLE)
  page[100, 12].copy_from(tree_page(page_type, cell_count, right_child: 1_u32).to_unsafe, 12)
  page
end

describe Grant::SQLiteEngine::BTreePage do
  describe ".new" do
    it "reads a typical leaf page of 10 cells" do
      parse(tree_page(PageType::LeafTable, 10_u16)).cell_count.should eq(10)
    end

    context "at the boundary of the page type: 2, 5, 10 and 13" do
      it "reads each page type" do
        PageType.values.each { |page_type| parse(tree_page(page_type)).page_type.should eq(page_type) }
      end
    end

    context "just past the boundary of the page type: the values next to 2, 5, 10 and 13, and 0 and 255" do
      it "raises CorruptDatabase for each" do
        {0_u8, 1_u8, 3_u8, 4_u8, 6_u8, 9_u8, 11_u8, 12_u8, 14_u8, 255_u8}.each do |code|
          page = tree_page(PageType::LeafTable)
          page[0] = code
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page type #{code} is not 2, 5, 10 or 13/) { parse(page) }
        end
      end
    end

    context "at the boundary of the cell count: 0 cells, and a cell pointer array that ends at the usable size" do
      it "reads a page of no cells" do
        parse(tree_page(PageType::LeafTable, 0_u16)).cell_count.should eq(0)
      end

      it "reads 252 cells on a leaf page, 250 on an interior page and 202 on page 1" do
        parse(tree_page(PageType::LeafTable, 252_u16)).cell_count.should eq(252)
        parse(tree_page(PageType::InteriorTable, 250_u16)).cell_count.should eq(250)
        parse(page_one(PageType::LeafTable, 202_u16), number: 1_u32).cell_count.should eq(202)
      end
    end

    context "just past the boundary of the cell count: one cell more, and the largest count the field holds" do
      it "raises CorruptDatabase for 253 cells on a leaf page, 251 on an interior page and 203 on page 1" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /253 cell pointers run past the usable size/) do
          parse(tree_page(PageType::LeafTable, 253_u16))
        end
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /251 cell pointers run past the usable size/) do
          parse(tree_page(PageType::InteriorTable, 251_u16))
        end
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /203 cell pointers run past the usable size/) do
          parse(page_one(PageType::LeafTable, 203_u16), number: 1_u32)
        end
      end

      it "raises CorruptDatabase for 65,535 cells" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /65535 cell pointers run past the usable size/) do
          parse(tree_page(PageType::LeafTable, UInt16::MAX))
        end
      end
    end

    context "at the boundary of page 1's usable size: 108 bytes for a leaf header and 112 for an interior one" do
      it "reads each header" do
        parse(page_one(PageType::LeafTable), number: 1_u32, usable_size: 108).cell_count.should eq(0)
        parse(page_one(PageType::InteriorTable), number: 1_u32, usable_size: 112).right_child.should eq(1_u32)
      end
    end

    context "just past the boundary of page 1's usable size: 107 and 111 bytes, and less than the database header" do
      it "raises CorruptDatabase for each" do
        {
          {PageType::LeafTable, 107}, {PageType::InteriorTable, 111}, {PageType::LeafTable, 100},
        }.each do |page_type, usable_size|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page header runs past the usable size/) do
            parse(page_one(page_type), number: 1_u32, usable_size: usable_size)
          end
        end
      end
    end

    context "at the boundary of the right child: 1 and the page count" do
      it "reads each" do
        {1_u32, 3_u32}.each do |child|
          parse(tree_page(PageType::InteriorTable, right_child: child), page_count: 3_u32).right_child.should eq(child)
        end
      end
    end

    context "just past the boundary of the right child: 0, the page count + 1, and UInt32::MAX" do
      it "raises CorruptDatabase for each" do
        {0_u32, 4_u32, UInt32::MAX}.each do |child|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /child page #{child} is outside 1\.\.3/) do
            parse(tree_page(PageType::InteriorTable, right_child: child), page_count: 3_u32)
          end
        end
      end
    end
  end

  # `BTreePage#cell_offset` declares `index : Int32` and returns Int32.
  describe "#cell_offset" do
    it "reads a typical pointer to offset 300" do
      page = tree_page(PageType::LeafTable, 1_u16)
      IO::ByteFormat::BigEndian.encode(300_u16, page[8, 2])
      parse(page).cell_offset(0).should eq(300)
    end

    context "at the boundary: the end of the pointer array (10) and the last usable byte (511)" do
      it "reads each pointer" do
        {10_u16, 511_u16}.each do |pointer|
          page = tree_page(PageType::LeafTable, 1_u16)
          IO::ByteFormat::BigEndian.encode(pointer, page[8, 2])
          parse(page).cell_offset(0).should eq(pointer)
        end
      end
    end

    context "just past the boundary: 9 and 512, 0, and 65,535" do
      it "raises CorruptDatabase for each" do
        {9_u16, 512_u16, 0_u16, UInt16::MAX}.each do |pointer|
          page = tree_page(PageType::LeafTable, 1_u16)
          IO::ByteFormat::BigEndian.encode(pointer, page[8, 2])
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 pointer #{pointer} is outside 10\.\.\.512/) do
            parse(page).cell_offset(0)
          end
        end
      end
    end
  end

  describe "#left_child" do
    it "reads a typical child pointer at offset 400" do
      page = tree_page(PageType::InteriorTable, 1_u16)
      IO::ByteFormat::BigEndian.encode(400_u16, page[12, 2])
      IO::ByteFormat::BigEndian.encode(2_u32, page[400, 4])
      parse(page).left_child(0).should eq(2_u32)
    end

    context "at the boundary: a child pointer right after the pointer array (14) and one that ends at the usable size (508), and children 1 and the page count" do
      it "reads a child pointer right after the pointer array" do
        page = tree_page(PageType::InteriorTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(14_u16, page[12, 2])
        IO::ByteFormat::BigEndian.encode(2_u32, page[14, 4])
        parse(page).left_child(0).should eq(2_u32)
      end

      it "reads a child pointer that ends at the usable size" do
        page = tree_page(PageType::InteriorTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(508_u16, page[12, 2])
        page[511] = 2_u8
        parse(page).left_child(0).should eq(2_u32)
      end

      it "reads children 1 and 2 on a file of 2 pages" do
        {1_u32, 2_u32}.each do |child|
          page = tree_page(PageType::InteriorTable, 1_u16)
          IO::ByteFormat::BigEndian.encode(400_u16, page[12, 2])
          IO::ByteFormat::BigEndian.encode(child, page[400, 4])
          parse(page).left_child(0).should eq(child)
        end
      end
    end

    context "just past the boundary: a child pointer inside the pointer array (13) and one byte past the usable size (509), and children 0, 3 and UInt32::MAX" do
      it "raises CorruptDatabase for a child pointer inside the pointer array" do
        page = tree_page(PageType::InteriorTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(13_u16, page[12, 2])
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 pointer 13 is outside 14\.\.\.512/) do
          parse(page).left_child(0)
        end
      end

      it "raises CorruptDatabase for a child pointer that ends one byte past the usable size" do
        page = tree_page(PageType::InteriorTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(509_u16, page[12, 2])
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 child pointer runs past the usable size/) do
          parse(page).left_child(0)
        end
      end

      it "raises CorruptDatabase for children 0, 3 and UInt32::MAX on a file of 2 pages" do
        {0_u32, 3_u32, UInt32::MAX}.each do |child|
          page = tree_page(PageType::InteriorTable, 1_u16)
          IO::ByteFormat::BigEndian.encode(400_u16, page[12, 2])
          IO::ByteFormat::BigEndian.encode(child, page[400, 4])
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /child page #{child} is outside 1\.\.2/) do
            parse(page).left_child(0)
          end
        end
      end
    end
  end

  describe "#payload" do
    it "keeps a typical 100-byte payload on a table leaf" do
      location = parse(leaf_with_cell(20_u16, varint_of(100_i64))).payload(0)
      location.spills?.should be_false
      location.total_size.should eq(100)
    end

    context "at the boundary of the payload size: 0, and what the file can hold" do
      it "reads a payload of 0 bytes" do
        location = parse(leaf_with_cell(20_u16, varint_of(0_i64))).payload(0)
        location.total_size.should eq(0)
        location.local_size.should eq(0)
        location.spills?.should be_false
      end

      it "reads 1,528 bytes on a file of 2 pages (2 overflow pages of 508 bytes plus one page)" do
        parse(leaf_with_cell(20_u16, varint_of(1_528_i64), local: 39_u16, overflow: 2_u32)).payload(0).total_size.should eq(1_528)
      end

      it "reads Int32::MAX bytes on a file large enough to hold more" do
        page = leaf_with_cell(20_u16, varint_of(Int32::MAX.to_i64), local: 39_u16, overflow: 2_u32)
        parse(page, page_count: 5_000_000_u32).payload(0).total_size.should eq(Int32::MAX)
      end
    end

    context "just past the boundary of the payload size: -1, one byte more than the file holds, and Int32::MAX + 1" do
      it "raises CorruptDatabase for -1" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload size -1 is negative/) do
          parse(leaf_with_cell(20_u16, varint_of(-1_i64))).payload(0)
        end
      end

      it "raises CorruptDatabase for 1,529 bytes on a file of 2 pages" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload size 1529 exceeds what the file can hold/) do
          parse(leaf_with_cell(20_u16, varint_of(1_529_i64), local: 39_u16, overflow: 2_u32)).payload(0)
        end
      end

      it "raises CorruptDatabase for Int32::MAX + 1 bytes on a file large enough to hold it" do
        page = leaf_with_cell(20_u16, varint_of(Int32::MAX.to_i64 + 1), local: 39_u16, overflow: 2_u32)
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload size 2147483648 exceeds what the file can hold/) do
          parse(page, page_count: 5_000_000_u32).payload(0)
        end
      end
    end

    context "at the boundary of the local size: 477 bytes (usable size - 35) on a table leaf, 102 on an index leaf" do
      it "keeps 477 bytes on a table leaf" do
        location = parse(leaf_with_cell(20_u16, varint_of(477_i64))).payload(0)
        location.spills?.should be_false
        location.local_size.should eq(477)
      end

      it "keeps 102 bytes on an index leaf" do
        location = parse(index_leaf_with_cell(varint_of(102_i64))).payload(0)
        location.spills?.should be_false
        location.local_size.should eq(102)
      end
    end

    context "just past the boundary of the local size: 478 bytes on a table leaf, 103 on an index leaf" do
      it "keeps the least local part (39 bytes) of 478 and spills the rest" do
        location = parse(leaf_with_cell(20_u16, varint_of(478_i64), local: 39_u16, overflow: 2_u32)).payload(0)
        location.spills?.should be_true
        location.local_size.should eq(39)
      end

      it "keeps the least local part (39 bytes) of 103 on an index leaf and spills the rest" do
        location = parse(index_leaf_with_cell(varint_of(103_i64), local: 39_u16, overflow: 2_u32)).payload(0)
        location.spills?.should be_true
        location.local_size.should eq(39)
      end
    end

    context "at the boundary of the cell's place: a local payload or a rowid varint that ends at the usable size" do
      it "reads a 20-byte payload that ends at the last usable byte" do
        parse(leaf_with_cell(490_u16, varint_of(20_i64))).payload(0).local_size.should eq(20)
      end

      it "reads an empty payload whose rowid varint is the last usable byte" do
        parse(leaf_with_cell(510_u16, varint_of(0_i64))).payload(0).total_size.should eq(0)
      end

      it "reads a spilling payload whose overflow pointer ends at the last usable byte" do
        location = parse(leaf_with_cell(466_u16, varint_of(478_i64), local: 39_u16, overflow: 2_u32)).payload(0)
        location.spills?.should be_true
        location.first_overflow_page.should eq(2_u32)
      end
    end

    context "just past the boundary of the cell's place: a local payload or a rowid varint one byte past the usable size" do
      it "raises CorruptDatabase for a 20-byte payload that ends one byte past the usable size" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload runs past the usable size/) do
          parse(leaf_with_cell(491_u16, varint_of(20_i64))).payload(0)
        end
      end

      it "raises CorruptDatabase for a spilling payload whose overflow pointer ends one byte past the usable size" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 payload runs past the usable size/) do
          parse(leaf_with_cell(467_u16, varint_of(478_i64))).payload(0)
        end
      end

      it "raises CorruptDatabase for a rowid varint that starts at the usable size" do
        page = tree_page(PageType::LeafTable, 1_u16)
        IO::ByteFormat::BigEndian.encode(511_u16, page[8, 2])
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 varint runs past the usable size/) do
          parse(page).payload(0)
        end
      end
    end

    context "at the boundary of the first overflow page: 1 and the page count" do
      it "reads each" do
        {1_u32, 2_u32}.each do |overflow|
          parse(leaf_with_cell(20_u16, varint_of(478_i64), local: 39_u16, overflow: overflow)).payload(0).first_overflow_page.should eq(overflow)
        end
      end
    end

    context "just past the boundary of the first overflow page: 0, the page count + 1, and UInt32::MAX" do
      it "raises CorruptDatabase for each" do
        {0_u32, 3_u32, UInt32::MAX}.each do |overflow|
          page = leaf_with_cell(20_u16, varint_of(478_i64), local: 39_u16, overflow: overflow)
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /cell 0 first overflow page #{overflow} is outside 1\.\.2/) do
            parse(page).payload(0)
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  depth = Grant::SQLiteEngine::Limits::MAX_BTREE_DEPTH.to_u8

  describe "#find_row" do
    it "finds no row in a typical tree of 3 pages from the root to the leaf" do
      database_with_chained_root(2_u8).find_row("t", 1_i64).should be_nil
    end

    context "at the boundary: a path of 1 page, and of MAX_BTREE_DEPTH pages from the root to the leaf" do
      it "descends to the leaf" do
        database_with_chained_root(0_u8).find_row("t", 1_i64).should be_nil
        database_with_chained_root(depth - 1).find_row("t", 1_i64).should be_nil
      end
    end

    context "just past the boundary: a path of MAX_BTREE_DEPTH + 1 pages" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /b-tree is deeper than #{depth} pages/) do
          database_with_chained_root(depth).find_row("t", 1_i64)
        end
      end
    end
  end

  describe "#rows" do
    it "walks a typical tree of 3 pages from the root to the leaf" do
      database_with_chained_root(2_u8).rows("t").should be_empty
    end

    context "at the boundary: a path of 1 page, and of MAX_BTREE_DEPTH pages from the root to the leaf" do
      it "walks the tree" do
        database_with_chained_root(0_u8).rows("t").should be_empty
        database_with_chained_root(depth - 1).rows("t").should be_empty
      end
    end

    context "just past the boundary: a path of MAX_BTREE_DEPTH + 1 pages" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /b-tree is deeper than #{depth} pages/) do
          database_with_chained_root(depth).rows("t")
        end
      end
    end
  end
end
