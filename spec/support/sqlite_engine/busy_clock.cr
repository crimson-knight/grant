require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

# The time a busy handler asks to sleep, counted instead of slept, for C
# SQLite and for Grant's engine alike. busy_timeout is a sum of requested
# sleeps in both (sqliteDefaultBusyCallback, BusyWait::Handler), so a spec
# that acts at a sum acts at the same try on any machine, however slow.
#
# While `run` runs its block, a wait of either engine moves the clock and
# returns at once. An action set with `at` runs inside that wait, so the
# waiting statement tries the lock again only after the action is done.
class BusyClock
  # The requested sleeps so far, in milliseconds.
  getter waited_milliseconds = 0_u32
  @list_of_actions = [] of {UInt32, Proc(Nil)}
  # What an action raised: no exception may cross C's frames.
  @error : Exception? = nil

  # The clock whose `run` is under way.
  class_getter running : BusyClock? = nil

  # Runs *action* in the wait that brings the sum to *milliseconds* or
  # past it. Actions run in the order they were set.
  #
  # An action runs inside C's step, which must begin and end on one thread
  # (it holds a mutex): it must not switch fibers, as `sleep`, channels and
  # reads of a pipe do, or the step may go on in another thread and hang.
  # `BusyClock.block_thread` waits without a switch.
  def at(milliseconds : UInt32, &action : -> Nil) : Nil
    @list_of_actions << {milliseconds, action}
  end

  # Sleeps with the thread, for an action that has to wait.
  def self.block_thread(span : Time::Span) : Nil
    request = LibC::Timespec.new(tv_sec: LibC::TimeT.new(span.to_i), tv_nsec: LibC::Long.new(span.nanoseconds))
    LibC.nanosleep(pointerof(request), nil)
  end

  # Runs the block on this clock, then raises what an action raised.
  def run(& : -> T) : T forall T
    raise "a busy clock is running already" if @@running
    vfs = LibBusyClock.vfs_find(nil)
    own_sleep = vfs.value.sleep
    @@running = self
    vfs.value.sleep = ->(_vfs : LibBusyClock::Vfs*, microseconds : Int32) do
      BusyClock.running.try(&.wait((microseconds // 1_000).to_u32))
      microseconds
    end
    begin
      result = yield
    ensure
      vfs.value.sleep = own_sleep
      @@running = nil
    end
    @error.try { |error| raise error }
    result
  end

  # One wait of *milliseconds*: moves the clock and runs what is due.
  def wait(milliseconds : UInt32) : Nil
    @waited_milliseconds += milliseconds
    while (due = @list_of_actions.first?) && due[0] <= @waited_milliseconds
      @list_of_actions.shift
      due[1].call
    end
  rescue error
    @error ||= error
  end

  # Runs the actions still to come, in order.
  def finish : Nil
    while due = @list_of_actions.shift?
      due[1].call
    end
  end
end

# sqlite3_vfs up to xSleep, which C's default busy handler sleeps with.
@[Link("sqlite3")]
lib LibBusyClock
  struct Vfs
    version : Int32
    file_size : Int32
    longest_path : Int32
    next : Vfs*
    vfs_name : UInt8*
    app_data : Void*
    open : Void*
    delete : Void*
    access : Void*
    full_path : Void*
    dl_open : Void*
    dl_error : Void*
    dl_sym : Void*
    dl_close : Void*
    randomness : Void*
    sleep : (Vfs*, Int32) -> Int32
  end

  fun vfs_find = sqlite3_vfs_find(name : UInt8*) : Vfs*
end

# The engine's busy handler sleeps through this method while its specs run:
# on the running clock, or for real when there is none.
class Grant::SQLiteEngine::BusyWait::Handler
  private def sleep(delay : Time::Span) : Nil
    if clock = BusyClock.running
      clock.wait(delay.total_milliseconds.to_u32)
    else
      ::sleep(delay)
    end
  end
end
