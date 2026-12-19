require "spec"
require "../../../../src/grant/sqlite_engine"

# The limits of statements run through their plans: how deeply triggers
# may recurse, and the values PRAGMA synchronous and PRAGMA
# wal_autocheckpoint take.

private alias Engine = Grant::SQLiteEngine

# A session on a new database held in memory.
private def empty_session : Engine::Query::Session
  Engine::Query::Session.new(Engine::Database.open(":memory:", read_write: true, file_system: Engine::MemoryFileSystem.new))
end

# Every row *sql* gives on *session*.
private def rows_on(session : Engine::Query::Session, sql : String) : Array(Array(Engine::Value))
  query = session.prepare(sql)
  rows = [] of Array(Engine::Value)
  while query.step
    rows << query.row.dup
  end
  rows
end

# A session whose table t holds row 1 with n = 0 and an UPDATE trigger
# that updates the row again while n is below *limit*: the first UPDATE
# takes the triggers *limit* - 1 levels deep and asks for one more.
private def recursing_session(limit : Int32) : Engine::Query::Session
  session = empty_session
  rows_on(session, "PRAGMA recursive_triggers = ON")
  rows_on(session, "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER NOT NULL)")
  rows_on(session, "INSERT INTO t VALUES (1, 0)")
  rows_on(session, "CREATE TRIGGER deep AFTER UPDATE ON t BEGIN UPDATE t SET n = n + 1 WHERE id = new.id AND n < #{limit}; END")
  session
end

describe Engine::Query::WriteRun do
  describe "#enter_trigger" do
    context "at the upper edge of trigger recursion (MAX_TRIGGER_DEPTH, 1,000 levels)" do
      it "runs every level" do
        Engine::Query::WriteRun::MAX_TRIGGER_DEPTH.should eq(1_000)
        session = recursing_session(1_000)
        rows_on(session, "UPDATE t SET n = n + 1")
        rows_on(session, "SELECT n FROM t").should eq([[1_000_i64] of Engine::Value])
      end
    end

    context "just past the upper edge of trigger recursion" do
      it "refuses the level past it with SQLite's message and undoes the statement" do
        session = recursing_session(1_001)
        expect_raises(Engine::SQLError, /\Atoo many levels of trigger recursion\z/) { rows_on(session, "UPDATE t SET n = n + 1") }
        rows_on(session, "SELECT n FROM t").should eq([[0_i64] of Engine::Value])
      end
    end
  end
end

describe Engine::Query::PragmaPlan do
  describe "#run" do
    context "at the edges of PRAGMA synchronous (0 OFF through 3 EXTRA)" do
      it "sets the pager to OFF at 0 and EXTRA at 3, and reads each back" do
        session = empty_session
        rows_on(session, "PRAGMA synchronous = 0")
        session.database.pager.synchronous.should eq(Engine::Synchronous::Off)
        rows_on(session, "PRAGMA synchronous").should eq([[0_i64] of Engine::Value])
        rows_on(session, "PRAGMA synchronous = 3")
        session.database.pager.synchronous.should eq(Engine::Synchronous::Extra)
        rows_on(session, "PRAGMA synchronous").should eq([[3_i64] of Engine::Value])
      end
    end

    context "just past the edges of PRAGMA synchronous (#296)" do
      it "reads -1 as NORMAL, 4 through 6 as levels that sync as FULL, and 7 and 8 as OFF, as C does" do
        session = empty_session
        {"-1" => {1_i64, Engine::Synchronous::Normal}, "4" => {4_i64, Engine::Synchronous::Full},
         "6" => {6_i64, Engine::Synchronous::Full}, "7" => {0_i64, Engine::Synchronous::Off},
         "8" => {0_i64, Engine::Synchronous::Off}}.each do |value, (level, synchronous)|
          rows_on(session, "PRAGMA synchronous = #{value}")
          rows_on(session, "PRAGMA synchronous").should eq([[level] of Engine::Value])
          session.database.pager.synchronous.should eq(synchronous)
        end
      end

      it "reads the words and the leading digits getSafetyLevel reads" do
        session = empty_session
        {"no" => 0_i64, "false" => 0_i64, "yes" => 1_i64, "normal" => 1_i64, "full" => 2_i64, "extra" => 3_i64, "'4abc'" => 4_i64}.each do |value, level|
          rows_on(session, "PRAGMA synchronous = #{value}")
          rows_on(session, "PRAGMA synchronous").should eq([[level] of Engine::Value])
        end
      end
    end

    context "at the edges of PRAGMA wal_autocheckpoint (1 through 2,147,483,647 frames)" do
      it "sets the pager and returns the value" do
        session = empty_session
        rows_on(session, "PRAGMA wal_autocheckpoint = 1").should eq([[1_i64] of Engine::Value])
        session.database.pager.wal_autocheckpoint.should eq(1)
        rows_on(session, "PRAGMA wal_autocheckpoint = 2147483647").should eq([[2_147_483_647_i64] of Engine::Value])
        session.database.pager.wal_autocheckpoint.should eq(Int32::MAX)
      end
    end

    context "just past the lower edge of PRAGMA wal_autocheckpoint" do
      it "turns automatic checkpoints off at 0 and returns 0" do
        session = empty_session
        rows_on(session, "PRAGMA wal_autocheckpoint = 0").should eq([[0_i64] of Engine::Value])
        session.database.pager.wal_autocheckpoint.should eq(0)
      end
    end

    context "just past the edges of PRAGMA wal_autocheckpoint (#297)" do
      it "returns 0 and turns checkpoints off for a negative number, a number past 32 bits and a word" do
        session = empty_session
        ["-1", "2147483648", "on"].each do |value|
          rows_on(session, "PRAGMA wal_autocheckpoint = 1000")
          rows_on(session, "PRAGMA wal_autocheckpoint = #{value}").should eq([[0_i64] of Engine::Value])
          rows_on(session, "PRAGMA wal_autocheckpoint").should eq([[0_i64] of Engine::Value])
          session.database.pager.wal_autocheckpoint.should eq(0)
        end
      end
    end
  end
end
