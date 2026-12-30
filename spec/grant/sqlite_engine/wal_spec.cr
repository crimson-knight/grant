require "spec"
require "file_utils"
require "../../support/sqlite_engine/crash_file"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/reference_library"
require "../../support/sqlite_engine/sqlite3_shell"

private alias Engine = Grant::SQLiteEngine

private def values(*list) : Array(Engine::Value)
  list.to_a.map(&.as(Engine::Value))
end

# The folder of this file's databases, removed when the run ends.
Spec.after_suite { FileUtils.rm_rf(Path[Dir.tempdir] / "grant-sqlite-engine-wal-#{Process.pid}") }

# A fresh database path in a directory of this spec run.
private def wal_database(name : String) : String
  directory = Path[Dir.tempdir] / "grant-sqlite-engine-wal-#{Process.pid}"
  Dir.mkdir_p(directory)
  path = (directory / "#{name}.db").to_s
  %w[-wal -shm -journal].each { |suffix| File.delete?("#{path}#{suffix}") }
  File.delete?(path)
  path
end

private def sqlite3(path : String, sql : String) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(SQLiteEngineReferenceLibrary.shell_command, [path, sql], output: output, error: error)
  raise "sqlite3 failed: #{error}" unless status.success? && error.empty?
  output.to_s
end

private def open_wal(path : String, wal_autocheckpoint : Int32 = 1000) : Engine::Database
  Engine::Database.open(path, read_write: true, journal_mode: Engine::JournalMode::Wal, wal_autocheckpoint: wal_autocheckpoint)
end

private def header_bytes(path : String) : Bytes
  bytes = Bytes.new(100)
  File.open(path, "rb", &.read_fully(bytes))
  bytes
end

# Two copies of a database whose log C left with two frames (a CREATE
# TABLE, committed by the second), their logs cut after *frames* frames:
# one for C to open, one for Grant.
private def copies_with_cut_log(frames : UInt8) : {String, String}
  source = wal_database("cut_after_#{frames}")
  copies = {wal_database("cut_after_#{frames}_c"), wal_database("cut_after_#{frames}_grant")}
  shell = SQLiteEngineShell.new(source)
  shell.run("PRAGMA journal_mode=WAL; CREATE TABLE t(a);")
  copies.each do |copy|
    File.copy(source, copy)
    File.copy("#{source}-wal", "#{copy}-wal")
    File.open("#{copy}-wal", "r+b") do |log|
      log.size.should eq(32 + 2 * (24 + 4096))
      log.truncate(32 + frames.to_u32 * (24 + 4096))
    end
  end
  shell.close
  copies
end

# The first copy of the wal-index header of the open database at *path*
# (48 bytes, https://sqlite.org/walformat.html), in hexadecimal.
private def index_header(path : String) : String
  bytes = Bytes.new(48)
  File.open("#{path}-shm", "rb", &.read_fully(bytes))
  bytes.hexstring
end

# The names of the tables C and Grant each read from a log cut after
# *frames* frames, with the wal-index header each builds from it.
private def recovered_by_c_and_grant(frames : UInt8) : { {Array(String), String}, {Array(String), String} }
  c_path, grant_path = copies_with_cut_log(frames)
  shell = SQLiteEngineShell.new(c_path)
  c_tables = shell.run("SELECT name FROM sqlite_schema;")
  c_header = index_header(c_path)
  shell.close
  database = Engine::Database.open(grant_path, read_write: true)
  grant_tables = database.schema.list_of_tables.map(&.object_name)
  grant_header = index_header(grant_path)
  database.close
  { {c_tables, c_header}, {grant_tables, grant_header} }
end

private def engine_rows(database : Engine::Database, table : String) : Array(Array(Engine::Value))
  database.rows(table).map(&.values)
end

