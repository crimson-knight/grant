require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../support/crystal_compiler"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/hot_journal"
require "../../support/sqlite_engine/reference_library"

private module HotJournalLock
  alias Engine = Grant::SQLite3::Engine
  alias Journal = SQLiteEngineHotJournal
  alias Level = Grant::SQLiteEngine::LockLevel

  LIST_OF_ENGINES = {"grant", "libsqlite3"}
  BUSY            = "5 database is locked"
  READ            = "SELECT a FROM t NOT INDEXED"
  WRITE           = "INSERT INTO t VALUES (8)"

  # Model the Windows interval between dropping SHARED and obtaining
  # EXCLUSIVE. The first handle still sees the journal header, but a
  # competing opener finishes recovery before the next open.
  class FinishedRecovery < Grant::SQLiteEngine::MemoryFileSystem
    property? finishing = false

    def open(path : String) : Grant::SQLiteEngine::DatabaseFile
      return super unless finishing? && path.ends_with?("-journal")
      raise "recreated a recovered journal" unless exists?(path)
      journal = super
      delete(path)
      journal
    end
  end

  class_property helper = ""

  def self.build_helper : Nil
    binary = File.tempname("grant_hot_journal_lock")
    source = File.expand_path("../../support/sqlite_engine/hot_journal_lock_helper.cr", __DIR__)
    arguments = ["build", "--no-color", "-o", binary, source]
    if flags = ENV["SPEC_GROUP_LINK_FLAGS"]?
      arguments << "--link-flags" << flags unless flags.empty?
    end
    output = IO::Memory.new
    status = Process.run(spec_crystal_compiler, arguments, output: output, error: output, chdir: File.expand_path("../../..", __DIR__))
    raise "building the recovery helper failed\n#{output}" unless status.success?
    self.helper = binary
  end

  def self.start(role : String, engine : String, path : String) : Process
    child = Process.new(helper, [role, engine, path], input: :pipe, output: :pipe, error: :inherit)
    child.output.read_timeout = 30.seconds
    child
  end

  def self.resume(child : Process) : Nil
    child.input.puts "go"
    child.input.flush
  end

  def self.connect(engine : String, path : String, & : Engine::Database ->) : Nil
    driver = engine == "grant" ? Engine::GrantEngine.new : Engine::LibSQLite3Engine.new
    code, connection = driver.open(path)
    begin
      code.should eq(0), "#{engine} open #{code} #{connection.error_message}"
      yield connection
    ensure
      connection.close
    end
  end

  def self.answer(connection : Engine::Database, sql : String) : String
    code, statement = connection.prepare(sql)
    begin
      list_of_rows = [] of String
      if code == Engine::OK_CODE
        while (code = statement.step) == Engine::ROW_CODE
          list_of_rows << statement.column_text(0)
        end
      end
      return "#{code} #{connection.error_message}" unless code == Engine::DONE_CODE
      list_of_rows.empty? ? "done" : list_of_rows.join(", ")
    ensure
      statement.finalize_statement
    end
  end

  def self.bytes(path : String) : Bytes
    File.open(path, "rb", &.getb_to_end)
  end

  # Two complete images from C. The file shows 99, the journal restores
  # 7, table first and index second. An interrupted replay is observable.
  def self.with_file(& : String, Bytes ->) : Nil
    folder = File.tempname("grant_recovery")
    Dir.mkdir(folder)
    path = File.join(folder, "main.db")
    begin
      connect("libsqlite3", path) do |db|
        db.exec("PRAGMA page_size=4096; PRAGMA journal_mode=DELETE; CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES(7)").should eq(0)
      end
      original = bytes(path)
      original.size.should eq(3 * 4096)
      connect("libsqlite3", path) do |db|
        db.exec("UPDATE t SET a=99").should eq(0)
        answer(db, READ).should eq("99")
      end
      list_of_records = [2_u32, 3_u32, 1_u32].map do |page|
        Journal::PageRecord.checked(17_u32, page, original[(page - 1) * 4096, 4096])
      end
      journal = Journal.encode([Journal::Segment.new(3_u32, 17_u32, 3_u32, 512_u32, 4096_u32, list_of_records)])
      yield path, journal
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  def self.refuses_access(db : Engine::Database) : Nil
    answer(db, READ).should eq(BUSY)
    answer(db, WRITE).should eq(BUSY)
    db.exec("PRAGMA busy_timeout=40").should eq(0)
    started = Time.instant
    answer(db, READ).should eq(BUSY)
    (Time.instant - started).total_milliseconds.should be >= 35
    db.exec("PRAGMA busy_timeout=0").should eq(0)
  end

  def self.check_pair(first : String, second : String, path : String, journal : Bytes) : Nil
    File.write("#{path}-journal", journal)
    child = start("pause", first, path)
    begin
      child.output.gets.should eq("shared")
      connect(second, path) do |db|
        refuses_access(db)
        bytes("#{path}-journal").should eq(journal)
        resume(child)
        if first == "grant"
          child.output.gets.should eq("one page")
          refuses_access(db)
          probe = Grant::SQLiteEngine::FileSystem.native.open(path)
          begin
            probe.reserved_elsewhere?.should be_false
            probe.lock(:shared).should be_false
          ensure
            probe.close
          end
          resume(child)
        end
        child.output.gets.should eq(first == "grant" ? "restored 7" : "read 7")
        File.exists?("#{path}-journal").should be_false
        answer(db, READ).should eq("7")
        answer(db, WRITE).should eq("done")
      end
    ensure
      child.input.close
      status = child.wait
    end
    status.success?.should be_true
  end
