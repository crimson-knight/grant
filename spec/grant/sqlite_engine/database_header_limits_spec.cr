require "spec"
require "../../../src/grant/sqlite_engine"

# The limits the 100-byte database header puts on a file the reader opens
# (fileformat2.html §1.3), each proven at its edges and one step past them.

# A one-page database image of *page_size* bytes: the header of an empty
# database whose page count may be trusted, then an empty sqlite_schema
# leaf. Specs change single fields of it.
private def header_image(page_size : UInt32 = 4_096_u32) : Bytes
  image = Bytes.new(page_size)
  Grant::SQLiteEngine::DatabaseHeader::MAGIC.copy_to(image)
  raw_page_size = page_size == 65_536_u32 ? 1_u16 : page_size.to_u16
  IO::ByteFormat::BigEndian.encode(raw_page_size, image[16, 2])
  image[18] = 1_u8
  image[19] = 1_u8
  image[21] = 64_u8
  image[22] = 32_u8
  image[23] = 32_u8
  IO::ByteFormat::BigEndian.encode(1_u32, image[28, 4])
  IO::ByteFormat::BigEndian.encode(4_u32, image[44, 4])
  IO::ByteFormat::BigEndian.encode(1_u32, image[56, 4])
  image[100] = 0x0d_u8
  content_start = page_size == 65_536_u32 ? 0_u16 : page_size.to_u16
  IO::ByteFormat::BigEndian.encode(content_start, image[105, 2])
  image
end

private def with_raw_page_size(raw : UInt16) : Bytes
  image = header_image
  IO::ByteFormat::BigEndian.encode(raw, image[16, 2])
  image
end

# The header image with byte *offset* (inside the 100-byte header) set to
# *value*.
private def with_byte(offset : UInt8, value : UInt8, page_size : UInt32 = 4_096_u32) : Bytes
  image = header_image(page_size)
  image[offset] = value
  image
end

private def with_encoding(code : UInt32) : Bytes
  image = header_image
  IO::ByteFormat::BigEndian.encode(code, image[56, 4])
  image
end

