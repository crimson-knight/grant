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
    FileUtils.rm_rf(folder) if folder
  end

  def self.connect(path : String) : Engine::Database
    code, connection = Engine::GrantEngine.new.open(path)
    raise "open failed: #{connection.error_message}" unless code == Engine::OK_CODE
    connection
  end
end

{% unless flag?(:win32) %}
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
{% end %}
