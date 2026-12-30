module Grant::SQLiteEngine
  # Where the reader's bytes come from: a file opened read-only, or bytes
  # already in memory (used by the damage fuzzer and by callers that hold a
  # database in memory).
  abstract class ByteSource
    # Total size in bytes.
    abstract def size : Int64

    # Fills *buffer* from *offset*. Returns the number of bytes read, which is
    # less than the buffer only at the end of the source.
    abstract def read_at(offset : Int64, buffer : Bytes) : Int32

    # Releases the source.
    abstract def close : Nil
  end

  # A file opened read-only. Nothing is ever written through it.
  class FileByteSource < ByteSource
    getter size : Int64
    @shared_locks : ProcessLockTable::FileLocks
    @file : File
    @closed = false

    # Takes over the file an earlier source of the same database had to
    # leave open (see `#close`), so that a program that opens and closes
    # sources beside a connection holds no more descriptors each time
    # (findReusableFd).
    {% if flag?(:win32) %}
      def initialize(path : String | Path)
        path = File.realpath(path)
        @shared_locks = ProcessLockTable.for(path)
        @file = @shared_locks.take_waiting_file(path) || File.open(path, "rb")
        @file.close_on_finalize = false
        @file.read_buffering = false
        @size = @file.size.to_i64
      end
    {% else %}
      @identity : FileIdentity

      def initialize(path : String | Path)
        path = path.to_s
        waiting = ProcessLockTable.for(path)
        @file = (waiting && waiting.take_waiting_file(path)) || File.open(path, "rb")
        # Use the same fstat for size and identity, even if a name changes.
        if LibC.fstat(@file.fd, out status) != 0
          error = IO::Error.from_errno("Error identifying #{path}")
          @file.close
          raise error
        end
        @size = begin
          logical_size(@file.fd, status.st_size.to_i64)
        rescue error
          @file.close
          raise error
        end
        @identity = {status.st_dev, status.st_ino}
        @shared_locks = ProcessLockTable.acquire(@identity)
        @file.close_on_finalize = false
        @file.read_buffering = false
      end

      # A writable open can leave SQLite's FAT marker as the whole file.
      # The read-only opener sees the same empty database and writes nothing.
      private def logical_size(descriptor : Int32, bytes : Int64) : Int64
        {% if flag?(:darwin) %}
          return 0_i64 if bytes == 1 && PosixDescriptor.fat?(descriptor)
        {% end %}
        bytes
      end
    {% end %}

    def read_at(offset : Int64, buffer : Bytes) : Int32
      raise IO::Error.new("Closed stream") if @closed
      return 0 if offset >= @size
      @file.pos = offset
      total = 0
      while total < buffer.size
        count = @file.read(buffer[total..])
        break if count == 0
        total += count
      end
      total
    end

    # POSIX drops every lock this process holds on a file with the first
    # descriptor of it that closes, so this one waits for the connections
    # that have the file open, or serves the next source. Windows keeps the
    # locks of each handle apart.
    def close : Nil
      return if @closed
      @closed = true # Another source may read the file from here on.
      {% if flag?(:win32) %}
        @file.close
      {% else %}
        ProcessLockTable.release(@identity) { @shared_locks.close_with_the_last(@file) }
      {% end %}
    end
  end

  # Bytes held in memory.
  class MemoryByteSource < ByteSource
    def initialize(@bytes : Bytes)
    end

    def size : Int64
      @bytes.size.to_i64
    end

    def read_at(offset : Int64, buffer : Bytes) : Int32
      return 0 if offset >= @bytes.size
      available = Math.min(buffer.size.to_i64, @bytes.size.to_i64 - offset).to_i32
      buffer.copy_from(@bytes[offset.to_i32, available].to_unsafe, available)
      available
    end

    def close : Nil
    end
  end
end
