require "../../../src/grant/sqlite_engine"

# The operating system's files, with a block that sees each read, write, sync,
# lock, deletion, cut and new journal before it happens. The block raises to
# stand for storage that refuses the call: a full disk, or a read that fails.
# It sees a close right after it, since a failed close(2) closes the file too.
class WatchedFileSystem < Grant::SQLiteEngine::FileSystem
  enum Call
    Read
    Write
    Sync
    Lock
    Delete
    Truncate
    CreateJournal
    Close
  end

  alias Watcher = Proc(Call, String, Nil)

  @native : Grant::SQLiteEngine::FileSystem = Grant::SQLiteEngine::FileSystem.native
  # Called with each call and the path it is for.
  property watcher : Watcher = Watcher.new { |_call, _path| }

  def open(path : String) : Grant::SQLiteEngine::DatabaseFile
    WatchedFile.new(@native.open(path), path, self)
  end

  def open_write_ahead_log(path : String) : Grant::SQLiteEngine::DatabaseFile
    WatchedFile.new(@native.open_write_ahead_log(path), path, self)
  end

  def create_journal(path : String) : Grant::SQLiteEngine::DatabaseFile
    @watcher.call(Call::CreateJournal, path)
    WatchedFile.new(@native.create_journal(path), path, self)
  end

  def full_path(path : String) : String
    @native.full_path(path)
  end

  def exists?(path : String) : Bool
    @native.exists?(path)
  end

  def delete(path : String) : Nil
    @watcher.call(Call::Delete, path)
    @native.delete(path)
  end

  def open_shared_memory(path : String) : Grant::SQLiteEngine::SharedMemory
    @native.open_shared_memory(path)
  end
end

class WatchedFile < Grant::SQLiteEngine::DatabaseFile
  def initialize(@file : Grant::SQLiteEngine::DatabaseFile, @path : String, @file_system : WatchedFileSystem)
  end

  def size : Int64
    @file.size
  end

  def read_at(offset : Int64, buffer : Bytes) : Int32
    @file_system.watcher.call(WatchedFileSystem::Call::Read, @path)
    @file.read_at(offset, buffer)
  end

  def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
    @file_system.watcher.call(WatchedFileSystem::Call::Write, @path)
    @file.write_at(offset, bytes_to_write)
  end

  def sync : Nil
    @file_system.watcher.call(WatchedFileSystem::Call::Sync, @path)
    @file.sync
  end

  def sync(mode : Grant::SQLiteEngine::SyncMode) : Nil
    @file_system.watcher.call(WatchedFileSystem::Call::Sync, @path)
    @file.sync(mode)
  end

  def truncate(size : Int64) : Nil
    @file_system.watcher.call(WatchedFileSystem::Call::Truncate, @path)
    @file.truncate(size)
  end

  def close : Nil
    @file.close
    @file_system.watcher.call(WatchedFileSystem::Call::Close, @path)
  end

  def lock(level : Grant::SQLiteEngine::LockLevel) : Bool
    @file_system.watcher.call(WatchedFileSystem::Call::Lock, @path)
    @file.lock(level)
  end

  def unlock(level : Grant::SQLiteEngine::LockLevel) : Nil
    @file.unlock(level)
  end

  def lock_level : Grant::SQLiteEngine::LockLevel
    @file.lock_level
  end

  def reserved_elsewhere? : Bool
    @file.reserved_elsewhere?
  end
end
