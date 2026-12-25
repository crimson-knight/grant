require "../../../src/grant/sqlite_engine"
require "spec"
require "file_utils"

# Several connections of one program on several threads (-Dpreview_mt, or a
# parallel Fiber::ExecutionContext) share the regions of one wal-index. One
# connection reads the log's index while another one, on a thread of its own,
# adds a region to it.
private module SharedIndexThreads
  {% if flag?(:win32) %}
    alias Memory = Grant::SQLiteEngine::WindowsSharedMemory
  {% else %}
    alias Memory = Grant::SQLiteEngine::MappedSharedMemory
  {% end %}
  REGION_SIZE = Grant::SQLiteEngine::SharedMemory::REGION_SIZE

  # Where in each region the spec keeps the region's own number.
  MARK_OFFSET = 4096

  def self.with_index_path(& : String ->) : Nil
    folder = File.tempname("grant_shared_index")
    Dir.mkdir(folder)
    yield File.join(folder, "app.db-shm")
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  def self.map_and_mark(memory : Memory, index : Int32) : Nil
    raise "region #{index} was not mapped" unless memory.map_region(index, grow: true)
    memory.write_u32(index * REGION_SIZE + MARK_OFFSET, index.to_u32 + 1)
  end

  def self.mark(memory : Memory, index : Int32) : UInt32
    memory.read_u32(index * REGION_SIZE + MARK_OFFSET)
  end

  # Opens two connections with *from* regions mapped, then maps up to *to*
  # regions on one while a second thread reads the first *from* on the other.
  # Returns how many reads there were, and how many saw another value.
  def self.read_while_growing(path : String, from : Int32, to : Int32) : {Int64, Int64}
    reader, grower = Memory.new(path), Memory.new(path)
    from.times { |index| map_and_mark(grower, index) }
    raise "the reader could not map its regions" unless reader.map_region(from - 1, grow: false)
    reads, wrong = Atomic(Int64).new(0), Atomic(Int64).new(0)
    done = Atomic(Int32).new(0)
    thread = Thread.new do
      while done.get == 0
        from.times { |index| wrong.add(1) if mark(reader, index) != index + 1 }
        reads.add(from)
      end
    end
    while reads.get == 0
      Thread.yield
    end
    from.upto(to - 1) { |index| map_and_mark(grower, index) }
    done.set(1)
    thread.join
    reader.close(delete: false)
    grower.close(delete: true)
    {reads.get, wrong.get}
  end
end

describe "The wal-index of one file, open on several threads" do
  # The shared list of regions starts with room for 3 and doubles: it moves
  # when region 4, 7 and 13 are added.
  {3, 6, 12}.each do |count|
    it "keeps the first #{count} regions readable for one connection while another one adds the next" do
      SharedIndexThreads.with_index_path do |path|
        500.times do
          reads, wrong = SharedIndexThreads.read_while_growing(path, count, count + 1)
          reads.should be > 0
          wrong.should eq(0)
        end
      end
    end
  end

  it "gives a connection the regions another one mapped, once it asks for them" do
    SharedIndexThreads.with_index_path do |path|
      first, second = SharedIndexThreads::Memory.new(path), SharedIndexThreads::Memory.new(path)
      13.times { |index| SharedIndexThreads.map_and_mark(first, index) }
      first.mapped_region_count.should eq(13)
      second.mapped_region_count.should eq(0)
      second.map_region(12, grow: false).should be_true
      second.mapped_region_count.should eq(13)
      (0..12).map { |index| SharedIndexThreads.mark(second, index) }.should eq((1_u32..13_u32).to_a)
      second.map_region(13, grow: false).should be_false
      second.mapped_region_count.should eq(13)
      first.close(delete: false)
      SharedIndexThreads.mark(second, 12).should eq(13)
      second.close(delete: true)
    end
  end
end
