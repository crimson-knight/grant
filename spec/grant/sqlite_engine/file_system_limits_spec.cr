require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"

# The limits of the file layer: the buffers one pwritev(2) takes, the
# offsets an in-memory source reads, and the 32 KiB wal-index regions a
# file-backed wal-index maps.

# *count* one-byte buffers, the Nth holding N modulo 251.
private def list_of_numbered_buffers(count : UInt16) : Array(Bytes)
  Array(Bytes).new(count.to_i32) { |index| Bytes[(index % 251).to_u8] }
end

# The bytes of a new, empty file after `PositionedIO.write_run_at` writes
# *count* numbered buffers at offset 3.
private def written_by_run(count : UInt16) : Bytes
  path = File.tempname("write_run", ".bin")
  File.write(path, Bytes.empty)
  file = File.open(path, "r+b")
  begin
    Grant::SQLiteEngine::PositionedIO.write_run_at(file.fd, 3_i64, list_of_numbered_buffers(count), path)
    file.close
    File.read(path).to_slice
  ensure
    file.close unless file.closed?
    File.delete?(path)
  end
end

private def numbered_bytes(count : UInt16) : Bytes
  Bytes.new(count.to_i32) { |index| (index % 251).to_u8 }
end

describe Grant::SQLiteEngine::PositionedIO do
  describe ".write_run_at" do
    it "writes a typical run of 3 buffers after a gap of 3 bytes" do
      written = written_by_run(3_u16)
      written.should eq(Bytes[0, 0, 0, 0, 1, 2])
    end

    context "at the boundary: no buffers, 1 buffer, and MAX_WRITE_VECTORS (1,024) buffers in one call" do
      it "writes nothing for no buffers" do
        written_by_run(0_u16).should be_empty
      end

      it "writes 1 buffer and 1,024 buffers, each byte where one write per buffer puts it" do
        {1_u16, Grant::SQLiteEngine::PositionedIO::MAX_WRITE_VECTORS.to_u16}.each do |count|
          written = written_by_run(count)
          written.size.should eq(3 + count)
          written[3, count].should eq(numbered_bytes(count))
        end
      end
    end

    context "just past the boundary: 1,025 buffers, which take two calls, and a descriptor that is not open" do
      it "writes 1,025 buffers, each byte where one write per buffer puts it" do
        count = Grant::SQLiteEngine::PositionedIO::MAX_WRITE_VECTORS.to_u16 + 1
        written = written_by_run(count)
        written.size.should eq(3 + count)
        written[0, 3].should eq(Bytes.new(3))
        written[3, count].should eq(numbered_bytes(count))
      end

      it "raises IO::Error naming the path for a descriptor that is not open" do
        expect_raises(IO::Error, /Error writing not-open\.bin/) do
          Grant::SQLiteEngine::PositionedIO.write_run_at(-1, 0_i64, list_of_numbered_buffers(1_u16), "not-open.bin")
        end
      end
    end
  end
end

# `MemoryByteSource#read_at` declares `offset : Int64` (the ByteSource
# API), so the specs pass Int64 offsets, including a negative one.
describe Grant::SQLiteEngine::MemoryByteSource do
  describe "#read_at" do
    it "reads a typical 2 bytes from offset 1" do
      buffer = Bytes.new(2)
      Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3]).read_at(1_i64, buffer).should eq(2)
      buffer.should eq(Bytes[2, 3])
    end

    context "at the boundary: offsets 0 and size - 1, and an empty buffer" do
      it "reads from offset 0" do
        buffer = Bytes.new(4)
        Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3]).read_at(0_i64, buffer).should eq(3)
        buffer[0, 3].should eq(Bytes[1, 2, 3])
      end

      it "reads the last byte at offset size - 1" do
        buffer = Bytes.new(4)
        Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3]).read_at(2_i64, buffer).should eq(1)
        buffer[0].should eq(3_u8)
      end

      it "reads nothing into an empty buffer" do
        Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3]).read_at(0_i64, Bytes.empty).should eq(0)
      end
    end

    context "just past the boundary: offsets size and Int64::MAX, and -1" do
      it "reads nothing at offsets size and Int64::MAX" do
        source = Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3])
        buffer = Bytes.new(4)
        {3_i64, Int64::MAX}.each do |offset|
          source.read_at(offset, buffer).should eq(0)
          buffer.should eq(Bytes.new(4))
        end
      end

      it "raises IndexError at offset -1" do
        expect_raises(IndexError, /Index out of bounds/) do
          Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3]).read_at(-1_i64, Bytes.new(4))
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::FileSharedMemory do
  describe "#map_region" do
    it "maps a typical first region of a file that holds it" do
      file = Grant::SQLiteEngine::MemoryFileSystem.new.open("wal-index")
      file.write_at(Grant::SQLiteEngine::SharedMemory::REGION_SIZE.to_i64 - 1, Bytes[0])
      shared_memory = Grant::SQLiteEngine::FileSharedMemory.new(file, survivor: true)
      shared_memory.map_region(0, grow: false).should be_true
      shared_memory.mapped_region_count.should eq(1)
    end

    context "at the boundary: the last region the file holds whole, and region 0 of an empty file when asked to grow" do
      it "maps the second of two whole regions" do
        region_size = Grant::SQLiteEngine::SharedMemory::REGION_SIZE
        file = Grant::SQLiteEngine::MemoryFileSystem.new.open("wal-index")
        file.write_at(2_i64 * region_size - 1, Bytes[0])
        shared_memory = Grant::SQLiteEngine::FileSharedMemory.new(file, survivor: true)
        shared_memory.map_region(1, grow: false).should be_true
        shared_memory.mapped_region_count.should eq(2)
      end

      it "grows an empty file to one region for region 0" do
        file = Grant::SQLiteEngine::MemoryFileSystem.new.open("wal-index")
        shared_memory = Grant::SQLiteEngine::FileSharedMemory.new(file, survivor: true)
        shared_memory.map_region(0, grow: true).should be_true
        file.size.should eq(Grant::SQLiteEngine::SharedMemory::REGION_SIZE)
      end
    end

    context "just past the boundary: one region past the end of the file" do
      it "refuses it, leaving the file and the mapped regions as they were, unless asked to grow" do
        region_size = Grant::SQLiteEngine::SharedMemory::REGION_SIZE
        file = Grant::SQLiteEngine::MemoryFileSystem.new.open("wal-index")
        file.write_at(region_size.to_i64 - 1, Bytes[0])
        shared_memory = Grant::SQLiteEngine::FileSharedMemory.new(file, survivor: true)
        shared_memory.map_region(0, grow: false).should be_true
        shared_memory.map_region(1, grow: false).should be_false
        file.size.should eq(region_size)
        shared_memory.mapped_region_count.should eq(1)
        shared_memory.map_region(1, grow: true).should be_true
        file.size.should eq(2 * region_size)
        shared_memory.mapped_region_count.should eq(2)
      end
    end
  end
end
