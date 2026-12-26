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
    pending!(SQLiteEngineReferenceLibrary.pending_reason("Comparing SQLITE_FULL rollback")) unless SQLiteEngineReferenceLibrary.linked?
    expected = answers(Engine::LibSQLite3Engine.new, list_of_statements, attached)
    actual = answers(Engine::GrantEngine.new, list_of_statements, attached)
    actual.zip?(expected).reject { |grant, reference| grant == reference }.should be_empty
    actual.should eq(expected)
    actual
  end

  COMMITTED   = "COMMIT -> 101 []"
  ROLLED_BACK = "COMMIT -> 1 cannot commit - no transaction is active []"

  def self.outcomes(setup : Array(String), statement : String, savepoint : Bool = false, attached : Bool = false, look : Array(String) = LOOK) : Array(String)
    opening = savepoint ? "SAVEPOINT s" : "BEGIN"
    closing = savepoint ? "RELEASE s" : "COMMIT"
    before = setup + ["CREATE TABLE log(x)", opening, EARLIER]
    if attached
      before << "INSERT INTO aux.previous VALUES(1)"
      look = LOOK + ["SELECT x FROM aux.previous", "SELECT id, v FROM aux.target ORDER BY id", "SELECT seq FROM aux.sqlite_sequence"]
    end
    list = compare(before + [statement, "SELECT changes()"] + look + [closing] + look + REUSE + ["PRAGMA integrity_check"], attached)
    list.should contain(%(PRAGMA integrity_check -> 101 ["ok"]))
    list.should contain("#{EARLIER} -> 101 []")
    list.should contain("#{statement} -> #{FULL}")
    list.should contain("SELECT changes() -> 101 [\"0\"]")
    journal = list.includes?("#{closing} -> 101 []")
    list.should contain("#{LOG} -> 101 #{journal ? %(["earlier statement"]) : "[]"}")
    list.should contain("BEGIN IMMEDIATE -> 101 []")
    list.should contain("END -> 101 []")
    rows = journal ? %(["earlier statement", "next", "fresh"]) : %(["next", "fresh"])
    list.should contain("#{LOG} -> 101 #{rows}")
    list
  end
end

private alias FullTable = FullAutoincrementDifferentialSpec

