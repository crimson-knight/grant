{% skip_file if flag?(:win32) %}

require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/file_check"

# Closing a descriptor drops every POSIX lock the program holds on its file,
# so while another connection of the program has the database open, the
# descriptor of one that closes waits for the next one to open (C's
# findReusableFd). Windows gives each connection locks of its own.
private module ReusedDescriptor
  alias Engine = Grant::SQLite3::Engine

  def self.connect(path : String) : Engine::Database
    code, connection = Engine::GrantEngine.new.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end

  def self.run(connection : Engine::Database, sql : String) : Array(String)
    code, statement = connection.prepare(sql)
    raise "#{sql}: #{connection.error_message}" unless code == Engine::OK_CODE
    list_of_values = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      list_of_values << statement.column_text(0)
    end
    statement.finalize_statement
    raise "#{sql}: #{code} #{connection.error_message}" unless code == Engine::DONE_CODE
    list_of_values
  end

  # Yields the path of a new database in *journal_mode* that holds *row*,
  # and one connection that stays open on it.
  def self.with_a_kept_connection(journal_mode : String, row : Int32 = 0, & : String, Engine::Database ->) : Nil
    folder = File.tempname("grant_reused_descriptor")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    create(path, journal_mode, row)
    kept = connect(path)
    yield path, kept
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  def self.create(path : String, journal_mode : String, row : Int32) : Nil
    connection = connect(path)
    run(connection, "PRAGMA journal_mode = #{journal_mode}")
    run(connection, "CREATE TABLE t(a)")
    run(connection, "CREATE INDEX i ON t(a)")
    run(connection, "INSERT INTO t VALUES (#{row})")
    connection.close
  end

  def self.open_descriptor_count : Int32
    Dir.children("/dev/fd").size
  end
end

describe Grant::SQLiteEngine::PosixFile do
  describe "#close" do
    {"DELETE", "WAL"}.each do |journal_mode|
      it "leaves a descriptor another connection saves rows through, beside one that reads and writes, in #{journal_mode} mode" do
        ReusedDescriptor.with_a_kept_connection(journal_mode) do |path, kept|
          ReusedDescriptor.connect(path).close
          (1..20).each do |round|
            code, reading = kept.prepare("SELECT a FROM t ORDER BY a")
            code.should eq(0)
            reading.step.should eq(100)
            other = ReusedDescriptor.connect(path)
            ReusedDescriptor.run(other, "SELECT count(*) FROM t").should eq([(2 * round - 1).to_s])
            other.close
            # The kept connection reads on, and its lock is still there.
            (2 * round - 2).times { reading.step.should eq(100) }
            reading.step.should eq(101)
            reading.finalize_statement
            other = ReusedDescriptor.connect(path)
            ReusedDescriptor.run(other, "INSERT INTO t VALUES (#{2 * round - 1})")
            ReusedDescriptor.run(kept, "SELECT count(*) FROM t").should eq([(2 * round).to_s])
            other.close
            ReusedDescriptor.run(kept, "INSERT INTO t VALUES (#{2 * round})")
          end
          kept.close
          SQLiteFileCheck.expect_sound(path, 0..40)
        end
      end

      it "holds no more descriptors after 2,000 connections beside one that stays, in #{journal_mode} mode" do
        ReusedDescriptor.with_a_kept_connection(journal_mode) do |path, kept|
          ReusedDescriptor.run(kept, "SELECT count(*) FROM t").should eq(["1"])
          open_count = 0
          2_000.times do |round|
            other = ReusedDescriptor.connect(path)
            ReusedDescriptor.run(other, "SELECT count(*) FROM t").should eq(["1"])
            other.close
            open_count = ReusedDescriptor.open_descriptor_count if round == 0
          end
          ReusedDescriptor.open_descriptor_count.should eq(open_count)
          kept.close
          SQLiteFileCheck.expect_sound(path, {0})
        end
      end
    end

    it "leaves no descriptor to a connection that opens another file put at the same path" do
      ReusedDescriptor.with_a_kept_connection("DELETE") do |path, kept|
        ReusedDescriptor.run(kept, "SELECT a FROM t").should eq(["0"])
        ReusedDescriptor.connect(path).close
        replacement = "#{path}.new"
        ReusedDescriptor.create(replacement, "DELETE", row: 7)
        File.rename(replacement, path)
        other = ReusedDescriptor.connect(path)
        ReusedDescriptor.run(other, "SELECT a FROM t").should eq(["7"])
        ReusedDescriptor.run(other, "INSERT INTO t VALUES (8)")
        # The kept connection still has the file it opened.
        ReusedDescriptor.run(kept, "SELECT a FROM t").should eq(["0"])
        kept.close
        other.close
        SQLiteFileCheck.expect_sound(path, {7, 8})
      end
    end
  end
end
