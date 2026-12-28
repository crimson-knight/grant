{% skip_file if flag?(:win32) %}

require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/sqlite3_shell"
require "../../support/sqlite_engine/counting_file_system"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/folder_syncs"

# What a connection does when another file, or none, stands at its
# database's path: C SQLite's databaseIsUnmoved (pager.c). Compare Grant
# with the sqlite3 shell for statements and libsqlite3 for backup results.
#
# macOS and Linux only. Windows asks nothing (see `DatabaseFile#moved_from?`).
private module ReplacedFile
  alias Engine = Grant::SQLite3::Engine

  # The connection whose file is moved.
  abstract class Holder
    # The rows of *sql* as `sqlite3` prints them, or "refused: <message>".
    abstract def run(sql : String) : Array(String)
    abstract def close : Nil
  end

  class CHolder < Holder
    @shell : SQLiteEngineShell

    def initialize(path : String)
      @shell = SQLiteEngineShell.new(path)
    end

    def run(sql : String) : Array(String)
      @shell.run("#{sql};").map do |line|
        next line unless line.starts_with?("error:")
        "refused: #{line.sub(/^error: .*?(near line \d+|stepping): /, "").sub(/ \(\d+\)$/, "")}"
      end
    end

    def close : Nil
      @shell.close
    end
  end

  class GrantHolder < Holder
    getter connection : Engine::Database

    def initialize(path : String)
      code, @connection = Engine::GrantEngine.new.open(path)
      raise "open failed: #{@connection.error_message}" unless code == Engine::OK_CODE
    end

    def run(sql : String) : Array(String)
      code, statement = @connection.prepare(sql)
      return ["refused: #{@connection.error_message}"] unless code == Engine::OK_CODE
      list_of_rows = [] of String
      while (code = statement.step) == Engine::ROW_CODE
        list_of_rows << (0...statement.column_count).join('|') { |index| statement.column_text(index) }
      end
      statement.finalize_statement
      list_of_rows << "refused: #{@connection.error_message}" unless code == Engine::DONE_CODE
      list_of_rows
    end

    def close : Nil
      @connection.close
    end
  end

  LIST_OF_HOLDERS = {"C SQLite", "Grant's engine"}
  REFUSED         = ["refused: attempt to write a readonly database"]

  def self.hold(holder : String, path : String) : Holder
    holder == "C SQLite" ? CHolder.new(path) : GrantHolder.new(path)
  end

  def self.in_a_folder(& : String ->) : Nil
    folder = File.tempname("grant_replaced_file")
    Dir.mkdir(folder)
    yield File.realpath(folder)
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  # A database in *journal_mode* holding *row* in table t, closed by the
  # program that made it.
  def self.create(path : String, journal_mode : String, row : String) : Nil
    shell = SQLiteEngineShell.new(path)
    shell.run("PRAGMA journal_mode = #{journal_mode}; CREATE TABLE t(a); CREATE INDEX t_a ON t(a); INSERT INTO t VALUES ('#{row}');")
    shell.close
  end

  # A second program that saves *row* and leaves it in the log, as one that
  # is stopped before it checkpoints does.
  def self.save_in_the_log(path : String, row : String) : Nil
    shell = SQLiteEngineShell.new(path)
    shell.run(".dbconfig no_ckpt_on_close on")
    shell.run("INSERT INTO t VALUES ('#{row}');")
    shell.close
  end

  # Checks that no lock stays held on *path* after a connection closes.
  def self.expect_unlocked(path : String) : Nil
    probe = Grant::SQLiteEngine::FileSystem.native.open(path)
    begin
      probe.lock(Grant::SQLiteEngine::LockLevel::Exclusive).should be_true
    ensure
      probe.close
    end
  end

  # C SQLite reads the whole database at *path*, which holds *list_of_rows*.
  def self.expect_rows(path : String, list_of_rows : Array(String)) : Nil
    SQLiteFileCheck.expect_sound(path, list_of_rows)
  end

  # The log and the wal-index beside *path*, by the files they are now.
  def self.log_files(path : String) : Array(File::Info?)
    ["#{path}-wal", "#{path}-shm"].map { |name| File.info?(name) }
  end

  def self.expect_same_log_files(path : String, list_of_before : Array(File::Info?)) : Nil
    log_files(path).zip(list_of_before) do |after, before|
      if after && before
        after.same_file?(before).should be_true
      else
        fail "expected both -wal and -shm log files to exist"
      end
    end
  end

  def self.expect_moved_refusal(engine : Engine, & : Engine::Database, String -> Int32) : Nil
    in_a_folder do |folder|
      path, source = File.join(folder, "app.db"), File.join(folder, "source.db")
      create(path, "DELETE", "old")
      create(source, "DELETE", "source")
      code, target = engine.open(path)
      code.should eq(Engine::OK_CODE)
      begin
        target.exec("SELECT a FROM t").should eq(Engine::OK_CODE)
        File.rename(path, "#{path}.away")
        result = yield target, source
        target.error_message.should eq("attempt to write a readonly database")
        target.error_code.should eq(8)
        target.extended_error_code.should eq(1032)
        result.should eq(1032)
        File.exists?("#{path}-journal").should be_false
      ensure
        target.close.should eq(Engine::OK_CODE)
      end
      expect_rows("#{path}.away", ["old"])
      expect_rows(source, ["source"])
    end
  end

  # What stands at the path a connection opened its database by.
  enum Place : UInt8
    Same
    Returned
    Missing
    ZeroBytes
    AnotherDatabase

    def moved? : Bool
      missing? || zero_bytes? || another_database?
    end
  end

  # The database the connection holds.
  enum Original : UInt8
    WithLog
    WithJournal
    WithoutPage
  end

  # What the connection does next.
  enum Step : UInt8
    Write
    LeaveLog
    Close
  end

  # One situation, with the rules for it in `#accepted?` and `#own_log_removed?`.
  record Situation, original : Original, place : Place, step : Step do
    # A moved database refuses to leave WAL mode and to start a rollback
    # journal. One without a page may start it when a file stands at the path.
    def accepted? : Bool
      return true if step.close? || !place.moved?
      return false if step.leave_log?
      original.with_log? || (original.without_page? && !place.missing?)
    end

    # The last connection removes the log only while its file is at the path.
    def own_log_removed? : Bool
      original.with_log? && !step.write? && !place.moved?
    end

    # Goes through the situation with Grant's engine and checks its rules.
    # Then the file returns, and an open connection writes again.
    def check(folder : String) : Nil
      path = File.join(folder, "app.db")
      prepare(path)
      holder = GrantHolder.new(path)
      closed = false
      begin
        holder.run(first_statement)
        move(path)
        before = standing_at(path)
        list_of_log_files = ReplacedFile.log_files(path)
        answer = take_step(holder, 1_u8)
        closed = step.close?
        {self, answer}.should eq({self, expected_answer})
        {self, standing_at(path)}.should eq({self, before}) if place.moved?
        if own_log_removed?
          {self, ReplacedFile.log_files(path)}.should eq({self, [nil, nil]})
        elsif original.with_log?
          ReplacedFile.expect_same_log_files(path, list_of_log_files)
        end
        File.rename("#{path}.away", path) if place.moved?
        {self, holder.run(write_statement(2_u8))}.should eq({self, [] of String}) unless closed
      ensure
        holder.close unless closed
      end
    end

    private def prepare(path : String) : Nil
      case original
      in .with_log?     then ReplacedFile.create(path, "WAL", "old")
      in .with_journal? then ReplacedFile.create(path, "DELETE", "old")
      in .without_page? then File.write(path, "")
      end
    end

    private def first_statement : String
      return "SELECT 1" if original.without_page?
      original.with_log? ? "INSERT INTO t VALUES ('first')" : "SELECT a FROM t"
    end

    private def move(path : String) : Nil
      return if place.same?
      File.rename(path, "#{path}.away")
      case place
      in .returned?         then File.rename("#{path}.away", path)
      in .zero_bytes?       then File.write(path, "")
      in .another_database? then put_another_database(path)
      in .same?, .missing?
      end
    end

    private def put_another_database(path : String) : Nil
      ReplacedFile.create("#{path}.new", original.with_log? ? "WAL" : "DELETE", "new")
      File.rename("#{path}.new", path)
    end

    private def standing_at(path : String) : Bytes?
      File.open(path, "rb", &.getb_to_end) if File.exists?(path)
    end

    private def write_statement(number : UInt8) : String
      original.without_page? ? "CREATE TABLE t#{number}(a)" : "INSERT INTO t VALUES ('#{number}')"
    end

    private def take_step(holder : GrantHolder, number : UInt8) : Array(String)
      case step
      in .write?     then holder.run(write_statement(number))
      in .leave_log? then holder.run("PRAGMA journal_mode = DELETE")
      in .close?
        holder.close
        [] of String
      end
    end

    private def expected_answer : Array(String)
      return REFUSED unless accepted?
      step.leave_log? ? ["delete"] : [] of String
    end
  end

  def self.each_situation(& : Situation ->) : Nil
    Original.each do |original|
      Place.each do |place|
        Step.each do |step|
          next if step.leave_log? && !original.with_log?
          yield Situation.new(original, place, step)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  it "keeps the rules of a moved database in every situation" do
    count = 0_u8
    ReplacedFile.each_situation do |situation|
      ReplacedFile.in_a_folder { |folder| situation.check(folder) }
      count += 1
    end
    count.should eq(35)
  end

  describe "#close" do
    it "removes the log of a database that stayed at its path" do
      ReplacedFile.in_a_folder do |folder|
        path = File.join(folder, "app.db")
        ReplacedFile.create(path, "WAL", "old")
        holder = ReplacedFile::GrantHolder.new(path)
        holder.run("INSERT INTO t VALUES ('kept')")
        holder.close
        ReplacedFile.log_files(path).should eq([nil, nil])
        ReplacedFile.expect_rows(path, ["kept", "old"])
      end
    end

    ReplacedFile::LIST_OF_HOLDERS.each do |name|
      context "with #{name} holding a WAL database that is replaced" do
        it "keeps every row and both log files when the new file joins the old log" do
          ReplacedFile.in_a_folder do |folder|
            path, incoming = File.join(folder, "app.db"), File.join(folder, "incoming.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.create(incoming, "WAL", "new 1")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT a FROM t").should eq(["old"])
            File.rename(incoming, path)
            ReplacedFile.save_in_the_log(path, "new 2")
            list_of_log_files = ReplacedFile.log_files(path)
            holder.close
            ReplacedFile.expect_same_log_files(path, list_of_log_files)
            ReplacedFile.expect_rows(path, ["new 1", "new 2"])
          end
        end

        it "keeps the log files the new database made for itself" do
          ReplacedFile.in_a_folder do |folder|
            path, incoming = File.join(folder, "app.db"), File.join(folder, "incoming.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.create(incoming, "WAL", "new 1")
            holder = ReplacedFile.hold(name, path)
            holder.run("INSERT INTO t VALUES ('old 2')")
            {path, "#{path}-wal", "#{path}-shm"}.each { |file| File.delete(file) }
            File.rename(incoming, path)
            ReplacedFile.save_in_the_log(path, "new 2")
            list_of_log_files = ReplacedFile.log_files(path)
            holder.close
            ReplacedFile.expect_same_log_files(path, list_of_log_files)
            ReplacedFile.expect_rows(path, ["new 1", "new 2"])
          end
        end
      end

      context "with #{name} holding a WAL database that is moved" do
        it "keeps both log files when nothing is put at the path" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            ReplacedFile.create(path, "WAL", "old")
            holder = ReplacedFile.hold(name, path)
            holder.run("INSERT INTO t VALUES ('kept')")
            list_of_log_files = ReplacedFile.log_files(path)
            File.delete(path)
            holder.close
            ReplacedFile.expect_same_log_files(path, list_of_log_files)
            File.exists?(path).should be_false
          end
        end

        it "checkpoints and removes the log when the file is back at close" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            ReplacedFile.create(path, "WAL", "old")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT a FROM t")
            File.rename(path, "#{path}.away")
            holder.run("INSERT INTO t VALUES ('kept')").should be_empty
            File.rename("#{path}.away", path)
            holder.close
            ReplacedFile.log_files(path).should eq([nil, nil])
            ReplacedFile.expect_rows(path, ["kept", "old"])
          end
        end

        it "skips the log and folder sync at close when replaced before its first sync" do
          ReplacedFile.in_a_folder do |folder|
            path, incoming = File.join(folder, "app.db"), File.join(folder, "incoming.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.create(incoming, "WAL", "new 1")
            ReplacedFile.save_in_the_log(path, "in log")
            SQLiteEngineFolderSyncs.record do |recorder|
              holder = ReplacedFile.hold(name, path)
              closed = false
              begin
                holder.run("PRAGMA synchronous = NORMAL").should be_empty
                holder.run("INSERT INTO t VALUES ('more')").should be_empty
                recorder.list_of_calls.should be_empty
                {path, "#{path}-wal", "#{path}-shm"}.each { |file| File.delete(file) }
                File.rename(incoming, path)
                ReplacedFile.save_in_the_log(path, "new 2")
                list_of_log_files = ReplacedFile.log_files(path)
                holder.close
                closed = true
                recorder.list_of_calls.should be_empty
                ReplacedFile.expect_same_log_files(path, list_of_log_files)
                ReplacedFile.expect_rows(path, ["new 1", "new 2"])
              ensure
                holder.close unless closed
              end
            end
          end
        end

        it "syncs the log and its folder at close when returned before its first sync" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.save_in_the_log(path, "in log")
            SQLiteEngineFolderSyncs.record do |recorder|
              holder = ReplacedFile.hold(name, path)
              closed = false
              begin
                holder.run("PRAGMA synchronous = NORMAL").should be_empty
                holder.run("INSERT INTO t VALUES ('more')").should be_empty
                recorder.list_of_calls.should be_empty
                File.rename(path, "#{path}.away")
                File.rename("#{path}.away", path)
                holder.close
                closed = true
                if holder.is_a?(ReplacedFile::GrantHolder)
                  recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
                end
                ReplacedFile.log_files(path).should eq([nil, nil])
                ReplacedFile.expect_rows(path, ["in log", "more", "old"])
                ReplacedFile.expect_unlocked(path)
              ensure
                holder.close unless closed
              end
            end
          end
        end

        {"PASSIVE", "TRUNCATE"}.each do |mode|
          it "writes, runs a #{mode} checkpoint into the moved file and keeps the log at close" do
            ReplacedFile.in_a_folder do |folder|
              path = File.join(folder, "app.db")
              ReplacedFile.create(path, "WAL", "old")
              holder = ReplacedFile.hold(name, path)
              holder.run("SELECT a FROM t")
              File.rename(path, "#{path}.away")
              holder.run("INSERT INTO t VALUES ('kept')").should be_empty
              holder.run("SELECT a FROM t ORDER BY a").should eq(["kept", "old"])
              holder.run("PRAGMA wal_checkpoint(#{mode})").should eq([mode == "TRUNCATE" ? "0|0|0" : "0|2|2"])
              holder.close
              ReplacedFile.log_files(path).compact.size.should eq(2)
              ReplacedFile.expect_rows("#{path}.away", ["kept", "old"])
            end
          end
        end
      end

      context "with #{name}, a database opened through a link" do
        it "keeps the new log when the file the link leads to is replaced" do
          ReplacedFile.in_a_folder do |folder|
            path, incoming, link = File.join(folder, "app.db"), File.join(folder, "incoming.db"), File.join(folder, "link.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.create(incoming, "WAL", "new 1")
            File.symlink(path, link)
            holder = ReplacedFile.hold(name, link)
            holder.run("SELECT a FROM t").should eq(["old"])
            File.rename(incoming, path)
            ReplacedFile.save_in_the_log(path, "new 2")
            list_of_log_files = ReplacedFile.log_files(path)
            holder.close
            ReplacedFile.expect_same_log_files(path, list_of_log_files)
            ReplacedFile.expect_rows(path, ["new 1", "new 2"])
          end
        end

        it "removes its own log when only the link is led elsewhere" do
          ReplacedFile.in_a_folder do |folder|
            path, other, link = File.join(folder, "app.db"), File.join(folder, "other.db"), File.join(folder, "link.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.create(other, "WAL", "other")
            File.symlink(path, link)
            holder = ReplacedFile.hold(name, link)
            holder.run("INSERT INTO t VALUES ('kept')")
            File.delete(link)
            File.symlink(other, link)
            holder.close
            ReplacedFile.log_files(path).should eq([nil, nil])
            ReplacedFile.expect_rows(path, ["kept", "old"])
          end
        end
      end
    end

    context "at the boundary: a custom file system whose database path is emptied" do
      it "checkpoints and removes the log, as before" do
        file_system = SQLiteEngineCountingFileSystem.new
        database = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(file_system, "app.db"))
        database.journal_mode = Grant::SQLiteEngine::JournalMode::Wal
        file_system.delete("app.db")
        database.close
        file_system.exists?("app.db-wal").should be_false
      end
    end

    context "just past the boundary: an attached database is replaced and the main one is not" do
      ReplacedFile::LIST_OF_HOLDERS.each do |name|
        it "with #{name}, keeps the attached log and removes the main one" do
          ReplacedFile.in_a_folder do |folder|
            path, other, incoming = File.join(folder, "app.db"), File.join(folder, "other.db"), File.join(folder, "incoming.db")
            ReplacedFile.create(path, "WAL", "old")
            ReplacedFile.create(other, "WAL", "attached")
            ReplacedFile.create(incoming, "WAL", "new 1")
            holder = ReplacedFile.hold(name, path)
            holder.run("ATTACH '#{other}' AS aux")
            holder.run("INSERT INTO main.t VALUES ('kept')")
            holder.run("SELECT a FROM aux.t").should eq(["attached"])
            File.rename(incoming, other)
            ReplacedFile.save_in_the_log(other, "new 2")
            list_of_log_files = ReplacedFile.log_files(other)
            holder.close
            ReplacedFile.expect_same_log_files(other, list_of_log_files)
            ReplacedFile.expect_rows(other, ["new 1", "new 2"])
            ReplacedFile.log_files(path).should eq([nil, nil])
            File.exists?("#{path}-wal").should_not be_true
          end
        end
      end
    end
  end

  describe "#begin_write" do
    ReplacedFile::LIST_OF_HOLDERS.each do |name|
      context "with #{name}, a rollback-journal database that is moved" do
        it "refuses each write, leaves the new file alone, and writes again once the file is back" do
          ReplacedFile.in_a_folder do |folder|
            path, incoming = File.join(folder, "app.db"), File.join(folder, "incoming.db")
            ReplacedFile.create(path, "DELETE", "old")
            ReplacedFile.create(incoming, "DELETE", "new 1")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT a FROM t").should eq(["old"])
            File.rename(path, "#{path}.away")
            File.rename(incoming, path)
            holder.run("INSERT INTO t VALUES ('refused')").should eq(ReplacedFile::REFUSED)
            holder.run("UPDATE t SET a = 'none' WHERE a = 'absent'").should be_empty
            holder.run("BEGIN").should be_empty
            holder.run("INSERT INTO t VALUES ('refused')").should eq(ReplacedFile::REFUSED)
            holder.run("CREATE TABLE u(a)").should eq(ReplacedFile::REFUSED)
            holder.run("COMMIT").should be_empty
            holder.run("PRAGMA journal_mode = WAL").should eq(ReplacedFile::REFUSED)
            holder.run("SELECT a FROM t").should eq(["old"])
            File.exists?("#{path}-journal").should be_false
            ReplacedFile.expect_rows(path, ["new 1"])
            File.rename(path, incoming)
            File.rename("#{path}.away", path)
            holder.run("INSERT INTO t VALUES ('kept')").should be_empty
            holder.close
            ReplacedFile.expect_rows(path, ["kept", "old"])
          end
        end

        it "refuses a write after the path is deleted" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            ReplacedFile.create(path, "DELETE", "old")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT a FROM t")
            File.delete(path)
            holder.run("INSERT INTO t VALUES ('refused')").should eq(ReplacedFile::REFUSED)
            holder.close
            Dir.children(folder).should be_empty
          end
        end

        it "finishes a transaction whose journal it opened before the move" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            ReplacedFile.create(path, "DELETE", "old")
            holder = ReplacedFile.hold(name, path)
            holder.run("BEGIN")
            holder.run("INSERT INTO t VALUES ('first')")
            File.rename(path, "#{path}.away")
            holder.run("INSERT INTO t VALUES ('second')").should be_empty
            holder.run("COMMIT").should be_empty
            holder.close
            ReplacedFile.expect_rows("#{path}.away", ["first", "old", "second"])
          end
        end

        it "refuses a write to a replaced attached database and writes the main one" do
          ReplacedFile.in_a_folder do |folder|
            path, other, incoming = File.join(folder, "app.db"), File.join(folder, "other.db"), File.join(folder, "incoming.db")
            ReplacedFile.create(path, "DELETE", "old")
            ReplacedFile.create(other, "DELETE", "attached")
            ReplacedFile.create(incoming, "DELETE", "new 1")
            holder = ReplacedFile.hold(name, path)
            holder.run("ATTACH '#{other}' AS aux")
            holder.run("SELECT a FROM aux.t").should eq(["attached"])
            File.rename(incoming, other)
            holder.run("INSERT INTO aux.t VALUES ('refused')").should eq(ReplacedFile::REFUSED)
            holder.run("INSERT INTO main.t VALUES ('kept')").should be_empty
            holder.close
            ReplacedFile.expect_rows(path, ["kept", "old"])
            ReplacedFile.expect_rows(other, ["new 1"])
          end
        end
      end
    end

    it "reports SQLITE_READONLY_DBMOVED" do
      ReplacedFile.in_a_folder do |folder|
        path = File.join(folder, "app.db")
        ReplacedFile.create(path, "DELETE", "old")
        holder = ReplacedFile::GrantHolder.new(path)
        holder.run("SELECT a FROM t")
        File.delete(path)
        holder.run("INSERT INTO t VALUES ('refused')").should eq(ReplacedFile::REFUSED)
        holder.connection.error_code.should eq(8)
        holder.connection.extended_error_code.should eq(1032)
        holder.close
      end
    end

    context "at the boundary: a moved database with no page" do
      ReplacedFile::LIST_OF_HOLDERS.each do |name|
        it "with #{name}, writes its first table when the replacement is zero bytes" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            File.write(path, "")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT 1").should eq(["1"])
            File.rename(path, "#{path}.away")
            File.write(path, "")
            File.size(path).should eq(0)
            holder.run("CREATE TABLE t(a)").should be_empty
            holder.run("SELECT count(*) FROM t").should eq(["0"])
            holder.close
            File.size("#{path}.away").should be > 0
            File.size(path).should eq(0)
            File.exists?("#{path}-journal").should be_false
          end
        end

        it "with #{name}, writes its first table when the replacement has pages" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            File.write(path, "")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT 1").should eq(["1"])
            File.rename(path, "#{path}.away")
            ReplacedFile.create(path, "DELETE", "new")
            holder.run("CREATE TABLE t(a)").should be_empty
            holder.close
            File.size("#{path}.away").should be > 0
            ReplacedFile.expect_rows(path, ["new"])
          end
        end

        it "with #{name}, refuses its first table when nothing stands at the path" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            File.write(path, "")
            holder = ReplacedFile.hold(name, path)
            holder.run("SELECT 1").should eq(["1"])
            File.rename(path, "#{path}.away")
            if holder.is_a?(ReplacedFile::GrantHolder)
              holder.run("CREATE TABLE t(a)").should eq(ReplacedFile::REFUSED)
              holder.connection.extended_error_code.should eq(1032)
            else
              holder.run("CREATE TABLE t(a)").should eq(["refused: disk I/O error"])
            end
            holder.close
            File.size("#{path}.away").should eq(0)
          end
        end
      end
    end

    context "just past the boundary: a moved database with a schema and no table" do
      ReplacedFile::LIST_OF_HOLDERS.each do |name|
        it "with #{name}, refuses its first table" do
          ReplacedFile.in_a_folder do |folder|
            path = File.join(folder, "app.db")
            ReplacedFile.create(path, "DELETE", "old")
            holder = ReplacedFile.hold(name, path)
            holder.run("DROP TABLE t")
            File.rename(path, "#{path}.away")
            holder.run("CREATE TABLE t(a)").should eq(ReplacedFile::REFUSED)
            holder.run("SELECT count(*) FROM sqlite_schema").should eq(["0"])
            File.exists?("#{path}-journal").should be_false
            holder.close
          end
        end
      end
    end
  end

  describe "#leave_wal_mode" do
    it "leaves WAL mode for a database that stayed at its path" do
      ReplacedFile.in_a_folder do |folder|
        path = File.join(folder, "app.db")
        ReplacedFile.create(path, "WAL", "old")
        holder = ReplacedFile::GrantHolder.new(path)
        holder.run("PRAGMA journal_mode = DELETE").should eq(["delete"])
        holder.close
      end
    end

    # C's sqlite3PagerCloseWal asks nothing: it removes the log at the path
    # and only then refuses the header write. The engine refuses first.
    ReplacedFile::LIST_OF_HOLDERS.each do |name|
      it "refuses journal_mode=DELETE on a replaced file with #{name}" do
        ReplacedFile.in_a_folder do |folder|
          path, incoming = File.join(folder, "app.db"), File.join(folder, "incoming.db")
          ReplacedFile.create(path, "WAL", "old")
          ReplacedFile.create(incoming, "WAL", "new 1")
          holder = ReplacedFile.hold(name, path)
          holder.run("SELECT a FROM t")
          File.rename(incoming, path)
          ReplacedFile.save_in_the_log(path, "new 2")
          list_of_log_files = ReplacedFile.log_files(path)
          holder.run("PRAGMA journal_mode = DELETE").should eq(ReplacedFile::REFUSED)
          if name == "C SQLite"
            ReplacedFile.log_files(path).should eq([nil, nil])
          else
            ReplacedFile.expect_same_log_files(path, list_of_log_files)
          end
          holder.close
        end
      end
    end

    context "at the boundary: the file is moved away and back before the pragma" do
      it "leaves WAL mode" do
        ReplacedFile.in_a_folder do |folder|
          path = File.join(folder, "app.db")
          ReplacedFile.create(path, "WAL", "old")
          holder = ReplacedFile::GrantHolder.new(path)
          holder.run("SELECT a FROM t")
          File.rename(path, "#{path}.away")
          File.rename("#{path}.away", path)
          holder.run("PRAGMA journal_mode = DELETE").should eq(["delete"])
          holder.close
        end
      end
    end

    context "just past the boundary: the file is moved away" do
      it "Database#journal_mode= raises DatabaseMoved and keeps WAL mode until the file returns" do
        ReplacedFile.in_a_folder do |folder|
          path = File.join(folder, "app.db")
          ReplacedFile.create(path, "WAL", "old")
          database = Grant::SQLiteEngine::Database.open(path, read_write: true)
          begin
            database.journal_mode.should eq(Grant::SQLiteEngine::JournalMode::Wal)
            list_of_log_files = ReplacedFile.log_files(path)
            File.rename(path, "#{path}.away")
            error = expect_raises(Grant::SQLiteEngine::DatabaseMoved, "attempt to write a readonly database") do
              database.journal_mode = Grant::SQLiteEngine::JournalMode::Delete
            end
            error.extended_result_code.should eq(1032)
            database.journal_mode.should eq(Grant::SQLiteEngine::JournalMode::Wal)
            ReplacedFile.expect_same_log_files(path, list_of_log_files)
            File.rename("#{path}.away", path)
            database.journal_mode = Grant::SQLiteEngine::JournalMode::Delete
            database.journal_mode.should eq(Grant::SQLiteEngine::JournalMode::Delete)
          ensure
            database.close
          end
          ReplacedFile.log_files(path).should eq([nil, nil])
          ReplacedFile.expect_rows(path, ["old"])
        end
      end

      it "stays in WAL mode" do
        ReplacedFile.in_a_folder do |folder|
          path = File.join(folder, "app.db")
          ReplacedFile.create(path, "WAL", "old")
          holder = ReplacedFile::GrantHolder.new(path)
          holder.run("SELECT a FROM t")
          File.rename(path, "#{path}.away")
          holder.run("PRAGMA journal_mode = DELETE").should eq(ReplacedFile::REFUSED)
          holder.connection.extended_error_code.should eq(1032)
          holder.run("PRAGMA journal_mode").should eq(["wal"])
          holder.close
        end
      end
    end
  end

  describe "#replace_contents_with" do
    it "copies into a database that stayed at its path" do
      ReplacedFile.in_a_folder do |folder|
        path, source = File.join(folder, "app.db"), File.join(folder, "source.db")
        ReplacedFile.create(path, "DELETE", "old")
        ReplacedFile.create(source, "DELETE", "source")
        file_system = Grant::SQLiteEngine::FileSystem.native
        destination = Grant::SQLiteEngine::Pager.open_read_write(file_system, path)
        origin = Grant::SQLiteEngine::Pager.open_read_write(file_system, source)
        destination.replace_contents_with(origin)
        destination.close
        origin.close
        ReplacedFile.expect_rows(path, ["source"])
      end
    end

    context "at the boundary: the destination is moved away and back before the copy" do
      it "copies into it" do
        ReplacedFile.in_a_folder do |folder|
          path, source = File.join(folder, "app.db"), File.join(folder, "source.db")
          ReplacedFile.create(path, "DELETE", "old")
          ReplacedFile.create(source, "DELETE", "source")
          file_system = Grant::SQLiteEngine::FileSystem.native
          destination = Grant::SQLiteEngine::Pager.open_read_write(file_system, path)
          origin = Grant::SQLiteEngine::Pager.open_read_write(file_system, source)
          File.rename(path, "#{path}.away")
          File.rename("#{path}.away", path)
          destination.replace_contents_with(origin)
          destination.close
          origin.close
          ReplacedFile.expect_rows(path, ["source"])
        end
      end
    end

    context "just past the boundary: the destination is moved away" do
      {Grant::SQLite3::Engine::LibSQLite3Engine.new, Grant::SQLite3::Engine::GrantEngine.new}.each do |engine|
        it "backup_to reports 1032 on a moved backup destination with #{engine.class}" do
          ReplacedFile.expect_moved_refusal(engine) do |target, path|
            code, source = engine.open(path)
            code.should eq(Grant::SQLite3::Engine::OK_CODE)
            begin
              source.backup_to(target)
            ensure
              source.close.should eq(Grant::SQLite3::Engine::OK_CODE)
            end
          end
        end

        it "restore_from_file reports 1032 on a moved restore destination with #{engine.class}" do
          ReplacedFile.expect_moved_refusal(engine) do |target, path|
            target.restore_from_file(path)
          end
        end
      end

      {4096, 8192}.each do |page_size|
        it "refuses a backup of #{page_size}-byte pages into a moved rollback-journal database" do
          ReplacedFile.in_a_folder do |folder|
            path, source = File.join(folder, "app.db"), File.join(folder, "source.db")
            ReplacedFile.create(path, "DELETE", "old")
            shell = SQLiteEngineShell.new(source)
            shell.run("PRAGMA page_size = #{page_size}; CREATE TABLE t(a); INSERT INTO t VALUES ('source');")
            shell.close
            holder = ReplacedFile::CHolder.new(path)
            holder.run("SELECT a FROM t")
            File.rename(path, "#{path}.away")
            holder.run(".restore '#{source}'\nSELECT a FROM t").should contain("old")
            holder.close
            ReplacedFile.expect_rows("#{path}.away", ["old"])
            File.rename("#{path}.away", path)

            file_system = Grant::SQLiteEngine::FileSystem.native
            destination = Grant::SQLiteEngine::Pager.open_read_write(file_system, path)
            origin = Grant::SQLiteEngine::Pager.open_read_write(file_system, source)
            File.rename(path, "#{path}.away")
            expect_raises(Grant::SQLiteEngine::DatabaseMoved, "attempt to write a readonly database") { destination.replace_contents_with(origin) }
            File.exists?("#{path}-journal").should be_false
            destination.close
            origin.close
            ReplacedFile.expect_rows("#{path}.away", ["old"])
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::DatabaseFile do
  describe "#moved_from?" do
    it "is false for a file the engine holds in memory" do
      file_system = Grant::SQLiteEngine::MemoryFileSystem.new
      file = file_system.open("app.db")
      file_system.delete("app.db")
      file.moved_from?("app.db").should be_false
    end

    context "at the boundary: the same file under its path again" do
      it "is false for a native file" do
        ReplacedFile.in_a_folder do |folder|
          path = File.join(folder, "app.db")
          file = Grant::SQLiteEngine::FileSystem.native.open(path)
          file.moved_from?(path).should be_false
          File.rename(path, "#{path}.away")
          File.rename("#{path}.away", path)
          file.moved_from?(path).should be_false
          file.close
        end
      end
    end

    context "just past the boundary: no file, and another file" do
      it "is true for a native file" do
        ReplacedFile.in_a_folder do |folder|
          path = File.join(folder, "app.db")
          file = Grant::SQLiteEngine::FileSystem.native.open(path)
          File.rename(path, "#{path}.away")
          file.moved_from?(path).should be_true
          file.moved_from?("#{path}.away").should be_false
          File.write(path, "")
          file.moved_from?(path).should be_true
          file.close
        end
      end
    end
  end
end
