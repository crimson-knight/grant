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
private def recursing_session(limit : UInt16) : Engine::Query::Session
  session = empty_session
  rows_on(session, "PRAGMA recursive_triggers = ON")
  rows_on(session, "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER NOT NULL)")
  rows_on(session, "INSERT INTO t VALUES (1, 0)")
  rows_on(session, "CREATE TRIGGER deep AFTER UPDATE ON t BEGIN UPDATE t SET n = n + 1 WHERE id = new.id AND n < #{limit}; END")
  session
end

# The level PRAGMA synchronous reports after it is set to *value*, and the
# pager's synchronous mode then.
private def synchronous_after(session : Engine::Query::Session, value : String) : {Array(Array(Engine::Value)), Engine::Synchronous}
  rows_on(session, "PRAGMA synchronous = #{value}")
  {rows_on(session, "PRAGMA synchronous"), session.database.pager.synchronous}
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#enter_trigger" do
    it "runs a typical trigger ten levels deep" do
      session = recursing_session(10_u16)
      rows_on(session, "UPDATE t SET n = n + 1")
      rows_on(session, "SELECT n FROM t").should eq([[10_i64] of Engine::Value])
    end

    context "at the boundary: trigger recursion (1 and MAX_TRIGGER_DEPTH, 1,000 levels)" do
      it "runs one level, a trigger that does not recurse" do
        session = recursing_session(1_u16)
        rows_on(session, "UPDATE t SET n = n + 1")
        rows_on(session, "SELECT n FROM t").should eq([[1_i64] of Engine::Value])
      end

      it "runs every level" do
        Engine::Query::WriteRun::MAX_TRIGGER_DEPTH.should eq(1_000)
        session = recursing_session(1_000_u16)
        rows_on(session, "UPDATE t SET n = n + 1")
        rows_on(session, "SELECT n FROM t").should eq([[1_000_i64] of Engine::Value])
      end
    end

    context "just past the boundary: trigger recursion (1,001 levels)" do
      it "refuses the level past it with SQLite's message and undoes the statement" do
        session = recursing_session(1_001_u16)
        expect_raises(Engine::SQLError, /\Atoo many levels of trigger recursion\z/) { rows_on(session, "UPDATE t SET n = n + 1") }
        rows_on(session, "SELECT n FROM t").should eq([[0_i64] of Engine::Value])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe "#run" do
    it "sets a typical synchronous level and checkpoint size" do
      session = empty_session
      synchronous_after(session, "FULL").should eq({[[2_i64] of Engine::Value], Engine::Synchronous::Full})
      rows_on(session, "PRAGMA wal_autocheckpoint = 500").should eq([[500_i64] of Engine::Value])
      session.database.pager.wal_autocheckpoint.should eq(500)
    end

    context "at the boundary: PRAGMA synchronous (0 OFF and 3 EXTRA)" do
      it "sets the pager to OFF at 0 and EXTRA at 3, and reads each back" do
        session = empty_session
        synchronous_after(session, "0").should eq({[[0_i64] of Engine::Value], Engine::Synchronous::Off})
        synchronous_after(session, "3").should eq({[[3_i64] of Engine::Value], Engine::Synchronous::Extra})
      end
    end

    context "just past the boundary: PRAGMA synchronous (-1, 4 through 8, 255, 256, 2147483648, '' and words, #296)" do
      it "reads -1 and '' as NORMAL, 4 through 6 as levels that sync as FULL, and 7, 8, 255, 256 and 2147483648 as OFF, as C does" do
        session = empty_session
        {"-1" => {1_i64, Engine::Synchronous::Normal}, "''" => {1_i64, Engine::Synchronous::Normal},
         "4" => {4_i64, Engine::Synchronous::Full}, "6" => {6_i64, Engine::Synchronous::Full},
         "7" => {0_i64, Engine::Synchronous::Off}, "8" => {0_i64, Engine::Synchronous::Off},
         "255" => {0_i64, Engine::Synchronous::Off}, "256" => {0_i64, Engine::Synchronous::Off},
         "2147483648" => {0_i64, Engine::Synchronous::Off}}.each do |value, (level, synchronous)|
          synchronous_after(session, value).should eq({[[level] of Engine::Value], synchronous})
        end
        synchronous_after(session, "5")[1].should_not eq(Engine::Synchronous::Extra)
      end

      it "reads the words and the leading digits getSafetyLevel reads" do
        session = empty_session
        {"no" => 0_i64, "false" => 0_i64, "yes" => 1_i64, "normal" => 1_i64, "full" => 2_i64, "extra" => 3_i64, "'4abc'" => 4_i64}.each do |value, level|
          synchronous_after(session, value)[0].should eq([[level] of Engine::Value])
        end
      end
    end

    context "at the boundary: PRAGMA wal_autocheckpoint (0 and 2,147,483,647 frames)" do
      it "turns automatic checkpoints off at 0 and returns 0" do
        session = empty_session
        rows_on(session, "PRAGMA wal_autocheckpoint = 0").should eq([[0_i64] of Engine::Value])
        session.database.pager.wal_autocheckpoint.should eq(0)
      end

      it "sets the pager and returns the value at 1 and at 2,147,483,647" do
        session = empty_session
        rows_on(session, "PRAGMA wal_autocheckpoint = 1").should eq([[1_i64] of Engine::Value])
        session.database.pager.wal_autocheckpoint.should eq(1)
        rows_on(session, "PRAGMA wal_autocheckpoint = 2147483647").should eq([[2_147_483_647_i64] of Engine::Value])
        session.database.pager.wal_autocheckpoint.should eq(Int32::MAX)
      end
    end

    context "just past the boundary: PRAGMA wal_autocheckpoint (-1, -2147483648, 2147483648, a word and '', #297)" do
      it "returns 0 and turns checkpoints off for a negative number, Int32::MIN, a number past 32 bits, a word and empty text" do
        session = empty_session
        ["-1", "-2147483648", "2147483648", "on", "''"].each do |value|
          rows_on(session, "PRAGMA wal_autocheckpoint = 1000")
          rows_on(session, "PRAGMA wal_autocheckpoint = #{value}").should eq([[0_i64] of Engine::Value])
          rows_on(session, "PRAGMA wal_autocheckpoint").should eq([[0_i64] of Engine::Value])
          session.database.pager.wal_autocheckpoint.should_not eq(1000)
          session.database.pager.wal_autocheckpoint.should eq(0)
        end
      end
    end
  end

  describe ".synchronous_level" do
    it "reads a typical level" do
      Engine::Query::PragmaPlan.synchronous_level("2").should eq(2_u8)
    end

    context "at the boundary: the levels C reports (0 and 6)" do
      it "gives 0 for 0 and 6 for 6" do
        Engine::Query::PragmaPlan.synchronous_level("0").should eq(0_u8)
        Engine::Query::PragmaPlan.synchronous_level("6").should eq(6_u8)
      end
    end

    context "just past the boundary: 7, 8, the UInt8 wrap, 32-bit overflow, -1, '' and words" do
      it "wraps past 6 as C's three-bit mask does, and never reports more than 6" do
        {"7" => 0_u8, "8" => 0_u8, "9" => 1_u8, "255" => 0_u8, "256" => 0_u8, "257" => 1_u8, "2147483648" => 0_u8}.each do |text, level|
          Engine::Query::PragmaPlan.synchronous_level(text).should eq(level)
        end
        ["7", "255", "65535", "4294967295"].each do |text|
          (Engine::Query::PragmaPlan.synchronous_level(text) > 6_u8).should be_false
        end
      end

      it "takes -1, empty text and an unknown word as NORMAL, and reads the words" do
        {"-1" => 1_u8, "" => 1_u8, "maybe" => 1_u8, "off" => 0_u8, "no" => 0_u8, "extra" => 3_u8, "4abc" => 4_u8}.each do |text, level|
          Engine::Query::PragmaPlan.synchronous_level(text).should eq(level)
        end
      end
    end
  end
end
