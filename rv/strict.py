"""Has read_page note (not raise) every page read in WAL mode outside a read, also one from the cache, with its callers."""
import sys
p=sys.argv[1]+'/src/grant/sqlite_engine/pager.cr'; s=open(p).read()
a="    def read_page(page_number : UInt32) : Bytes\n"; assert s.count(a)==1
s=s.replace(a,'''    STRICT_SEEN = Set(String).new
    STRICT_BUSY = [false]

    def note_unlocked(kind : String, page_number : UInt32) : Nil
      return if STRICT_BUSY[0] || STRICT_SEEN.size > 400
      STRICT_BUSY[0] = true
      frames = caller.reject(&.includes?("note_unlocked")).select(&.includes?("grant")).first(9).map { |f| f.split(" in ").first.split("/src/grant/").last }
      line = "#{kind} #{frames.join(" < ")}"
      if STRICT_SEEN.add?(line)
        File.open(ENV["STRICT_LOG"]? || "/tmp/strict.log", "a") { |f| f.puts line }
      end
    ensure
      STRICT_BUSY[0] = false
    end

'''+a+'''      if (strict_log = @wal_log) && !strict_log.reading?
        note_unlocked(@cache.has_key?(page_number) || @dirty.has_key?(page_number) ? "CACHED" : "MISS", page_number)
      elsif @wal_log.nil? && @read_depth == 0 && !@in_write_transaction && @file && @path != ":memory:"
        note_unlocked(@cache.has_key?(page_number) ? "ROLLBACK-JOURNAL CACHED" : "ROLLBACK-JOURNAL", page_number)
      end
''')
open(p,'w').write(s)
