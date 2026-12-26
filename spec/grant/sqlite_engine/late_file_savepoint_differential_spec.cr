require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"
require "../../../src/grant/sqlite_engine/query"
require "../../support/sqlite_engine/two_file_scenarios"
require "../../support/sqlite_engine/watched_file_system"

# ROLLBACK TO gives every file of the transaction what it held when the
# savepoint opened, also a file that joined the write later or after a refused
# write. In C SQLite 3.51.0 a file that begins its write opens every savepoint
# of the connection (sqlite3BtreeBeginTrans, sqlite3PagerOpenSavepoint), and
# OP_Savepoint rolls back or releases them in each file (sqlite3BtreeSavepoint).
private module LateFileSavepoints
  alias Scenarios = TwoFileScenarios
  alias Modes = TwoFileScenarios::JournalModes
  alias Engine = Grant::SQLiteEngine

  LIST_OF_MODES = {Modes.new("DELETE", "DELETE"), Modes.new("WAL", "WAL"), Modes.new("WAL", "DELETE"), Modes.new("DELETE", "WAL")}

  # One statement that changes both files: `t` in the trigger is main's.
  TRIGGER = "CREATE TEMP TRIGGER both AFTER UPDATE ON aux.t BEGIN UPDATE t SET a = new.a WHERE a = old.a; END"
  BOTH    = "UPDATE aux.t SET a = 11 WHERE a = 10"

  # What the connection itself reads.
  OWN_ROWS = ["SELECT a FROM main.t ORDER BY a", "SELECT a FROM aux.t ORDER BY a", "SELECT a FROM scratch"]

  # What another connection reads from each file once the transaction has
  # ended. C reads the files after that (`TwoFileScenarios::Files#expect_stored`).
  STORED = {"main", "aux", "third"}.flat_map do |file|
    ["#{file}: SELECT a, ifnull(length(filler), 0) FROM t ORDER BY a", "#{file}: SELECT name FROM sqlite_schema",
     "#{file}: PRAGMA page_count", "#{file}: PRAGMA integrity_check"]
  end

  # Lines to run, and the rows that the files hold after them.
  record Scenario, list_of_lines : Array(String), main : Array(Int32), aux : Array(Int32) = [10], third : Array(Int32) = [10], has_temp : Bool = true

  # A write to both files, refused because another connection writes *busy*.
  def self.refused(busy : String) : Array(String)
    ["hold #{busy}: BEGIN IMMEDIATE", BOTH, "free"]
  end

  # The row *row* for `t` of each file.
  def self.insert(row : Int32, *list_of_files : String) : Array(String)
    list_of_files.map { |file| "INSERT INTO #{file}.t(a) VALUES (#{row})" }.to_a
  end

  # The lines whose answers differ, as {C's, Grant's}. Both engines' files hold
  # the rows of *scenario* after them.
  def self.differences(scenario : Scenario, modes : Modes) : Array({String, String})
    c, grant = {Scenarios::Engine::LibSQLite3Engine.new, Scenarios::Engine::GrantEngine.new}.map do |engine|
      Scenarios.answers(engine, scenario.list_of_lines + STORED, modes, scenario.main, scenario.aux, third: scenario.third, has_temp: scenario.has_temp)
    end
    c.zip(grant).reject { |c_answer, grant_answer| c_answer == grant_answer }
  end

  # An example: both engines answer the lines of every scenario alike, and both
  # store its rows.
  def self.match_c(description : String, modes : Modes, list_of_scenarios : Array(Scenario)) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      list_of_scenarios.each do |scenario|
        {scenario.list_of_lines, differences(scenario, modes)}.should eq({scenario.list_of_lines, [] of {String, String}})
      end
    end
  end

  # Runs *sql* on *session* to its end.
  def self.run(session : Engine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # Yields a session on `main.db` with `aux.db` and `third.db` attached, a
  # connection to `aux.db`, and the file system of the session. Each file holds
  # the row 10 before and after the block.
  def self.with_three_files(& : Engine::Query::Session, Engine::Query::Session, WatchedFileSystem ->) : Nil
    folder = File.tempname("grant_late_file")
    Dir.mkdir(folder)
    begin
      paths = {"main.db", "aux.db", "third.db"}.map { |name| File.join(folder, name) }
      paths.each { |path| with_session(path) { |session| Scenarios::SETUP.each { |sql| run(session, sql) } } }
      file_system = WatchedFileSystem.new
      with_session(paths[0], file_system) do |session|
        {"aux" => paths[1], "third" => paths[2]}.each do |name, path|
          session.list_of_attached << {name, Engine::Database.new(Engine::Pager.open_read_write(file_system, path), path)}
        end
        session.reset_schema
        with_session(paths[1]) { |other| yield session, other, file_system }
        session.close_attached
      end
      paths.each { |path| SQLiteFileCheck.expect_sound(path, {10}) }
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  def self.with_session(path : String, file_system : Engine::FileSystem = Engine::FileSystem.native, & : Engine::Query::Session ->) : Nil
    database = Engine::Database.new(Engine::Pager.open_read_write(file_system, path), path)
    begin
      yield Engine::Query::Session.new(database)
    ensure
      database.close
    end
  end

  # How a file joins the write after a savepoint opened.
  enum LateFile : UInt8
    # aux, whose first write another connection refused.
    Refused
    # A file attached during the transaction.
    Attached
    # The TEMP database, made during the transaction.
    Temp

    # The words for it in the name of an example.
    def description : String
      case self
      in .refused?  then "a file that refused the first write"
      in .attached? then "a file attached after the savepoint"
      in .temp?     then "a TEMP database made after the savepoint"
      end
    end

    # Its schema name.
    def schema : String
      case self
      in .refused?  then "aux"
      in .attached? then "third"
      in .temp?     then "temp"
      end
    end

    # The lines with which it joins the write.
    def join : Array(String)
      case self
      in .refused?  then [] of String
      in .attached? then ["attach third"]
      in .temp?     then ["CREATE TEMP TABLE t(a, filler)"]
      end
    end

    # What the connection reads: main, then this file.
    def rows : Array(String)
      ["SELECT a FROM main.t ORDER BY a", "SELECT a FROM #{schema}.t ORDER BY a"]
    end

    # A write to it on another connection, which the transaction's lock refuses.
    def others_write : Array(String)
      temp? ? [] of String : ["#{schema}: UPDATE t SET a = a"]
    end

    # The scenario whose lines leave the rows *main* in main and *late* here.
    def scenario(list_of_lines : Array(String), main : Array(Int32), late : Array(Int32)) : Scenario
      Scenario.new(list_of_lines, main, aux: refused? ? late : [10], third: attached? ? late : [10], has_temp: refused?)
    end
  end

  # *count* savepoints in the transaction that *start* opens, s1 the outermost.
  # *late_file* joins the write after savepoint number *joins*, and the row
  # 20 + n goes after savepoint n into each file in the write. A refused write
  # comes right after s1.
  def self.nested(late_file : LateFile, count : UInt8, joins : UInt8, start : String = "BEGIN") : Array(String)
    lines = late_file.refused? ? [TRIGGER, start] : [start] + insert(20, "main")
    (1_u8..count).each do |number|
      lines << "SAVEPOINT s#{number}"
      lines.concat(refused("aux")) if late_file.refused? && number == 1
      lines.concat(late_file.join) if number == joins
      lines.concat(insert(20 + number, "main")) if number >= joins || !late_file.refused?
      lines.concat(insert(20 + number, late_file.schema)) if number >= joins
    end
    lines + late_file.rows
  end

  # The rows that main and *late_file* hold after ROLLBACK TO savepoint *target*
  # of the lines `nested` gives.
  def self.kept(late_file : LateFile, joins : UInt8, target : UInt8) : {Array(Int32), Array(Int32)}
    before = {0_u8, 1_u8, 2_u8, 3_u8}.select { |number| number < target }
    late = before.select { |number| number >= joins }
    main = late_file.refused? ? late : before
    {main, late}.map { |list_of_numbers| [10] + list_of_numbers.map { |number| 20 + number } }
  end
end

describe "SQLite engine: ROLLBACK TO after a file joined the write late" do
  LateFileSavepoints::LIST_OF_MODES.each do |modes|
    context "with #{modes}" do
      {"BEGIN", "SAVEPOINT outer"}.each do |start|
        LateFileSavepoints.match_c "after #{start}, a savepoint undoes an UPDATE of main that follows a write refused by aux", modes,
          [LateFileSavepoints::Scenario.new([LateFileSavepoints::TRIGGER, start, "SAVEPOINT s"] + LateFileSavepoints.refused("aux") + ["UPDATE main.t SET a = 12", "ROLLBACK TO s", "COMMIT"], [10])]

        {"aux", "main"}.each do |busy|
          refused = LateFileSavepoints.refused(busy)
          {"a write" => [] of String, "a SELECT" => LateFileSavepoints::OWN_ROWS, "another refused write" => refused, "a new savepoint" => ["SAVEPOINT inner"]}.each do |next_step, lines|
            LateFileSavepoints.match_c "after #{start}, a savepoint undoes what follows a write refused by #{busy} and then #{next_step}", modes,
              [["main"], ["aux"], ["main", "aux"]].flat_map { |list_of_files|
                written = ["INSERT INTO scratch VALUES (1)", LateFileSavepoints::TRIGGER, start, "SAVEPOINT s"] + refused + lines +
                          list_of_files.flat_map { |file| LateFileSavepoints.insert(12, file) } + ["INSERT INTO scratch VALUES (2)"] + LateFileSavepoints::OWN_ROWS
                undone = written + ["ROLLBACK TO s"] + LateFileSavepoints::OWN_ROWS + LateFileSavepoints.insert(13, "main", "aux")
                {"COMMIT" => [10, 13], "ROLLBACK" => [10]}.map { |ending, rows| LateFileSavepoints::Scenario.new(undone + [ending] + LateFileSavepoints::OWN_ROWS, rows, rows) }
              }
          end
        end
      end

      LateFileSavepoints::LateFile.each do |late_file|
        context "for #{late_file.description}" do
          (1_u8..3_u8).each do |count|
            LateFileSavepoints.match_c "ROLLBACK TO each of #{count} nested savepoints, twice in a row", modes,
              (1_u8..count).flat_map { |joins|
                (1_u8..count).map { |target|
                  back = ["ROLLBACK TO s#{target}"] + late_file.rows + late_file.others_write
                  lines = LateFileSavepoints.nested(late_file, count, joins) + back + back + LateFileSavepoints.insert(30, "main") + back
                  late_file.scenario(lines + ["COMMIT"], *LateFileSavepoints.kept(late_file, joins, target))
                }
              }
          end

          LateFileSavepoints.match_c "RELEASE of the inner savepoint, then ROLLBACK TO the outer", modes,
            (1_u8..3_u8).map { |joins|
              lines = LateFileSavepoints.nested(late_file, 3, joins) + ["RELEASE s3"] + late_file.rows + ["ROLLBACK TO s2"] + late_file.rows +
                      LateFileSavepoints.insert(30, "main") + ["RELEASE s2"] + late_file.rows + ["ROLLBACK TO s1"] + late_file.rows
              late_file.scenario(lines + ["COMMIT"], *LateFileSavepoints.kept(late_file, joins, 1))
            }

          LateFileSavepoints.match_c "a new savepoint after RELEASE of the one before the file joined", modes,
            [late_file.scenario(LateFileSavepoints.nested(late_file, 3, 2) + ["RELEASE s2", "SAVEPOINT s4"] + LateFileSavepoints.insert(30, "main", late_file.schema) +
                                ["ROLLBACK TO s4"] + late_file.rows + ["RELEASE s4", "COMMIT"], (late_file.refused? ? [10] : [10, 20, 21]) + [22, 23], [10, 22, 23])]

          LateFileSavepoints.match_c "two savepoints with the same name", modes,
            [late_file.scenario(LateFileSavepoints.nested(late_file, 1, 1) + ["SAVEPOINT s1"] + LateFileSavepoints.insert(30, "main", late_file.schema) +
                                ["ROLLBACK TO s1"] + late_file.rows + ["RELEASE s1"] + LateFileSavepoints.insert(31, "main", late_file.schema) +
                                ["ROLLBACK TO s1"] + late_file.rows + ["COMMIT"], *LateFileSavepoints.kept(late_file, 1, 1))]

          LateFileSavepoints.match_c "RELEASE of the outermost savepoint, COMMIT and ROLLBACK, each after ROLLBACK TO and after RELEASE", modes,
            {"RELEASE s0", "COMMIT", "ROLLBACK"}.to_a.flat_map { |ending|
              {"ROLLBACK TO s2" => 2_u8, "ROLLBACK TO s0" => 0_u8, "RELEASE s1" => 3_u8}.map { |line, target|
                lines = LateFileSavepoints.nested(late_file, 2, 1, start: "SAVEPOINT s0") + [line] + late_file.rows + [ending] + late_file.rows
                rows = ending == "ROLLBACK" ? {[10], [10]} : LateFileSavepoints.kept(late_file, 1, target)
                late_file.scenario(lines, *rows)
              }
            }

          LateFileSavepoints.match_c "a statement that fails at its last row undoes its own changes in both files, and ROLLBACK TO the earlier ones", modes,
            [false, true].map { |goes_back|
              # `u` is a second table of the late file, and `t` in the trigger is main's.
              table = "#{late_file.schema}.u"
              rows = late_file.rows + ["SELECT a FROM #{table} ORDER BY a"]
              failing = "INSERT INTO #{table} VALUES (30, 1), (31, 2), (32, 1)"
              lines = LateFileSavepoints.nested(late_file, 1, 1) + ["CREATE TABLE #{table}(a, b UNIQUE)", "CREATE TEMP TRIGGER copy AFTER INSERT ON #{table} BEGIN INSERT INTO v(a) VALUES (new.a); END"] +
                      [failing] + rows + ["INSERT INTO #{table} VALUES (33, 3)", failing] + rows
              lines += ["ROLLBACK TO s1"] + late_file.rows if goes_back
              late_file.scenario(["main: CREATE TABLE v(a)"] + lines + ["SELECT a FROM v", "COMMIT", "main: SELECT a FROM v"], *LateFileSavepoints.kept(late_file, 1, goes_back ? 1_u8 : 2_u8))
            }

          LateFileSavepoints.match_c "rows with overflow pages, deleted rows and new tables", modes,
            [true, false].map { |writes_again|
              schema = late_file.schema
              sizes = ["PRAGMA main.page_count", "PRAGMA main.freelist_count"]
              sizes += ["PRAGMA #{schema}.page_count", "PRAGMA #{schema}.freelist_count"] unless late_file.temp?
              large = "WITH RECURSIVE n(i) AS (SELECT 100 UNION ALL SELECT i + 1 FROM n WHERE i < 140) SELECT i, printf('%.*c', 9000, 'x') FROM n"
              lines = {"main", "aux", "third"}.to_a.map { |file| "#{file}: INSERT INTO t(a, filler) VALUES (15, printf('%.*c', 30000, 'y'))" }
              lines += LateFileSavepoints.nested(late_file, 1, 1) + sizes
              {"main", schema}.each do |file|
                lines += ["DELETE FROM #{file}.t WHERE a = 15", "INSERT INTO #{file}.t(a, filler) #{large}", "CREATE TABLE #{file}.fresh(x)", "INSERT INTO #{file}.fresh VALUES (1)"]
              end
              lines += sizes + ["ROLLBACK TO s1"] + sizes + late_file.rows
              main, late = LateFileSavepoints.kept(late_file, 1, 1)
              lines += LateFileSavepoints.insert(40, "main") if writes_again
              lines += ["COMMIT", "process main: SELECT a, length(filler) FROM t; PRAGMA integrity_check;"]
              scenario = late_file.scenario(lines, main + [15] + (writes_again ? [40] : [] of Int32), late + [15])
              scenario.copy_with(aux: scenario.aux | [15], third: scenario.third | [15])
            }
        end
      end
    end
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "keeps the lock of a late file, so a writer that waits for it cannot stop ROLLBACK TO before the next file" do
      LateFileSavepoints.with_three_files do |session, other, file_system|
        LateFileSavepoints.run(other, "BEGIN IMMEDIATE")
        {"BEGIN", "SAVEPOINT s"}.each { |sql| LateFileSavepoints.run(session, sql) }
        expect_raises(Grant::SQLiteEngine::SQLError, "database is locked") { LateFileSavepoints.run(session, "INSERT INTO main.t(a) VALUES (11)") }
        LateFileSavepoints.run(other, "ROLLBACK")
        LateFileSavepoints.insert(12, "main", "aux", "third").each { |sql| LateFileSavepoints.run(session, sql) }

        # The waiting writer tries again whenever the session takes a lock.
        list_of_locks = [] of String
        file_system.watcher = WatchedFileSystem::Watcher.new do |call, file|
          next unless call.lock?
          list_of_locks << File.basename(file)
          LateFileSavepoints.run(other, "BEGIN IMMEDIATE") if list_of_locks.size == 1
        end
        LateFileSavepoints.run(session, "ROLLBACK TO s")
        list_of_locks.should be_empty
        file_system.watcher = WatchedFileSystem::Watcher.new { |_call, _file| }
        LateFileSavepoints.run(session, "COMMIT")
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("keeps the lock of a late file, so a writer that waits for it cannot stop ROLLBACK TO before the next file")
  end
end
