require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../support/sqlite_engine/file_check"
require "../../support/sqlite_engine/sqlite3_shell"
require "../../support/sqlite_engine/watched_file_system"

# A rollback that storage refuses as well (#580). The result codes and rows are
# those of C SQLite 3.51.0, run with a file system that fails the same way.
private module FailedRollback
  alias Engine = Grant::SQLiteEngine
  alias C = Grant::SQLite3::Engine
  alias Call = WatchedFileSystem::Call

  # sqlite3.h's SQLITE_ERROR, SQLITE_BUSY and SQLITE_IOERR.
  ERROR    =  1
  BUSY     =  5
  IO_ERROR = 10

  # The rows a spilling transaction changes: far more pages than its cache.
  MANY_ROWS = 40_u8

  # Two connections to `app.db`: *connection* through watched files, and
  # *other* through the operating system's.
  class Files
    getter path : String
    getter connection : C::GrantEngine::Database
    getter other : C::Database
    getter file_system = WatchedFileSystem.new
    # The calls since `#refuse_from`, each with the name of its file.
    getter list_of_calls = [] of {Call, String}

    def initialize(@path : String)
      @connection = open(@path)
      _, @other = C::GrantEngine.new.open(@path)
    end

    def open(path : String) : C::GrantEngine::Database
      C::GrantEngine::Database.new(Engine::Database.new(Engine::Pager.open_read_write(@file_system, path), path))
    end

    # Attaches `aux.db`, through watched files too.
    def attach_aux : Nil
      session = @connection.session
      session.list_of_attached << {"aux", Engine::Database.new(Engine::Pager.open_read_write(@file_system, aux_path), aux_path)}
      session.reset_schema
    end

    def aux_path : String
      File.join(File.dirname(@path), "aux.db")
    end

    # From call number *first* on, every call that reaches the disk fails.
    def refuse_from(first : UInt16) : Nil
      refuse { @list_of_calls.size >= first }
    end

    # Every call fails for which the block is true.
    def refuse(&block : Call, String -> Bool) : Nil
      @list_of_calls.clear
      @file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
        next if call.lock? || (call.close? && !file.ends_with?("-journal"))
        @list_of_calls << {call, File.basename(file)}
        raise IO::Error.from_os_error("Error using #{file}", Errno::EIO) if block.call(call, File.basename(file))
      end
    end

    def work_again : Nil
      @file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _file| }
    end

    # Whether the last refusal left a journal behind.
    def journal_left? : Bool
      File.exists?("#{@path}-journal")
    end

    # The program dies now: a copy of the files as they are must be whole
    # and hold *saved*.
    def expect_sound_after_a_crash(saved : Enumerable, path : String = @path) : Nil
      folder = File.tempname("grant_failed_rollback_crash")
      Dir.mkdir(folder)
      copy = File.join(folder, "copy.db")
      {"", "-journal"}.each { |ending| File.copy("#{path}#{ending}", "#{copy}#{ending}") if File.exists?("#{path}#{ending}") }
      _, database = C::GrantEngine.new.open(copy)
      FailedRollback.run(database, "SELECT a FROM t ORDER BY a").should eq(saved.map(&.to_s).to_a)
      database.close
      SQLiteFileCheck.expect_sound(copy, saved)
    ensure
      FileUtils.rm_rf(folder) if folder
    end

    # Both connections read *saved* and write, *other* before *connection*
    # when *other_first*, and nothing else is in the file.
    def expect_both_to_go_on(saved : Array(Int32), other_first : Bool) : Nil
      saved = saved.dup
      pair = [{@other, 1001}, {@connection, 1002}] of {C::Database, Int32}
      (other_first ? pair : pair.reverse).each do |connection, row|
        FailedRollback.run(connection, "SELECT a FROM t ORDER BY a").should eq(saved.map(&.to_s))
        FailedRollback.run(connection, "INSERT INTO t(a) VALUES (#{row})")
        saved << row
        saved.sort!
      end
      File.exists?("#{@path}-journal").should be_false
      close
      SQLiteFileCheck.expect_sound(@path, saved)
    end

    def close : Nil
      @other.close
      @connection.close.should eq(C::OK_CODE)
    end
  end

  # Yields the files of a database that holds the rows 1 to *rows* in `t`,
  # and beside it `aux.db` with the row 1.
  def self.with_files(rows : UInt8 = 1_u8, journal_mode : String = "DELETE", & : Files ->) : Nil
    folder = File.tempname("grant_failed_rollback")
    Dir.mkdir(folder)
    path = File.join(File.realpath(folder), "app.db")
    make_database(path, rows, journal_mode)
    make_database(File.join(File.dirname(path), "aux.db"), 1_u8, journal_mode)
    yield Files.new(path)
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  def self.make_database(path : String, rows : UInt8, journal_mode : String) : Nil
    _, database = C::GrantEngine.new.open(path)
    {"PRAGMA journal_mode = #{journal_mode}", "CREATE TABLE t(a, b)", "CREATE INDEX i ON t(a)", "BEGIN"}.each { |sql| run(database, sql) }
    (1..rows).each { |row| run(database, "INSERT INTO t VALUES (#{row}, printf('%02000d', #{row}))") }
    run(database, "COMMIT")
    database.close
  end

  # Sends *statement* to new files after *before*, once for each of its calls:
  # that call and all after it fail until the statement ends. Yields the files,
  # its result code and the number of the call, and returns how many times the
  # refusal left a journal behind.
  def self.refuse_each_call(statement : String, before : Array(String) = [] of String, rows : UInt8 = 1_u8, attach : Bool = false, & : Files, Int32, UInt16 ->) : UInt16
    first = 1_u16
    journals_left = 0_u16
    loop do
      with_files(rows) do |files|
        files.attach_aux if attach
        before.each { |sql| run(files.connection, sql) }
        files.refuse_from(first)
        code = statement == "close" ? files.connection.close : answer(files.connection, statement)[0]
        files.work_again
        # A COMMIT over two files keeps the first file's change when a call
        # fails after the one that ends the first journal (#515).
        first_journal_ended = attach && files.list_of_calls.first(first - 1).includes?({Call::Delete, "app.db-journal"})
        if files.list_of_calls.size < first || first_journal_ended
          statement == "close" ? files.other.close : files.close
          return journals_left
        end
        if files.journal_left?
          journals_left += 1
          files.list_of_calls.count({Call::Close, "app.db-journal"}).should eq(1)
        end
        yield files, code, first
      end
      first += 1
    end
  end

  # The result code of *sql* and the first column of its rows.
  def self.answer(connection : C::Database, sql : String) : {Int32, Array(String)}
    code, statement = connection.prepare(sql)
    list_of_values = [] of String
    if code == C::OK_CODE
      while (code = statement.step) == C::ROW_CODE
        list_of_values << statement.column_text(0)
      end
    end
    statement.finalize_statement
    {code, list_of_values}
  end

  # The first column of each row of *sql*, which must succeed.
  def self.run(connection : C::Database, sql : String) : Array(String)
    code, list_of_values = answer(connection, sql)
    raise "#{sql}: #{code} #{connection.error_message}" unless code == C::DONE_CODE
    list_of_values
  end

  # A SELECT on the first of its rows.
  def self.start_reading(connection : C::Database, sql : String) : C::PreparedStatement
    _, statement = connection.prepare(sql)
    statement.step.should eq(C::ROW_CODE)
    statement
  end

  # Every sync of `app.db` fails, and every write and deletion after the
  # first of them: COMMIT and its rollback fail once the file has the change.
  def self.refuse_from_first_sync(files : Files, name : String = "app.db") : Nil
    has_synced = false
    files.refuse do |call, file|
      has_synced ||= call.sync? && file == name
      has_synced
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  # Storage refuses it in every example, and C's results are expected.
  describe "#rollback" do
    it "undoes an INSERT outside a transaction" do
      journals_left = FailedRollback.refuse_each_call("INSERT INTO t(a) VALUES (2)") do |files, code, first|
        code.should eq(FailedRollback::IO_ERROR)
        files.expect_sound_after_a_crash({1})
        files.expect_both_to_go_on([1], other_first: first.even?)
      end
      journals_left.should be > 5
    end

    it "undoes an UPDATE whose pages spill" do
      all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
      journals_left = FailedRollback.refuse_each_call("UPDATE t SET a = a + 100, b = b || 'x'", ["PRAGMA cache_size = 5"], FailedRollback::MANY_ROWS) do |files, code, first|
        code.should eq(FailedRollback::IO_ERROR)
        files.expect_sound_after_a_crash(all_rows)
        files.expect_both_to_go_on(all_rows, other_first: first.even?)
      end
      journals_left.should be > 20
    end

    it "ends the transaction of a COMMIT, and another COMMIT or ROLLBACK is refused" do
      journals_left = FailedRollback.refuse_each_call("COMMIT", ["BEGIN", "INSERT INTO t(a) VALUES (2)"]) do |files, code, first|
        code.should eq(FailedRollback::IO_ERROR)
        files.expect_sound_after_a_crash({1})
        {"COMMIT" => "cannot commit - no transaction is active", "ROLLBACK" => "cannot rollback - no transaction is active"}.each do |sql, message|
          FailedRollback.answer(files.connection, sql)[0].should eq(FailedRollback::ERROR)
          files.connection.error_message.should eq(message)
        end
        files.expect_both_to_go_on([1], other_first: first.even?)
      end
      journals_left.should be > 5
    end

    {"COMMIT" => FailedRollback::IO_ERROR, "ROLLBACK" => FailedRollback::C::DONE_CODE}.each do |statement, expected_code|
      it "undoes a CREATE TABLE at a refused #{statement}, and the table can be made again" do
        before = ["BEGIN", "CREATE TABLE made(a)", "INSERT INTO made VALUES (1)"]
        FailedRollback.refuse_each_call(statement, before) do |files, code, first|
          code.should eq(expected_code)
          FailedRollback.answer(files.connection, "SELECT a FROM made")[0].should eq(FailedRollback::ERROR)
          FailedRollback.run(files.connection, "CREATE TABLE made(a)")
          FailedRollback.run(files.other, "SELECT a FROM made").should be_empty
          files.expect_both_to_go_on([1], other_first: first.even?)
        end
      end
    end

    it "answers a ROLLBACK after a spill with success, and the rows are gone" do
      all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
      before = ["PRAGMA cache_size = 5", "BEGIN", "UPDATE t SET a = a + 100, b = b || 'x'"]
      journals_left = FailedRollback.refuse_each_call("ROLLBACK", before, FailedRollback::MANY_ROWS) do |files, code, first|
        code.should eq(FailedRollback::C::DONE_CODE)
        files.expect_sound_after_a_crash(all_rows)
        files.expect_both_to_go_on(all_rows, other_first: first.even?)
      end
      journals_left.should be > 0
    end

    it "undoes a transaction whose UPDATE was refused as it spilled" do
      all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
      before = ["PRAGMA cache_size = 5", "BEGIN"]
      FailedRollback.refuse_each_call("UPDATE t SET a = a + 100, b = b || 'x'", before, FailedRollback::MANY_ROWS) do |files, code, first|
        code.should eq(FailedRollback::IO_ERROR)
        files.expect_sound_after_a_crash(all_rows)
        files.refuse_from(1_u16)
        FailedRollback.run(files.connection, "ROLLBACK")
        files.work_again
        files.expect_both_to_go_on(all_rows, other_first: first.even?)
      end
    end

    it "closes the connection, and the next one finds the old rows" do
      all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
      before = ["PRAGMA cache_size = 5", "BEGIN", "UPDATE t SET a = a + 100, b = b || 'x'"]
      journals_left = FailedRollback.refuse_each_call("close", before, FailedRollback::MANY_ROWS) do |files, code, _|
        code.should eq(FailedRollback::C::OK_CODE)
        files.expect_sound_after_a_crash(all_rows)
        FailedRollback.run(files.other, "SELECT a FROM t ORDER BY a").should eq(all_rows.map(&.to_s))
        FailedRollback.run(files.other, "INSERT INTO t(a) VALUES (1001)")
        files.other.close
        SQLiteFileCheck.expect_sound(files.path, all_rows + [1001])
      end
      journals_left.should be > 0
    end

    it "undoes a COMMIT in both files, with TEMP in use, and another COMMIT is refused" do
      before = ["CREATE TEMP TABLE kept(a)", "BEGIN", "UPDATE main.t SET a = 2", "UPDATE aux.t SET a = 2", "INSERT INTO kept VALUES (3)"]
      journals_left = FailedRollback.refuse_each_call("COMMIT", before, attach: true) do |files, code, first|
        code.should eq(FailedRollback::IO_ERROR)
        {files.path, files.aux_path}.each { |path| files.expect_sound_after_a_crash({1}, path) }
        FailedRollback.answer(files.connection, "COMMIT")[0].should eq(FailedRollback::ERROR)
        FailedRollback.answer(files.connection, "ROLLBACK")[0].should eq(FailedRollback::ERROR)
        FailedRollback.run(files.connection, "SELECT a FROM aux.t").should eq(["1"])
        FailedRollback.run(files.connection, "SELECT count(*) FROM kept").should eq(["0"])
        FailedRollback.run(files.connection, "INSERT INTO aux.t(a) VALUES (4)")
        files.expect_both_to_go_on([1], other_first: first.even?)
        SQLiteFileCheck.expect_sound(files.aux_path, {1, 4})
      end
      journals_left.should be > 5
    end

    # What each statement changed in the attached file's schema before its
    # ROLLBACK, with a statement that reads that schema, then the INSERT after
    # it with its error, and the saved rows of `t`.
    {
      "a CREATE TABLE"                    => {["CREATE TABLE aux.made(a, b)", "INSERT INTO aux.made VALUES (5, 6)"], "made(a) VALUES (2)", "no such table: aux.made", [1]},
      "a DROP TABLE"                      => {["DROP TABLE aux.t", "SELECT count(*) FROM aux.sqlite_schema"], "t(a) VALUES (2)", nil, [1, 2]},
      "a table made again, other columns" => {["DROP TABLE aux.t", "CREATE TABLE aux.t(b, a)", "INSERT INTO aux.t VALUES (5, 6)"], "t(a) VALUES (2)", nil, [1, 2]},
      "a CREATE INDEX"                    => {["CREATE INDEX aux.j ON t(b)", "INSERT INTO aux.t VALUES (5, 6)"], "t(a) VALUES (2)", nil, [1, 2]},
      "a DROP INDEX"                      => {["DROP INDEX aux.i", "INSERT INTO aux.t VALUES (5, 6)"], "t(a) VALUES (2)", nil, [1, 2]},
    }.each do |name, (list_of_changes, insert, expected_error, saved)|
      {false, true}.each do |page_used_by_another|
        it "undoes #{name} in an attached file at a refused ROLLBACK#{", and another program uses its page" if page_used_by_another}" do
          FailedRollback.with_files do |files|
            files.attach_aux
            connection = files.connection
            (["BEGIN"] + list_of_changes).each { |sql| FailedRollback.run(connection, sql) }
            files.refuse { |call, file| call.delete? && file == "aux.db-journal" }
            FailedRollback.run(connection, "ROLLBACK")
            files.work_again
            File.exists?("#{files.aux_path}-journal").should be_true
            if page_used_by_another
              shell = SQLiteEngineShell.new(files.aux_path)
              shell.run("CREATE TABLE z(a, b); CREATE INDEX zi ON z(a); INSERT INTO z VALUES (9, 'z');").should be_empty
              shell.close
            end
            if expected_error
              FailedRollback.answer(connection, "INSERT INTO aux.#{insert}")[0].should eq(FailedRollback::ERROR)
              connection.error_message.should eq(expected_error)
            else
              FailedRollback.run(connection, "INSERT INTO aux.#{insert}")
            end
            files.expect_both_to_go_on([1], other_first: true)
            SQLiteFileCheck.expect_sound(files.aux_path, saved)
            SQLiteFileCheck.expect_sound(files.aux_path, {9}, table: "z") if page_used_by_another
          end
        end
      end
    end

    # The file is as it was, so C reads on, and page 1 is not read again.
    {
      "an UPDATE without a journal"      => {nil, "UPDATE t SET a = a + 100", FailedRollback::IO_ERROR},
      "a CREATE TABLE without a journal" => {nil, "CREATE TABLE made(a)", FailedRollback::IO_ERROR},
      "a ROLLBACK that has no change"    => {"BEGIN IMMEDIATE", "ROLLBACK", FailedRollback::C::DONE_CODE},
    }.each do |name, (before, statement, expected_code)|
      it "lets an open SELECT read on after #{name}" do
        FailedRollback.with_files(FailedRollback::MANY_ROWS) do |files|
          all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
          FailedRollback.run(files.connection, before) if before
          reading = FailedRollback.start_reading(files.connection, "SELECT a, b FROM t NOT INDEXED")
          is_away = before ? true : false
          files.refuse do |call, _|
            is_away ||= call.create_journal?
            is_away
          end
          FailedRollback.answer(files.connection, statement)[0].should eq(expected_code)
          files.work_again
          list_of_values = [reading.column_text(0)]
          while (code = reading.step) == FailedRollback::C::ROW_CODE
            list_of_values << reading.column_text(0)
          end
          code.should eq(FailedRollback::C::DONE_CODE)
          list_of_values.should eq(all_rows.map(&.to_s))
          reading.finalize_statement
          files.expect_both_to_go_on(all_rows, other_first: true)
        end
      end
    end

    it "keeps the write lock until an open SELECT ends when the journal was never written" do
      FailedRollback.with_files do |files|
        FailedRollback.run(files.connection, "BEGIN")
        reading = FailedRollback.start_reading(files.connection, "SELECT a FROM t")
        FailedRollback.run(files.connection, "INSERT INTO t(a) VALUES (2)")
        files.refuse_from(1_u16)
        FailedRollback.answer(files.connection, "COMMIT")[0].should eq(FailedRollback::IO_ERROR)
        files.work_again
        FailedRollback.answer(files.other, "BEGIN IMMEDIATE")[0].should eq(FailedRollback::BUSY)
        reading.finalize_statement
        files.expect_both_to_go_on([1], other_first: true)
      end
    end

    it "keeps the transaction when ROLLBACK TO undoes a file that joined after the savepoint" do
      FailedRollback.with_files do |files|
        connection = files.connection
        {"BEGIN", "INSERT INTO t(a) VALUES (2)", "SAVEPOINT s"}.each { |sql| FailedRollback.run(connection, sql) }
        files.attach_aux
        FailedRollback.run(connection, "INSERT INTO aux.t(a) VALUES (2)")
        files.refuse { |call, _| call.delete? }
        FailedRollback.run(connection, "ROLLBACK TO s")
        files.work_again
        FailedRollback.run(connection, "COMMIT")
        files.expect_both_to_go_on([1, 2], other_first: true)
        SQLiteFileCheck.expect_sound(files.aux_path, {1})
      end
    end

    {true, false}.each do |process_first|
      it "lets another process write #{process_first ? "before" : "after"} this connection is used again" do
        FailedRollback.with_files do |files|
          files.other.close
          shell = SQLiteEngineShell.new(files.path)
          shell.run("SELECT a FROM t;").should eq(["1"])
          FailedRollback.run(files.connection, "BEGIN")
          reading = FailedRollback.start_reading(files.connection, "SELECT a FROM t")
          FailedRollback.run(files.connection, "INSERT INTO t(a) VALUES (2)")
          FailedRollback.refuse_from_first_sync(files)
          FailedRollback.answer(files.connection, "COMMIT")[0].should eq(FailedRollback::IO_ERROR)
          files.work_again
          SQLiteEngineShell.busy?(shell.run("SELECT a FROM t;")).should be_true
          reading.finalize_statement
          FailedRollback.run(files.connection, "INSERT INTO t(a) VALUES (3)") unless process_first
          shell.run("SELECT a FROM t ORDER BY a;").should eq(process_first ? ["1"] : ["1", "3"])
          shell.run("INSERT INTO t(a) VALUES (4);").should be_empty
          FailedRollback.run(files.connection, "INSERT INTO t(a) VALUES (3)") if process_first
          shell.close
          files.connection.close
          SQLiteFileCheck.expect_sound(files.path, {1, 3, 4})
        end
      end
    end

    it "ends Database#transaction, and the next one is stored" do
      FailedRollback.with_files do |files|
        database = files.connection.engine_database
        FailedRollback.refuse_from_first_sync(files)
        expect_raises(IO::Error, "Error using") do
          database.transaction(&.insert("t", nil, [2_i64, nil] of Grant::SQLiteEngine::Value))
        end
        files.work_again
        files.expect_sound_after_a_crash({1})
        database.transaction(&.insert("t", nil, [3_i64, nil] of Grant::SQLiteEngine::Value))
        files.expect_both_to_go_on([1, 3], other_first: true)
      end
    end

    it "leaves the old rows after a crash when a refused journal record was written by the next statement" do
      FailedRollback.with_files(200_u8) do |files|
        all_rows = (1..200).to_a
        FailedRollback.run(files.connection, "BEGIN")
        files.refuse { |call, file| call.write? && file == "app.db-journal" }
        FailedRollback.answer(files.connection, "UPDATE t SET a = a + 100, b = b || 'x'")[0].should eq(FailedRollback::IO_ERROR)
        files.work_again
        FailedRollback.run(files.connection, "UPDATE t SET a = a + 100, b = b || 'x'")
        FailedRollback.refuse_from_first_sync(files)
        FailedRollback.answer(files.connection, "COMMIT")[0].should eq(FailedRollback::IO_ERROR)
        files.work_again
        files.expect_sound_after_a_crash(all_rows)
        files.expect_both_to_go_on(all_rows, other_first: true)
      end
    end

    context "at the boundary: a file without a page" do
      it "leaves a new file empty when its first table is refused" do
        folder = File.tempname("grant_failed_rollback_new")
        Dir.mkdir(folder)
        path = File.join(File.realpath(folder), "new.db")
        first = 1_u16
        loop do
          File.delete?(path)
          files = FailedRollback::Files.new(path)
          files.refuse_from(first)
          code = FailedRollback.answer(files.connection, "CREATE TABLE t(a)")[0]
          files.work_again
          break files.close if files.list_of_calls.size < first
          code.should eq(FailedRollback::IO_ERROR)
          FailedRollback.run(files.connection, "SELECT name FROM sqlite_schema").should be_empty
          {"CREATE TABLE t(a)", "CREATE INDEX i ON t(a)"}.each { |sql| FailedRollback.run(files.other, sql) }
          files.expect_both_to_go_on([] of Int32, other_first: first.even?)
          first += 1
        end
        first.should be > 5
      ensure
        FileUtils.rm_rf(folder) if folder
      end
    end

    context "just past the boundary: a write-ahead log" do
      # A WAL is not part of #580: the error is raised and the transaction stays.
      it "is raised as before in WAL mode" do
        FailedRollback.with_files(journal_mode: "WAL") do |files|
          {"BEGIN", "INSERT INTO t(a) VALUES (2)", "CREATE TABLE u(a)"}.each { |sql| FailedRollback.run(files.connection, sql) }
          files.refuse { |call, _| call.read? }
          FailedRollback.answer(files.connection, "ROLLBACK")[0].should eq(FailedRollback::IO_ERROR)
          expect_raises(IO::Error, "Error using") { files.connection.engine_database.pager.rollback }
          files.work_again
          files.connection.session.in_transaction?.should be_true
          FailedRollback.run(files.connection, "ROLLBACK")
          files.close
          SQLiteFileCheck.expect_sound(files.path, {1})
        end
      end
    end
  end

  describe "#read_page" do
    # C keeps its error until the last open statement ends (PAGER_ERROR).
    {
      "in a transaction"                 => {["BEGIN"], "COMMIT", "no such savepoint: s"},
      "with a savepoint open"            => {["BEGIN", "SAVEPOINT s"], "COMMIT", "no such savepoint: s"},
      "in a transaction of a SAVEPOINT"  => {["SAVEPOINT s"], "RELEASE s", nil},
      "outside a transaction, one write" => {[] of String, "UPDATE t SET a = a + 100", "no such savepoint: s"},
    }.each do |name, (before, refused_statement, savepoint_error)|
      it "fails an open SELECT and every other statement until that SELECT ends, #{name}" do
        FailedRollback.with_files(FailedRollback::MANY_ROWS) do |files|
          all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
          connection = files.connection
          before.each { |sql| FailedRollback.run(connection, sql) }
          reading = FailedRollback.start_reading(connection, "SELECT b FROM t")
          FailedRollback.run(connection, "UPDATE t SET a = a + 100") unless before.empty?
          FailedRollback.refuse_from_first_sync(files)
          FailedRollback.answer(connection, refused_statement)[0].should eq(FailedRollback::IO_ERROR)
          files.work_again
          code, _ = FailedRollback.answer(connection, "ROLLBACK TO s")
          savepoint_error ? connection.error_message.should(eq(savepoint_error)) : code.should(eq(FailedRollback::C::DONE_CODE))
          {"SELECT a FROM t", "INSERT INTO t(a) VALUES (3)", "BEGIN IMMEDIATE"}.each do |sql|
            FailedRollback.answer(files.other, sql)[0].should eq(FailedRollback::BUSY)
            next if sql == "BEGIN IMMEDIATE" && !savepoint_error # the transaction of the SAVEPOINT is open
            FailedRollback.answer(connection, sql)[0].should eq(FailedRollback::IO_ERROR)
          end
          reading.step.should eq(FailedRollback::IO_ERROR)
          reading.finalize_statement
          FailedRollback.run(connection, "ROLLBACK") unless savepoint_error
          files.expect_sound_after_a_crash(all_rows)
          files.expect_both_to_go_on(all_rows, other_first: true)
        end
      end
    end

    it "gives an open SELECT on the attached file, and one run again, the old rows" do
      FailedRollback.with_files do |files|
        files.attach_aux
        connection = files.connection
        (2..FailedRollback::MANY_ROWS).each { |row| FailedRollback.run(connection, "INSERT INTO aux.t VALUES (#{row}, printf('%02000d', #{row}))") }
        all_rows = (1..FailedRollback::MANY_ROWS.to_i).to_a
        again = FailedRollback.start_reading(connection, "SELECT a FROM aux.t")
        again.reset
        FailedRollback.run(connection, "BEGIN")
        reading = FailedRollback.start_reading(connection, "SELECT a FROM aux.t")
        FailedRollback.run(connection, "UPDATE aux.t SET a = a + 100")
        FailedRollback.refuse_from_first_sync(files, "aux.db")
        FailedRollback.answer(connection, "COMMIT")[0].should eq(FailedRollback::IO_ERROR)
        files.work_again
        File.exists?("#{files.aux_path}-journal").should be_true
        {again => all_rows, reading => all_rows[1..]}.each do |statement, expected|
          list_of_values = [] of Int32
          while statement.step == FailedRollback::C::ROW_CODE
            list_of_values << statement.column_text(0).to_i
          end
          list_of_values.should eq(expected)
          statement.finalize_statement
        end
        File.exists?("#{files.aux_path}-journal").should be_false
        files.expect_both_to_go_on([1], other_first: true)
        SQLiteFileCheck.expect_sound(files.aux_path, all_rows)
      end
    end

    context "at the boundary: the last read ends" do
      it "raises until then, and reads the old page after it" do
        FailedRollback.with_files do |files|
          pager = files.connection.engine_database.pager
          old_page = pager.with_read_lock { pager.read_page(1_u32).dup }
          FailedRollback.run(files.connection, "BEGIN")
          FailedRollback.run(files.connection, "INSERT INTO t(a) VALUES (2)")
          2.times { pager.acquire_read_lock }
          FailedRollback.refuse_from_first_sync(files)
          FailedRollback.answer(files.connection, "COMMIT")[0].should eq(FailedRollback::IO_ERROR)
          files.work_again
          2.times do
            expect_raises(IO::Error, "Error using") { pager.read_page(1_u32) }
            pager.release_read_lock
          end
          pager.with_read_lock { pager.read_page(1_u32).should eq(old_page) }
          files.expect_both_to_go_on([1], other_first: true)
        end
      end
    end

    context "just past the boundary: a page that only the refused transaction had" do
      it "refuses the page number" do
        FailedRollback.with_files do |files|
          pager = files.connection.engine_database.pager
          old_page_count = pager.page_count
          {"BEGIN", "INSERT INTO t VALUES (2, printf('%09000d', 2))"}.each { |sql| FailedRollback.run(files.connection, sql) }
          pager.read_page(old_page_count + 1)
          FailedRollback.refuse_from_first_sync(files)
          FailedRollback.answer(files.connection, "COMMIT")[0].should eq(FailedRollback::IO_ERROR)
          files.work_again
          expect_raises(Grant::SQLiteEngine::CorruptDatabase, "page number #{old_page_count + 1} is outside") do
            pager.with_read_lock { pager.read_page(old_page_count + 1) }
          end
          files.expect_both_to_go_on([1], other_first: true)
        end
      end
    end
  end
end
