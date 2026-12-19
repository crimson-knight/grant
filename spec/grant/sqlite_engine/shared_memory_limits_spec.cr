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

describe Grant::SQLiteEngine::SharedMemory do
  describe "#lock_shared" do
    it "takes slots 0 and 7 and refuses -1 and 8 with ArgumentError" do
      each_shared_memory do |shared_memory|
        shared_memory.lock_shared(0).should be_true
        shared_memory.lock_shared(7).should be_true
        {-1, 8}.each do |slot|
          expect_raises(ArgumentError, /lock slots #{slot}\.\.#{slot} are outside 0\.\.7/) { shared_memory.lock_shared(slot) }
        end
        shared_memory.unlock(0, 8)
      end
    end
  end

  describe "#lock_exclusive" do
    it "takes the run of all 8 slots and refuses a run that starts at -1, ends at 8 or is empty" do
      each_shared_memory do |shared_memory|
        shared_memory.lock_exclusive(0, 8).should be_true
        shared_memory.unlock(0, 8)
        shared_memory.lock_exclusive(7).should be_true
        shared_memory.unlock(7)
        expect_raises(ArgumentError, /lock slots -1\.\.0 are outside 0\.\.7/) { shared_memory.lock_exclusive(-1, 2) }
        expect_raises(ArgumentError, /lock slots 7\.\.8 are outside 0\.\.7/) { shared_memory.lock_exclusive(7, 2) }
        expect_raises(ArgumentError, /lock slots 0\.\.8 are outside 0\.\.7/) { shared_memory.lock_exclusive(0, 9) }
        expect_raises(ArgumentError, /lock slots 3\.\.2 are outside 0\.\.7/) { shared_memory.lock_exclusive(3, 0) }
        # Nothing the refused calls named is left held.
        shared_memory.lock_exclusive(0, 8).should be_true
        shared_memory.unlock(0, 8)
      end
    end
  end

  describe "#unlock" do
    it "takes the run of all 8 slots and refuses a slot past either end" do
      each_shared_memory do |shared_memory|
        shared_memory.lock_shared(3).should be_true
        shared_memory.unlock(0, 8)
        expect_raises(ArgumentError, /lock slots 8\.\.8 are outside 0\.\.7/) { shared_memory.unlock(8) }
        expect_raises(ArgumentError, /lock slots -1\.\.-1 are outside 0\.\.7/) { shared_memory.unlock(-1) }
        shared_memory.lock_exclusive(3).should be_true
        shared_memory.unlock(3)
      end
    end
  end
end
