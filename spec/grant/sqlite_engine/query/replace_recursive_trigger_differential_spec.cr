require "spec"
require "../../../support/sqlite_engine/replace_differential"

private module RecursiveReplaceFixture
  SETUP = [
    "PRAGMA recursive_triggers = ON",
    "CREATE TABLE t0(a INTEGER PRIMARY KEY ON CONFLICT IGNORE, b UNIQUE DEFAULT 1, c, g AS (a+1) STORED)",
    "CREATE TABLE t1(a INT UNIQUE REFERENCES t1(a) ON DELETE RESTRICT ON UPDATE SET DEFAULT, b INT REFERENCES t1(a) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED, c ANY) STRICT",
    "CREATE TRIGGER g0 BEFORE DELETE ON t1 BEGIN INSERT OR ABORT INTO t0(a,b,c) SELECT a,4,a FROM t0; SELECT RAISE(IGNORE) WHERE old.a=4; END",
    "CREATE TRIGGER g2 AFTER UPDATE ON t0 BEGIN UPDATE OR IGNORE t1 SET a=b, b=new.c; INSERT INTO t0(b,c) SELECT b,a FROM t1; END",
    "INSERT OR IGNORE INTO t0(a,b,c) VALUES (5,2,4)",
    "INSERT OR IGNORE INTO t1(a,b,c) VALUES (4,2,NULL)",
    "INSERT OR IGNORE INTO t1(a,b,c) VALUES (1,NULL,2)",
    "UPDATE OR REPLACE t1 SET b=abs(4)",
  ]

  UPDATE   = "UPDATE OR REPLACE t0 SET c=CASE a WHEN 3 THEN 2 ELSE a END, a=1 WHERE a IS NOT NULL"
  POLICIES = ["", "OR ABORT", "OR FAIL", "OR IGNORE", "OR REPLACE", "OR ROLLBACK"]
  ERROR    = "UNIQUE constraint failed: t1.a"
  LIMIT    = 312_u16

  # Reads the same rows on each connection, even inside a transaction.
  def self.rows(pair : SQLiteWriteOracle::Pair, sql : String) : Array(Array(Grant::SQLiteEngine::Value))
    reference, _ = ReplaceDifferential.c_step(pair, sql)
    grant, _ = ReplaceDifferential.engine_step(pair, sql)
    reference.outcome.error.should be_nil
    SQLiteWriteOracle::Pair.difference(reference, grant, true).should be_nil
    reference.outcome.list_of_rows
  end

  # Checks the original rows on both sides of the failed statement.
  def self.refuses(setup : Array(String), update : String, transaction : Bool, & : SQLiteWriteOracle::Pair ->) : Nil
    ReplaceDifferential.with_pair do |pair|
      setup.each do |sql|
        rows(pair, sql)
        pair.open_row_difference.should be_nil
      end
      rows(pair, "BEGIN") if transaction
      yield pair
      reference, c_code = ReplaceDifferential.c_step(pair, update)
      grant, grant_code = ReplaceDifferential.engine_step(pair, update)
      reference.outcome.error.should eq(ERROR)
      grant.outcome.error.should eq(ERROR)
      c_code.should eq(19)
      grant_code.should eq(19)
      grant.changes.should eq(0_i64)
      SQLiteWriteOracle::Pair.difference(reference, grant, true).should be_nil
      pair.autocommit?.should eq(!transaction)
      pair.session.in_transaction?.should eq(transaction)
      yield pair
      rows(pair, "COMMIT") if transaction
      pair.file_difference.should be_nil
    end
  end

  # Runs one collision in two fresh in-memory databases. A DELETE step
  # has its own trigger so its nested INSERT also encounters the key 4.
  def self.compare(outer : String, step : String, timing : String, recursive : String) : Nil
    label = "UPDATE #{outer}, #{timing}, #{step}, recursive_triggers=#{recursive}"
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    connection = SQLiteQueryOracle::Connection.new(":memory:")
    update = "UPDATE #{outer} t0 SET a=2"
    [
      "PRAGMA recursive_triggers=#{recursive}",
      "CREATE TABLE t0(a)",
      "CREATE TABLE t1(a UNIQUE)",
      "INSERT INTO t0 VALUES (1)",
      "INSERT INTO t1 VALUES (4), (1)",
      "CREATE TRIGGER keep BEFORE DELETE ON t1 WHEN old.a=4 BEGIN SELECT RAISE(IGNORE); END",
      "CREATE TRIGGER collide BEFORE DELETE ON t1 WHEN old.a=1 BEGIN INSERT INTO t1 VALUES (4); END",
      "CREATE TRIGGER fire #{timing} UPDATE ON t0 BEGIN #{step}; END",
      update,
      "SELECT changes(), total_changes()",
      "SELECT rowid, a FROM t0 ORDER BY rowid",
      "SELECT rowid, a FROM t1 ORDER BY rowid",
    ].each do |sql|
      reference = connection.query(sql)
      grant = SQLiteQueryOracle.engine_query(session, sql)
      if sql == update && reference.error
        reference.error.should eq(ERROR), label
      else
        reference.error.should be_nil, "#{label}: #{sql}"
      end
      if difference = SQLiteQueryOracle.difference(reference, grant, true)
        fail "#{label}: #{sql}: #{difference}"
      end
    end
  ensure
    connection.close if connection
    session.database.close if session
  end
