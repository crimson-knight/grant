module Grant::SQLiteEngine
  # The lock a connection holds on a database file (lockingv3.html §3).
  enum LockLevel
    None
    Shared
    Reserved
    Pending
    Exclusive
  end

  # How hard a sync pushes a file to the disk (SQLITE_SYNC_NORMAL and
  # SQLITE_SYNC_FULL of os_unix.c): `Normal` is fdatasync on Linux and fsync
  # elsewhere; `Full` is macOS's `fcntl(F_FULLFSYNC)`, which also empties the
  # drive's write cache, and is the `Normal` sync on the other systems.
  enum SyncMode
    Normal
    Full
  end

  # A database or journal file the writer reads, writes and syncs. The
  # crash simulator implements it in memory to record every write and sync.
  abstract class DatabaseFile < ByteSource
    # Writes *bytes_to_write* at *offset*, growing the file when needed.
    abstract def write_at(offset : Int64, bytes_to_write : Bytes) : Nil

    # Writes *list_of_buffers* one after another from *offset*: the same
    # bytes as one `write_at` per buffer, which is what this default does.
    # A file may send them in fewer calls (see `PosixFile`).
    def write_run_at(offset : Int64, list_of_buffers : Indexable(Bytes)) : Nil
      list_of_buffers.each do |buffer|
        write_at(offset, buffer)
        offset += buffer.size
      end
    end

    # Makes every earlier write durable (fsync).
    abstract def sync : Nil

    # Makes every earlier write durable the way *mode* asks. A file that
    # has only one kind of sync uses it for both modes.
    def sync(mode : SyncMode) : Nil
      sync
    end

    abstract def truncate(size : Int64) : Nil

    # Moves this connection's lock up to *level*. Returns false, holding the
    # lock it had, when another process holds a conflicting lock.
    abstract def lock(level : LockLevel) : Bool

    # Moves this connection's lock down to *level* (None or Shared).
    abstract def unlock(level : LockLevel) : Nil

    # The lock this connection holds.
    abstract def lock_level : LockLevel

    # True when another process holds the RESERVED lock (pagerHasHotJournal).
    abstract def reserved_elsewhere? : Bool

    # SQLITE_FCNTL_HAS_MOVED: whether *path*, the one this file was opened
    # by, names another file now, or none. False where a file system cannot
    # tell: in memory, one an app provides, and Windows, whose C code
    # (os_win.c) does not answer the question either.
    def moved_from?(path : String) : Bool
      false
    end
  end

  # Opens, tests and deletes the files of one database: the database and
  # its rollback journal.
  abstract class FileSystem
    # The operating system's own files with the locks C SQLite takes there:
    # `WindowsFileSystem` (os_win.c) on Windows, `PosixFileSystem`
    # (os_unix.c) everywhere else.
    def self.native : FileSystem
      {% if flag?(:win32) %}
        WindowsFileSystem.new
      {% else %}
        PosixFileSystem.new
      {% end %}
    end

    abstract def open(path : String) : DatabaseFile

    # Opens the main database. Native macOS files can need a stable inode
    # before their first page is written. Sidecars keep their exact bytes.
    def open_database(path : String) : DatabaseFile
      open(path)
    end

    # The one name every connection gives the database *path*
    # (sqlite3_vfs.xFullPathname): its journal, log and wal-index lie beside
    # that name. A file system the engine provides knows each file by one
    # name only.
    def full_path(path : String) : String
      path
    end

    # Opens the rollback journal *path* for a commit to write, empty: created
    # when it does not exist, cut to nothing when it does.
    def create_journal(path : String) : DatabaseFile
      journal = open(path)
      journal.truncate(0)
      journal
    end

    # Opens (creating) the write-ahead log *path* for one connection. File
    # systems the engine provides keep it as an ordinary file of theirs.
    def open_write_ahead_log(path : String) : DatabaseFile
      open(path)
    end

    # Whether *path* is there with something in it: as in C, an empty file
    # counts as none, so that both agree on whether a log lies beside a
    # database (unixAccess and winAccess with SQLITE_ACCESS_EXISTS).
    abstract def exists?(path : String) : Bool
    abstract def delete(path : String) : Nil

    def self.holds_something?(path : String) : Bool
      found = File.info?(path)
      !found.nil? && (!found.file? || found.size > 0)
    end

    # Opens (creating) the wal-index file *path* for one connection. File
    # systems the engine provides keep it as an ordinary file of theirs.
    def open_shared_memory(path : String) : SharedMemory
      FileSharedMemory.new(open(path))
    end
  end

  # The operating system's files, with the POSIX advisory locks C SQLite
  # takes (os_unix.c), so a `sqlite3` process and the engine never write one
  # file at the same time. Windows uses `WindowsFileSystem` instead
  # (`FileSystem.native` picks the one for the platform).
  class PosixFileSystem < FileSystem
    {% if flag?(:darwin) %}
      def open_database(path : String) : DatabaseFile
        PosixFile.new(path, database: true)
      end
    {% end %}

    def open(path : String) : DatabaseFile
      {% if flag?(:win32) %}
        raise UnsupportedPlatform.new("PosixFileSystem", "Windows", "WindowsFileSystem")
      {% else %}
        PosixFile.new(path)
      {% end %}
    end

    # C's unixOpen of a `-wal` file (SQLITE_OPEN_WAL with SQLITE_OPEN_CREATE,
    # sqlite3WalOpen): the first sync of the file this returns also syncs the
    # folder that holds it, whether the open created the file or found it.
    def open_write_ahead_log(path : String) : DatabaseFile
      {% if flag?(:win32) %}
        raise UnsupportedPlatform.new("PosixFileSystem", "Windows", "WindowsFileSystem")
      {% else %}
        PosixFile.new(path, folder_sync_due: true)
      {% end %}
    end

    # Steps on the way to a database not made yet, each past one link. The
    # system refuses a longer chain or a circle itself (ELOOP, 32 links on
    # macOS and 40 on Linux), as it does for the open of any file.
    LINK_LIMIT = 200_u8

    # unixFullPathname: the absolute path with every link followed, so that a
    # program that opens the database through a link and one that opens the
    # file itself use the same journal and log. Raises when an older version
    # left either of them beside the link.
    def full_path(path : String) : String
      full = follow_links(path)
      refuse_files_left_beside(path, full)
      full
    end

    # A database not made yet has no real path; its folder has one, and its
    # name may be a link to where the database will be.
    private def follow_links(path : String) : String
      LINK_LIMIT.times do
        return File.realpath(path)
      rescue File::NotFoundError
        directory = File.dirname(path)
        return path unless Dir.exists?(directory)
        directory = File.realpath(directory)
        path = File.join(directory, File.basename(path))
        return path unless File.symlink?(path)
        target = File.readlink(path)
        path = target.starts_with?('/') ? target : File.join(directory, target)
      end
      raise File::Error.new("Too many links", file: path)
    end

    # Grant 0.32.2 and older kept the journal and the log beside the name the
    # app gave, also when that is a link to the file. After a crash they can
    # hold saved rows no other connection has seen, or the pages that undo
    # half a transaction. Which of them is newer than the database cannot be
    # told from the files, so a person decides.
    private def refuse_files_left_beside(path : String, full : String) : Nil
      return if path == full || !File.symlink?(path)
      {WriteAheadLog.path_for(path), RollbackJournal.path_for(path)}.each do |left|
        next unless FileSystem.holds_something?(left)
        suffix = left[path.size..]
        next if File.exists?("#{full}#{suffix}") && File.same?(left, "#{full}#{suffix}")
        raise Error.new("unable to open database file: #{path} is a link to #{full}, and #{left} beside the link " \
                        "may hold rows that an older version of Grant saved there. To keep them: stop every program that uses " \
                        "the database; copy #{full} and #{left} into a new folder, named copy.db and copy.db#{suffix}; open copy.db " \
                        "and bring the rows the database lacks over from it; then move #{left} away")
      end
    end

    # C's unixOpen of a journal: one open(2) with C's flags, creating the
    # file, and no lock. A stale journal left behind is cut to nothing.
    def create_journal(path : String) : DatabaseFile
      {% if flag?(:win32) %}
        raise UnsupportedPlatform.new("PosixFileSystem", "Windows", "WindowsFileSystem")
      {% else %}
        PosixJournalFile.new(path)
      {% end %}
    end

    def exists?(path : String) : Bool
      FileSystem.holds_something?(path)
    end

    def delete(path : String) : Nil
      File.delete?(path)
    end

    def open_shared_memory(path : String) : SharedMemory
      {% if flag?(:win32) %}
        raise UnsupportedPlatform.new("PosixFileSystem", "Windows", "WindowsFileSystem")
      {% else %}
        MappedSharedMemory.new(path)
      {% end %}
    end
  end

  {% unless flag?(:win32) %}
  # Preserve dev_t and ino_t exactly, including the sign bit of Darwin's dev_t.
  alias FileIdentity = {LibC::DevT, LibC::InoT}

  {% if flag?(:darwin) %}
    # Darwin sys/mount.h, __DARWIN_STRUCT_STATFS64. The type name sits
    # between the volume statistics and the two MAXPATHLEN mount names.
    lib LibVolume
      struct StatFS
        block_size : UInt32
        io_size : Int32
        counts : UInt64[5]
        fsid : Int32[2]
        owner : UInt32
        type : UInt32
        flags : UInt32
        subtype : UInt32
        type_name : UInt8[16]
        mount_point : UInt8[1024]
        mounted_from : UInt8[1024]
        flags_ext : UInt32
        reserved : UInt32[7]
      end

      fun fstatfs64(fd : Int32, info : StatFS*) : Int32
    end
  {% end %}

  # fcntl(2) byte-range locks, bound from the C library Crystal already
  # links. The `flock` layout and command numbers differ between macOS and
  # Linux.
  lib LibFileLock
    {% if flag?(:darwin) %}
      struct Flock
        l_start : Int64
        l_len : Int64
        l_pid : Int32
        l_type : Int16
        l_whence : Int16
      end

      F_GETLK = 7
      F_SETLK = 8
      F_RDLCK = 1
      F_UNLCK = 2
      F_WRLCK = 3
    {% else %}
      struct Flock
        l_type : Int16
        l_whence : Int16
        l_start : Int64
        l_len : Int64
        l_pid : Int32
      end

      F_GETLK = 5
      F_SETLK = 6
      F_RDLCK = 0
      F_WRLCK = 1
      F_UNLCK = 2
    {% end %}

    {% if flag?(:darwin) %}
      F_FULLFSYNC = 51
    {% end %}

    fun fcntl(fd : Int32, command : Int32, ...) : Int32
  end

  # pwrite(2), which the standard library's LibC leaves out (it binds pread).
  lib LibPositionedWrite
    # struct iovec
    struct WriteVector
      base : Void*
      length : LibC::SizeT
    end

    fun pwrite(fd : Int32, buffer : Void*, count : LibC::SizeT, offset : LibC::OffT) : LibC::SSizeT
    fun pwritev(fd : Int32, vectors : WriteVector*, count : Int32, offset : LibC::OffT) : LibC::SSizeT
  end

  # Reads and writes at an offset of a descriptor with pread(2) and
  # pwrite(2), as os_unix.c's seekAndRead and seekAndWrite do: one call per
  # transfer, with no lseek(2) first.
  module PositionedIO
    # Reads into *buffer* from *offset* until it is full or the file ends;
    # returns the bytes read.
    def self.read_at(descriptor : Int32, offset : Int64, buffer : Bytes, path : String) : Int32
      total = 0
      while total < buffer.size
        count = LibC.pread(descriptor, (buffer + total).to_unsafe.as(Void*), buffer.size - total, offset + total)
        if count < 0
          next if Errno.value == Errno::EINTR
          raise IO::Error.from_errno("Error reading #{path}")
        end
        break if count == 0
        total += count
      end
      total
    end

    # Writes all of *bytes_to_write* at *offset*.
    def self.write_at(descriptor : Int32, offset : Int64, bytes_to_write : Bytes, path : String) : Nil
      written = 0
      while written < bytes_to_write.size
        count = LibPositionedWrite.pwrite(descriptor, (bytes_to_write + written).to_unsafe.as(Void*),
          bytes_to_write.size - written, offset + written)
        if count < 0
          next if Errno.value == Errno::EINTR
          raise IO::Error.from_errno("Error writing #{path}")
        end
        written += count
      end
    end

    # The most buffers one pwritev(2) takes (IOV_MAX on Linux and macOS).
    MAX_WRITE_VECTORS = 1024

    # Writes *list_of_buffers* back to back from *offset* with pwritev(2),
    # up to `MAX_WRITE_VECTORS` buffers a call: the bytes of one pwrite(2)
    # per buffer in one call per run. A short write finishes with
    # `write_at` from the first byte not written.
    def self.write_run_at(descriptor : Int32, offset : Int64, list_of_buffers : Indexable(Bytes), path : String) : Nil
      vectors = uninitialized LibPositionedWrite::WriteVector[MAX_WRITE_VECTORS]
      first = 0
      while first < list_of_buffers.size
        count = Math.min(MAX_WRITE_VECTORS, list_of_buffers.size - first)
        expected = 0_i64
        count.times do |index|
          buffer = list_of_buffers.unsafe_fetch(first + index)
          vectors[index] = LibPositionedWrite::WriteVector.new(base: buffer.to_unsafe.as(Void*), length: buffer.size)
          expected += buffer.size
        end
        written = LibPositionedWrite.pwritev(descriptor, vectors.to_unsafe, count, offset)
        if written < 0
          next if Errno.value == Errno::EINTR
          raise IO::Error.from_errno("Error writing #{path}")
        end
        if written < expected
          finish_short_write(descriptor, offset, list_of_buffers, first, count, written.to_i64, path)
        end
        offset += expected
        first += count
      end
    end

    private def self.finish_short_write(descriptor : Int32, offset : Int64, list_of_buffers : Indexable(Bytes), first : Int32, count : Int32, written : Int64, path : String) : Nil
      position = offset
      count.times do |index|
        buffer = list_of_buffers.unsafe_fetch(first + index)
        done = (written - (position - offset)).clamp(0_i64, buffer.size.to_i64)
        write_at(descriptor, position + done, buffer + done, path) if done < buffer.size
        position += buffer.size
      end
    end

    # unixSync on *descriptor*: `fcntl(F_FULLFSYNC)` for a `Full` sync on
    # macOS, falling back when the file system refuses it; fdatasync on
    # Linux; fsync elsewhere.
    def self.sync(descriptor : Int32, mode : SyncMode, path : String) : Nil
      return if mode.full? && PosixFile.full_fsync?(descriptor)
      result = PosixFile.sync_flushes_metadata? ? LibC.fsync(descriptor) : LibC.fdatasync(descriptor)
      raise IO::Error.from_errno("Error syncing #{path}") if result != 0
    end
  end

  # The sync of the folder that holds a new journal's or log's name, which
  # os_unix.c makes at the first sync of a file opened with UNIXFILE_DIRSYNC.
  # It ignores every error, as C does: a folder that cannot be opened or
  # synced is passed over.
  module FolderSync
    # Syncs the folder that holds *path*.
    def self.sync_folder_of(path : String) : Nil
      descriptor = open(File.dirname(path))
      return if descriptor < 0
      sync(descriptor)
      LibC.close(descriptor)
    end

    # openDirectory: a descriptor of *folder*, or -1.
    def self.open(folder : String) : Int32
      LibC.open(folder, LibC::O_RDONLY | LibC::O_CLOEXEC)
    end

    # A folder's sync is a plain one (full_fsync of the directory asks no
    # F_FULLFSYNC): fdatasync on Linux, fsync elsewhere.
    def self.sync(descriptor : Int32) : Int32
      PosixFile.sync_flushes_metadata? ? LibC.fsync(descriptor) : LibC.fdatasync(descriptor)
    end
  end

  # Descriptors opened with open(2) alone, as os_unix.c's robust_open does.
  # A number has no finalizer: the garbage collector never closes one, and
  # so never drops the POSIX locks the process holds on its file.
  module PosixDescriptor
    {% if flag?(:darwin) %}
      # :nodoc:
      def self.fat?(descriptor : Int32) : Bool
        raise IO::Error.from_errno("Error identifying the volume") if LibVolume.fstatfs64(descriptor, out volume) != 0
        kind = volume.type_name
        LibC.memcmp(kind.to_unsafe, "msdos".to_unsafe, 6) == 0 || LibC.memcmp(kind.to_unsafe, "exfat".to_unsafe, 6) == 0
      end
    {% end %}

    # One open(2), read-write, that creates the file (0644, masked by the
    # umask) when it does not exist and leaves the bytes of one that does.
    # Asking first whether the file exists would leave a moment in which
    # another connection makes it and commits. Raises the errno's own
    # `File::Error` (`File::AccessDeniedError` for a folder that takes no
    # new file), as `File.open` does, which the driver turns into C's
    # result code.
    def self.open(path : String, extra_flags : Int32 = 0) : Int32
      loop do
        descriptor = LibC.open(path, LibC::O_RDWR | LibC::O_CREAT | LibC::O_CLOEXEC | extra_flags, 0o644)
        return descriptor if descriptor >= 0
        raise File::Error.from_errno("Error opening file", file: path) unless Errno.value == Errno::EINTR
      end
    end

    # The path that names the file *path* for every connection of this
    # process. A file not made yet has no real path of its own; its folder
    # has one.
    def self.real_path_of(path : String) : String
      File.realpath(path)
    rescue File::NotFoundError
      File.join(File.realpath(File.dirname(path)), File.basename(path))
    end

    # Matches a live descriptor to a name by the same key as ProcessLockTable.
    # A closed descriptor or a missing name has no identity.
    def self.same_file?(held : FileIdentity?, named : FileIdentity?) : Bool
      !held.nil? && held == named
    end

    # Whether *descriptor* is still the file at *path*, by device and inode.
    def self.open_on?(descriptor : Int32, path : String) : Bool
      held = if LibC.fstat(descriptor, out opened) == 0
               {opened.st_dev, opened.st_ino}
             end
      named = if held && LibC.stat(path, out there) == 0
                {there.st_dev, there.st_ino}
              end
      same_file?(held, named)
    end

    def self.size(descriptor : Int32, path : String) : Int64
      raise IO::Error.from_errno("Error reading the size of #{path}") if LibC.fstat(descriptor, out status) != 0
      status.st_size.to_i64
    end

    def self.truncate(descriptor : Int32, size : Int64, path : String) : Nil
      raise IO::Error.from_errno("Error truncating #{path}") if LibC.ftruncate(descriptor, size) != 0
    end
  end

  # A file opened read-write (created when it does not exist, see
  # `PosixDescriptor.open`), locked the way os_unix.c locks it: the PENDING byte at
  # 2^30, the RESERVED byte after it and the 510-byte SHARED range after that.
  class PosixFile < DatabaseFile
    PENDING_BYTE  = Pager::PENDING_BYTE_OFFSET
    RESERVED_BYTE = PENDING_BYTE + 1
    SHARED_FIRST  = PENDING_BYTE + 2
    SHARED_SIZE   = 510_i64

    getter lock_level : LockLevel = LockLevel::None

    # Connections of this process that opened the same file share one set
    # of POSIX locks (fcntl locks belong to the process, so two descriptors
    # never block each other); the table orders them as C's unixInodeInfo
    # does.
    @shared_locks : ProcessLockTable::FileLocks
    # :nodoc:
    getter identity : FileIdentity

    @descriptor : Int32

    @has_empty_marker = false

    # *folder_sync_due*: the first sync also syncs the folder that holds the
    # file (C's UNIXFILE_DIRSYNC), as for a write-ahead log. *database*: the
    # file is a main database, which needs a stable inode before its first page.
    def initialize(@path : String, @folder_sync_due : Bool = false, *, database : Bool = false)
      waiting = ProcessLockTable.for(@path)
      @descriptor = (waiting && waiting.take_unused(@path)) || PosixDescriptor.open(@path)
      status = begin
        identify(@descriptor, @path, database)
      rescue error
        LibC.close(@descriptor)
        raise error
      end
      @identity = {status.st_dev, status.st_ino}
      @shared_locks = ProcessLockTable.acquire(@identity)
    end

    private def identify(descriptor : Int32, path : String, database : Bool) : LibC::Stat
      raise IO::Error.from_errno("Error identifying #{path}") if LibC.fstat(descriptor, out status) != 0
      {% if flag?(:darwin) %}
        if database && status.st_size <= 1 && PosixDescriptor.fat?(descriptor)
          @has_empty_marker = true
          if status.st_size == 0
            stabilize_inode(descriptor, path)
            raise IO::Error.from_errno("Error identifying #{path}") if LibC.fstat(descriptor, pointerof(status)) != 0
          end
        end
      {% end %}
      status
    end

    {% if flag?(:darwin) %}
      # findInodeInfo, ticket 3260. Allocation can change the inode. Use the
      # first byte of SQLite's header in case another writer just filled it.
      private def stabilize_inode(descriptor : Int32, path : String) : Nil
        loop do
          written = LibPositionedWrite.pwrite(descriptor, "S".to_unsafe, 1, 0)
          break if written == 1
          next if written < 0 && Errno.value == Errno::EINTR
          raise IO::Error.new("Short write initializing #{path}") if written == 0
          raise IO::Error.from_errno("Error initializing #{path}")
        end
        raise IO::Error.from_errno("Error syncing #{path}") if LibC.fsync(descriptor) != 0
      end
    {% end %}

    def size : Int64
      bytes = PosixDescriptor.size(@descriptor, @path)
      @has_empty_marker && bytes == 1 ? 0_i64 : bytes
    end

    def read_at(offset : Int64, buffer : Bytes) : Int32
      PositionedIO.read_at(@descriptor, offset, buffer, @path)
    end

    # fileHasMoved (os_unix.c), by device and inode where C compares the
    # inode alone.
    def moved_from?(path : String) : Bool
      !PosixDescriptor.open_on?(@descriptor, path)
    end

    def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
      PositionedIO.write_at(@descriptor, offset, bytes_to_write, @path)
    end

    def write_run_at(offset : Int64, list_of_buffers : Indexable(Bytes)) : Nil
      PositionedIO.write_run_at(@descriptor, offset, list_of_buffers, @path)
    end

    def sync : Nil
      sync(SyncMode::Normal)
    end

    # unixSync and full_fsync: a `Full` sync on macOS asks the drive itself
    # to write its cache (F_FULLFSYNC), and falls back to fsync on a file
    # system that refuses the request. Every other sync is fdatasync on
    # Linux, as C SQLite's build there does (HAVE_FDATASYNC): it flushes the
    # data and the metadata needed to read it back (the file size), and
    # leaves out the timestamps. Elsewhere it is fsync. When the folder's
    # sync is due, the first sync that succeeds makes it (see `FolderSync`).
    def sync(mode : SyncMode) : Nil
      PositionedIO.sync(@descriptor, mode, @path)
      return unless @folder_sync_due
      @folder_sync_due = false
      FolderSync.sync_folder_of(@path)
    end

    # True where a sync is fsync (every metadata field); false on Linux,
    # where it is fdatasync.
    def self.sync_flushes_metadata? : Bool
      {% if flag?(:linux) %}
        false
      {% else %}
        true
      {% end %}
    end

    # Runs `fcntl(F_FULLFSYNC)` on *descriptor* and tells whether it
    # succeeded; false on a system without it.
    def self.full_fsync?(descriptor : Int32) : Bool
      {% if flag?(:darwin) %}
        LibFileLock.fcntl(descriptor, LibFileLock::F_FULLFSYNC, 0) == 0
      {% else %}
        false
      {% end %}
    end

    def truncate(size : Int64) : Nil
      PosixDescriptor.truncate(@descriptor, size, @path)
    end

    # Closing a descriptor drops every POSIX lock the process holds on the
    # file, so while other connections of this process still have it open
    # the descriptor is kept (as os_unix.c's unused list does), for the next
    # connection to take or closed with the last one.
    def close : Nil
      unlock(LockLevel::None)
      return if @descriptor < 0
      ProcessLockTable.release(@identity) { @shared_locks.release(self, @descriptor) }
      @descriptor = -1
    end

    def lock(level : LockLevel) : Bool
      return true if level <= @lock_level
      @shared_locks.synchronize do
        return false if level.exclusive? && @lock_level.reserved? && !hold_pending_lock
        return false if @shared_locks.refuses?(self, level)
        held = @shared_locks.process_level
        return false if level > held && !process_lock(level, held)
        @lock_level = level
        @shared_locks.set(self, level)
        true
      end
    end

    def unlock(level : LockLevel) : Nil
      return if level >= @lock_level
      @shared_locks.synchronize do
        before = @shared_locks.process_level
        @lock_level = level
        @shared_locks.set(self, level)
        after = @shared_locks.process_level
        process_unlock(after) if after < before
      end
    end

    # unixLock on the way from RESERVED to EXCLUSIVE: takes the PENDING byte
    # and keeps it when readers refuse the rest, so those readers finish and
    # no new one starts, in this process or in another. Returns false, with
    # RESERVED kept, while a new reader of another process holds the byte for
    # the moment its own lock takes.
    private def hold_pending_lock : Bool
      return false unless set_lock(LibFileLock::F_WRLCK, PENDING_BYTE, 1)
      @lock_level = LockLevel::Pending
      @shared_locks.set(self, LockLevel::Pending)
      true
    end

    # Moves the process's POSIX locks from *held* up to *level*.
    private def process_lock(level : LockLevel, held : LockLevel) : Bool
      # unixLock upgrades SHARED in one operation. RESERVED would tell
      # another opener that a live writer owns the hot journal (#581).
      if held.shared? && level.exclusive?
        return set_lock(LibFileLock::F_WRLCK, SHARED_FIRST, SHARED_SIZE)
      end
      if held < LockLevel::Shared
        return false unless set_lock(LibFileLock::F_RDLCK, PENDING_BYTE, 1)
        acquired = set_lock(LibFileLock::F_RDLCK, SHARED_FIRST, SHARED_SIZE)
        set_lock(LibFileLock::F_UNLCK, PENDING_BYTE, 1)
        return false unless acquired
        return true if level.shared?
      end
      if level >= LockLevel::Reserved && held < LockLevel::Reserved
        unless set_lock(LibFileLock::F_WRLCK, RESERVED_BYTE, 1)
          process_unlock(held)
          return false
        end
        return true if level.reserved?
      end
      if held < LockLevel::Pending
        unless set_lock(LibFileLock::F_WRLCK, PENDING_BYTE, 1)
          return false
        end
      end
      return true if level.pending?
      set_lock(LibFileLock::F_WRLCK, SHARED_FIRST, SHARED_SIZE)
    end

    # Moves the process's POSIX locks down to *level* (None, Shared or
    # Reserved).
    private def process_unlock(level : LockLevel) : Nil
      if level >= LockLevel::Shared
        set_lock(LibFileLock::F_RDLCK, SHARED_FIRST, SHARED_SIZE)
        # The PENDING byte and, below RESERVED, the RESERVED byte after it
        # in one call, as posixUnlock does.
        set_lock(LibFileLock::F_UNLCK, PENDING_BYTE, level < LockLevel::Reserved ? 2_i64 : 1_i64)
      else
        set_lock(LibFileLock::F_UNLCK, 0_i64, 0_i64)
      end
    end

    def reserved_elsewhere? : Bool
      return false if @lock_level >= LockLevel::Reserved
      return true if @shared_locks.synchronize { @shared_locks.highest_other(self) >= LockLevel::Reserved }
      request = LibFileLock::Flock.new
      request.l_type = LibFileLock::F_WRLCK.to_i16
      request.l_whence = IO::Seek::Set.value.to_i16
      request.l_start = RESERVED_BYTE
      request.l_len = 1_i64
      return false if LibFileLock.fcntl(@descriptor, LibFileLock::F_GETLK, pointerof(request)) != 0
      request.l_type != LibFileLock::F_UNLCK
    end

    private def set_lock(type : Int32, start : Int64, length : Int64) : Bool
      request = LibFileLock::Flock.new
      request.l_type = type.to_i16
      request.l_whence = IO::Seek::Set.value.to_i16
      request.l_start = start
      request.l_len = length
      LibFileLock.fcntl(@descriptor, LibFileLock::F_SETLK, pointerof(request)) == 0
    end
  end

  # A rollback journal a commit writes: opened with C's flags, cut to
  # nothing when a stale one was left behind, positioned reads and writes,
  # and no locks (C locks only the database file). Its first sync also syncs
  # the folder that holds it, so the new journal's name is on the disk
  # before the commit counts on it, as os_unix.c does for a journal it
  # creates (UNIXFILE_DIRSYNC).
  class PosixJournalFile < DatabaseFile
    @directory_sync_due = true

    # unixOpen's flags for a journal (O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC).
    # C opens without `O_TRUNC`; a journal the last commit deleted is new,
    # so only a stale one left behind has bytes to cut, and the fstat(2)
    # that finds them is the one C makes after its open (robust_open).
    def initialize(@path : String)
      @descriptor = PosixDescriptor.open(@path, LibC::O_NOFOLLOW)
      begin
        truncate(0) if size > 0
      rescue error
        close
        raise error
      end
    end

    def size : Int64
      PosixDescriptor.size(@descriptor, @path)
    end

    def read_at(offset : Int64, buffer : Bytes) : Int32
      PositionedIO.read_at(@descriptor, offset, buffer, @path)
    end

    def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
      PositionedIO.write_at(@descriptor, offset, bytes_to_write, @path)
    end

    def sync : Nil
      sync(SyncMode::Normal)
    end

    # unixSync: the file, then, the first time, its folder (see `FolderSync`).
    def sync(mode : SyncMode) : Nil
      PositionedIO.sync(@descriptor, mode, @path)
      return unless @directory_sync_due
      @directory_sync_due = false
      FolderSync.sync_folder_of(@path)
    end

    def truncate(size : Int64) : Nil
      PosixDescriptor.truncate(@descriptor, size, @path)
    end

    def close : Nil
      return if @descriptor < 0
      LibC.close(@descriptor)
      @descriptor = -1
    end

    # The journal takes no lock; the database file's lock covers it.
    def lock(level : LockLevel) : Bool
      true
    end

    def unlock(level : LockLevel) : Nil
    end

    def lock_level : LockLevel
      LockLevel::None
    end

    def reserved_elsewhere? : Bool
      false
    end
  end
  {% end %}

  # The lock each connection of this process holds on each database file
  # (by device and inode on POSIX, real path on Windows). Connections
  # exclude each other as connections of different processes do.
  module ProcessLockTable
    class FileLocks
      @levels = {} of UInt64 => LockLevel
      @mutex = Mutex.new(:reentrant)

      def synchronize(& : -> T) : T forall T
        @mutex.synchronize { yield }
      end

      def set(file : DatabaseFile, level : LockLevel) : Nil
        @levels[file.object_id] = level
      end

      @list_of_unused_descriptors = [] of Int32

      # Forgets *file*'s lock and closes *descriptor*, or keeps it open
      # while another connection of the process still uses the file.
      def release(file : DatabaseFile, descriptor : Int32) : Nil
        synchronize do
          @levels.delete(file.object_id)
          if @levels.empty?
            @list_of_unused_descriptors.each { |unused| LibC.close(unused) }
            @list_of_unused_descriptors.clear
            LibC.close(descriptor)
            @list_of_files_to_close.each(&.close)
            @list_of_files_to_close.clear
          else
            @list_of_unused_descriptors << descriptor
          end
        end
      end

      @list_of_files_to_close = [] of File

      # Closes *file*, opened for reading alone, now or with the last
      # connection of the process: closing it would drop the locks of the
      # others.
      def close_with_the_last(file : File) : Nil
        synchronize { @levels.empty? ? file.close : @list_of_files_to_close << file }
      end

      # A file `#close_with_the_last` had to keep, for the next one that only
      # reads the same file. On Windows none is kept.
      def take_waiting_file(path : String) : File?
        {% unless flag?(:win32) %}
          synchronize do
            index = @list_of_files_to_close.index { |file| PosixDescriptor.open_on?(file.fd, path) }
            index ? @list_of_files_to_close.delete_at(index) : nil
          end
        {% end %}
      end

      # A descriptor a closed connection left, for a new one to the same file
      # (findReusableFd): so a program that keeps one connection and opens
      # and closes others holds no more descriptors than connections.
      def take_unused(path : String) : Int32?
        synchronize do
          index = @list_of_unused_descriptors.index { |unused| PosixDescriptor.open_on?(unused, path) }
          index ? @list_of_unused_descriptors.delete_at(index) : nil
        end
      end

      # Forgets *file*'s lock when it closes. On Windows each connection has
      # its own handle, whose locks go with it, so there is no descriptor to
      # keep open.
      def forget(file : DatabaseFile) : Nil
        synchronize { @levels.delete(file.object_id) }
      end

      # True when another connection of this process holds a lock that
      # keeps *file* from moving up to *level* (unixLock's checks against
      # the other connections of one unixInodeInfo).
      def refuses?(file : DatabaseFile, level : LockLevel) : Bool
        others = highest_other(file)
        case level
        when .shared?
          others >= LockLevel::Pending
        when .reserved?
          others >= LockLevel::Reserved
        when .pending?
          others >= LockLevel::Pending
        else
          others >= LockLevel::Shared || any_other_shared?(file)
        end
      end

      def highest_other(file : DatabaseFile) : LockLevel
        highest = LockLevel::None
        @levels.each { |owner, level| highest = level if owner != file.object_id && level > highest }
        highest
      end

      def any_other_shared?(file : DatabaseFile) : Bool
        @levels.any? { |owner, level| owner != file.object_id && level >= LockLevel::Shared }
      end

      def process_level : LockLevel
        @levels.values.max? || LockLevel::None
      end
    end

    @@mutex = Mutex.new

    {% if flag?(:win32) %}
      @@table = {} of String => FileLocks

      def self.for(path : String) : FileLocks
        @@mutex.synchronize { @@table[path] ||= FileLocks.new }
      end
    {% else %}
      # Count open sources as well as connections, including those which have
      # yet to take a lock. A recycled inode must start with a fresh record.
      @@table = {} of FileIdentity => {FileLocks, UInt32}

      # The path is a hint for finding a reusable descriptor. Only fstat on
      # the descriptor actually opened decides which locks the caller owns.
      def self.for(path : String) : FileLocks?
        return unless LibC.stat(path, out status) == 0
        @@mutex.synchronize do
          entry = @@table[{status.st_dev, status.st_ino}]?
          entry[0] if entry
        end
      end

      # :nodoc:
      def self.acquire(identity : FileIdentity) : FileLocks
        @@mutex.synchronize do
          locks, count = @@table[identity]? || {FileLocks.new, 0_u32}
          @@table[identity] = {locks, count + 1}
          locks
        end
      end

      # :nodoc:
      # Serialize the final close with registration. Otherwise an opener
      # could establish new process locks just before close drops them.
      def self.release(identity : FileIdentity, &) : Nil
        @@mutex.synchronize do
          locks, count = @@table[identity]
          if count == 1
            @@table.delete(identity)
          else
            @@table[identity] = {locks, count - 1}
          end
          yield
        end
      end
    {% end %}
  end
end
