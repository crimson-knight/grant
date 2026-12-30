{% skip_file if flag?(:win32) %}

require "../../../src/grant/sqlite_engine"

# An open file description lock. The system answers it from what the process
# holds with its other locks too, so a program can ask here what another
# program would find.
lib LibOpenFileLock
  {% if flag?(:darwin) %}
    F_OFD_GETLK = 92
  {% else %}
    F_OFD_GETLK = 36
  {% end %}
end

# Every state that two names, two files and three open handles of one process
# can reach, walked with the engine's own `PosixFile` and `FileByteSource`.
#
# Facts: the file each name leads to; each handle's kind, file and lock; the
# number of handles the engine's record of a file counts; the descriptors the
# process has on a file; the lock another program finds on it.
#
# Moves: open a connection or a reader by a name, ask for a lock, give one
# back, close, and put the other file behind a name.
#
# `RULES` says in plain words what holds after every move, and `Expected`
# answers from those sentences alone. The system answers what another program
# would find, so a close that drops a lock shows.
module SQLiteEngineSharedLockWalk
  alias Table = Grant::SQLiteEngine::ProcessLockTable
  alias Connection = Grant::SQLiteEngine::PosixFile
  alias Reader = Grant::SQLiteEngine::FileByteSource
  alias Level = Grant::SQLiteEngine::LockLevel
  alias Locking = Grant::SQLiteEngine::LibFileLock

  enum Rule : UInt8
    OneFileOneLock
    LocksOutliveOtherCloses
    RecordCountsHandles
    RecordEndsWithLastHandle
    WaitingDescriptorIsTaken
    LastCloseLeavesNoDescriptor
  end

  RULES = {
    Rule::OneFileOneLock              => "handles on one file exclude each other whatever their names, and handles on two files never do",
    Rule::LocksOutliveOtherCloses     => "another program finds the strongest lock that a handle of the file holds, whichever others close",
    Rule::RecordCountsHandles         => "the record of a file counts every handle open on it",
    Rule::RecordEndsWithLastHandle    => "a file with no open handle has no record",
    Rule::WaitingDescriptorIsTaken    => "a handle takes a descriptor that waits before it opens another",
    Rule::LastCloseLeavesNoDescriptor => "the last close leaves no descriptor of the file open",
  }

  HANDLES = 3_u8
  NAMES   = 2_u8
  FILES   = 2_u8

  # File numbers are the independent answer. Files 1 and 2 each differ
  # from file 0 in just one field of the key the engine sees.
  struct IdentityWalk
    RULE = "Only a live handle on the file behind the name matches"
    KEYS = {
      {LibC::DevT.new(0), LibC::InoT.new(0)},
      {LibC::DevT::MAX, LibC::InoT.new(0)},
      {LibC::DevT.new(0), LibC::InoT::MAX},
    }

    # Both names start on file 0. Each recursive call gets a value copy
    # so a replacement leaves every existing handle on its original file.
    def self.visit(steps : UInt8, names : StaticArray(UInt8, 2) = StaticArray(UInt8, 2).new(0_u8),
                   handles : StaticArray(UInt8?, 6) = StaticArray(UInt8?, 6).new(nil)) : UInt32
      raise ArgumentError.new("Identity walk allows at most six moves") if steps > 6
      names.each do |file|
        handles.each do |held|
          actual = Grant::SQLiteEngine::PosixDescriptor.same_file?(held && KEYS[held], KEYS[file])
          raise "#{RULE}: handle #{held.inspect}, name #{file}" unless actual == (held == file)
        end
      end
      count = 1_u32
      return count if steps == 0
      free = handles.index(nil) || raise "Identity walk ran out of handles"
      names.each_with_index do |file, name|
        opened = handles
        opened[free] = file
        count += visit(steps - 1_u8, names, opened)
        3_u8.times do |replacement|
          next if replacement == file
          replaced = names
          replaced[name] = replacement
          count += visit(steps - 1_u8, replaced, handles)
        end
      end
      handles.each_with_index do |held, slot|
        next unless held
        closed = handles
        closed[slot] = nil
        count += visit(steps - 1_u8, names, closed)
      end
      count
    end
  end

  enum Act : UInt8
    OpenConnection
    OpenReader
    Lock
    Unlock
    Close
    PointName
  end

  # *subject* is a handle, or for `Act::PointName` a name. *detail* is the
  # name to open by, the level to reach, or the file to put behind the name.
  record Move, act : Act, subject : UInt8, detail : UInt8

  # What one handle is expected to be. *was_locked* stays set after a first
  # lock, because the engine treats such a handle differently at a close.
  record Handle, reader : Bool, file : UInt8, level : Level = Level::None, was_locked : Bool = false

  # The facts, and the answers the rules give for them. Nothing here reads
  # the engine.
  struct Expected
    getter list_of_handles : StaticArray(Handle?, 3)
    getter list_of_files : StaticArray(UInt8, 2)

    def initialize
      @list_of_handles = StaticArray(Handle?, 3).new(nil)
      @list_of_files = StaticArray(UInt8, 2).new(0_u8)
    end

    # Every move the engine makes from here. A handle opens in the first free
    # place, because the places differ in nothing else.
    def moves(handles : UInt8, readers : UInt8) : Array(Move)
      list_of_moves = [] of Move
      free = @list_of_handles.index(nil)
      if free && @list_of_handles.count(&.itself) < handles
        a_reader_fits = @list_of_handles.count { |handle| handle && handle.reader } < readers
        NAMES.times do |name|
          list_of_moves << Move.new(:open_connection, free.to_u8, name)
          list_of_moves << Move.new(:open_reader, free.to_u8, name) if a_reader_fits
        end
      end
      @list_of_handles.each_with_index do |handle, place|
        next unless handle
        list_of_moves << Move.new(:close, place.to_u8, 0_u8)
        next if handle.reader
        levels_up(handle.level).each { |level| list_of_moves << Move.new(:lock, place.to_u8, level.value.to_u8) }
        {Level::None, Level::Shared}.each do |level|
          list_of_moves << Move.new(:unlock, place.to_u8, level.value.to_u8) if level < handle.level
        end
      end
      NAMES.times { |name| list_of_moves << Move.new(:point_name, name, 1_u8 - @list_of_files[name]) }
      list_of_moves
    end

    # The locks a pager asks for: SHARED first; then RESERVED to write or
    # EXCLUSIVE to play a journal back; then EXCLUSIVE.
    private def levels_up(level : Level) : Array(Level)
      case level
      when .none?   then [Level::Shared]
      when .shared? then [Level::Reserved, Level::Exclusive]
      when .reserved?, .pending?
        [Level::Exclusive]
      else
        [] of Level
      end
    end

    # The facts after *move*, and for a lock whether it is granted.
    def after(move : Move) : {self, Bool}
      copy, granted = self, true
      place = move.subject
      case move.act
      in .open_connection?, .open_reader?
        copy.put(place, Handle.new(move.act.open_reader?, @list_of_files[move.detail]))
      in .lock?
        level = Level.new(move.detail.to_i)
        granted, reached = answer(place, level)
        copy.lock(place, reached)
      in .unlock?
        copy.lock(place, Level.new(move.detail.to_i))
      in .close?
        copy.put(place, nil)
      in .point_name?
        copy.point(move.subject, move.detail)
      end
      {copy, granted}
    end

    # `Rule::OneFileOneLock`, as SQLite's locking page words the levels: any
    # number read beside one that plans to write; a writer that waits for
    # readers lets no new one in; one that writes the file is alone.
    private def answer(place : UInt8, wanted : Level) : {Bool, Level}
      own = @list_of_handles[place].try(&.level) || Level::None
      strongest = strongest_beside(place)
      case wanted
      when .shared?
        strongest < Level::Pending ? {true, wanted} : {false, own}
      when .reserved?
        strongest < Level::Reserved ? {true, wanted} : {false, own}
      else
        return {true, wanted} if strongest.none?
        # A writer that waits for readers keeps the door shut behind them.
        {false, own.reserved? ? Level::Pending : own}
      end
    end

    private def strongest_beside(place : UInt8) : Level
      file = @list_of_handles[place].try(&.file)
      strongest = Level::None
      @list_of_handles.each_with_index do |handle, other|
        next if handle.nil? || other == place || handle.file != file
        strongest = handle.level if handle.level > strongest
      end
      strongest
    end

    def strongest(file : UInt8) : Level
      @list_of_handles.max_of { |handle| handle && handle.file == file ? handle.level : Level::None }
    end

    def count(file : UInt8, reader : Bool? = nil) : UInt8
      @list_of_handles.count { |handle| handle && handle.file == file && (reader.nil? || handle.reader == reader) }.to_u8
    end

    protected def put(place : UInt8, handle : Handle?) : Nil
      @list_of_handles[place] = handle
    end

    protected def lock(place : UInt8, level : Level) : Nil
      return unless handle = @list_of_handles[place]
      @list_of_handles[place] = handle.copy_with(level: level, was_locked: handle.was_locked || level > Level::None)
    end

    protected def point(name : UInt8, file : UInt8) : Nil
      @list_of_files[name] = file
    end

    # One number for this state. The two files, the two names and the places
    # of the handles can each trade roles, so a state and its mirror images
    # share the number and are walked once.
    def number(descriptors : Descriptors) : UInt64
      [{0_u8, 0_u8}, {0_u8, 1_u8}, {1_u8, 0_u8}, {1_u8, 1_u8}].min_of do |swap_files, swap_names|
        codes = @list_of_handles.map do |handle|
          next 0_u64 unless handle
          1_u64 + (handle.file ^ swap_files) + 2_u64 * (handle.reader ? 1 : 0) + 4_u64 * handle.level.value + 32_u64 * (handle.was_locked ? 1 : 0)
        end
        number = codes.to_a.sort!.reduce(0_u64) { |sum, code| sum * 128 + code }
        NAMES.times { |name| number = number * 2 + (@list_of_files[name ^ swap_names] ^ swap_files) }
        FILES.times do |file|
          {false, true}.each { |reader| number = number * 8 + descriptors.waiting(self, file ^ swap_files, reader) }
        end
        number
      end
    end
  end

  # How many descriptors the process has on each file: for connections, and
  # for readers. The walk's own are left out.
  record Descriptors, counts : StaticArray(UInt8, 4) do
    def count(file : UInt8, reader : Bool) : UInt8
      counts[file * 2 + (reader ? 1 : 0)]
    end

    # Those that no handle uses. Fewer descriptors than handles is a fault
    # that `Folder#fault_after` names, and counts as none here.
    def waiting(expected : Expected, file : UInt8, reader : Bool) : UInt8
      used = expected.count(file, reader)
      count(file, reader) > used ? count(file, reader) - used : 0_u8
    end
  end

  # What the walk covered. *list_of_faults* names the rule each move broke.
  record Summary, states : UInt32, moves : UInt32, list_of_faults : Array({Rule, String}) do
    def broken_rules : Array(Rule)
      list_of_faults.map(&.first).uniq!.sort!
    end
  end

  # Known by the name a file has when it is opened, as before the change.
  class KnownByName < Connection
    @@table = {} of String => Table::FileLocks

    def initialize(path : String)
      super(path)
      @shared_locks = @@table[path] ||= Table::FileLocks.new
    end
  end

  # One record for every file.
  class OneRecordForAll < Connection
    @@locks = Table::FileLocks.new

    def initialize(path : String)
      super(path)
      @shared_locks = @@locks
    end
  end

  # Closes its descriptor whoever else has the file.
  class ClosesAtOnce < Connection
    def close : Nil
      unlock(Level::None)
      Table.release(@identity) { @shared_locks.forget(self) }
      LibC.close(@descriptor)
      @descriptor = -1
    end
  end

  # The same for a reader.
  class ReaderClosesAtOnce < Reader
    def close : Nil
      return if @closed
      @closed = true
      Table.release(@identity) { @file.close }
    end
  end

  # Uses the record without being counted.
  class LeftOutOfTheCount < Connection
    def initialize(path : String)
      super(path)
      Table.release(@identity) { }
    end

    def close : Nil
      unlock(Level::None)
      @shared_locks.release(self, @descriptor)
      @descriptor = -1
    end
  end

  # Leaves the record behind.
  class RecordOutlivesHandles < Connection
    def close : Nil
      Table.acquire(@identity) if Table.count_of(@identity) == 1
      super
    end
  end

  # Passes a waiting descriptor over and opens another.
  class PassesOverTheWaiting < Connection
    def initialize(path : String)
      if locks = Table.for(path)
        while locks.take_unused(path)
        end
      end
      super(path)
    end
  end

  # Keeps every descriptor open.
  class NeverCloses < Connection
    def close : Nil
      unlock(Level::None)
      Table.release(@identity) { @shared_locks.forget(self) }
      @descriptor = -1
    end
  end

  # The files, the names and the open handles of one walk.
  class Folder
    # Where SQLite's locks lie, as first byte and length (os.h).
    PENDING_BYTE  = {0x4000_0000_i64, 1_i64}
    RESERVED_BYTE = {0x4000_0001_i64, 1_i64}
    SHARED_RANGE  = {0x4000_0002_i64, 510_i64}

    @path : String
    @list_of_connections = Array(Connection?).new(HANDLES, nil)
    @list_of_readers = Array(Reader?).new(HANDLES, nil)
    @list_of_files = StaticArray(UInt8, 2).new(0_u8)
    # One descriptor per file asks for the locks. It stays open until the
    # walk is over, as closing it would drop them.
    @list_of_questioners : Array(Int32)
    @list_of_identities : Array(Grant::SQLiteEngine::FileIdentity)
    @descriptor_limit : Int32

    def initialize(@connection_type : Connection.class, @reader_type : Reader.class)
      @path = File.tempname("grant_shared_lock_walk")
      Dir.mkdir(@path)
      @list_of_questioners = Array.new(FILES) do |file|
        File.write(kept_path(file.to_u8), "file #{file}, with bytes of its own")
        Grant::SQLiteEngine::PosixDescriptor.open(kept_path(file.to_u8))
      end
      @list_of_identities = @list_of_questioners.map { |descriptor| identity_of(descriptor) }
      NAMES.times { |name| File.link(kept_path(0_u8), name_path(name)) }
      @descriptor_limit = highest_descriptor + 1
    end

    # A new descriptor gets the lowest free number, so the walk's few all lie
    # below the highest of 32 opened together.
    private def highest_descriptor : Int32
      list_of_descriptors = Array.new(32) { Grant::SQLiteEngine::PosixDescriptor.open(kept_path(0_u8)) }
      highest = list_of_descriptors.max
      list_of_descriptors.each { |descriptor| LibC.close(descriptor) }
      highest
    end

    private def identity_of(descriptor : Int32) : Grant::SQLiteEngine::FileIdentity
      raise IO::Error.from_errno("fstat") if LibC.fstat(descriptor, out status) != 0
      {status.st_dev, status.st_ino}
    end

    private def kept_path(file : UInt8) : String
      File.join(@path, "kept#{file}")
    end

    private def name_path(name : UInt8) : String
      File.join(@path, "name#{name}.db")
    end

    # Runs *move* with the engine; for a lock, returns its answer.
    def run(move : Move) : Bool
      place = move.subject
      case move.act
      in .open_connection?
        @list_of_connections[place] = @connection_type.new(name_path(move.detail))
      in .open_reader?
        @list_of_readers[place] = @reader_type.new(name_path(move.detail))
      in .lock?
        return @list_of_connections[place].try(&.lock(Level.new(move.detail.to_i))) || false
      in .unlock?
        @list_of_connections[place].try(&.unlock(Level.new(move.detail.to_i)))
      in .close?
        close(place)
      in .point_name?
        point(move.subject, move.detail)
      end
      true
    end

    private def close(place : UInt8) : Nil
      @list_of_connections[place].try(&.close)
      @list_of_readers[place].try(&.close)
      @list_of_connections[place] = nil
      @list_of_readers[place] = nil
    end

    # Puts *file* behind *name* as a program that replaces a database does.
    private def point(name : UInt8, file : UInt8) : Nil
      return if @list_of_files[name] == file
      File.link(kept_path(file), "#{name_path(name)}.new")
      File.rename("#{name_path(name)}.new", name_path(name))
      @list_of_files[name] = file
    end

    # Takes the last move back with one more, where a single move does that.
    # False when only the way from the first state leads there again.
    def undone?(state : State, now : Expected) : Bool
      if now != state.expected
        back = now.moves(HANDLES, HANDLES).find { |move| now.after(move)[0] == state.expected }
        return false unless back
        run(back)
      end
      descriptors == state.descriptors
    end

    # From the first state to *state* by its shortest way.
    def go_to(state : State) : Nil
      reset
      state.way.each { |move| run(move) }
    end

    # Back to the first state: nothing open, both names on the first file.
    def reset : Nil
      HANDLES.times { |place| close(place) }
      NAMES.times { |name| point(name, 0_u8) }
    end

    def descriptors : Descriptors
      counts = StaticArray(UInt8, 4).new(0_u8)
      @descriptor_limit.times do |descriptor|
        next if @list_of_questioners.includes?(descriptor)
        next if LibC.fstat(descriptor, out status) != 0
        next unless file = @list_of_identities.index({status.st_dev, status.st_ino})
        writable = Locking.fcntl(descriptor, LibC::F_GETFL).bits_set?(LibC::O_RDWR)
        counts[file * 2 + (writable ? 0 : 1)] += 1
      end
      Descriptors.new(counts)
    end

    # The first rule that does not hold after *move*, with what was found.
    def fault_after(move : Move, before : State, expected : Expected, granted : Bool, answer : Bool, now : Descriptors) : {Rule, String}?
      if move.act.lock? && answer != granted
        return {Rule::OneFileOneLock, "the lock was #{answer ? "granted" : "refused"}"}
      end
      FILES.times do |file|
        found, wanted = open_to_others(file), Folder.open_to_others(expected.strongest(file))
        return {Rule::LocksOutliveOtherCloses, "file #{file} lets another program #{found}, not #{wanted}"} if found != wanted
        count, handles = Table.count_of(@list_of_identities[file]), expected.count(file)
        if count != handles
          return {handles == 0 ? Rule::RecordEndsWithLastHandle : Rule::RecordCountsHandles, "file #{file} is counted #{count} times for #{handles} handles"}
        end
        {false, true}.each do |reader|
          open = now.count(file, reader)
          return {Rule::LastCloseLeavesNoDescriptor, "file #{file} has #{open} descriptors"} if handles == 0 && open > 0
          return {Rule::LocksOutliveOtherCloses, "file #{file} has #{open} descriptors for #{expected.count(file, reader)} handles"} if open < expected.count(file, reader)
          wanted_open = descriptor_limit_after(before, expected, file, reader)
          return {Rule::WaitingDescriptorIsTaken, "file #{file} has #{open} descriptors, not #{wanted_open}"} if open > wanted_open
        end
      end
    end

    private def descriptor_limit_after(before : State, expected : Expected, file : UInt8, reader : Bool) : UInt8
      limit = before.descriptors.count(file, reader)
      opened = expected.count(file, reader) > before.expected.count(file, reader)
      limit += 1 if opened && before.descriptors.waiting(before.expected, file, reader) == 0
      limit
    end

    # What a program beside this one can do with a file whose strongest lock
    # here is *level*: read it, plan to write it, and have it alone.
    def self.open_to_others(level : Level) : {read: Bool, write: Bool, alone: Bool}
      {read: level < Level::Pending, write: level < Level::Reserved, alone: level.none?}
    end

    private def open_to_others(file : UInt8) : {read: Bool, write: Bool, alone: Bool}
      questioner = @list_of_questioners[file]
      read = free?(questioner, Locking::F_RDLCK, PENDING_BYTE) &&
             free?(questioner, Locking::F_RDLCK, SHARED_RANGE)
      write = read && free?(questioner, Locking::F_WRLCK, RESERVED_BYTE)
      {read: read, write: write, alone: write && free?(questioner, Locking::F_WRLCK, SHARED_RANGE)}
    end

    private def free?(questioner : Int32, type : Int32, range : {Int64, Int64}) : Bool
      question = Locking::Flock.new
      question.l_type = type.to_i16
      question.l_whence = IO::Seek::Set.value.to_i16
      question.l_start, question.l_len = range
      raise IO::Error.from_errno("F_OFD_GETLK") if Locking.fcntl(questioner, LibOpenFileLock::F_OFD_GETLK, pointerof(question)) != 0
      question.l_type == Locking::F_UNLCK
    end

    # Leaves nothing behind for a file that gets the same inode later, also
    # after a type that breaks a rule.
    def delete : Nil
      @list_of_identities.each do |identity|
        while Table.count_of(identity) > 0
          Table.release(identity) { }
        end
      end
      @descriptor_limit.times do |descriptor|
        next if LibC.fstat(descriptor, out status) != 0
        LibC.close(descriptor) if @list_of_identities.includes?({status.st_dev, status.st_ino})
      end
      Dir.each_child(@path) { |child| File.delete(File.join(@path, child)) }
      Dir.delete(@path)
    end
  end

  # One state, the shortest way to it, and the descriptors it was found with.
  record State, expected : Expected, way : Array(Move), descriptors : Descriptors

  # Walks every state from the first, nearest first, and checks every rule
  # after every move, with at most *handles* open at a time, of which
  # *readers* may be readers. Ends early once *until_broken* is broken, for a
  # type that breaks a rule on purpose.
  def self.run(connection_type : Connection.class = Connection, reader_type : Reader.class = Reader, *, handles : UInt8 = HANDLES, readers : UInt8 = HANDLES, until_broken : Rule? = nil) : Summary
    folder = Folder.new(connection_type, reader_type)
    faults = [] of {Rule, String}
    moves = 0_u32
    seen = Set{Expected.new.number(folder.descriptors)}
    waiting = Deque{State.new(Expected.new, [] of Move, folder.descriptors)}
    initial_heap = GC.stats.heap_size
    while state = waiting.shift?
      raise "Lock walk grew the heap by more than 2 GB" if GC.stats.heap_size > initial_heap + 2_000_000_000_u64
      in_place = false
      state.expected.moves(handles, readers).each do |move|
        folder.go_to(state) unless in_place
        answer = folder.run(move)
        expected, granted = state.expected.after(move)
        descriptors = folder.descriptors
        moves += 1
        raise "Lock walk exceeded 150000 moves" if moves > 150_000
        if fault = folder.fault_after(move, state, expected, granted, answer, descriptors)
          faults << {fault[0], "#{state.way.join(", ")}, then #{move}: #{fault[1]}"}
          return Summary.new(seen.size.to_u32, moves, faults) if fault[0] == until_broken || faults.size > 1_000
          in_place = false
        else
          waiting << State.new(expected, state.way + [move], descriptors) if seen.add?(expected.number(descriptors))
          in_place = folder.undone?(state, expected)
        end
      end
    end
    Summary.new(seen.size.to_u32, moves, faults)
  ensure
    if folder
      folder.reset
      folder.delete
    end
  end
end

# How many handles the engine counts on a file; 0 for one without a record.
module Grant::SQLiteEngine::ProcessLockTable
  def self.count_of(identity : FileIdentity) : UInt32
    @@mutex.synchronize { @@table[identity]?.try(&.[1]) || 0_u32 }
  end
end