describe "Grant::SQLiteEngine WAL mode" do
  describe "#journal_mode=" do
    it "writes 2 into header bytes 18 and 19, as C does, and back to 1 when the WAL is left" do
      path = wal_database("switch")
      database = open_wal(path)
      database.journal_mode.should eq(Engine::JournalMode::Wal)
      header_bytes(path)[18, 2].should eq(Bytes[2, 2])
      sqlite3(path, "PRAGMA journal_mode;").should eq("wal\n")
      database.journal_mode = Engine::JournalMode::Delete
      header_bytes(path)[18, 2].should eq(Bytes[1, 1])
      File.exists?("#{path}-wal").should be_false
      File.exists?("#{path}-shm").should be_false
      database.close
      sqlite3(path, "PRAGMA journal_mode;").should eq("delete\n")
    end

    it "opens a database C put in WAL mode in WAL mode" do
      path = wal_database("c_wal")
      sqlite3(path, "PRAGMA journal_mode=WAL; CREATE TABLE t(a); INSERT INTO t VALUES (1);")
      database = Engine::Database.open(path, read_write: true)
      database.journal_mode.should eq(Engine::JournalMode::Wal)
      engine_rows(database, "t").should eq([values(1_i64)])
      database.close
    end

    # The switch's lock waits share one busy budget, started over for it,
    # as a statement's are (#216).
    context "at the boundary: a busy handler used up before, and a reader that lets go within busy_timeout" do
      it "starts the handler over, waits for the reader and switches" do
        path = wal_database("used_up_handler")
        sqlite3(path, "CREATE TABLE t(a); INSERT INTO t VALUES (1);")
        database = Engine::Database.open(path, read_write: true)
        shell : SQLiteEngineShell? = nil
        stop = false
        received = true
        released = Channel({Bool, Time::Instant, Time::Instant, String}).new(1)
        begin
          reader_shell = SQLiteEngineShell.new(path)
          shell = reader_shell
          timeout = 2.seconds
          database.pager.busy_timeout = timeout
          while database.pager.busy_handler.waited_for_another_try?
          end
          reader_shell.run("BEGIN; SELECT count(*) FROM t;", drain_errors: false)
          # Release the reader on a signal only after the switch has started
          # its write transaction and yielded on the restarted busy handler.
          received = false
          spawn do
            begin
              until database.pager.in_write_transaction? || stop
                sleep 1.millisecond
              end
              if stop
                now = Time.instant
                released.send({false, now, now, ""})
              else
                signaled_at = Time.instant
                reader_shell.run("COMMIT;", drain_errors: false)
                released.send({true, signaled_at, Time.instant, ""})
              end
            rescue error : Exception
              now = Time.instant
              released.send({false, now, now, error.message || error.class.name})
            end
          end
          database.journal_mode = Engine::JournalMode::Wal
          switched_at = Time.instant
          stop = true
          reader_released, signaled_at, released_at, release_error = select
          when result = released.receive
            result
          when timeout(35.seconds)
            now = Time.instant
            {false, now, now, "reader release fiber did not answer within 35 seconds"}
          end
          received = true
          release_error.should eq("")
          reader_released.should be_true
          switched_at.should be >= signaled_at
          (switched_at - released_at).should be < timeout
          database.journal_mode.should eq(Engine::JournalMode::Wal)
        ensure
          stop = true
          unless received
            select
            when released.receive
            when timeout(35.seconds)
            end
          end
          if close_shell = shell
            close_shell.close
          end
          database.close
        end
      end
    end

    context "just past the boundary: another connection holds RESERVED" do
      it "refuses the switch at once, as C's sqlite3BtreeSetVersion does from a read transaction" do
        path = wal_database("reserved_held")
        sqlite3(path, "CREATE TABLE t(a); INSERT INTO t VALUES (1);")
        database = Engine::Database.open(path, read_write: true)
        shell : SQLiteEngineShell? = nil
        begin
          writer_shell = SQLiteEngineShell.new(path)
          shell = writer_shell
          database.pager.busy_timeout = 1.second
          writer_shell.run("BEGIN IMMEDIATE; INSERT INTO t VALUES (2);")
          started = Time.instant
          expect_raises(Engine::Busy, "database is locked") { database.journal_mode = Engine::JournalMode::Wal }
          # 500 ms leaves room for scheduling jitter on loaded runners while
          # still staying well below the 1-second busy_timeout if it ran.
          (Time.instant - started).should be < 500.milliseconds
          database.journal_mode.should_not eq(Engine::JournalMode::Wal)
        ensure
          if close_shell = shell
            close_shell.run("COMMIT;")
            close_shell.close
          end
          database.close
        end
      end
    end
  end

  describe "the -wal and -shm files" do
    it "commits frames C reads while the engine still has the database open" do
      path = wal_database("frames")
      database = open_wal(path, wal_autocheckpoint: 0)
      database.create_table("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)")
      database.create_index("CREATE INDEX i ON t(b)")
      database.transaction do |writer|
        200.times { |number| writer.insert("t", nil, values(nil, "row #{number}" * 20)) }
      end
      File.size("#{path}-wal").should be > 32
      File.size(path).should eq(4096)
      sqlite3(path, "PRAGMA integrity_check; SELECT count(*), sum(a) FROM t;").should eq("ok\n200|20100\n")
      database.close
      File.exists?("#{path}-wal").should be_false
      SQLiteFileCheck.expect_sound(path, (0...200).map { |number| "row #{number}" * 20 }, column: "b")
    end

    it "reads what C commits to the WAL while the engine holds the database open" do
      path = wal_database("c_frames")
      database = open_wal(path)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      sqlite3(path, "INSERT INTO t VALUES (1), (2); INSERT INTO t VALUES (3);")
      # The engine's SHARED lock kept C from checkpointing and deleting the WAL.
      File.size("#{path}-wal").should be > 32
      engine_rows(database, "t").should eq([values(1_i64), values(2_i64), values(3_i64)])
      database.insert("t", nil, values(4_i64))
      sqlite3(path, "SELECT group_concat(a) FROM t;").should eq("1,2,3,4\n")
      database.close
      SQLiteFileCheck.expect_sound(path, {1, 2, 3, 4})
    end

    it "keeps a reader on one snapshot while another connection commits" do
      path = wal_database("snapshot")
      writer = open_wal(path)
      writer.create_table("CREATE TABLE t(a)")
      writer.create_index("CREATE INDEX i ON t(a)")
      writer.insert("t", nil, values(1_i64))
      reader = Engine::Database.open(path, read_write: true)
      reader.pager.with_read_lock do
        reader.rows("t").size.should eq(1)
        writer.insert("t", nil, values(2_i64))
        sqlite3(path, "INSERT INTO t VALUES (3);")
        reader.rows("t").size.should eq(1)
      end
      reader.rows("t").size.should eq(3)
      reader.close
      writer.close
      SQLiteFileCheck.expect_sound(path, {1, 2, 3})
    end
  end

  describe "#checkpoint" do
    it "reports busy, log and checkpointed frames as C's PRAGMA wal_checkpoint does" do
      engine_path = wal_database("ckpt_engine")
      c_path = wal_database("ckpt_c")
      database = open_wal(engine_path, wal_autocheckpoint: 0)
      database.create_table("CREATE TABLE t(a)")
      5.times { |number| database.insert("t", nil, values(number.to_i64)) }
      passive = database.checkpoint
      truncate = database.checkpoint(Engine::CheckpointMode::Truncate)
      database.close
      c_result = sqlite3(c_path, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t(a); " \
                                 "INSERT INTO t VALUES (0); INSERT INTO t VALUES (1); INSERT INTO t VALUES (2); " \
                                 "INSERT INTO t VALUES (3); INSERT INTO t VALUES (4); PRAGMA wal_checkpoint; PRAGMA wal_checkpoint(TRUNCATE);")
      c_result.should eq("wal\n0\n0|#{passive.log_frames}|#{passive.checkpointed_frames}\n" \
                         "#{truncate.busy ? 1 : 0}|#{truncate.log_frames}|#{truncate.checkpointed_frames}\n")
      truncate.log_frames.should eq(0)
    end

    it "copies no frame a C reader still needs and finishes once it leaves" do
      path = wal_database("ckpt_reader")
      database = open_wal(path, wal_autocheckpoint: 0)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      database.insert("t", nil, values(1_i64))
      shell = SQLiteEngineShell.new(path)
      shell.run("BEGIN; SELECT count(*) FROM t;").should eq(["1"])
      database.insert("t", nil, values(2_i64))
      result = database.checkpoint(Engine::CheckpointMode::Restart)
      result.busy.should be_true
      result.checkpointed_frames.should be < result.log_frames
      shell.run("SELECT count(*) FROM t; COMMIT;").should eq(["1"])
      result = database.checkpoint(Engine::CheckpointMode::Restart)
      result.busy.should be_false
      result.checkpointed_frames.should eq(result.log_frames)
      shell.close
      database.close
      SQLiteFileCheck.expect_sound(path, {1, 2})
    end

    context "at the boundary: a transaction that has only read" do
      it "copies every frame and reads on" do
        path = wal_database("ckpt_in_read")
        database = open_wal(path, wal_autocheckpoint: 0)
        database.create_table("CREATE TABLE t(a)")
        database.create_index("CREATE INDEX i ON t(a)")
        database.insert("t", nil, values(1_i64))
        database.pager.with_read_lock do
          result = database.checkpoint
          result.busy.should be_false
          result.checkpointed_frames.should eq(result.log_frames)
          database.rows("t").size.should eq(1)
        end
        database.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end

    context "just past the boundary: a transaction that has written" do
      it "is refused, and the transaction still commits" do
        path = wal_database("ckpt_in_write")
        database = open_wal(path, wal_autocheckpoint: 0)
        database.create_table("CREATE TABLE t(a)")
        database.create_index("CREATE INDEX i ON t(a)")
        database.transaction do
          database.insert("t", nil, values(1_i64))
          expect_raises(Engine::Error, "database table is locked") { database.checkpoint }
        end
        database.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end
  end

  describe "locks shared with C" do
    it "refuses a write while C holds the WAL write lock, and writes once C commits" do
      path = wal_database("write_lock")
      database = open_wal(path)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      shell = SQLiteEngineShell.new(path)
      shell.run("BEGIN IMMEDIATE; INSERT INTO t VALUES (1);").should be_empty
      expect_raises(Engine::Busy) { database.insert("t", nil, values(2_i64)) }
      shell.run("COMMIT;").should be_empty
      database.insert("t", nil, values(2_i64))
      engine_rows(database, "t").should eq([values(1_i64), values(2_i64)])
      shell.close
      database.close
      SQLiteFileCheck.expect_sound(path, {1, 2})
    end

    it "makes C wait for the engine's write transaction, as two C connections would" do
      path = wal_database("engine_writes")
      database = open_wal(path)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      shell = SQLiteEngineShell.new(path)
      database.pager.begin_write
      SQLiteEngineShell.busy?(shell.run("INSERT INTO t VALUES (1);")).should be_true
      shell.run("SELECT count(*) FROM t;").should eq(["0"])
      database.pager.rollback
      shell.run("INSERT INTO t VALUES (1);").should be_empty
      shell.close
      database.close
      SQLiteFileCheck.expect_sound(path, {1})
    end

    it "answers a stale snapshot's write with busy, as C's SQLITE_BUSY_SNAPSHOT" do
      path = wal_database("stale")
      database = open_wal(path)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      database.pager.acquire_read_lock
      database.rows("t")
      sqlite3(path, "INSERT INTO t VALUES (1);")
      expect_raises(Engine::BusySnapshot) { database.pager.begin_write(refresh_snapshot: false) }
      database.pager.release_read_lock
      database.insert("t", nil, values(2_i64))
      database.close
      SQLiteFileCheck.expect_sound(path, {1, 2})
    end

    it "refuses to leave WAL mode while C has the database open" do
      path = wal_database("leave_busy")
      database = open_wal(path)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      shell = SQLiteEngineShell.new(path)
      shell.run("SELECT count(*) FROM t;").should eq(["0"])
      expect_raises(Engine::Busy) { database.journal_mode = Engine::JournalMode::Delete }
      database.journal_mode.should eq(Engine::JournalMode::Wal)
      shell.close
      database.journal_mode = Engine::JournalMode::Delete
      database.close
      SQLiteFileCheck.expect_sound(path, [] of Int64)
    end
  end

  describe "recovery" do
    it "rebuilds the wal-index from the WAL after a crash, keeping committed frames only" do
      path = wal_database("recover")
      database = open_wal(path, wal_autocheckpoint: 0)
      database.create_table("CREATE TABLE t(a)")
      3.times { |number| database.insert("t", nil, values(number.to_i64)) }
      copy = wal_database("recover_copy")
      File.copy(path, copy)
      File.copy("#{path}-wal", "#{copy}-wal")
      # A torn last frame: the copy loses the end of the WAL.
      File.open("#{copy}-wal", "r+b") { |file| file.truncate(file.size - 100) }
      database.close
      reopened = Engine::Database.open(copy, read_write: true)
      engine_rows(reopened, "t").should eq([values(0_i64), values(1_i64)])
      reopened.close
      sqlite3(copy, "PRAGMA integrity_check; SELECT group_concat(a) FROM t;").should eq("ok\n0,1\n")
    end

    context "at the boundary: a log cut just before its first commit frame" do
      it_with_the_reference_library "reads no table and starts the frame checksums from the log header's, as C does" do
        by_c, by_grant = recovered_by_c_and_grant(frames: 1_u8)
        by_grant.should eq(by_c)
        tables, header = by_grant
        tables.should be_empty
        # Bytes 16 to 23, the last valid frame and the database's pages, are
        # zero; bytes 24 to 31, the checksum, are not.
        header[32, 16].should eq("0" * 16)
        header[48, 16].should_not eq("0" * 16)
      end
    end

    context "just past the boundary: a log that ends with its first commit frame" do
      it "reads the committed table and goes on from that frame's checksum, as C does" do
        by_c, by_grant = recovered_by_c_and_grant(frames: 2_u8)
        by_grant.should eq(by_c)
        by_grant.first.should eq(["t"])
      end
    end
  end

  describe "two connections of one process" do
    it "lets one write while the other reads, and both see the commit afterward" do
      path = wal_database("two")
      first = open_wal(path)
      first.create_table("CREATE TABLE t(a)")
      first.create_index("CREATE INDEX i ON t(a)")
      second = Engine::Database.open(path, read_write: true)
      second.insert("t", nil, values(1_i64))
      first.insert("t", nil, values(2_i64))
      engine_rows(first, "t").should eq(engine_rows(second, "t"))
      second.close
      # The first connection still holds its locks after the second closes.
      File.exists?("#{path}-wal").should be_true
      shell = SQLiteEngineShell.new(path)
      SQLiteEngineShell.busy?(shell.run("PRAGMA journal_mode=DELETE;")).should be_true
      shell.close
      first.close
      SQLiteFileCheck.expect_sound(path, {1, 2})
    end
  end
end
