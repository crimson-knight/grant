{% skip_file if flag?(:win32) %}

require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/counting_file_system"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/folder_syncs"
require "../../support/sqlite_engine/open_files"
require "../../support/sqlite_engine/watched_file_system"

private module WalFolderSync
  alias Engine = Grant::SQLiteEngine
  alias C = Grant::SQLite3::Engine

  # Yields a new folder, by its real path, and removes it.
  def self.with_folder(& : String ->) : Nil
    made = File.tempname("grant_wal_folder_sync")
    Dir.mkdir(made)
    folder = File.realpath(made)
    yield folder
  ensure
    if made
      File.chmod(made, 0o755)
      FileUtils.rm_rf(made)
    end
  end

  # A connection of Grant's engine to *path*, which runs *statements*.
  def self.connect(path : String, *statements : String) : C::Database
    _, connection = C::GrantEngine.new.open(path)
    statements.each { |sql| run(connection, sql) }
    connection
  end

  # Runs one statement to its end; raises with the message of an error.
  def self.run(connection : C::Database, sql : String) : Array(String)
    code, statement = connection.prepare(sql)
    list_of_values = [] of String
    if code == C::OK_CODE
      while (code = statement.step) == C::ROW_CODE
        list_of_values << statement.column_text(0)
      end
    end
    message = connection.error_message
    statement.finalize_statement
    raise "#{sql}: #{message}" unless code == C::DONE_CODE || code == C::OK_CODE
    list_of_values
  end

  # A database in *folder* in WAL mode with one table, closed again, so it
  # has no `-wal` file.
  def self.make_database(folder : String) : String
    path = File.join(folder, "app.db")
    connect(path, "PRAGMA journal_mode=wal", "CREATE TABLE t(a)", "CREATE INDEX i ON t(a)").close
    path
  end

  # Runs `PRAGMA wal_checkpoint` in *mode*.
  def self.checkpoint(connection : C::Database, mode : String = "passive") : Nil
    run(connection, "PRAGMA wal_checkpoint(#{mode})")
  end
end

