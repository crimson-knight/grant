require "../../../support/sqlite_engine/two_file_scenarios"

# SQLITE_FULL from OP_NewRowid (#391). Keep one connection through the
# failure, the attempted COMMIT or RELEASE, and the next transaction.
private module FullAutoincrementDifferentialSpec
  alias Engine = Grant::SQLite3::Engine

  TABLE   = "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v)"
  UNIQUE  = "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)"
  LAST    = "INSERT INTO t VALUES(9223372036854775807, 'last')"
  ROOM    = "INSERT INTO t VALUES(9223372036854775806, 'seed')"
  ONE     = "INSERT INTO t(v) VALUES('one more')"
  TWO     = "INSERT INTO t(v) VALUES('last'), ('one more')"
  EARLIER = "INSERT INTO log VALUES('earlier statement')"
  LOG     = "SELECT x FROM log ORDER BY rowid"
  LOOK    = [LOG, "SELECT id, v FROM t ORDER BY id", "SELECT seq FROM sqlite_sequence WHERE name = 't'"]
  REUSE   = ["INSERT INTO log VALUES('next')", "BEGIN IMMEDIATE", "INSERT INTO log VALUES('fresh')", "END", LOG]
  FULL    = "13 database or disk is full []"

  def self.answers(engine : Engine, list_of_statements : Array(String), attached : Bool) : Array(String)
    directory = File.tempname("full-table")
    Dir.mkdir_p(directory)
    begin
      code, database = engine.open(File.join(directory, "main.db"))
      code.should eq(Engine::OK_CODE)
      begin
        if attached
          TwoFileScenarios.run(database, "ATTACH '#{File.join(directory, "aux.db")}' AS aux").should eq("101 []")
        end
        list_of_statements.map { |sql| "#{sql} -> #{TwoFileScenarios.run(database, sql)}" }
      ensure
        database.close.should eq(Engine::OK_CODE)
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  def self.compare(list_of_statements : Array(String), attached : Bool = false) : Array(String)
    actual = answers(Engine::GrantEngine.new, list_of_statements, attached)
    if SQLiteEngineReferenceLibrary.linked?
      expected = answers(Engine::LibSQLite3Engine.new, list_of_statements, attached)
      actual.zip?(expected).reject { |grant, reference| grant == reference }.should be_empty
      actual.should eq(expected)
    end
    actual
  end

  def self.check(setup : Array(String), statement : String, journal : Bool, savepoint : Bool = false, attached : Bool = false, look : Array(String) = LOOK) : Nil
    opening = savepoint ? "SAVEPOINT s" : "BEGIN"
    closing = savepoint ? "RELEASE s" : "COMMIT"
    refusal = savepoint ? "1 no such savepoint: s []" : "1 cannot commit - no transaction is active []"
    before = setup + ["CREATE TABLE log(x)", opening, EARLIER]
    if attached
      before << "INSERT INTO aux.previous VALUES(1)"
      look = LOOK + ["SELECT x FROM aux.previous", "SELECT id, v FROM aux.target ORDER BY id", "SELECT seq FROM aux.sqlite_sequence"]
    end
    list = compare(before + [statement, "SELECT changes()"] + look + [closing] + look + REUSE, attached)
    list.should contain("#{EARLIER} -> 101 []")
    list.should contain("#{statement} -> #{FULL}")
    list.should contain("SELECT changes() -> 101 [\"0\"]")
    list.should contain("#{closing} -> #{journal ? "101 []" : refusal}")
    list.should contain("#{LOG} -> 101 #{journal ? %(["earlier statement"]) : "[]"}")
    list.should contain("BEGIN IMMEDIATE -> 101 []")
    list.should contain("END -> 101 []")
    rows = journal ? %(["earlier statement", "next", "fresh"]) : %(["next", "fresh"])
    list.should contain("#{LOG} -> 101 #{rows}")
  end
end

private alias FullTable = FullAutoincrementDifferentialSpec

