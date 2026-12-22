module Grant::SQLiteEngine
  # Sorts index entries in bounded memory, as C's sorter (vdbesort.c) does
  # for CREATE INDEX and REINDEX: entries gather in memory up to a limit,
  # each full batch goes sorted to a temporary file, and `each_in_key_order` merges the
  # batches. An index that fits in memory writes no file.
  #
  # ```
  # sorter = EntrySorter.new(layout.comparator, TextEncoding::UTF8)
  # list_of_entries.each { |entry| sorter.add_entry(entry) }
  # sorter.each_in_key_order { |entry| writer.index_insert(root, entry, layout.comparator, bulk: true) }
  # sorter.remove_file
  # ```
  class EntrySorter
    # What the entries in memory may take, as `memory_size` counts them.
    MEMORY_LIMIT = 16_u32 * 1024 * 1024
    # What is read of each batch at a time while merging.
    READ_SIZE = 64_u32 * 1024

    # Batches written to the temporary file.
    getter batch_count = 0_u32

    @entries = [] of Array(Value)
    @memory_used = 0_u64
    @file : File? = nil
    @file_size = 0_u64
    @list_of_batches = [] of Batch

    def initialize(@comparator : KeyComparator, @encoding : TextEncoding, @memory_limit : UInt32 = MEMORY_LIMIT)
    end

    def add_entry(entry : Array(Value)) : Nil
      @entries << entry
      @memory_used += EntrySorter.memory_size(entry)
      write_batch if @memory_used > @memory_limit
    end

    # Yields every entry in key order, once.
    # collar: none, an order has no bounds; entry_sorter_spec.cr covers it
    def each_in_key_order(& : Array(Value) ->) : Nil
      sort_entries
      if @list_of_batches.empty?
        @entries.each { |entry| yield entry }
        return
      end
      write_batch unless @entries.empty?
      flush
      heap = @list_of_batches.select(&.advance)
      (heap.size // 2 - 1).downto(0) { |position| sift_down(heap, position) }
      while batch = heap.first?
        yield batch.entry
        unless batch.advance
          last = heap.pop
          break if heap.empty?
          heap[0] = last
        end
        sift_down(heap, 0)
      end
    end

    # collar: none, #each_in_key_order calls it; the full drive is #add_entry's case in entry_sorter_spec.cr
    private def flush : Nil
      @file.try(&.flush)
    rescue error : IO::Error
      raise no_room(error)
    end

    # Removes the temporary file.
    # collar: none, it has one path; entry_sorter_spec.cr covers it
    def remove_file : Nil
      file = @file
      return unless file
      @file = nil
      begin
        file.close
      rescue IO::Error
        # A full drive fails the last write again; `no_room` reported it.
      end
      File.delete?(file.path)
    end

    # The temporary file loses its name at once where the system allows that,
    # as C's has none, so a killed process leaves nothing behind.
    # collar: none, it opens one file; entry_sorter_spec.cr covers it through the entries that come back
    private def open_file : File
      file = File.tempfile("grant-index-sort")
      {% unless flag?(:win32) %}
        File.delete(file.path)
      {% end %}
      file
    end

    # About what *entry* takes in memory: its array and each value.
    # collar: none, a sum without bounds; entry_sorter_spec.cr covers it
    def self.memory_size(entry : Array(Value)) : UInt64
      entry.sum(48_u64) do |value|
        case value
        when String then value.bytesize.to_u64 + 48
        when Bytes  then value.size.to_u64 + 48
        else             24_u64
        end
      end
    end

    private def sort_entries : Nil
      @entries.unstable_sort! { |left, right| @comparator.compare(left, right) }
    end

    # Writes the entries in memory, sorted, each as its size and its record.
    private def write_batch : Nil
      sort_entries
      file = @file ||= open_file
      start = @file_size
      @entries.each do |entry|
        record = RecordEncoder.encode(entry, @encoding)
        file.write_bytes(record.size.to_u32, IO::ByteFormat::LittleEndian)
        file.write(record)
        @file_size += 4_u64 + record.size
      end
      @list_of_batches << Batch.new(file, start, @file_size, @encoding)
      @batch_count += 1
      @entries.clear
      @memory_used = 0_u64
    rescue error : IO::Error
      raise no_room(error)
    end

    # collar: none, #add_entry calls it; entry_sorter_spec.cr covers it there
    private def no_room(error : IO::Error) : DatabaseFull
      remove_file
      DatabaseFull.new("database or disk is full: sorting an index failed in the temporary folder #{Dir.tempdir} (#{error.message})")
    end

    # Restores the heap below *position*: the batch with the smallest entry
    # first.
    # collar: none, #each_in_key_order calls it; entry_sorter_spec.cr covers it there
    private def sift_down(heap : Array(Batch), position : Int32) : Nil
      loop do
        smallest = position
        {2 * position + 1, 2 * position + 2}.each do |child|
          next if child >= heap.size
          smallest = child if @comparator.compare(heap[child].entry, heap[smallest].entry) < 0
        end
        return if smallest == position
        heap.swap(position, smallest)
        position = smallest
      end
    end

    # One sorted batch in the temporary file, read an entry at a time.
    private class Batch
      getter entry = [] of Value

      @buffer = Bytes.empty
      # The bytes of @buffer read from the file, and those of them used.
      @filled = 0_u32
      @used = 0_u32

      def initialize(@file : File, @position : UInt64, @finish : UInt64, @encoding : TextEncoding)
      end

      # Moves to the next entry; false after the last.
      def advance : Bool
        return false if @position == @finish && @used == @filled
        size = IO::ByteFormat::LittleEndian.decode(UInt32, take(4_u32))
        @entry = Record.decode(take(size), @encoding, 0_u32)
        true
      end

      # The next *count* bytes, valid until the next call.
      private def take(count : UInt32) : Bytes
        fill(count) if @filled - @used < count
        taken = @buffer[@used, count]
        @used += count
        taken
      end

      private def fill(count : UInt32) : Nil
        kept = @buffer[@used, @filled - @used]
        if @buffer.size < count
          larger = Bytes.new(Math.max(count, READ_SIZE))
          kept.copy_to(larger)
          @buffer = larger
        else
          kept.move_to(@buffer)
        end
        @used = 0_u32
        @filled = kept.size.to_u32
        wanted = Math.min((@buffer.size.to_u32 - @filled).to_u64, @finish - @position)
        @file.read_at(@position.to_i64, wanted.to_i64) { |io| io.read_fully(@buffer[@filled, wanted]) }
        @filled += wanted.to_u32
        @position += wanted
      end
    end
  end
end