describe "Grant::SQLiteEngine, the folder of a write-ahead log" do
  describe "#open_write_ahead_log" do
    it "syncs the folder at the first sync of the file, and at no later one" do
      WalFolderSync.with_folder do |folder|
        SQLiteEngineFolderSyncs.record do |recorder|
          log = Grant::SQLiteEngine::PosixFileSystem.new.open_write_ahead_log(File.join(folder, "app.db-wal"))
          recorder.list_of_calls.should be_empty
          3.times { log.sync }
          log.close
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
        end
      end
    end

    it "leaves no descriptor of the folder open" do
      WalFolderSync.with_folder do |folder|
        before = OpenFiles.count
        log = Grant::SQLiteEngine::PosixFileSystem.new.open_write_ahead_log(File.join(folder, "app.db-wal"))
        log.sync(Grant::SQLiteEngine::SyncMode::Full)
        log.close
        OpenFiles.count.should eq(before)
      end
    end

    it "gives a file system of its own the log through `open`" do
      file_system = SQLiteEngineCountingFileSystem.new
      SQLiteEngineFolderSyncs.record do |recorder|
        log = file_system.open_write_ahead_log("counted.db-wal")
        log.sync
        file_system.list_of_sync_lines.should eq(["open wal normal"])
        recorder.list_of_calls.should be_empty
      end
    end

    it "keeps the folder's sync behind the file system that watches the calls" do
      WalFolderSync.with_folder do |folder|
        SQLiteEngineFolderSyncs.record do |recorder|
          log = WatchedFileSystem.new.open_write_ahead_log(File.join(folder, "app.db-wal"))
          2.times { log.sync }
          log.close
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
        end
      end
    end

    context "at the boundary: a file that exists already" do
      it "syncs the folder at its first sync, as C does" do
        WalFolderSync.with_folder do |folder|
          path = File.join(folder, "app.db-wal")
          File.write(path, "a log")
          SQLiteEngineFolderSyncs.record do |recorder|
            log = Grant::SQLiteEngine::PosixFileSystem.new.open_write_ahead_log(path)
            log.sync
            log.close
            recorder.count_of_syncs(folder).should eq(1)
            File.read(path).should eq("a log")
          end
        end
      end
    end

    context "just past the boundary: a file opened as no log" do
      it "syncs no folder for a database file" do
        WalFolderSync.with_folder do |folder|
          SQLiteEngineFolderSyncs.record do |recorder|
            file = Grant::SQLiteEngine::PosixFileSystem.new.open(File.join(folder, "app.db"))
            file.sync
            file.close
            recorder.list_of_calls.should be_empty
          end
        end
      end
    end
  end

  describe "#sync" do
    it "keeps the folder's sync due while the file's own sync fails" do
      WalFolderSync.with_folder do |folder|
        SQLiteEngineFolderSyncs.record do |recorder|
          log = Grant::SQLiteEngine::PosixFileSystem.new.open_write_ahead_log(File.join(folder, "app.db-wal"))
          recorder.failing_file_suffix = "-wal"
          expect_raises(IO::Error, "Error syncing") { log.sync }
          recorder.list_of_calls.should be_empty
          recorder.failing_file_suffix = nil
          2.times { log.sync }
          log.close
          recorder.count_of_syncs(folder).should eq(1)
        end
      end
    end

    it "still syncs the folder of a new rollback journal once" do
      WalFolderSync.with_folder do |folder|
        SQLiteEngineFolderSyncs.record do |recorder|
          journal = Grant::SQLiteEngine::PosixFileSystem.new.create_journal(File.join(folder, "app.db-journal"))
          2.times { journal.sync }
          journal.close
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
        end
      end
    end

    context "at the boundary: the first commit of a new log" do
      it "syncs the folder once with synchronous=FULL, and not at later commits or checkpoints" do
        WalFolderSync.with_folder do |folder|
          path = WalFolderSync.make_database(folder)
          connection = WalFolderSync.connect(path, "PRAGMA synchronous=FULL")
          SQLiteEngineFolderSyncs.record do |recorder|
            WalFolderSync.run(connection, "INSERT INTO t VALUES (1)")
            recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
            WalFolderSync.run(connection, "INSERT INTO t VALUES (2)")
            WalFolderSync.checkpoint(connection)
            WalFolderSync.run(connection, "INSERT INTO t VALUES (3)")
            recorder.count_of_syncs(folder).should eq(1)
          end
          connection.close
        end
      end

      it "syncs the folder with synchronous=NORMAL too, at the sync of the new log's header, as C does" do
        WalFolderSync.with_folder do |folder|
          path = WalFolderSync.make_database(folder)
          connection = WalFolderSync.connect(path, "PRAGMA synchronous=NORMAL")
          SQLiteEngineFolderSyncs.record do |recorder|
            2.times { WalFolderSync.run(connection, "INSERT INTO t VALUES (1)") }
            recorder.count_of_syncs(folder).should eq(1)
          end
          connection.close
        end
      end
    end

    context "just past the boundary: a second sync" do
      it "leaves the folder alone after wal_checkpoint(TRUNCATE) cuts the log and a commit writes its header again" do
        WalFolderSync.with_folder do |folder|
          path = WalFolderSync.make_database(folder)
          connection = WalFolderSync.connect(path, "PRAGMA synchronous=FULL", "INSERT INTO t VALUES (1)")
          SQLiteEngineFolderSyncs.record do |recorder|
            WalFolderSync.checkpoint(connection, "truncate")
            File.size("#{path}-wal").should eq(0)
            WalFolderSync.run(connection, "INSERT INTO t VALUES (2)")
            recorder.list_of_calls.should be_empty
          end
          connection.close
        end
      end
    end

    it "syncs the folder at the first checkpoint of a NORMAL connection that opens a log with frames" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        first = WalFolderSync.connect(path, "INSERT INTO t VALUES (1)")
        second = WalFolderSync.connect(path, "PRAGMA synchronous=NORMAL")
        SQLiteEngineFolderSyncs.record do |recorder|
          WalFolderSync.run(second, "INSERT INTO t VALUES (2)")
          recorder.list_of_calls.should be_empty
          2.times { WalFolderSync.checkpoint(second) }
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
        end
        second.close
        first.close
        SQLiteFileCheck.expect_sound(path, {1, 2})
      end
    end

    it "syncs the folder once for a second connection that opens the same log" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        SQLiteEngineFolderSyncs.record do |recorder|
          first = WalFolderSync.connect(path, "PRAGMA synchronous=FULL", "INSERT INTO t VALUES (1)")
          second = WalFolderSync.connect(path, "PRAGMA synchronous=FULL")
          recorder.count_of_syncs(folder).should eq(1)
          2.times { WalFolderSync.run(second, "INSERT INTO t VALUES (2)") }
          recorder.count_of_syncs(folder).should eq(2)
          second.close
          first.close
          recorder.count_of_syncs(folder).should eq(2)
        end
        SQLiteFileCheck.expect_sound(path, {1, 2, 2})
      end
    end

    it "syncs the folder of the main file and of an attached one, each once" do
      WalFolderSync.with_folder do |folder|
        WalFolderSync.with_folder do |other_folder|
          path = WalFolderSync.make_database(folder)
          other = WalFolderSync.make_database(other_folder)
          connection = WalFolderSync.connect(path, "ATTACH '#{other}' AS aux", "PRAGMA main.synchronous=FULL",
            "PRAGMA aux.synchronous=FULL")
          SQLiteEngineFolderSyncs.record do |recorder|
            2.times do
              {"BEGIN", "INSERT INTO main.t VALUES (1)", "INSERT INTO aux.t VALUES (1)", "COMMIT"}.each do |sql|
                WalFolderSync.run(connection, sql)
              end
            end
            recorder.count_of_syncs(folder).should eq(1)
            recorder.count_of_syncs(other_folder).should eq(1)
          end
          connection.close
          SQLiteFileCheck.expect_sound(path, {1, 1})
          SQLiteFileCheck.expect_sound(other, {1, 1})
        end
      end
    end

    it "syncs the folder again for a log that the last connection removed and a new one created" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        SQLiteEngineFolderSyncs.record do |recorder|
          2.times do |turn|
            File.exists?("#{path}-wal").should be_false
            connection = WalFolderSync.connect(path, "PRAGMA synchronous=FULL", "INSERT INTO t VALUES (1)")
            connection.close
            recorder.count_of_syncs(folder).should eq(turn + 1)
          end
        end
      end
    end

    it "syncs the folder again for the log of a connection that left WAL mode and came back" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        connection = WalFolderSync.connect(path, "PRAGMA synchronous=FULL", "INSERT INTO t VALUES (1)",
          "PRAGMA journal_mode=delete", "PRAGMA journal_mode=wal")
        SQLiteEngineFolderSyncs.record do |recorder|
          2.times { WalFolderSync.run(connection, "INSERT INTO t VALUES (2)") }
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
        end
        connection.close
      end
    end

    it "syncs the folder that holds the log of a database opened through a link" do
      WalFolderSync.with_folder do |folder|
        WalFolderSync.with_folder do |link_folder|
          path = WalFolderSync.make_database(folder)
          link = File.join(link_folder, "link.db")
          File.symlink(path, link)
          SQLiteEngineFolderSyncs.record do |recorder|
            connection = WalFolderSync.connect(link, "PRAGMA synchronous=FULL", "INSERT INTO t VALUES (1)")
            recorder.count_of_syncs(folder).should eq(1)
            recorder.count_of_syncs(link_folder).should eq(0)
            connection.close
          end
        end
      end
    end

    it "syncs neither the log nor its folder with synchronous=OFF" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        SQLiteEngineFolderSyncs.record do |recorder|
          # A file sync would raise.
          recorder.failing_file_suffix = "-wal"
          connection = WalFolderSync.connect(path, "PRAGMA synchronous=OFF", "INSERT INTO t VALUES (1)")
          WalFolderSync.checkpoint(connection)
          WalFolderSync.run(connection, "INSERT INTO t VALUES (2)")
          connection.close
          recorder.list_of_calls.should be_empty
        end
      end
    end

    it "syncs the folder at the first sync after synchronous=OFF becomes FULL" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        connection = WalFolderSync.connect(path, "PRAGMA synchronous=OFF", "INSERT INTO t VALUES (1)")
        SQLiteEngineFolderSyncs.record do |recorder|
          WalFolderSync.run(connection, "PRAGMA synchronous=FULL")
          WalFolderSync.run(connection, "INSERT INTO t VALUES (2)")
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
        end
        connection.close
      end
    end

    it "passes over a folder that cannot be opened, and does not try again" do
      pending!("root opens every folder") if LibC.getuid == 0
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        # The folder takes new files and lets nobody read it.
        File.chmod(folder, 0o333)
        SQLiteEngineFolderSyncs.record do |recorder|
          connection = WalFolderSync.connect(path, "PRAGMA synchronous=FULL",
            "INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)")
          recorder.list_of_calls.should eq(["refused #{folder}"])
          WalFolderSync.run(connection, "SELECT count(*) FROM t").should eq(["2"])
          connection.close
        end
      end
    end

    it "passes over a folder whose sync fails, and does not try again" do
      WalFolderSync.with_folder do |folder|
        path = WalFolderSync.make_database(folder)
        SQLiteEngineFolderSyncs.record do |recorder|
          recorder.folder_sync_fails = true
          connection = WalFolderSync.connect(path, "PRAGMA synchronous=FULL",
            "INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)")
          recorder.list_of_calls.should eq(["open #{folder}", "sync #{folder}"])
          WalFolderSync.run(connection, "SELECT count(*) FROM t").should eq(["2"])
          connection.close
        end
      end
    end
  end
end
