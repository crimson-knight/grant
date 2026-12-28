module Grant::SQLiteEngine
  # The super-journal of a COMMIT that C SQLite makes in several rollback
  # journal files at once (atomiccommit.html §5): a file beside the main
  # database that lists every file's journal, while each of those journals
  # names it at its own end. Deleting the super-journal is the commit, so
  # after a crash a journal that names one still there is played back, and a
  # journal that names one that is gone belongs to a saved transaction.
  #
  # Reads the names and cleans up after a crash; the engine's own COMMIT over
  # several files writes no super-journal.
  module SuperJournal
    # What ends a journal that names a super-journal: the name's length, its
    # checksum and the journal magic, after the name itself.
    TRAILER_SIZE = 16

    # The bytes of "-mj", six hex digits, '9' and two hex digits, which end
    # every super-journal's name.
    NAME_ENDING_SIZE = 12

    # sqlite3_vfs.mxPathname: the longest name C reads from a journal.
    MAX_NAME_SIZE = {% if flag?(:win32) %} 1040_u32 {% else %} 512_u32 {% end %}

    # readSuperJournal: the super-journal that *journal* names, or nil when
    # it names none or what stands there is damaged (the journal is then
    # played back like any other).
    #
    # C versions before 3.55.0 summed the name as the platform's `char`,
    # signed on some and unsigned on others, so either sum is accepted.
    def self.name_in(journal : DatabaseFile) : String?
      size = journal.size
      return if size < TRAILER_SIZE
      trailer = Bytes.new(TRAILER_SIZE)
      return if journal.read_at(size - TRAILER_SIZE, trailer) < TRAILER_SIZE
      return unless trailer[8, 8] == RollbackJournal::MAGIC
      length = RollbackJournal.get_u32(trailer, 0)
      return if length == 0 || length > MAX_NAME_SIZE || length > size - TRAILER_SIZE
      bytes = Bytes.new(length)
      return if journal.read_at(size - TRAILER_SIZE - length, bytes) < length
      return unless checksum?(bytes, RollbackJournal.get_u32(trailer, 4))
      name = String.new(bytes[0, bytes.index(0_u8) || bytes.size])
      name if name?(name)
    end

    # pagerIsSuperJrnlName: whether *name* ends as every super-journal's
    # does. A damaged or crafted journal can make the engine look for, and
    # delete, only a file with such a name.
    def self.name?(name : String) : Bool
      return false if name.bytesize < NAME_ENDING_SIZE
      ending = name.to_slice[name.bytesize - NAME_ENDING_SIZE, NAME_ENDING_SIZE]
      ending[0, 3] == "-mj".to_slice && ending[9] == '9'.ord && ending[3, 9].all?(&.unsafe_chr.hex?)
    end

    # pager_delsuper: deletes the super-journal *name* once *journal_path*,
    # which named it, is played back and gone, unless another journal it
    # lists still names it: that file is yet to be rolled back, and would
    # keep its half of the transaction without it. A super-journal that does
    # not list *journal_path* belongs to someone else and stays.
    def self.delete_unless_needed(file_system : FileSystem, name : String, journal_path : String) : Nil
      return unless file_system.exists?(name)
      list_of_journals = list_of_journals_in(file_system, name)
      return unless list_of_journals.includes?(journal_path)
      return if list_of_journals.any? { |path| path != journal_path && named_by?(file_system, path, name) }
      file_system.delete(name)
    end

    # The journals the super-journal *name* lists, each ended by a zero byte.
    private def self.list_of_journals_in(file_system : FileSystem, name : String) : Array(String)
      file = file_system.open(name)
      begin
        content = Bytes.new(file.size)
        read = file.read_at(0, content)
        String.new(content[0, read]).split('\0', remove_empty: true)
      ensure
        file.close
      end
    end

    # Whether the journal *path* is there and names the super-journal *name*.
    private def self.named_by?(file_system : FileSystem, path : String, name : String) : Bool
      return false unless file_system.exists?(path)
      journal = file_system.open(path)
      begin
        name_in(journal) == name
      ensure
        journal.close
      end
    end

    private def self.checksum?(name : Bytes, checksum : UInt32) : Bool
      unsigned = 0_u32
      signed = 0_u32
      name.each do |byte|
        unsigned &+= byte
        signed &+= byte.to_i8!.to_u32!
      end
      unsigned == checksum || signed == checksum
    end
  end
end
