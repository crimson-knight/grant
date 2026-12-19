require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"

# The limits of the file layer: the buffers one pwritev(2) takes, the
# offsets an in-memory source reads, and the 32 KiB wal-index regions a
# file-backed wal-index maps.

# *count* one-byte buffers, the Nth holding N modulo 251.
private def list_of_numbered_buffers(count : Int32) : Array(Bytes)
  Array(Bytes).new(count) { |index| Bytes[(index % 251).to_u8] }
end

private def written_by_run(count : Int32) : Bytes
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

describe Grant::SQLiteEngine::PositionedIO do
  describe ".write_run_at" do
    it "writes MAX_WRITE_VECTORS buffers in one call and one buffer more in two, each byte where one write per buffer puts it" do
      maximum = Grant::SQLiteEngine::PositionedIO::MAX_WRITE_VECTORS
      {maximum - 1, maximum, maximum + 1}.each do |count|
        written = written_by_run(count)
        written.size.should eq(3 + count)
        written[0, 3].should eq(Bytes.new(3))
        written[3, count].should eq(Bytes.new(count) { |index| (index % 251).to_u8 })
      end
    end
  end
end

describe Grant::SQLiteEngine::MemoryByteSource do
  describe "#read_at" do
    it "reads the last byte at offset size - 1 and nothing at offset size" do
      source = Grant::SQLiteEngine::MemoryByteSource.new(Bytes[1, 2, 3])
      buffer = Bytes.new(4)
      source.read_at(2_i64, buffer).should eq(1)
      buffer[0].should eq(3_u8)
      source.read_at(3_i64, buffer).should eq(0)
    end
  end
end

describe Grant::SQLiteEngine::FileSharedMemory do
  describe "#map_region" do
    it "maps a region the file holds whole and refuses one past it unless asked to grow" do
      region_size = Grant::SQLiteEngine::SharedMemory::REGION_SIZE
      file = Grant::SQLiteEngine::MemoryFileSystem.new.open("wal-index")
      file.write_at(region_size.to_i64 - 1, Bytes[0])
      shared_memory = Grant::SQLiteEngine::FileSharedMemory.new(file, survivor: true)
      shared_memory.map_region(0, grow: false).should be_true
      shared_memory.map_region(1, grow: false).should be_false
      file.size.should eq(region_size)
      shared_memory.map_region(1, grow: true).should be_true
      file.size.should eq(2 * region_size)
      shared_memory.mapped_region_count.should eq(2)
    end
  end
end
