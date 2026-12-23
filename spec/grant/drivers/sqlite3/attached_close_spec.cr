require "spec"
require "file_utils"
require "../../../../src/grant/sqlite_engine"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../support/sqlite_engine/file_check"
require "../../../support/sqlite_engine/sqlite3_shell"

# Files attached to a connection that closes without DETACH: sqlite3_close
# closes them with it.
private module AttachedClose
  alias Engine = Grant::SQLite3::Engine

  # Yields the paths of a main database and two others, each with a table t,
  # its index and the row 0, in *journal_mode*.
  def self.with_three_files(journal_mode : String, & : String, String, String ->) : Nil
    folder = File.tempname("grant_attached_close")
    Dir.mkdir(folder)
    main, first, second = File.join(folder, "main.db"), File.join(folder, "first.db"), File.join(folder, "second.db")
    {main, first, second}.each do |path|
      connection = connect(path)
      run(connection, "PRAGMA journal_mode = #{journal_mode}")
      run(connection, "CREATE TABLE t(a)")
      run(connection, "CREATE INDEX i ON t(a)")
      run(connection, "INSERT INTO t VALUES (0)")
      connection.close
    end
    yield main, first, second
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  def self.connect(path : String) : Engine::Database
    code, connection = Engine::GrantEngine.new.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end

  def self.connect_with_both(main : String, first : String, second : String) : Engine::Database
    connection = connect(main)
    run(connection, "ATTACH '#{first}' AS f")
    run(connection, "ATTACH '#{second}' AS s")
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

  def self.close(connection : Engine::Database) : Nil
    code = connection.close
    raise "#{code} #{connection.error_message}" unless code == Engine::OK_CODE
  end

  # The descriptors this process has open; Windows has no list of them.
  def self.open_descriptor_count : Int32
    {% if flag?(:win32) %} 0 {% else %} Dir.children("/dev/fd").size {% end %}
  end
end

