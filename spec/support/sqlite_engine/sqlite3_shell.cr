require "./reference_library"

# A `sqlite3` process kept open on one database, so a spec can hold a C
# SQLite transaction or read lock while the engine acts, and compare the
# lock outcomes of the two. Each `run` sends SQL and returns what sqlite3
# printed for it (output and errors) once a marker comes back.
class SQLiteEngineShell
  getter path : String
  @process : Process
  @marker = 0

  def initialize(@path : String, *, busy_timeout : Int32 = 0)
    @process = Process.new(SQLiteEngineReferenceLibrary.shell_command, [@path] of String, input: :pipe, output: :pipe, error: :pipe)
    # sqlite3 writes errors to stderr; one reader fiber copies them into
    # the output channel in order with the results.
    @lines = Channel(String).new(1_024)
    spawn { @process.output.each_line { |line| @lines.send(line) } }
    spawn { @process.error.each_line { |line| @lines.send("error: #{line}") } }
    run(".timeout #{busy_timeout}") if busy_timeout > 0
  end

  # Runs *sql* and returns the lines sqlite3 printed for it, errors
  # prefixed with "error: ". Pass `drain_errors: false` when releasing a lock
  # on a signal so the caller can read the release time right when the marker
  # lands, without waiting for late stderr lines.
  def run(sql : String, *, drain_errors : Bool = true) : Array(String)
    @marker += 1
    marker = "-- marker #{@marker} --"
    @process.input.puts(sql)
    @process.input.puts("SELECT '#{marker}';")
    @process.input.flush
    collected = [] of String
    loop do
      line = select
      when received = @lines.receive
        received
      when timeout(30.seconds)
        raise "sqlite3 did not answer #{sql.inspect}; so far: #{collected}"
      end
      break if line == marker
      collected << line
    end
    if drain_errors
      # Errors arrive on their own pipe; give a late one a moment to land.
      sleep 20.milliseconds
      while extra = (select
            when received = @lines.receive then received
            else
              nil
            end)
        collected << extra
      end
    end
    collected
  end

  # Sends *script* (SQL and dot-commands, one per line) and returns at
  # once: sqlite3 runs it on its own clock while the spec acts. The next
  # `run` collects whatever it printed first.
  def send_without_waiting(script : String) : Nil
    @process.input.puts(script)
    @process.input.flush
  end

  # True when the lines name SQLITE_BUSY ("database is locked").
  def self.busy?(lines : Array(String)) : Bool
    lines.any?(&.includes?("database is locked"))
  end

  def close : Nil
    @process.input.puts(".quit")
    @process.input.close
    @process.wait
  end
end