describe Grant::SQLiteEngine::Database do
  describe "#next_rowid" do
    plain = [FullTable::TABLE, FullTable::LAST]
    unique = [FullTable::UNIQUE, FullTable::ROOM]

    it "rolls back BEGIN and the earlier statement on a full AUTOINCREMENT table" do
      FullTable.check(plain, FullTable::ONE, journal: false)
    end

    it "reports a full database at the statement floor even with an empty tree" do
      database = Grant::SQLiteEngine::Database.open(":memory:", read_write: true, file_system: Grant::SQLiteEngine::MemoryFileSystem.new)
      begin
        database.create_table(FullTable::TABLE)
        database.transaction do |writer|
          layout = writer.write_layout("t")
          writer.next_rowid(layout).should eq(1_i64)
          writer.next_rowid(layout, Int64::MAX - 1_i64).should eq(Int64::MAX)
          expect_raises(Grant::SQLiteEngine::DatabaseFull, "database or disk is full") do
            writer.next_rowid(layout, Int64::MAX)
          end
        end
      ensure
        database.close
      end
    end

    it "allocates under one MiB to reject the row and roll back a small transaction" do
      code, database = FullTable::Engine::GrantEngine.new.open(":memory:")
      code.should eq(FullTable::Engine::OK_CODE)
      begin
        (plain + ["CREATE TABLE log(x)", "BEGIN", FullTable::EARLIER]).each do |sql|
          TwoFileScenarios.run(database, sql).should eq("101 []")
        end
        before = GC.stats.total_bytes
        answer = TwoFileScenarios.run(database, FullTable::ONE)
        (GC.stats.total_bytes - before).should be < 1_048_576_u64
        answer.should eq(FullTable::FULL)
        TwoFileScenarios.run(database, "BEGIN").should eq("101 []")
        TwoFileScenarios.run(database, "ROLLBACK").should eq("101 []")
      ensure
        database.close
      end
    end

    context "at the boundary: the last automatic key still fits" do
      it "allocates the first and last keys, refuses the next, and accepts an explicit unused key" do
        list = FullTable.compare([FullTable::TABLE, "INSERT INTO t DEFAULT VALUES", FullTable::ROOM,
                                  "INSERT INTO t(v) VALUES('last')", FullTable::ONE, "BEGIN", "INSERT INTO t VALUES(2, 'explicit')",
                                  "COMMIT", "SELECT id FROM t ORDER BY id"])
        list.should contain("#{FullTable::ONE} -> #{FullTable::FULL}")
        list.should contain(%(SELECT id FROM t ORDER BY id -> 101 ["1", "2", "9223372036854775806", "9223372036854775807"]))
      end
    end

    context "just past the boundary: an omitted or NULL key needs another rowid" do
      it "closes the outer SAVEPOINT" do
        FullTable.check(plain, FullTable::ONE, journal: false, savepoint: true)
      end

      it "closes a nested savepoint and BEGIN together" do
        list = FullTable.compare(plain + ["CREATE TABLE log(x)", "BEGIN", FullTable::EARLIER, "SAVEPOINT inner_point",
                                          FullTable::ONE, "RELEASE inner_point", "COMMIT", FullTable::LOG])
        list.should contain("RELEASE inner_point -> 1 no such savepoint: inner_point []")
        list.should contain("COMMIT -> 1 cannot commit - no transaction is active []")
        list.should contain("#{FullTable::LOG} -> 101 []")
      end

      it "honors the sequence even after deleting the last row" do
        FullTable.check(plain + ["DELETE FROM t"], "INSERT INTO t VALUES(NULL, 'more')", journal: false)
      end

      it "discards a partial pair without an ABORT check" do
        FullTable.check([FullTable::TABLE, FullTable::ROOM], FullTable::TWO, journal: false)
      end

      it "undoes only the pair with a UNIQUE check in BEGIN and SAVEPOINT" do
        FullTable.check(unique, FullTable::TWO, journal: true)
        FullTable.check(unique, FullTable::TWO, journal: true, savepoint: true)
      end

      it "requires multiple writes as well as a UNIQUE check" do
        full = [FullTable::UNIQUE, FullTable::LAST]
        FullTable.check(full, FullTable::ONE, journal: false)
        FullTable.check(full, "#{FullTable::ONE} RETURNING id", journal: true)
        FullTable.check(full, "INSERT INTO t(v) SELECT 'more'", journal: true)
      end

      {"IGNORE", "FAIL", "REPLACE"}.each do |action|
        it "rolls back the transaction for OR #{action} with no ABORT check" do
          FullTable.check(unique, "INSERT OR #{action} INTO t(v) VALUES('last'), ('more')", journal: false)
        end
      end

      {"#{FullTable::TWO} RETURNING id", "INSERT INTO t(v) SELECT 'last' UNION ALL SELECT 'more'"}.each do |sql|
        it "needs both flags for #{sql}" do
          FullTable.check([FullTable::TABLE, FullTable::ROOM], sql, journal: false)
          FullTable.check(unique, sql, journal: true)
        end
      end

      it "counts the ABORT check of an UPSERT update, while DO NOTHING has none" do
        FullTable.check(unique, "#{FullTable::TWO} ON CONFLICT(v) DO NOTHING", journal: false)
        FullTable.check(unique, "#{FullTable::TWO} ON CONFLICT(v) DO UPDATE SET v = excluded.v", journal: true)
      end

      {"INSERT" => "INSERT INTO source VALUES(2)", "UPDATE" => "UPDATE source SET a = 2", "DELETE" => "DELETE FROM source"}.each do |event, sql|
        it "uses the outer #{event} journal when a trigger reaches the limit" do
          trigger = ["CREATE TABLE source(a)", "INSERT INTO source VALUES(1)",
                     "CREATE TRIGGER fill AFTER #{event} ON source BEGIN #{FullTable::ONE}; END"]
          look = FullTable::LOOK + ["SELECT a FROM source ORDER BY a"]
          FullTable.check(plain + trigger, sql, journal: false, look: look)
          FullTable.check([FullTable::UNIQUE, FullTable::LAST] + trigger, sql, journal: true, look: look)
        end
      end

      it "uses the view write's journal for an INSTEAD OF trigger" do
        trigger = ["CREATE VIEW target AS SELECT v FROM t",
                   "CREATE TRIGGER fill INSTEAD OF INSERT ON target BEGIN #{FullTable::ONE}; END"]
        FullTable.check(plain + trigger, "INSERT INTO target VALUES('more')", journal: false)
        FullTable.check([FullTable::UNIQUE, FullTable::LAST] + trigger, "INSERT INTO target VALUES('more')", journal: true)
      end

      it "rolls back main and the attached file to the same point" do
        setup = plain + ["CREATE TABLE aux.previous(x)", "CREATE TABLE aux.target(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)",
                         "INSERT INTO aux.target VALUES(9223372036854775806, 'seed')"]
        FullTable.check(setup, "INSERT INTO aux.target(v) VALUES('last'), ('more')", journal: true, attached: true)
        FullTable.check(setup, "INSERT OR IGNORE INTO aux.target(v) VALUES('last'), ('more')", journal: false, attached: true)
      end
    end
  end
end