end

describe "REPLACE under recursive triggers (#389)" do
  if SQLiteEngineReferenceLibrary.linked?
    direct = [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t1(a UNIQUE)",
      "CREATE TRIGGER g0 BEFORE DELETE ON t1 BEGIN SELECT RAISE(IGNORE); END",
      "INSERT INTO t1 VALUES (4)",
      "INSERT INTO t1 VALUES (1)",
    ]
    nested = direct + [
      "CREATE TABLE t0(a)",
      "CREATE TRIGGER g2 AFTER UPDATE ON t0 BEGIN UPDATE OR IGNORE t1 SET a = 4; END",
      "INSERT INTO t0 VALUES (1)",
    ]
    {"autocommit" => false, "inside BEGIN" => true}.each do |mode, transaction|
      it "aborts r11990 and restores both tables after an ignored delete (#{mode})" do
        RecursiveReplaceFixture.refuses(RecursiveReplaceFixture::SETUP, RecursiveReplaceFixture::UPDATE, transaction) do |pair|
          RecursiveReplaceFixture.rows(pair, "SELECT a, b, c, g FROM t0").should eq([[5_i64, 2_i64, 4_i64, 6_i64]])
          RecursiveReplaceFixture.rows(pair, "SELECT a, b, c FROM t1 ORDER BY rowid").should eq([[4_i64, 4_i64, nil], [1_i64, 4_i64, 2_i64]])
        end
      end
      it "lets outer REPLACE override the trigger's OR IGNORE (#{mode})" do
        RecursiveReplaceFixture.refuses(nested, "UPDATE OR REPLACE t0 SET a = 2", transaction) do |pair|
          RecursiveReplaceFixture.rows(pair, "SELECT a FROM t0").should eq([[1_i64]])
          RecursiveReplaceFixture.rows(pair, "SELECT a FROM t1 ORDER BY rowid").should eq([[4_i64], [1_i64]])
        end
      end
      it "rechecks the unique key when a BEFORE DELETE trigger keeps its row (#{mode})" do
        RecursiveReplaceFixture.refuses(direct, "UPDATE OR REPLACE t1 SET a = 4", transaction) do |pair|
          RecursiveReplaceFixture.rows(pair, "SELECT a FROM t1 ORDER BY rowid").should eq([[4_i64], [1_i64]])
        end
      end
    end

    it "applies the firing policy to INSERT and UPDATE and resets it for DELETE in 312 cases" do
      list_of_steps = ["DELETE FROM t1 WHERE a=1"]
      RecursiveReplaceFixture::POLICIES.each do |policy|
        list_of_steps << "INSERT #{policy} INTO t1 VALUES (4)"
        list_of_steps << "UPDATE #{policy} t1 SET a=4"
      end
      count = 0_u16
      RecursiveReplaceFixture::POLICIES.each do |outer|
        list_of_steps.each do |step|
          {"BEFORE", "AFTER"}.each do |timing|
            {"ON", "OFF"}.each do |recursive|
              fail "the trigger walk exceeds 312 cases" if count >= RecursiveReplaceFixture::LIMIT
              RecursiveReplaceFixture.compare(outer, step, timing, recursive)
              count += 1_u16
              fail "the trigger walk exceeds 2 GB" if GC.stats.heap_size > 2_000_000_000_u64
            end
          end
        end
      end
      count.should eq(RecursiveReplaceFixture::LIMIT)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("REPLACE under recursive triggers (#389)")
  end
end