describe Grant::SQLiteEngine::DatabaseHeader do
  describe ".parse" do
    it "decodes a typical 4,096-byte header with its payload fractions" do
      header = Grant::SQLiteEngine::DatabaseHeader.parse(header_image)
      header.page_size.should eq(4_096)
      header.max_embedded_payload_fraction.should eq(64_u8)
      header.min_embedded_payload_fraction.should eq(32_u8)
      header.leaf_payload_fraction.should eq(32_u8)
    end

    context "at the boundary: exactly 100 bytes" do
      it "decodes the header" do
        Grant::SQLiteEngine::DatabaseHeader.parse(header_image[0, 100]).page_size.should eq(4_096)
      end
    end

    context "just past the boundary: 99 bytes and 0 bytes" do
      it "raises CorruptDatabase for 99 bytes" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /file is shorter than the 100-byte header/) do
          Grant::SQLiteEngine::DatabaseHeader.parse(header_image[0, 99])
        end
      end

      it "raises CorruptDatabase for an empty buffer" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /file is shorter than the 100-byte header/) do
          Grant::SQLiteEngine::DatabaseHeader.parse(Bytes.empty)
        end
      end
    end

    context "at the boundary of the read format version: 1 and 2" do
      it "decodes each" do
        Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(19_u8, 1_u8)).read_format_version.should eq(1_u8)
        Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(19_u8, 2_u8)).read_format_version.should eq(2_u8)
      end
    end

    context "just past the boundary of the read format version: 0 and 3" do
      it "raises CorruptDatabase for each" do
        {0_u8, 3_u8}.each do |version|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /read format version #{version} is not 1 or 2/) do
            Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(19_u8, version))
          end
        end
      end
    end

    context "just past the boundary of the payload fractions: one step either side of 64, 32 and 32" do
      it "raises CorruptDatabase for each" do
        {21_u8 => {63_u8, 65_u8}, 22_u8 => {31_u8, 33_u8}, 23_u8 => {31_u8, 33_u8}}.each do |offset, outside|
          outside.each do |value|
            expect_raises(Grant::SQLiteEngine::CorruptDatabase, /payload fractions are not 64, 32, 32/) do
              Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(offset, value))
            end
          end
        end
      end
    end

    context "at the boundary of the usable size: 480 bytes (512-byte pages, 32 reserved), 65,536 (none reserved) and 255 reserved on a 65,536-byte page" do
      it "decodes a usable size of 480" do
        Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(20_u8, 32_u8, 512_u32)).usable_size.should eq(480)
      end

      it "decodes the largest usable size, 65,536, on a 65,536-byte page with no reserved bytes" do
        Grant::SQLiteEngine::DatabaseHeader.parse(header_image(65_536_u32)).usable_size.should eq(65_536)
      end

      it "decodes 255 reserved bytes on a 65,536-byte page" do
        Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(20_u8, 255_u8, 65_536_u32)).usable_size.should eq(65_281)
      end
    end

    context "just past the boundary of the usable size: 479 bytes (33 reserved)" do
      it "raises CorruptDatabase" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /usable page size 479 is below 480/) do
          Grant::SQLiteEngine::DatabaseHeader.parse(with_byte(20_u8, 33_u8, 512_u32))
        end
      end
    end

    context "at the boundary of the text encoding: 0 (read as UTF-8), 1 and 3" do
      it "decodes each" do
        Grant::SQLiteEngine::DatabaseHeader.parse(with_encoding(0_u32)).text_encoding.should eq(Grant::SQLiteEngine::TextEncoding::UTF8)
        Grant::SQLiteEngine::DatabaseHeader.parse(with_encoding(1_u32)).text_encoding.should eq(Grant::SQLiteEngine::TextEncoding::UTF8)
        Grant::SQLiteEngine::DatabaseHeader.parse(with_encoding(3_u32)).text_encoding.should eq(Grant::SQLiteEngine::TextEncoding::UTF16BE)
      end
    end

    context "just past the boundary of the text encoding: 4 and 0xffffffff" do
      it "raises CorruptDatabase for each" do
        {4_u32, UInt32::MAX}.each do |code|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /text encoding #{code} is not 1, 2 or 3/) do
            Grant::SQLiteEngine::DatabaseHeader.parse(with_encoding(code))
          end
        end
      end
    end
  end

  describe ".page_size_from" do
    it "returns a typical 4,096" do
      Grant::SQLiteEngine::DatabaseHeader.page_size_from(with_raw_page_size(4_096_u16)).should eq(4_096)
    end

    context "at the boundary: 512, 32,768 and the value 1, which means 65,536" do
      it "returns each size" do
        Grant::SQLiteEngine::DatabaseHeader.page_size_from(with_raw_page_size(512_u16)).should eq(512)
        Grant::SQLiteEngine::DatabaseHeader.page_size_from(with_raw_page_size(32_768_u16)).should eq(32_768)
        Grant::SQLiteEngine::DatabaseHeader.page_size_from(with_raw_page_size(1_u16)).should eq(65_536)
      end
    end

    context "just past the boundary: 511 and 256 below, 0, 2, 32,769 and 65,535 beside and above" do
      it "raises CorruptDatabase for each" do
        {511_u16, 256_u16, 0_u16, 2_u16, 32_769_u16, 65_535_u16}.each do |raw|
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, /page size #{raw} is not a power of two from 512 to 65536/) do
            Grant::SQLiteEngine::DatabaseHeader.page_size_from(with_raw_page_size(raw))
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe ".new" do
    it "opens a typical one-page database" do
      Grant::SQLiteEngine::Database.from_bytes(header_image).page_count.should eq(1_u32)
    end

    context "at the boundary: an empty file, a file of exactly one page, and a header page count equal to the pages in the file" do
      it "opens an empty file as a database of no pages" do
        Grant::SQLiteEngine::Database.from_bytes(Bytes.empty).page_count.should eq(0_u32)
      end

      it "opens a file of exactly one page" do
        Grant::SQLiteEngine::Database.from_bytes(header_image(512_u32)).page_count.should eq(1_u32)
      end

      it "takes the header's count when it equals the pages in the file" do
        image = Bytes.new(8_192)
        header_image.copy_to(image)
        IO::ByteFormat::BigEndian.encode(2_u32, image[28, 4])
        image[4_096] = 0x0d_u8
        Grant::SQLiteEngine::Database.from_bytes(image).page_count.should eq(2_u32)
      end
    end

    context "just past the boundary: a file one byte short of a page or of the header, and a header page count one past the file" do
      it "raises CorruptDatabase for a file one byte short of a page" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /file is shorter than one page/) do
          Grant::SQLiteEngine::Database.from_bytes(header_image[0, 4_095])
        end
      end

      it "raises CorruptDatabase for a file one byte short of the header" do
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /file is shorter than the 100-byte header/) do
          Grant::SQLiteEngine::Database.from_bytes(header_image[0, 99])
        end
      end

      it "raises CorruptDatabase for a header page count one past the pages in the file" do
        image = header_image
        IO::ByteFormat::BigEndian.encode(2_u32, image[28, 4])
        expect_raises(Grant::SQLiteEngine::CorruptDatabase, /header says 2 pages but the file holds 1/) do
          Grant::SQLiteEngine::Database.from_bytes(image)
        end
      end
    end
  end

  # `Pager.open_read_write` declares `page_size : Int32`, so the specs pass
  # Int32 values, including a negative one.
  describe ".open_read_write" do
    it "creates a new database with the default 4,096-byte pages" do
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, "new.db")
      pager.current_page_size.should eq(4_096_u32)
      pager.close
    end

    context "at the boundary: 512 and 65,536" do
      it "creates a new database with each page size" do
        {512, 65_536}.each do |page_size|
          pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, "new.db", page_size: page_size)
          pager.current_page_size.should eq(page_size.to_u32)
          pager.close
        end
      end
    end

    context "just past the boundary: 511, 513 and 65,537, the off-power sizes 256 and 131,072, and 0 and -512" do
      it "raises ArgumentError for each and leaves no file behind" do
        {511, 513, 65_537, 256, 131_072, 0, -512}.each do |page_size|
          file_system = Grant::SQLiteEngine::MemoryFileSystem.new
          expect_raises(ArgumentError, /page_size #{page_size} is not a power of two from 512 to 65536/) do
            Grant::SQLiteEngine::Pager.open_read_write(file_system, "new.db", page_size: page_size)
          end
          file_system.exists?("new.db").should be_false
        end
      end
    end
  end
end
