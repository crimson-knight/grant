# A helper process of spec/grant/sqlite_engine/super_journal_spec.cr: C SQLite
# dies in a COMMIT that changes two rollback-journal files. Such a COMMIT
# deletes the super-journal, which saves the transaction, and then the
# journal of each file. The process ends with _exit in place of deletion
# number STOP_BEFORE of that COMMIT.
#
#   super_journal_writer MAIN ATTACHED STOP_BEFORE
#
# Each file holds a table t(a) whose rows read 'old' before the transaction
# and 'new' after it. Prints the paths deleted before it stopped.
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

# The first fields of sqlite3_vfs, up to the method this process replaces.
lib LibSQLiteFileMethods
  struct Vfs
    version : Int32
    file_size : Int32
    longest_path : Int32
    next_vfs : Void*
    name : UInt8*
    app_data : Void*
    open : Void*
    delete : (Vfs*, UInt8*, Int32) -> Int32
  end

  fun find = sqlite3_vfs_find(name : UInt8*) : Vfs*
end

module SuperJournalWriter
  alias Engine = Grant::SQLite3::Engine

  ROWS = 40

  class_property stop_before = 0
  class_property deletions = 0
  class_property! delete : (LibSQLiteFileMethods::Vfs*, UInt8*, Int32) -> Int32

  def self.run(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    abort "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end

  def self.open(path : String) : Engine::Database
    code, database = Engine::LibSQLite3Engine.new.open(path)
    abort "open #{code} #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  def self.perform(main : String, attached : String) : NoReturn
    {main, attached}.each do |path|
      database = open(path)
      run(database, "PRAGMA page_size=1024; PRAGMA journal_mode=DELETE; CREATE TABLE t(a); " \
                    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < #{ROWS}) INSERT INTO t SELECT 'old' FROM n")
      database.close
    end
    database = open(main)
    run(database, "ATTACH '#{attached}' AS attached; BEGIN; UPDATE main.t SET a = 'new'; UPDATE attached.t SET a = 'new'")
    stop_at_deletion
    run(database, "COMMIT")
    LibC._exit(0)
  end

  def self.stop_at_deletion : Nil
    vfs = LibSQLiteFileMethods.find(nil)
    self.delete = vfs.value.delete
    vfs.value.delete = ->(this : LibSQLiteFileMethods::Vfs*, path : UInt8*, sync_folder : Int32) do
      LibC._exit(0) if SuperJournalWriter.deletions == SuperJournalWriter.stop_before
      SuperJournalWriter.deletions += 1
      STDOUT.puts String.new(path)
      STDOUT.flush
      SuperJournalWriter.delete.call(this, path, sync_folder)
    end
  end
end

SuperJournalWriter.stop_before = ARGV[2].to_i
SuperJournalWriter.perform(ARGV[0], ARGV[1])
