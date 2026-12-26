# A helper process of spec/grant/sqlite_engine/pending_lock_differential_spec.cr:
# it prints the locks that other processes hold on a database file, as
# fcntl(2) tells them to this process: "PENDING write, RESERVED write, SHARED
# read", or "none". With "hold" it takes a read lock on the PENDING byte, as a
# reader does while it starts, prints "held" and keeps it until its input
# ends. macOS and Linux only.
#
#   lock_bytes_helper PATH [hold]
require "../../../src/grant/sqlite_engine"

module LockBytesHelper
  alias PosixFile = Grant::SQLiteEngine::PosixFile
  alias LibFileLock = Grant::SQLiteEngine::LibFileLock

  # Each lock's name, first byte and number of bytes (lockingv3.html).
  LIST_OF_RANGES = {
    {"PENDING", PosixFile::PENDING_BYTE, 1_i64},
    {"RESERVED", PosixFile::RESERVED_BYTE, 1_i64},
    {"SHARED", PosixFile::SHARED_FIRST, PosixFile::SHARED_SIZE},
  }

  def self.lock_request(kind : Int32, start : Int64, length : Int64) : LibFileLock::Flock
    request = LibFileLock::Flock.new
    request.l_type = kind.to_i16
    request.l_whence = IO::Seek::Set.value.to_i16
    request.l_start = start
    request.l_len = length
    request
  end

  # The kind of lock another process holds on *length* bytes from *start*.
  def self.kind_of_lock(file : File, start : Int64, length : Int64) : String?
    request = lock_request(LibFileLock::F_WRLCK, start, length)
    raise IO::Error.from_errno("F_GETLK") if LibFileLock.fcntl(file.fd, LibFileLock::F_GETLK, pointerof(request)) != 0
    case request.l_type
    when LibFileLock::F_WRLCK then "write"
    when LibFileLock::F_RDLCK then "read"
    end
  end

  def self.hold_pending_byte(path : String) : Nil
    File.open(path, "r+") do |file|
      request = lock_request(LibFileLock::F_RDLCK, PosixFile::PENDING_BYTE, 1_i64)
      raise IO::Error.from_errno("F_SETLK") if LibFileLock.fcntl(file.fd, LibFileLock::F_SETLK, pointerof(request)) != 0
      puts "held"
      STDOUT.flush
      STDIN.gets
    end
  end

  def self.tell_locks(path : String) : Nil
    File.open(path, "r+") do |file|
      list_of_locks = LIST_OF_RANGES.compact_map do |name, start, length|
        kind = kind_of_lock(file, start, length)
        "#{name} #{kind}" if kind
      end
      puts list_of_locks.empty? ? "none" : list_of_locks.join(", ")
    end
  end
end

ARGV[1]? == "hold" ? LockBytesHelper.hold_pending_byte(ARGV[0]) : LockBytesHelper.tell_locks(ARGV[0])
