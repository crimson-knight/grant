require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/wrapped_memory"

# The moment of SQLite's "WAL-reset bug" (https://sqlite.org/wal.html#walresetbug),
# forced: a checkpoint has read the log's header, a writer starts the log over,
# and the checkpoint goes on with the header of the old log.
private module LogStartedOver
  alias Engine = Grant::SQLiteEngine
  alias C = Grant::SQLite3::Engine

  # A wal-index that calls a block before a checkpoint reads the count of copied frames,
  # and another when a writer that started the log over has given back the locks
  # it needed for that, the one on read mark 0 last. Once each.
  class WatchedMemory < WrappedMemory
    property before_backfill_read : Proc(Nil)? = nil
    property after_restart : Proc(Nil)? = nil
    @restarted = false
    @checkpointing = false

    def read_u32(offset : Int32) : UInt32
      if offset == Engine::WalIndexLayout::BACKFILL_OFFSET && @checkpointing && (block = @before_backfill_read)
        @before_backfill_read = nil
        block.call
      end
      @memory.read_u32(offset)
    end

    def unlock(slot : Int32, count : Int32 = 1) : Nil
      @memory.unlock(slot, count)
      @checkpointing = false if slot == Engine::WalIndexLayout::CKPT_LOCK
      @restarted = true if count == Engine::WalIndexLayout::READER_COUNT - 1
      if @restarted && slot == Engine::WalIndexLayout.read_lock(0) && (block = @after_restart)
        @after_restart = nil
        block.call
      end
    end

    def lock_exclusive(slot : Int32, count : Int32 = 1) : Bool
      @checkpointing = true if slot == Engine::WalIndexLayout::CKPT_LOCK
      @memory.lock_exclusive(slot, count)
    end
  end

  class WatchedFiles < Engine::FileSystem
    getter memory : WatchedMemory?
    @native : Engine::FileSystem = Engine::FileSystem.native

    def open(path : String) : Engine::DatabaseFile
      @native.open(path)
    end

    def exists?(path : String) : Bool
      @native.exists?(path)
    end

    def delete(path : String) : Nil
      @native.delete(path)
    end

    def open_shared_memory(path : String) : Engine::SharedMemory
      @memory = WatchedMemory.new(@native.open_shared_memory(path))
    end
  end

  # The columns of the one row *sql* gives, or its result code.
  def self.run(connection : C::Database, sql : String) : Array(Int64)
    code, statement = connection.prepare(sql)
    values = [] of Int64
    if code == C::OK_CODE
      while (code = statement.step) == C::ROW_CODE
        values = (0...statement.column_count).map { |index| statement.column_int64(index) }
      end
    end
    message = connection.error_message
    statement.finalize_statement
    raise "#{sql}: #{code} #{message}" unless code == C::DONE_CODE
    values
  end

  # Yields a connection for the checkpoints and one for the writes, on a log
  # of the rows 1 to 12 that is copied whole, and both wal-indexes.
  def self.with_a_copied_log(& : C::Database, C::Database, WatchedMemory, WatchedMemory ->) : Nil
    folder = File.tempname("grant_log_started_over")
    Dir.mkdir(folder)
    path = File.join(File.realpath(folder), "app.db")
    list_of_files = [WatchedFiles.new, WatchedFiles.new]
    checkpointer, writer = list_of_files.map do |files|
      pager = Engine::Pager.open_read_write(files, path)
      connection = C::GrantEngine::Database.new(Engine::Database.new(pager, path))
      connection.exec("PRAGMA journal_mode = WAL").should eq(C::OK_CODE)
      connection
    end
    {"PRAGMA wal_autocheckpoint = 0", "CREATE TABLE t(a, b)", "CREATE INDEX i ON t(a)"}.each { |sql| run(writer, sql) }
    (1..12).each { |row| run(writer, "INSERT INTO t VALUES (#{row}, 'small')") }
    busy, frames, copied = run(checkpointer, "PRAGMA wal_checkpoint")
    {busy, copied}.should eq({0, frames})
    memories = list_of_files.map { |files| files.memory || raise "no wal-index was opened" }
    yield checkpointer, writer, memories[0], memories[1]
    (14..40).each { |row| run(writer, "INSERT INTO t VALUES (#{row}, 'small')") }
    run(checkpointer, "PRAGMA wal_checkpoint").first.should eq(0)
    writer.close
    checkpointer.close
    SQLiteFileCheck.expect_sound(path, 1..40)
  ensure
    FileUtils.rm_rf(folder) if folder
  end
end

# The row 13 lies on pages of its own, which no later row writes again.
private SAVE_THIRTEEN = "INSERT INTO t VALUES (13, zeroblob(20000))"

describe "A checkpoint while another connection starts the log over" do
  it "copies nothing by the header of the old log, and every row reaches the database" do
    answer : Array(Int64) | Exception | Nil = nil
    LogStartedOver.with_a_copied_log do |checkpointer, writer, checkpointers_memory, writers_memory|
      header_read, log_restarted, checkpoint_done = Channel(Nil).new, Channel(Nil).new, Channel(Array(Int64) | Exception).new
      checkpointers_memory.before_backfill_read = -> do
        header_read.send(nil)
        log_restarted.receive
      end
      writers_memory.after_restart = -> do
        log_restarted.send(nil)
        answer = checkpoint_done.receive
      end
      spawn do
        result : Array(Int64) | Exception = begin
          LogStartedOver.run(checkpointer, "PRAGMA wal_checkpoint")
        rescue error
          error
        end
        checkpoint_done.send(result)
      end
      header_read.receive
      LogStartedOver.run(writer, SAVE_THIRTEEN)
    end
    # As C 3.51.3 answers: not busy, the old log's frames, none copied.
    busy, frames, copied = answer.as(Array(Int64))
    {busy, copied}.should eq({0, 0})
    frames.should be > 0
  end

  it "copies the whole new log when it was started over before the header was read" do
    LogStartedOver.with_a_copied_log do |checkpointer, writer, _, _|
      LogStartedOver.run(writer, SAVE_THIRTEEN)
      busy, frames, copied = LogStartedOver.run(checkpointer, "PRAGMA wal_checkpoint")
      {busy, copied}.should eq({0, frames})
    end
  end

  it "keeps every row when the writer has committed to the new log by then" do
    LogStartedOver.with_a_copied_log do |checkpointer, writer, checkpointers_memory, _|
      checkpointers_memory.before_backfill_read = -> { LogStartedOver.run(writer, SAVE_THIRTEEN); nil }
      busy, _, copied = LogStartedOver.run(checkpointer, "PRAGMA wal_checkpoint")
      {busy, copied}.should eq({0, 0})
    end
  end
end