end

describe "Opening a rollback database after a crash (#581)" do
  before_all { HotJournalLock.build_helper }
  after_all do
    File.delete?(HotJournalLock.helper)
    File.delete?("#{HotJournalLock.helper}.dwarf")
  end

  it "links the pinned C SQLite 3.51.0 reference for the comparison" do
    pending!(SQLiteEngineReferenceLibrary.pending_reason("reference comparison")) unless SQLiteEngineReferenceLibrary.linked?
    SQLiteEngineReferenceLibrary.source_id.should eq(SQLiteEngineReferenceLibrary::SOURCE_ID)
  end

  HotJournalLock::LIST_OF_ENGINES.each do |first|
    HotJournalLock::LIST_OF_ENGINES.each do |second|
      it "refuses reads and writes by #{second} while #{first} upgrades, then restores once" do
        HotJournalLock.with_file do |path, journal|
          HotJournalLock.check_pair(first, second, path, journal)
          File.exists?("#{path}-journal").should be_false
          SQLiteFileCheck.expect_sound(path, {7, 8})
        end
      end
    end

    it "allows only the restored row on two connections of one process on #{first}" do
      HotJournalLock.with_file do |path, journal|
        HotJournalLock.connect(first, path) do |holder|
          holder.exec("BEGIN; SELECT a FROM t").should eq(0)
          # Place the fixture after SHARED so this connection owns that
          # lock at the exact point where its peer checks for a writer.
          File.write("#{path}-journal", journal)
          HotJournalLock.connect(first, path) do |peer|
            HotJournalLock.refuses_access(peer)
            holder.exec("ROLLBACK").should eq(0)
            HotJournalLock.answer(peer, HotJournalLock::READ).should eq("7")
          end
        end
        File.exists?("#{path}-journal").should be_false
        SQLiteFileCheck.expect_sound(path, {7})
      end
    end

    it "lets #{first} finish after the recovering program dies between the table and index writes" do
      HotJournalLock.with_file do |path, journal|
        File.write("#{path}-journal", journal)
        dirty = HotJournalLock.bytes(path)
        child = HotJournalLock.start("interrupt", "grant", path)
        child.input.close
        child.output.gets.should eq("one page")
        child.wait.success?.should be_true
        partial = HotJournalLock.bytes(path)
        partial[4096, 4096].should_not eq(dirty[4096, 4096])
        partial[8192, 4096].should eq(dirty[8192, 4096])
        HotJournalLock.bytes("#{path}-journal").should eq(journal)
        HotJournalLock.connect(first, path) do |db|
          HotJournalLock.answer(db, HotJournalLock::READ).should eq("7")
        end
        File.exists?("#{path}-journal").should be_false
        SQLiteFileCheck.expect_sound(path, {7})
      end
    end

    it "leaves a live writer's journal intact and reads the committed row on #{first}" do
      HotJournalLock.with_file do |path, journal|
        HotJournalLock.connect(first, path) do |writer|
          writer.exec("BEGIN IMMEDIATE").should eq(0)
          # A readable header makes RESERVED the only reason to skip it.
          File.write("#{path}-journal", journal)
          child = HotJournalLock.start("read", first, path)
          child.input.close
          child.output.gets.should eq("read 99")
          child.wait.success?.should be_true
          HotJournalLock.bytes("#{path}-journal").should eq(journal)
          File.delete?("#{path}-journal")
          writer.exec("ROLLBACK").should eq(0)
        end
        SQLiteFileCheck.expect_sound(path, {99})
      end
    end

    it "opens three #{first} programs together twenty times and checks the table and index after each race" do
      20.times do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          list_of_children = [] of Process
          begin
            3.times { list_of_children << HotJournalLock.start("race", first, path) }
            list_of_children.each(&.output.gets.should(eq("ready")))
            list_of_children.each { |child| HotJournalLock.resume(child) }
            list_of_answers = list_of_children.map { |child| child.output.gets || "ended" }
            # Even all three can exhaust their budgets if they upgrade
            # together on every attempt. Only an exact SQLITE_BUSY can
            # retry, once on the same connection, after all have answered.
            list_of_children.each_with_index do |child, index|
              next unless list_of_answers[index] == HotJournalLock::BUSY
              HotJournalLock.resume(child)
              list_of_answers[index] = child.output.gets || "ended"
            end
            expected = first == "grant" ? ["read 7", "read 7", "restored 7"] : ["read 7", "read 7", "read 7"]
            list_of_answers.sort.should eq(expected)
          ensure
            list_of_children.each(&.input.close)
            list_of_statuses = list_of_children.map(&.wait)
          end
          list_of_statuses.each(&.success?.should be_true)
          File.exists?("#{path}-journal").should be_false
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end

    it "keeps the #{first} opener alive after its entire busy budget expires" do
      HotJournalLock.with_file do |path, journal|
        File.write("#{path}-journal", journal)
        reader = Grant::SQLiteEngine::FileSystem.native.open(path)
        begin
          reader.lock(:shared).should be_true
          child = HotJournalLock.start("race", first, path)
          begin
            child.output.gets.should eq("ready")
            HotJournalLock.resume(child)
            child.output.gets.should eq(HotJournalLock::BUSY)
            HotJournalLock.bytes("#{path}-journal").should eq(journal)
            reader.unlock(:none)
            HotJournalLock.resume(child)
            child.output.gets.should eq(first == "grant" ? "restored 7" : "read 7")
          ensure
            child.input.close
            status = child.wait
          end
          status.success?.should be_true
        ensure
          reader.close
        end
        File.exists?("#{path}-journal").should be_false
        SQLiteFileCheck.expect_sound(path, {7})
      end
    end
  end

  describe ".open_read_write" do
    it "reads normally with a missing journal" do
      HotJournalLock.with_file do |path, _|
        HotJournalLock.connect("grant", path) do |db|
          HotJournalLock.answer(db, HotJournalLock::READ).should eq("99")
        end
        SQLiteFileCheck.expect_sound(path, {99})
      end
    end

    it "leaves the journal gone if another opener finished before EXCLUSIVE" do
      HotJournalLock.with_file do |path, journal|
        files = HotJournalLock::FinishedRecovery.new
        files.open("main").write_at(0_i64, HotJournalLock.bytes(path))
        files.open("main-journal").write_at(0_i64, journal)
        files.finishing = true
        pager = Grant::SQLiteEngine::Pager.open_read_write(files, "main")
        begin
          files.exists?("main-journal").should be_false
          pager.page_count.should eq(3_u32)
          pager.lock_level.should eq(HotJournalLock::Level::None)
        ensure
          pager.close
        end
      end
    end

    context "at the boundary with no competing reader" do
      it "finishes recovery at open and gives the file back" do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path)
          begin
            pager.lock_level.should eq(HotJournalLock::Level::None)
            pager.page_count.should eq(3_u32)
            File.exists?("#{path}-journal").should be_false
          ensure
            pager.close
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end

    context "just past the boundary with one competing reader" do
      it "opens unread, drops SHARED after each refusal and retries on this pager" do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          files = Grant::SQLiteEngine::FileSystem.native
          reader = files.open(path)
          begin
            reader.lock(:shared).should be_true
            pager = Grant::SQLiteEngine::Pager.open_read_write(files, path)
            begin
              pager.lock_level.should eq(HotJournalLock::Level::None)
              pager.header.should be_nil
              expect_raises(Grant::SQLiteEngine::Busy, /\Adatabase is locked \(a hot journal needs an exclusive lock\)\z/) { pager.acquire_read_lock }
              pager.lock_level.should eq(HotJournalLock::Level::None)
              HotJournalLock.bytes("#{path}-journal").should eq(journal)
              reader.unlock(:none)
              pager.acquire_read_lock
              pager.lock_level.should eq(HotJournalLock::Level::Shared)
              pager.page_count.should eq(3_u32)
              File.exists?("#{path}-journal").should be_false
              pager.release_read_lock
              pager.lock_level.should eq(HotJournalLock::Level::None)
            ensure
              pager.close
            end
          ensure
            reader.close
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end
  end

  describe "#lock" do
    it "distinguishes a writer from a reader in this process" do
      HotJournalLock.with_file do |path, _|
        files = Grant::SQLiteEngine::FileSystem.native
        reader = files.open(path)
        writer = files.open(path)
        begin
          reader.lock(:shared).should be_true
          writer.lock(:shared).should be_true
          reader.reserved_elsewhere?.should be_false
          writer.lock(:reserved).should be_true
          reader.reserved_elsewhere?.should be_true
          writer.unlock(:shared)
          reader.reserved_elsewhere?.should be_false
        ensure
          writer.close
          reader.close
        end
        SQLiteFileCheck.expect_sound(path, {99})
      end
    end

    context "at the boundary with the last other reader gone" do
      it "takes EXCLUSIVE directly and drops back to SHARED" do
        HotJournalLock.with_file do |path, _|
          file = Grant::SQLiteEngine::FileSystem.native.open(path)
          begin
            file.lock(:shared).should be_true
            file.lock(:exclusive).should be_true
            file.lock_level.should eq(HotJournalLock::Level::Exclusive)
            file.unlock(:shared)
            file.lock_level.should eq(HotJournalLock::Level::Shared)
          ensure
            file.close
          end
          SQLiteFileCheck.expect_sound(path, {99})
        end
      end
    end

    context "just past the boundary with one other reader" do
      it "keeps SHARED on refusal and permits a retry" do
        HotJournalLock.with_file do |path, _|
          file = Grant::SQLiteEngine::FileSystem.native.open(path)
          other = Grant::SQLiteEngine::FileSystem.native.open(path)
          begin
            file.lock(:shared).should be_true
            other.lock(:shared).should be_true
            file.lock(:exclusive).should be_false
            file.lock_level.should eq(HotJournalLock::Level::Shared)
            other.reserved_elsewhere?.should be_false
            other.unlock(:none)
            file.lock(:exclusive).should be_true
          ensure
            other.close
            file.close
          end
          SQLiteFileCheck.expect_sound(path, {99})
        end
      end
    end
  end

  describe "Other callers of Pager.open_read_write" do
    it "defers Database.open recovery under a competing reader and recovers on retry" do
      HotJournalLock.with_file do |path, journal|
        File.write("#{path}-journal", journal)
        reader = Grant::SQLiteEngine::FileSystem.native.open(path)
        begin
          reader.lock(:shared).should be_true
          database = Grant::SQLiteEngine::Database.open(path, read_write: true, busy_timeout: 40.milliseconds)
          begin
            database.pager.lock_level.should eq(HotJournalLock::Level::None)
            database.header.should be_nil
            expect_raises(Grant::SQLiteEngine::Busy, /\Adatabase is locked \(a hot journal needs an exclusive lock\)\z/) do
              database.rows("t")
            end
            database.pager.lock_level.should eq(HotJournalLock::Level::None)
            started = Time.instant
            expect_raises(Grant::SQLiteEngine::Busy, /\Adatabase is locked\z/) do
              database.transaction { }
            end
            (Time.instant - started).total_milliseconds.should be >= 35
            database.pager.lock_level.should eq(HotJournalLock::Level::None)
            HotJournalLock.bytes("#{path}-journal").should eq(journal)
            reader.unlock(:none)
            database.rows("t").map(&.values).should eq([[7_i64]])
            database.pager.lock_level.should eq(HotJournalLock::Level::None)
            File.exists?("#{path}-journal").should be_false
          ensure
            database.close
          end
        ensure
          reader.close
        end
        SQLiteFileCheck.expect_sound(path, {7})
      end
    end

    HotJournalLock::LIST_OF_ENGINES.each do |engine|
      it "refuses ATTACH of a contended hot journal on #{engine}, then recovers on retry" do
        HotJournalLock.with_file do |path, journal|
          HotJournalLock.connect(engine, path) do |holder|
            holder.exec("BEGIN; SELECT a FROM t").should eq(0)
            File.write("#{path}-journal", journal)
            HotJournalLock.connect(engine, ":memory:") do |db|
              HotJournalLock.answer(db, "ATTACH '#{path}' AS aux").should eq(HotJournalLock::BUSY)
              db.exec("PRAGMA busy_timeout=40").should eq(0)
              started = Time.instant
              HotJournalLock.answer(db, "ATTACH '#{path}' AS aux").should eq(HotJournalLock::BUSY)
              (Time.instant - started).total_milliseconds.should be >= 35
              HotJournalLock.bytes("#{path}-journal").should eq(journal)
              holder.exec("ROLLBACK").should eq(0)
              HotJournalLock.answer(db, "ATTACH '#{path}' AS aux").should eq("done")
              File.exists?("#{path}-journal").should be_false
              HotJournalLock.answer(db, "SELECT a FROM aux.t NOT INDEXED").should eq("7")
              HotJournalLock.answer(db, "INSERT INTO aux.t VALUES (8)").should eq("done")
            end
          end
          SQLiteFileCheck.expect_sound(path, {7, 8})
        end
      end

      it "refuses VACUUM INTO an existing database with a contended hot journal on #{engine}, then reports output file already exists after release" do
        HotJournalLock.with_file do |path, journal|
          HotJournalLock.connect(engine, path) do |holder|
            holder.exec("BEGIN; SELECT a FROM t").should eq(0)
            File.write("#{path}-journal", journal)
            HotJournalLock.connect(engine, ":memory:") do |db|
              db.exec("CREATE TABLE s(v); INSERT INTO s VALUES (1)").should eq(0)
              HotJournalLock.answer(db, "VACUUM INTO '#{path}'").should eq(HotJournalLock::BUSY)
              db.exec("PRAGMA busy_timeout=40").should eq(0)
              started = Time.instant
              HotJournalLock.answer(db, "VACUUM INTO '#{path}'").should eq(HotJournalLock::BUSY)
              (Time.instant - started).total_milliseconds.should be >= 35
              HotJournalLock.bytes("#{path}-journal").should eq(journal)
              holder.exec("ROLLBACK").should eq(0)
              HotJournalLock.answer(db, "VACUUM INTO '#{path}'").should eq("1 output file already exists")
              File.exists?("#{path}-journal").should be_false
            end
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end
  end

  describe "#attach" do
    it "attaches a database without a hot journal" do
      HotJournalLock.with_file do |path, _|
        main = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:"))
        begin
          session = Grant::SQLiteEngine::Query::Session.new(main)
          session.attach(path, "aux")
          begin
            session.table("t", "aux").try(&.entry.object_name).should eq("t")
            session.list_of_attached.first[1].pager.lock_level.should eq(HotJournalLock::Level::None)
          ensure
            session.close_attached
          end
        ensure
          main.close
        end
      end
    end

    context "at the boundary with no competing reader on an attached hot journal" do
      it "recovers the journal and attaches the database" do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          main = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:"))
          begin
            session = Grant::SQLiteEngine::Query::Session.new(main)
            session.attach(path, "aux")
            begin
              session.table("t", "aux").try(&.entry.object_name).should eq("t")
              session.list_of_attached.first[1].pager.lock_level.should eq(HotJournalLock::Level::None)
              File.exists?("#{path}-journal").should be_false
            ensure
              session.close_attached
            end
          ensure
            main.close
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end

    context "just past the boundary with one competing reader on an attached hot journal" do
      it "raises SQLError database is locked without leaving the file attached" do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          reader = Grant::SQLiteEngine::FileSystem.native.open(path)
          begin
            reader.lock(:shared).should be_true
            main = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:"))
            begin
              session = Grant::SQLiteEngine::Query::Session.new(main)
              expect_raises(Grant::SQLiteEngine::SQLError, /\Adatabase is locked\z/) { session.attach(path, "aux") }
              session.list_of_attached.should be_empty
              HotJournalLock.bytes("#{path}-journal").should eq(journal)
              reader.unlock(:none)
              session.attach(path, "aux")
              begin
                session.table("t", "aux").try(&.entry.object_name).should eq("t")
                session.list_of_attached.first[1].pager.lock_level.should eq(HotJournalLock::Level::None)
                File.exists?("#{path}-journal").should be_false
              ensure
                session.close_attached
              end
            ensure
              main.close
            end
          ensure
            reader.close
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end
  end

  describe "#run" do
    it "copies a database into a new file" do
      HotJournalLock.with_file do |path, _|
        copy = "#{path}.copy"
        main = Grant::SQLiteEngine::Database.open(path, read_write: true)
        begin
          session = Grant::SQLiteEngine::Query::Session.new(main)
          parsed = Grant::SQLiteEngine::SQL::Parser.parse("VACUUM INTO '#{copy}'")
          if parsed.is_a?(Grant::SQLiteEngine::SQL::Vacuum) && (vacuum = Grant::SQLiteEngine::Query::VacuumIntoPlan.for(session, parsed))
            vacuum.run([] of Grant::SQLiteEngine::Value).should eq([] of Array(Grant::SQLiteEngine::Value))
          else
            fail "expected VacuumIntoPlan"
          end
        ensure
          main.close
        end
        SQLiteFileCheck.expect_sound(copy, {99})
      end
    end

    context "at the boundary with no competing reader on an existing hot-journal target" do
      it "recovers the target journal and reports output file already exists" do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          main = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:"))
          begin
            session = Grant::SQLiteEngine::Query::Session.new(main)
            parsed = Grant::SQLiteEngine::SQL::Parser.parse("VACUUM INTO '#{path}'")
            if parsed.is_a?(Grant::SQLiteEngine::SQL::Vacuum) && (vacuum = Grant::SQLiteEngine::Query::VacuumIntoPlan.for(session, parsed))
              expect_raises(Grant::SQLiteEngine::SQLError, /\Aoutput file already exists\z/) { vacuum.run([] of Grant::SQLiteEngine::Value) }
            else
              fail "expected VacuumIntoPlan"
            end
            File.exists?("#{path}-journal").should be_false
          ensure
            main.close
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end

    context "just past the boundary with one competing reader on an existing hot-journal target" do
      it "raises SQLError database is locked without touching the journal" do
        HotJournalLock.with_file do |path, journal|
          File.write("#{path}-journal", journal)
          reader = Grant::SQLiteEngine::FileSystem.native.open(path)
          begin
            reader.lock(:shared).should be_true
            main = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:"))
            begin
              session = Grant::SQLiteEngine::Query::Session.new(main)
              parsed = Grant::SQLiteEngine::SQL::Parser.parse("VACUUM INTO '#{path}'")
              if parsed.is_a?(Grant::SQLiteEngine::SQL::Vacuum) && (vacuum = Grant::SQLiteEngine::Query::VacuumIntoPlan.for(session, parsed))
                expect_raises(Grant::SQLiteEngine::SQLError, /\Adatabase is locked\z/) { vacuum.run([] of Grant::SQLiteEngine::Value) }
                HotJournalLock.bytes("#{path}-journal").should eq(journal)
                reader.unlock(:none)
                expect_raises(Grant::SQLiteEngine::SQLError, /\Aoutput file already exists\z/) { vacuum.run([] of Grant::SQLiteEngine::Value) }
                File.exists?("#{path}-journal").should be_false
              else
                fail "expected VacuumIntoPlan"
              end
            ensure
              main.close
            end
          ensure
            reader.close
          end
          SQLiteFileCheck.expect_sound(path, {7})
        end
      end
    end
  end
end
