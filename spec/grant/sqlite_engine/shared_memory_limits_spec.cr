require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"

# The wal-index has SLOT_COUNT (8) lock slots, 0 to 7 (WRITE, CKPT,
# RECOVER, READ0 to READ4); a lock call names a run of them inside that
# range or is refused before any lock is taken.

# Yields the native wal-index of a new file, then a file-backed one.
private def each_shared_memory(& : Grant::SQLiteEngine::SharedMemory ->) : Nil
  directory = File.tempname("shared_memory_limits")
  Dir.mkdir_p(directory)
  native = Grant::SQLiteEngine::FileSystem.native.open_shared_memory(File.join(directory, "limits.db-shm"))
  begin
    yield native
  ensure
    native.close(delete: true)
    FileUtils.rm_rf(directory)
  end
  yield Grant::SQLiteEngine::FileSharedMemory.new(Grant::SQLiteEngine::MemoryFileSystem.new.open("limits.db-shm"))
end

# Yields two connections' native wal-indexes of one new file, so one can
# see the locks the other holds.
private def with_two_native_connections(& : Grant::SQLiteEngine::SharedMemory, Grant::SQLiteEngine::SharedMemory ->) : Nil
  directory = File.tempname("shared_memory_limits")
  Dir.mkdir_p(directory)
  path = File.join(directory, "limits.db-shm")
  first = Grant::SQLiteEngine::FileSystem.native.open_shared_memory(path)
  second = Grant::SQLiteEngine::FileSystem.native.open_shared_memory(path)
  begin
    yield first, second
  ensure
    second.close(delete: false)
    first.close(delete: true)
    FileUtils.rm_rf(directory)
  end
end

# The lock methods declare `slot : Int32` and `count : Int32`, so the specs
# pass Int32 values, including the negative ones and the type's extremes.
describe Grant::SQLiteEngine::SharedMemory do
  describe "#lock_shared" do
    it "takes a typical reader slot, 3, and releases it" do
      each_shared_memory do |shared_memory|
        shared_memory.lock_shared(3).should be_true
        shared_memory.unlock(3)
        shared_memory.lock_exclusive(3).should be_true
        shared_memory.unlock(3)
      end
    end

    context "at the boundary: slots 0 and 7" do
      it "takes each" do
        each_shared_memory do |shared_memory|
          shared_memory.lock_shared(0).should be_true
          shared_memory.lock_shared(7).should be_true
          shared_memory.unlock(0, 8)
        end
      end
    end

    context "just past the boundary: slots -1 and 8, and Int32::MIN and Int32::MAX" do
      it "raises ArgumentError for each and takes no slot" do
        each_shared_memory do |shared_memory|
          {-1, 8, Int32::MIN, Int32::MAX}.each do |slot|
            expect_raises(ArgumentError, /lock slots #{slot}\.\.#{slot} are outside 0\.\.7/) { shared_memory.lock_shared(slot) }
          end
          # -1 once counted against slot 7 (#292): every slot is still free.
          shared_memory.lock_exclusive(0, 8).should be_true
          shared_memory.unlock(0, 8)
        end
      end
    end
  end

  describe "#lock_exclusive" do
    it "takes a typical single slot, the write lock (0)" do
      each_shared_memory do |shared_memory|
        shared_memory.lock_exclusive(0).should be_true
        shared_memory.unlock(0)
      end
    end

    context "at the boundary: the run of all 8 slots, and the single slot 7" do
      it "takes each" do
        each_shared_memory do |shared_memory|
          shared_memory.lock_exclusive(0, 8).should be_true
          shared_memory.unlock(0, 8)
          shared_memory.lock_exclusive(7).should be_true
          shared_memory.unlock(7)
        end
      end
    end

    context "just past the boundary: a run that starts at -1, ends at 8, is empty or negative, or reaches Int32's extremes" do
      it "raises ArgumentError for each and leaves the lock already held, and every slot it named, as they were" do
        with_two_native_connections do |first, second|
          first.lock_shared(3).should be_true
          {
            {-1, 2, "-1..0"}, {7, 2, "7..8"}, {0, 9, "0..8"}, {3, 0, "3..2"}, {3, -1, "3..1"},
            {Int32::MIN, 1, "-2147483648..-2147483648"}, {Int32::MAX, 1, "2147483647..2147483647"},
            {1, Int32::MAX, "1..2147483647"}, {Int32::MAX, Int32::MAX, "2147483647..4294967293"},
          }.each do |slot, count, run|
            expect_raises(ArgumentError, /lock slots #{Regex.escape(run)} are outside 0\.\.7/) { first.lock_exclusive(slot, count) }
          end
          # The first connection still shares slot 3, and holds no other slot.
          second.lock_exclusive(3).should be_false
          second.lock_exclusive(0, 3).should be_true
          second.lock_exclusive(4, 4).should be_true
          second.unlock(0, 8)
          first.unlock(3)
        end
      end
    end
  end

  describe "#unlock" do
    it "releases a typical shared lock on slot 3" do
      each_shared_memory do |shared_memory|
        shared_memory.lock_shared(3).should be_true
        shared_memory.unlock(3)
        shared_memory.lock_exclusive(3).should be_true
        shared_memory.unlock(3)
      end
    end

    context "at the boundary: the run of all 8 slots, and the single slots 0 and 7" do
      it "releases each" do
        each_shared_memory do |shared_memory|
          shared_memory.lock_shared(3).should be_true
          shared_memory.unlock(0, 8)
          {0, 7}.each do |slot|
            shared_memory.lock_exclusive(slot).should be_true
            shared_memory.unlock(slot)
          end
          shared_memory.lock_exclusive(0, 8).should be_true
          shared_memory.unlock(0, 8)
        end
      end
    end

    context "just past the boundary: slots -1 and 8, an empty or negative count, a run past either end, and Int32's extremes" do
      it "raises ArgumentError for each and keeps the lock already held" do
        with_two_native_connections do |first, second|
          first.lock_exclusive(3).should be_true
          {
            {8, 1, "8..8"}, {-1, 1, "-1..-1"}, {3, 0, "3..2"}, {3, -1, "3..1"}, {-1, 2, "-1..0"}, {7, 2, "7..8"},
            {0, 9, "0..8"}, {Int32::MIN, 1, "-2147483648..-2147483648"}, {Int32::MAX, 1, "2147483647..2147483647"},
          }.each do |slot, count, run|
            expect_raises(ArgumentError, /lock slots #{Regex.escape(run)} are outside 0\.\.7/) { first.unlock(slot, count) }
          end
          # Slot 3 is still the first connection's alone: no refused call released it.
          second.lock_shared(3).should be_false
          first.unlock(3)
          second.lock_shared(3).should be_true
          second.unlock(3)
        end
      end
    end
  end
end
