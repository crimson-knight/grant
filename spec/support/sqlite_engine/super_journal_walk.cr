require "./crash_file"
require "./hot_journal"

# Every state a crash can leave while C SQLite commits two rollback-journal
# files at once, and while Grant's engine brings them back, walked in memory.
#
# The COMMIT is laid out here step by step from atomiccommit.html §5 and
# vdbeCommit: the super-journal is written and synced; then each file's
# journal gets the super-journal's name and is synced, and the file its new
# pages; deleting the super-journal saves the transaction; the journals go
# last. The files come from `SQLiteEngineCrashFileSystem`, which leaves
# writes out or tears them.
#
# From each state both files are opened, in both orders. Afterward both hold
# the old pages when the super-journal had not been deleted, and both hold
# the new pages when it had. Each opening can crash too: every state that
# leaves is walked the same way, until no new one appears.
module SQLiteEngineSuperJournalWalk
  alias CrashFiles = SQLiteEngineCrashFileSystem

  LIST_OF_DATABASES = {"first.db", "second.db"}
  SUPER_JOURNAL     = "first.db-mj0A1B2C9DE"
  PAGE_SIZE         = 512

  # What the walk covered, and each state that came back wrong.
  record Summary, states : UInt32, recoveries : UInt32, list_of_faults : Array(String)

  # A file system that answers `exists?` as a broken rule would, so that the
  # walk can be shown to notice. *opening* is the database being opened.
  abstract class BrokenRule < CrashFiles
    property opening = ""

    def exists?(path : String) : Bool
      answer(path, super)
    end

    abstract def answer(path : String, there : Bool) : Bool
  end

  # Plays a journal back although its super-journal is gone.
  class GoneSuperJournalIgnored < BrokenRule
    def answer(path : String, there : Bool) : Bool
      there || path == SUPER_JOURNAL
    end
  end

  # Takes a journal that names a super-journal for saved.
  class SuperJournalNeverLookedFor < BrokenRule
    def answer(path : String, there : Bool) : Bool
      there && path != SUPER_JOURNAL
    end
  end

  # Deletes the super-journal while another file's journal names it.
  class OtherJournalOverlooked < BrokenRule
    def answer(path : String, there : Bool) : Bool
      there && (path == SUPER_JOURNAL || path == "#{opening}-journal")
    end
  end

  # One database file before and after the transaction.
  record Change, path : String, before : Bytes, after : Bytes do
    def self.of(path : String) : self
      files = CrashFiles.new
      database = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: PAGE_SIZE, file_system: files)
      database.create_table("CREATE TABLE t(a)")
      12.times { |row| database.insert("t", nil, ["old #{path} #{row}" * 6] of Grant::SQLiteEngine::Value) }
      before = files.files[path].dup
      12.times { |row| database.update("t", row.to_i64 + 1, ["new #{path} #{row}" * 6] of Grant::SQLiteEngine::Value) }
      8.times { |row| database.insert("t", nil, ["added #{path} #{row}" * 6] of Grant::SQLiteEngine::Value) }
      database.close
      new(path, before, files.files[path].dup)
    end

    def journal_path : String
      "#{path}-journal"
    end

    # The journal as the transaction wrote it: every old page, and a header
    # without its magic and count, which the journal's sync fills in.
    def journal : Bytes
      page_count = (before.size // PAGE_SIZE).to_u32
      segment = SQLiteEngineHotJournal::Segment.new(0_u32, 77_u32, page_count, 512_u32, PAGE_SIZE.to_u32, magic: Bytes.new(8))
      page_count.times do |index|
        segment.list_of_records << SQLiteEngineHotJournal::PageRecord.checked(77_u32, index + 1, before[index * PAGE_SIZE, PAGE_SIZE])
      end
      SQLiteEngineHotJournal.encode([segment])
    end

    # The magic and the record count of a synced header.
    def synced_header : Bytes
      header = Bytes.new(12)
      header.copy_from(SQLiteEngineHotJournal::MAGIC)
      SQLiteEngineHotJournal.put_u32(header, 8, (before.size // PAGE_SIZE).to_u32)
      header
    end
  end

  # One state to recover from: its files, and whether the transaction was
  # saved when the crash came.
  record State, files : Hash(String, Bytes), saved : Bool, story : String

  def self.run(file_system : CrashFiles.class = CrashFiles) : Summary
    list_of_changes = LIST_OF_DATABASES.map { |path| Change.of(path) }
    waiting = crashes_in_commit(list_of_changes)
    seen = Set(UInt64).new
    faults = [] of String
    recoveries = 0_u32
    while state = waiting.pop?
      next unless seen.add?(state_key(state))
      [list_of_changes.to_a, list_of_changes.to_a.reverse].each do |order|
        recoveries += 1
        story = "#{state.story}, opened #{order.first.path} first"
        files, operations = begin
          recover(file_system, state, order)
        rescue error : Grant::SQLiteEngine::CorruptDatabase
          faults << "#{story}: a file cannot be opened (#{error.message})"
          next
        end
        if fault = fault_in(files, state, list_of_changes.to_a)
          faults << "#{story}: #{fault}"
        end
        waiting.concat(crashes_in(state.files, operations) { |crash, _count| State.new(crash, state.saved, "#{story}, crashed again") })
        waiting.concat(lost_deletions(state, operations, story))
      end
      break if faults.size > 20
    end
    Summary.new(seen.size.to_u32, recoveries, faults)
  end

  # The states of a crash at each step of the COMMIT.
  private def self.crashes_in_commit(list_of_changes : Tuple(Change, Change)) : Array(State)
    disk = CrashFiles.new(list_of_changes.to_h { |change| {change.path, change.before.dup} })
    list_of_changes.each { |change| disk.open(change.journal_path).write_at(0_i64, change.journal) }
    start = disk.snapshot
    disk.start_recording
    super_journal = disk.open(SUPER_JOURNAL)
    super_journal.write_at(0_i64, list_of_changes.map { |change| "#{change.journal_path}\0" }.join.to_slice)
    super_journal.sync
    list_of_changes.each { |change| write_file(disk, change) }
    saved_from = disk.list_of_operations.size + 1
    disk.delete(SUPER_JOURNAL)
    list_of_changes.each { |change| disk.delete(change.journal_path) }
    crashes_in(start, disk.stop_recording) do |files, count|
      State.new(files, count >= saved_from, "commit step #{count}")
    end
  end

  # sqlite3PagerCommitPhaseOne of one file.
  private def self.write_file(disk : CrashFiles, change : Change) : Nil
    journal = disk.open(change.journal_path)
    unnamed = change.journal
    named = SQLiteEngineHotJournal.with_super_journal(unnamed, SUPER_JOURNAL.to_slice, PAGE_SIZE.to_u32)
    journal.write_at(unnamed.size.to_i64, named[unnamed.size..])
    journal.sync
    journal.write_at(0_i64, change.synced_header)
    journal.sync
    database = disk.open(change.path)
    change.after.each_slice(PAGE_SIZE).each_with_index do |page, index|
      database.write_at(index.to_i64 * PAGE_SIZE, Slice.new(page.to_unsafe, page.size))
    end
    database.sync
  end

  private def self.crashes_in(start : Hash(String, Bytes), operations : Array(CrashFiles::Operation), & : Hash(String, Bytes), Int32 -> State) : Array(State)
    list = [] of State
    (0..operations.size).each do |count|
      CrashFiles::Variant.each do |variant|
        next unless files = CrashFiles.crash_state(start, operations, count, variant)
        list << (yield files, count)
      end
    end
    list
  end

  # A power loss can bring a deleted file back although a later deletion
  # stayed: the folder is not synced between them.
  private def self.lost_deletions(state : State, operations : Array(CrashFiles::Operation), story : String) : Array(State)
    operations.select(&.kind.delete?).compact_map do |deletion|
      kept = operations.reject(deletion)
      files = CrashFiles.crash_state(state.files, kept, kept.size, CrashFiles::Variant::Kept)
      State.new(files, state.saved, "#{story}, #{deletion.path} came back") if files
    end
  end

  # Opens each database of *order*; returns the files and what was done.
  private def self.recover(file_system : CrashFiles.class, state : State, order : Array(Change)) : {Hash(String, Bytes), Array(CrashFiles::Operation)}
    files = file_system.new(state.files.transform_values(&.dup))
    files.start_recording
    order.each do |change|
      files.opening = change.path if files.is_a?(BrokenRule)
      Grant::SQLiteEngine::Database.open(change.path, read_write: true, file_system: files).close
    end
    {files.files, files.stop_recording}
  end

  # What is wrong with *files* once both databases were opened.
  private def self.fault_in(files : Hash(String, Bytes), state : State, list_of_changes : Array(Change)) : String?
    list_of_changes.each do |change|
      expected = state.saved ? change.after : change.before
      return "#{change.path} lacks its #{state.saved ? "new" : "old"} rows" unless files[change.path] == expected
    end
    # A journal whose header the crash kept from being written was not hot,
    # so it is still there: C, too, keeps the super-journal it names.
    named = list_of_changes.any? { |change| names_super_journal?(files[change.journal_path]?) }
    return "the super-journal stays" if files.has_key?(SUPER_JOURNAL) && !named && rolled_back?(state, list_of_changes)
    hot = list_of_changes.find { |change| (journal = files[change.journal_path]?) && !journal.empty? && journal[0] != 0 }
    "#{hot.journal_path} stays" if hot
  end

  # Whether one of the files had a hot journal that names the super-journal.
  private def self.rolled_back?(state : State, list_of_changes : Array(Change)) : Bool
    list_of_changes.any? do |change|
      journal = state.files[change.journal_path]?
      !journal.nil? && journal[0]? != 0 && names_super_journal?(journal)
    end
  end

  private def self.names_super_journal?(journal : Bytes?) : Bool
    ending = SUPER_JOURNAL.bytesize + 16
    return false if journal.nil? || journal.size <= ending
    journal[journal.size - ending, SUPER_JOURNAL.bytesize] == SUPER_JOURNAL.to_slice &&
      journal[journal.size - 8, 8] == SQLiteEngineHotJournal::MAGIC
  end

  private def self.state_key(state : State) : UInt64
    hasher = Crystal::Hasher.new
    state.files.keys.sort!.each { |path| hasher = state.files[path].hash(path.hash(hasher)) }
    state.saved.hash(hasher).result
  end
end