describe Grant::SQLite3::Engine::GrantEngine::Database do
  describe "#close" do
    {"DELETE", "WAL"}.each do |journal_mode|
      it "closes the attached files too, 200 times over, in #{journal_mode} mode" do
        AttachedClose.with_three_files(journal_mode) do |main, first, second|
          before = AttachedClose.open_descriptor_count
          (1..200).each do |number|
            connection = AttachedClose.connect_with_both(main, first, second)
            AttachedClose.run(connection, "INSERT INTO f.t VALUES (#{number})")
            AttachedClose.run(connection, "SELECT count(*) FROM s.t").should eq(["1"])
            connection.close.should eq(0)
          end
          AttachedClose.open_descriptor_count.should eq(before)
          File.exists?("#{first}-wal").should be_false
          SQLiteFileCheck.expect_sound(main, {0})
          SQLiteFileCheck.expect_sound(first, 0..200)
          SQLiteFileCheck.expect_sound(second, {0})
        end
      end
    end

    it "takes back what an open transaction wrote to an attached file" do
      AttachedClose.with_three_files("DELETE") do |main, first, second|
        connection = AttachedClose.connect_with_both(main, first, second)
        AttachedClose.run(connection, "BEGIN")
        AttachedClose.run(connection, "INSERT INTO t VALUES (1)")
        AttachedClose.run(connection, "INSERT INTO f.t VALUES (1)")
        connection.close.should eq(0)
        {main, first, second}.each { |path| SQLiteFileCheck.expect_sound(path, {0}) }
      end
    end

    context "at the boundary: another connection of the program reads one of the files" do
      it "leaves that connection its locks" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          reader = AttachedClose.connect(first)
          code, reading = reader.prepare("SELECT a FROM t")
          code.should eq(0)
          reading.step.should eq(100)
          connection = AttachedClose.connect_with_both(main, first, second)
          AttachedClose.run(connection, "SELECT count(*) FROM f.t").should eq(["1"])
          connection.close.should eq(0)
          shell = SQLiteEngineShell.new(first)
          shell.run("PRAGMA busy_timeout = 0; INSERT INTO t VALUES (1);").join('\n').should contain("database is locked")
          reading.finalize_statement
          shell.run("INSERT INTO t VALUES (2);").should be_empty
          shell.close
          reader.close
          SQLiteFileCheck.expect_sound(first, {0, 2})
        end
      end
    end

    context "just past the boundary: a statement that is not finalized" do
      it "is refused, and every file stays usable" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          connection = AttachedClose.connect_with_both(main, first, second)
          code, reading = connection.prepare("SELECT a FROM f.t")
          code.should eq(0)
          reading.step.should eq(100)
          expect_raises(Exception, "5 unable to close due to unfinalized statements") { AttachedClose.close(connection) }
          reading.finalize_statement
          AttachedClose.run(connection, "INSERT INTO f.t VALUES (1)")
          AttachedClose.run(connection, "INSERT INTO s.t VALUES (2)")
          connection.close.should eq(0)
          SQLiteFileCheck.expect_sound(first, {0, 1})
          SQLiteFileCheck.expect_sound(second, {0, 2})
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#close_attached" do
    it "closes each attached file and leaves the main database open" do
      AttachedClose.with_three_files("DELETE") do |main, first, second|
        session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(main, read_write: true))
        session.attach(first, "f")
        session.attach(second, "s")
        session.close_attached
        session.list_of_attached.should be_empty
        session.database.rows("t").size.should eq(1)
        session.database.close
        SQLiteFileCheck.expect_sound(main, {0})
      end
    end

    context "at the boundary: nothing attached" do
      it "does nothing" do
        AttachedClose.with_three_files("DELETE") do |main, _, _|
          session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(main, read_write: true))
          session.close_attached
          session.database.rows("t").size.should eq(1)
          session.database.close
          SQLiteFileCheck.expect_sound(main, {0})
        end
      end
    end

    context "just past the boundary: a file whose log is cut short" do
      it "raises, and closes the other files all the same" do
        AttachedClose.with_three_files("WAL") do |main, first, second|
          before = AttachedClose.open_descriptor_count
          session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(main, read_write: true))
          session.attach(first, "f")
          session.attach(second, "s")
          session.list_of_attached.last[1].insert("t", nil, [1_i64.as(Grant::SQLiteEngine::Value)])
          File.open("#{second}-wal", "r+b", &.truncate(100))
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, "is truncated") { session.close_attached }
          session.list_of_attached.should be_empty
          session.database.close
          AttachedClose.open_descriptor_count.should eq(before)
          SQLiteFileCheck.expect_sound(first, {0})
          SQLiteFileCheck.expect_sound(second, {0})
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#attach" do
    it "opens a file whose tables the connection then reads" do
      AttachedClose.with_three_files("DELETE") do |main, first, second|
        connection = AttachedClose.connect(main)
        AttachedClose.run(connection, "ATTACH '#{first}' AS f")
        AttachedClose.run(connection, "SELECT a FROM f.t").should eq(["0"])
        connection.close.should eq(0)
      end
    end

    {"DELETE", "WAL"}.each do |journal_mode|
      it "closes a file it could not join to the open transaction, in #{journal_mode} mode" do
        AttachedClose.with_three_files(journal_mode) do |main, first, second|
          writer = AttachedClose.connect(first)
          connection = AttachedClose.connect(main)
          AttachedClose.run(writer, "BEGIN IMMEDIATE")
          AttachedClose.run(connection, "BEGIN IMMEDIATE")
          open_count = 0
          50.times do |round|
            expect_raises(Exception, "database is locked") { AttachedClose.run(connection, "ATTACH '#{first}' AS f") }
            open_count = AttachedClose.open_descriptor_count if round == 0
          end
          AttachedClose.open_descriptor_count.should eq(open_count)
          AttachedClose.run(connection, "ROLLBACK")
          AttachedClose.run(writer, "INSERT INTO t VALUES (1)")
          AttachedClose.run(writer, "COMMIT")
          writer.close.should eq(0)
          shell = SQLiteEngineShell.new(first)
          shell.run("PRAGMA journal_mode = DELETE; INSERT INTO t VALUES (2);").should eq(["delete"])
          shell.close
          AttachedClose.run(connection, "ATTACH '#{first}' AS f")
          AttachedClose.run(connection, "SELECT count(*) FROM f.t").should eq(["3"])
          connection.close.should eq(0)
          SQLiteFileCheck.expect_sound(first, 0..2)
        end
      end
    end

    context "at the boundary: a file that holds no database" do
      it "is refused, and keeps no descriptor" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          File.write("#{main}.txt", "no database " * 100)
          connection = AttachedClose.connect(main)
          before = AttachedClose.open_descriptor_count
          50.times do
            expect_raises(Exception, "unable to open database") { AttachedClose.run(connection, "ATTACH '#{main}.txt' AS f") }
          end
          AttachedClose.open_descriptor_count.should eq(before)
          connection.close.should eq(0)
        end
      end
    end

    context "just past the boundary: an eleventh file" do
      it "is refused before it is opened" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          connection = AttachedClose.connect(main)
          10.times { |number| AttachedClose.run(connection, "ATTACH ':memory:' AS m#{number}") }
          before = AttachedClose.open_descriptor_count
          expect_raises(Exception, "too many attached databases - max 10") { AttachedClose.run(connection, "ATTACH '#{first}' AS f") }
          AttachedClose.open_descriptor_count.should eq(before)
          connection.close.should eq(0)
        end
      end
    end
  end

  describe "#detach" do
    it "closes the file and forgets its tables" do
      AttachedClose.with_three_files("WAL") do |main, first, second|
        connection = AttachedClose.connect(main)
        before = AttachedClose.open_descriptor_count
        AttachedClose.run(connection, "ATTACH '#{first}' AS f")
        AttachedClose.run(connection, "SELECT a FROM f.t").should eq(["0"])
        AttachedClose.run(connection, "DETACH f")
        AttachedClose.open_descriptor_count.should eq(before)
        expect_raises(Exception, "no such table: f.t") { AttachedClose.run(connection, "SELECT a FROM f.t") }
        connection.close.should eq(0)
      end
    end

    context "at the boundary: a transaction that has written" do
      it "is refused until the transaction ends" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          connection = AttachedClose.connect(main)
          AttachedClose.run(connection, "ATTACH '#{first}' AS f")
          AttachedClose.run(connection, "BEGIN IMMEDIATE")
          expect_raises(Exception, "database f is locked") { AttachedClose.run(connection, "DETACH f") }
          AttachedClose.run(connection, "COMMIT")
          AttachedClose.run(connection, "DETACH f")
          connection.close.should eq(0)
        end
      end
    end

    context "just past the boundary: a name that is not attached" do
      it "raises" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          connection = AttachedClose.connect(main)
          expect_raises(Exception, "no such database: f") { AttachedClose.run(connection, "DETACH f") }
          connection.close.should eq(0)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe ".open" do
    it "reads a database" do
      AttachedClose.with_three_files("DELETE") do |main, first, second|
        database = Grant::SQLiteEngine::Database.open(main)
        database.page_count.should eq(3)
        database.close
      end
    end

    context "at the boundary: an empty log" do
      it "reads the database without it" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          File.write("#{main}-wal", "")
          database = Grant::SQLiteEngine::Database.open(main)
          database.page_count.should eq(3)
          database.close
        end
      end
    end

    context "just past the boundary: a log that cannot be read" do
      it "raises and leaves nothing open" do
        AttachedClose.with_three_files("DELETE") do |main, first, second|
          Dir.mkdir("#{main}-wal")
          before = AttachedClose.open_descriptor_count
          50.times { expect_raises(IO::Error) { Grant::SQLiteEngine::Database.open(main) } }
          AttachedClose.open_descriptor_count.should eq(before)
        end
      end
    end
  end
end
