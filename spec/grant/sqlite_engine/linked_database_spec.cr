{% skip_file if flag?(:win32) %}

require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/sqlite3_shell"

# A database file opened through a symbolic link, as a deploy that links the
# database into each release has it, while another program uses the file by
# its own name: both must use one journal and one log.
private module LinkedDatabase
  alias Engine = Grant::SQLite3::Engine

  # Yields the path of a new database and the path of a link to it in
  # another folder.
  def self.with_a_link(journal_mode : String, & : String, String ->) : Nil
    folder = File.tempname("grant_linked_database")
    Dir.mkdir_p(File.join(folder, "shared"))
    Dir.mkdir_p(File.join(folder, "release"))
    folder = File.realpath(folder)
    path, link = File.join(folder, "shared", "app.db"), File.join(folder, "release", "app.db")
    shell = SQLiteEngineShell.new(path)
    shell.run("PRAGMA journal_mode = #{journal_mode}; CREATE TABLE t(a); CREATE INDEX i ON t(a);")
    shell.close
    File.symlink(path, link)
    yield path, link
  ensure
    if folder
      # The links first, by name: up to Crystal 1.22.0, `rm_rf` follows a link
      # to see if it is a folder, and stops without a word at a circle.
      release = File.join(folder, "release")
      Dir.children(release).each { |name| File.delete(File.join(release, name)) } if Dir.exists?(release)
      FileUtils.rm_rf(folder)
    end
  end

  # *count* more links, each to the one before, beginning with *link*. Gives
  # the last.
  def self.chain_of_links(link : String, count : Int32) : String
    (1..count).reduce(link) do |target, number|
      File.symlink(target, "#{link}.#{number}")
      "#{link}.#{number}"
    end
  end

  def self.connect(path : String) : Engine::Database
    code, connection = Engine::GrantEngine.new.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end
end

describe Grant::SQLiteEngine::PosixFileSystem do
  describe "#full_path" do
    it "keeps the name of a file the engine holds in memory" do
      Grant::SQLiteEngine::MemoryFileSystem.new.full_path("notes.db").should eq("notes.db")
    end

    it "names the file a link leads to" do
      LinkedDatabase.with_a_link("DELETE") do |path, link|
        Grant::SQLiteEngine::PosixFileSystem.new.full_path(link).should eq(path)
        Grant::SQLiteEngine::PosixFileSystem.new.full_path(path).should eq(path)
      end
    end

    context "at the boundary: 30 links in a row, to a file and to none yet" do
      it "follows them all" do
        LinkedDatabase.with_a_link("DELETE") do |path, link|
          last = LinkedDatabase.chain_of_links(link, 29)
          Grant::SQLiteEngine::PosixFileSystem.new.full_path(last).should eq(path)
          File.delete(path)
          Grant::SQLiteEngine::PosixFileSystem.new.full_path(last).should eq(path)
        end
      end
    end

    context "just past the boundary: more links than the system follows, and a circle" do
      it "raises" do
        LinkedDatabase.with_a_link("DELETE") do |path, link|
          last = LinkedDatabase.chain_of_links(link, 60)
          expect_raises(File::Error) { Grant::SQLiteEngine::PosixFileSystem.new.full_path(last) }
          File.delete(path)
          File.symlink(link, path)
          expect_raises(File::Error) { Grant::SQLiteEngine::PosixFileSystem.new.full_path(link) }
        end
      end

      it "raises for an older version's log of one byte beside the link, and leaves an empty one" do
        LinkedDatabase.with_a_link("DELETE") do |path, link|
          File.write("#{link}-wal", "")
          Grant::SQLiteEngine::PosixFileSystem.new.full_path(link).should eq(path)
          File.write("#{link}-wal", "w")
          expect_raises(Grant::SQLiteEngine::Error, "unable to open database file") do
            Grant::SQLiteEngine::PosixFileSystem.new.full_path(link)
          end
        end
      end
    end
  end
end

describe "A database opened through a link" do
  it "shares the log with a program that opens the file itself" do
    LinkedDatabase.with_a_link("WAL") do |path, link|
      connection = LinkedDatabase.connect(link)
      connection.exec("INSERT INTO t VALUES (1)").should eq(0)
      File.exists?("#{path}-wal").should be_true
      File.exists?("#{link}-wal").should be_false
      shell = SQLiteEngineShell.new(path)
      shell.run("SELECT a FROM t; INSERT INTO t VALUES (2);").should eq(["1"])
      connection.exec("INSERT INTO t VALUES (3)").should eq(0)
      shell.run("SELECT count(*) FROM t;").should eq(["3"])
      connection.close
      shell.close
      SQLiteFileCheck.expect_sound(path, {1, 2, 3})
    end
  end

  it "keeps its rollback journal beside the file" do
    LinkedDatabase.with_a_link("DELETE") do |path, link|
      connection = LinkedDatabase.connect(link)
      connection.exec("BEGIN; INSERT INTO t VALUES (1)").should eq(0)
      File.exists?("#{path}-journal").should be_true
      File.exists?("#{link}-journal").should be_false
      connection.exec("COMMIT").should eq(0)
      connection.close
      SQLiteFileCheck.expect_sound(path, {1})
    end
  end

  it "is created where a link to no file yet points" do
    LinkedDatabase.with_a_link("DELETE") do |path, link|
      File.delete(path)
      connection = LinkedDatabase.connect(link)
      connection.exec("CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES (1)").should eq(0)
      connection.close
      File.symlink?(link).should be_true
      SQLiteFileCheck.expect_sound(path, {1})
    end
  end

  {"-wal", "-journal"}.each do |suffix|
    it "refuses to open while an older version's #{suffix} file lies beside the link, and names both files" do
      LinkedDatabase.with_a_link("DELETE") do |path, link|
        File.write("#{link}#{suffix}", "saved rows")
        code, connection = Grant::SQLite3::Engine::GrantEngine.new.open(link)
        code.should eq(14)
        connection.error_message.should contain("#{link} is a link to #{path}, and #{link}#{suffix} beside the link")
        File.read("#{link}#{suffix}").should eq("saved rows")
        File.write("#{link}#{suffix}", "")
        connection = LinkedDatabase.connect(link)
        connection.exec("INSERT INTO t VALUES (1)").should eq(0)
        connection.close
        SQLiteFileCheck.expect_sound(path, {1})
      end
    end
  end
end
