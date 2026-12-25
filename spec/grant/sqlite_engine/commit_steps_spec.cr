require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/sqlite_engine/query"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/watched_file_system"

private module CommitSteps
  alias Engine = Grant::SQLiteEngine
  alias Call = WatchedFileSystem::Call

  # Yields the folder of a database `app.db` in *journal_mode* that holds the
  # row 1 in `t`.
  def self.with_database(journal_mode : Engine::JournalMode, & : String ->) : Nil
    folder = File.tempname("grant_commit_steps")
    Dir.mkdir(folder)
    begin
      path = File.join(File.realpath(folder), "app.db")
      make_database(path, journal_mode)
      yield path
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  # Yields a pager in a write transaction that changed no page, while
  # another connection reads the file.
  def self.with_no_changed_page(& : String, Engine::Pager ->) : Nil
    with_database(:delete) do |path|
      pager = open(path).pager
      other = open(path).pager
      other.acquire_read_lock
      pager.begin_write
      yield path, pager
      other.release_read_lock
      other.close
      pager.close
      SQLiteFileCheck.expect_sound(path, {1})
    end
  end

  def self.make_database(path : String, journal_mode : Engine::JournalMode) : Nil
    database = open(path)
    database.journal_mode = journal_mode
    session = Engine::Query::Session.new(database)
    {"CREATE TABLE t(a)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1)"}.each { |sql| run(session, sql) }
    database.close
  end

  def self.open(path : String, file_system : Engine::FileSystem = Engine::FileSystem.native) : Engine::Database
    Engine::Database.new(Engine::Pager.open_read_write(file_system, path), path)
  end

  def self.run(session : Engine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # Yields a pager in a write transaction that changed page 1 (its
  # application id becomes 7), and a second pager of the same file.
  def self.with_changed_page(journal_mode : Engine::JournalMode, & : String, Engine::Pager, Engine::Pager ->) : Nil
    with_database(journal_mode) do |path|
      pager = open(path).pager
      other = open(path).pager
      pager.begin_write
      pager.page_for_write(1_u32)[APPLICATION_ID_LAST_BYTE] = 7_u8
      yield path, pager, other
      other.close
      pager.close
      SQLiteFileCheck.expect_sound(path, {1})
    end
  end

  # Yields a session on `app.db`.
  def self.with_session(& : Engine::Query::Session ->) : Nil
    with_database(:delete) do |path|
      database = open(path)
      yield Engine::Query::Session.new(database)
      database.close
    end
  end

  # Yields a session on `app.db` with `aux.db` attached, both with a change in
  # the open transaction, the files it uses, and the two paths. Afterward
  # `app.db` must hold *main_row* and `aux.db` *aux_row*: 2 is the change, 1
  # the row before it.
  def self.with_changes_in_two_files(journal_mode : Engine::JournalMode = :delete, main_row : UInt8 = 2_u8, aux_row : UInt8 = 2_u8, & : Engine::Query::Session, WatchedFileSystem, String, String ->) : Nil
    with_database(journal_mode) do |path|
      aux_path = File.join(File.dirname(path), "aux.db")
      make_database(aux_path, journal_mode)
      file_system = WatchedFileSystem.new
      database = open(path, file_system)
      session = Engine::Query::Session.new(database)
      session.list_of_attached << {"aux", open(aux_path, file_system)}
      session.reset_schema
      {"BEGIN", "UPDATE main.t SET a = 2", "UPDATE aux.t SET a = 2"}.each { |sql| run(session, sql) }
      yield session, file_system, path, aux_path
      session.close_attached
      database.close
      SQLiteFileCheck.expect_sound(path, {main_row})
      SQLiteFileCheck.expect_sound(aux_path, {aux_row})
    end
  end

  # Yields what `with_changes_in_two_files` yields while another connection
  # reads each file, and the list that gets the file of every try to lock.
  # `app.db`'s reader leaves at the 5th try and `aux.db`'s at the try
  # *aux_reader_leaves_at*.
  #
  # With busy_timeout 100 the handler sleeps 8 times: 1, 2, 5, 10, 15, 20, 25
  # and the last 22 ms. Four go to `app.db` and four to `aux.db`, whose last
  # try is the 10th of all.
  def self.with_readers_of_two_files(aux_reader_leaves_at : UInt8, & : Engine::Query::Session, Array(String) ->) : Nil
    with_changes_in_two_files do |session, file_system, path, aux_path|
      main_reader = open(path)
      aux_reader = open(aux_path)
      {main_reader, aux_reader}.each(&.pager.acquire_read_lock)
      list_of_tries = [] of String
      file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
        next unless call.lock?
        list_of_tries << File.basename(file)
        main_reader.close if list_of_tries.size == 5
        aux_reader.close if list_of_tries.size == aux_reader_leaves_at
      end
      session.database.pager.busy_timeout = 100.milliseconds
      yield session, list_of_tries
    end
  end

  # From now on every sync of the file *name* fails, or only the first one.
  def self.refuse_sync(file_system : WatchedFileSystem, name : String, once : Bool) : Nil
    has_refused = false
    file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
      next unless call.sync? && File.basename(file) == name
      next if once && has_refused
      has_refused = true
      raise IO::Error.new("sync of #{name} refused")
    end
  end

  # The database header's application id is at bytes 68 to 71.
  APPLICATION_ID_LAST_BYTE = 71

  def self.application_id_in_file(path : String) : UInt8
    File.open(path) do |file|
      file.seek(APPLICATION_ID_LAST_BYTE)
      file.read_byte || raise "#{path} is too short"
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#lock_for_commit" do
    it "is refused while another connection reads, and taken after it, with nothing written before" do
      CommitSteps.with_changed_page(:delete) do |path, pager, other|
        other.acquire_read_lock
        expect_raises(Grant::SQLiteEngine::Busy) { pager.lock_for_commit }
        CommitSteps.application_id_in_file(path).should eq(0)
        other.release_read_lock
        pager.lock_for_commit
        CommitSteps.application_id_in_file(path).should eq(0)
        expect_raises(Grant::SQLiteEngine::Busy) { other.acquire_read_lock }
        pager.commit
        CommitSteps.application_id_in_file(path).should eq(7)
      end
    end

    it "lets another connection go on reading in WAL mode" do
      CommitSteps.with_changed_page(:wal) do |_, pager, other|
        other.acquire_read_lock
        pager.lock_for_commit
        pager.commit
        other.read_page(1_u32)[CommitSteps::APPLICATION_ID_LAST_BYTE].should eq(0)
        other.release_read_lock
      end
    end

    context "at the boundary: a transaction that changed no page" do
      it "takes no lock, so another connection's read stops nothing" do
        CommitSteps.with_no_changed_page do |_, pager|
          pager.lock_for_commit
          pager.lock_level.reserved?.should be_true
        end
      end
    end

    context "just past the boundary: no transaction" do
      it "raises" do
        CommitSteps.with_database(:delete) do |path|
          pager = CommitSteps.open(path).pager
          expect_raises(Grant::SQLiteEngine::Error, "no write transaction is open") { pager.lock_for_commit }
          pager.close
        end
      end
    end
  end

  describe "#write_for_commit" do
    it "writes the file beside its journal, and a rollback puts the file back" do
      CommitSteps.with_changed_page(:delete) do |path, pager, _|
        pager.lock_for_commit
        pager.write_for_commit
        CommitSteps.application_id_in_file(path).should eq(7)
        File.exists?("#{path}-journal").should be_true
        pager.in_write_transaction?.should be_true
        pager.rollback
        CommitSteps.application_id_in_file(path).should eq(0)
        File.exists?("#{path}-journal").should be_false
        pager.read_page(1_u32)[CommitSteps::APPLICATION_ID_LAST_BYTE].should eq(0)
      end
    end

    it "leaves the WAL as it is in WAL mode" do
      CommitSteps.with_changed_page(:wal) do |path, pager, _|
        size = File.size("#{path}-wal")
        pager.lock_for_commit
        pager.write_for_commit
        File.size("#{path}-wal").should eq(size)
        pager.finish_commit
        File.size("#{path}-wal").should be > size
      end
    end

    context "at the boundary: a transaction that changed no page" do
      it "writes no journal" do
        CommitSteps.with_no_changed_page do |path, pager|
          pager.write_for_commit
          File.exists?("#{path}-journal").should be_false
        end
      end
    end

    context "just past the boundary: the file is not locked" do
      it "raises and writes nothing" do
        CommitSteps.with_changed_page(:delete) do |path, pager, _|
          expect_raises(Grant::SQLiteEngine::Error, "the file is not locked for the commit") { pager.write_for_commit }
          CommitSteps.application_id_in_file(path).should eq(0)
        end
      end
    end
  end

  describe "#finish_commit" do
    it "ends the journal and the transaction, and another connection reads the change" do
      CommitSteps.with_changed_page(:delete) do |path, pager, other|
        pager.lock_for_commit
        pager.write_for_commit
        pager.finish_commit
        pager.in_write_transaction?.should be_false
        File.exists?("#{path}-journal").should be_false
        other.with_read_lock { other.read_page(1_u32)[CommitSteps::APPLICATION_ID_LAST_BYTE].should eq(7) }
      end
    end

    context "at the boundary: a transaction that changed no page" do
      it "ends it without the other steps" do
        CommitSteps.with_no_changed_page do |_, pager|
          pager.finish_commit
          pager.in_write_transaction?.should be_false
        end
      end
    end

    context "just past the boundary: the changed pages are not written" do
      it "raises and keeps the transaction" do
        CommitSteps.with_changed_page(:delete) do |path, pager, _|
          pager.lock_for_commit
          expect_raises(Grant::SQLiteEngine::Error, "the changed pages are not written") { pager.finish_commit }
          pager.in_write_transaction?.should be_true
          pager.commit
          CommitSteps.application_id_in_file(path).should eq(7)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#commit_transaction" do
    it "locks both files before it writes one, and syncs both before a journal ends" do
      CommitSteps.with_changes_in_two_files do |session, file_system, _, _|
        list_of_calls = [] of {CommitSteps::Call, String}
        file_system.watcher = WatchedFileSystem::Watcher.new { |call, file| list_of_calls << {call, File.basename(file)} unless call.read? }
        session.commit_transaction
        list_of_calls.reject { |call, file| file.ends_with?("-journal") && !call.delete? }.uniq!.should eq([
          {CommitSteps::Call::Lock, "app.db"}, {CommitSteps::Call::Lock, "aux.db"},
          {CommitSteps::Call::Write, "app.db"}, {CommitSteps::Call::Sync, "app.db"},
          {CommitSteps::Call::Write, "aux.db"}, {CommitSteps::Call::Sync, "aux.db"},
          {CommitSteps::Call::Delete, "app.db-journal"}, {CommitSteps::Call::Delete, "aux.db-journal"},
        ])
      end
    end

    context "at the boundary: the last reader leaves at the last try of one busy_timeout" do
      it "stores both files" do
        CommitSteps.with_readers_of_two_files(aux_reader_leaves_at: 10_u8) do |session, list_of_tries|
          session.commit_transaction
          session.in_transaction?.should be_false
          list_of_tries.should eq(["app.db"] * 5 + ["aux.db"] * 5)
        end
      end
    end

    context "just past the boundary: the last reader leaves after that try" do
      it "is refused with the transaction open, and the next COMMIT stores both files" do
        CommitSteps.with_readers_of_two_files(aux_reader_leaves_at: 11_u8) do |session, list_of_tries|
          error = expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { session.commit_transaction }
          error.result_code.should eq(Grant::SQLiteEngine::SQLError::BUSY)
          list_of_tries.should eq(["app.db"] * 5 + ["aux.db"] * 5)
          session.in_transaction?.should be_true
          session.commit_transaction
        end
      end
    end

    {"app.db", "app.db-journal", "aux.db", "aux.db-journal"}.each do |name|
      it "undoes both files when one sync of #{name} fails" do
        CommitSteps.with_changes_in_two_files(main_row: 1_u8, aux_row: 1_u8) do |session, file_system, path, aux_path|
          CommitSteps.refuse_sync(file_system, name, once: true)
          expect_raises(IO::Error, "sync of #{name} refused") { session.commit_transaction }
          session.in_transaction?.should be_false
          {path, aux_path}.each { |file| File.exists?("#{file}-journal").should be_false }
        end
      end
    end

    it "undoes both files in WAL mode when one sync of the first WAL fails" do
      CommitSteps.with_changes_in_two_files(:wal, main_row: 1_u8, aux_row: 1_u8) do |session, file_system, _, _|
        CommitSteps.refuse_sync(file_system, "app.db-wal", once: true)
        expect_raises(IO::Error, "sync of app.db-wal refused") { session.commit_transaction }
        session.in_transaction?.should be_false
      end
    end

    # Each WAL is permanent once its frames are in it (#515).
    it "keeps the first file's change in WAL mode when one sync of the second WAL fails" do
      CommitSteps.with_changes_in_two_files(:wal, main_row: 2_u8, aux_row: 1_u8) do |session, file_system, _, _|
        CommitSteps.refuse_sync(file_system, "aux.db-wal", once: true)
        expect_raises(IO::Error, "sync of aux.db-wal refused") { session.commit_transaction }
        session.in_transaction?.should be_false
      end
    end

    context "when the rollback of a failed COMMIT fails as well" do
      it "keeps the transaction open, and a ROLLBACK undoes both files once the drive works" do
        CommitSteps.with_changes_in_two_files(main_row: 1_u8, aux_row: 1_u8) do |session, file_system, _, _|
          CommitSteps.refuse_sync(file_system, "aux.db", once: false)
          expect_raises(IO::Error, "sync of aux.db refused") { session.commit_transaction }
          session.in_transaction?.should be_true
          file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _file| }
          CommitSteps.run(session, "ROLLBACK")
          session.in_transaction?.should be_false
        end
      end

      # The behavior #580 is to repair: a COMMIT must be refused here.
      it "stores only the second file with another COMMIT once the drive works" do
        CommitSteps.with_changes_in_two_files(main_row: 1_u8, aux_row: 2_u8) do |session, file_system, _, _|
          CommitSteps.refuse_sync(file_system, "aux.db", once: false)
          expect_raises(IO::Error, "sync of aux.db refused") { session.commit_transaction }
          file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _file| }
          session.commit_transaction
          session.in_transaction?.should be_false
        end
      end
    end

    context "at the boundary: a transaction that changed nothing" do
      it "ends it" do
        CommitSteps.with_session do |session|
          CommitSteps.run(session, "BEGIN")
          session.commit_transaction
          session.in_transaction?.should be_false
        end
      end
    end

    context "just past the boundary: no transaction" do
      it "raises" do
        CommitSteps.with_session do |session|
          expect_raises(Grant::SQLiteEngine::SQLError, "cannot commit - no transaction is active") { session.commit_transaction }
        end
      end
    end
  end

  describe "#release" do
    it "closes an inner savepoint and keeps the transaction open" do
      CommitSteps.with_session do |session|
        {"SAVEPOINT s", "SAVEPOINT inner"}.each { |sql| CommitSteps.run(session, sql) }
        session.release("inner")
        session.in_transaction?.should be_true
        expect_raises(Grant::SQLiteEngine::SQLError, "no such savepoint: inner") { session.release("inner") }
      end
    end

    context "at the boundary: the outermost savepoint" do
      it "commits the transaction" do
        CommitSteps.with_session do |session|
          {"SAVEPOINT s", "SAVEPOINT inner"}.each { |sql| CommitSteps.run(session, sql) }
          session.release("s")
          session.in_transaction?.should be_false
        end
      end
    end

    context "just past the boundary: no savepoint" do
      it "raises" do
        CommitSteps.with_session do |session|
          expect_raises(Grant::SQLiteEngine::SQLError, "no such savepoint: s") { session.release("s") }
        end
      end
    end
  end
end