describe Grant::SQLiteEngine::Database do
  describe "#next_rowid" do
    plain = [FullTable::TABLE, FullTable::LAST]
    unique = [FullTable::UNIQUE, FullTable::ROOM]

    it "rolls back BEGIN and the earlier statement on a full AUTOINCREMENT table" do
      FullTable.outcomes(plain, FullTable::ONE).should contain(FullTable::ROLLED_BACK)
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

      it "closes the outer SAVEPOINT" do
        FullTable.outcomes(plain, FullTable::ONE, savepoint: true).should contain("RELEASE s -> 1 no such savepoint: s []")
      end

      it "closes a nested savepoint and BEGIN together" do
        list = FullTable.compare(plain + ["CREATE TABLE log(x)", "BEGIN", FullTable::EARLIER, "SAVEPOINT inner_point",
                                          FullTable::ONE, "RELEASE inner_point", "COMMIT", FullTable::LOG])
        list.should contain("RELEASE inner_point -> 1 no such savepoint: inner_point []")
        list.should contain("COMMIT -> 1 cannot commit - no transaction is active []")
        list.should contain("#{FullTable::LOG} -> 101 []")
      end

      it "honors the sequence even after deleting the last row" do
        FullTable.outcomes(plain + ["DELETE FROM t"], "INSERT INTO t VALUES(NULL, 'more')").should contain(FullTable::ROLLED_BACK)
      end

      it "discards a partial pair without an ABORT check" do
        FullTable.outcomes([FullTable::TABLE, FullTable::ROOM], FullTable::TWO).should contain(FullTable::ROLLED_BACK)
      end

      it "undoes only the pair with a UNIQUE check in BEGIN and SAVEPOINT" do
        FullTable.outcomes(unique, FullTable::TWO).should contain(FullTable::COMMITTED)
        FullTable.outcomes(unique, FullTable::TWO, savepoint: true).should contain("RELEASE s -> 101 []")
      end

      it "requires multiple writes as well as a UNIQUE check" do
        full = [FullTable::UNIQUE, FullTable::LAST]
        FullTable.outcomes(full, FullTable::ONE).should contain(FullTable::ROLLED_BACK)
        FullTable.outcomes(full, FullTable::TWO).should contain(FullTable::COMMITTED)
        FullTable.outcomes(full, "#{FullTable::ONE} RETURNING id").should contain(FullTable::COMMITTED)
        FullTable.outcomes(full, "INSERT INTO t(v) SELECT 'more'").should contain(FullTable::COMMITTED)
      end

      {"IGNORE", "FAIL", "REPLACE", "ROLLBACK"}.each do |action|
        it "rolls back the transaction for OR #{action} with no ABORT check" do
          FullTable.outcomes(unique, "INSERT OR #{action} INTO t(v) VALUES('last'), ('more')").should contain(FullTable::ROLLED_BACK)
        end
      end

      {"#{FullTable::TWO} RETURNING id", "INSERT INTO t(v) SELECT 'last' UNION ALL SELECT 'more'"}.each do |sql|
        it "needs both flags for #{sql}" do
          FullTable.outcomes([FullTable::TABLE, FullTable::ROOM], sql).should contain(FullTable::ROLLED_BACK)
          FullTable.outcomes(unique, sql).should contain(FullTable::COMMITTED)
        end
      end

      it "counts the ABORT check of an UPSERT update, while DO NOTHING has none" do
        FullTable.outcomes(unique, "#{FullTable::TWO} ON CONFLICT(v) DO NOTHING").should contain(FullTable::ROLLED_BACK)
        FullTable.outcomes(unique, "#{FullTable::TWO} ON CONFLICT(v) DO UPDATE SET v = excluded.v").should contain(FullTable::COMMITTED)
      end

      {"INSERT" => "INSERT INTO source VALUES(2)", "UPDATE" => "UPDATE source SET a = 2", "DELETE" => "DELETE FROM source"}.each do |event, sql|
        it "uses the outer #{event} journal when a trigger reaches the limit" do
          trigger = ["CREATE TABLE source(a)", "INSERT INTO source VALUES(1)",
                     "CREATE TRIGGER fill AFTER #{event} ON source BEGIN #{FullTable::ONE}; END"]
          look = FullTable::LOOK + ["SELECT a FROM source ORDER BY a"]
          FullTable.outcomes(plain + trigger, sql, look: look).should contain(FullTable::ROLLED_BACK)
          FullTable.outcomes([FullTable::UNIQUE, FullTable::LAST] + trigger, sql, look: look).should contain(FullTable::COMMITTED)
        end
      end

      it "uses the view write's journal for an INSTEAD OF trigger" do
        trigger = ["CREATE VIEW target AS SELECT v FROM t",
                   "CREATE TRIGGER fill INSTEAD OF INSERT ON target BEGIN #{FullTable::ONE}; END"]
        FullTable.outcomes(plain + trigger, "INSERT INTO target VALUES('more')").should contain(FullTable::ROLLED_BACK)
        FullTable.outcomes([FullTable::UNIQUE, FullTable::LAST] + trigger, "INSERT INTO target VALUES('more')").should contain(FullTable::COMMITTED)
      end

      it "rolls back main and the attached file to the same point" do
        setup = plain + ["CREATE TABLE aux.previous(x)", "CREATE TABLE aux.target(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)",
                         "INSERT INTO aux.target VALUES(9223372036854775806, 'seed')"]
        FullTable.outcomes(setup, "INSERT INTO aux.target(v) VALUES('last'), ('more')", attached: true).should contain(FullTable::COMMITTED)
        FullTable.outcomes(setup, "INSERT OR IGNORE INTO aux.target(v) VALUES('last'), ('more')", attached: true).should contain(FullTable::ROLLED_BACK)
      end
    end
  end
end
