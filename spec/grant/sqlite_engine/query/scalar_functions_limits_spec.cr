require "spec"
require "../../../../src/grant/sqlite_engine"

# The limits of the built-in scalar functions: round()'s digits, the size
# of a LIKE or GLOB pattern, the ESCAPE character, and the sizes zeroblob()
# and randomblob() accept.

private alias Engine = Grant::SQLiteEngine

# A session on a new database held in memory.
private def empty_session : Engine::Query::Session
  Engine::Query::Session.new(Engine::Database.open(":memory:", read_write: true, file_system: Engine::MemoryFileSystem.new))
end

# The one row *sql* gives on a new database.
private def row_of(sql : String) : Array(Engine::Value)
  query = empty_session.prepare(sql)
  raise "no row for #{sql[0, 80]}" unless query.step
  query.row.dup
end

describe Engine::Query::ScalarFunctions do
  describe ".round" do
    context "at the edges of the digits (0 through 30)" do
      it "rounds to a whole number at 0 digits and to the 30th decimal place at 30" do
        row_of("SELECT round(2.5, 0), round(1.6e-30, 30), round(1.6e-30, 29)").should eq([3.0, 2.0e-30, 0.0] of Engine::Value)
      end
    end

    context "just past the edges of the digits" do
      it "takes a negative count as 0 and a count past 30 as 30" do
        row_of("SELECT round(2.5, -1), round(1.6e-30, 31), round(1.6e-30, 1000)").should eq([3.0, 2.0e-30, 2.0e-30] of Engine::Value)
      end
    end
  end

  describe ".like" do
    context "at the upper edge of a pattern (50,000 bytes)" do
      it "matches with a pattern of exactly 50,000 bytes" do
        pattern = "%" * 50_000
        row_of("SELECT 'a' LIKE '#{pattern}', 'a' GLOB '#{"*" * 50_000}'").should eq([1_i64, 1_i64] of Engine::Value)
      end
    end

    context "just past the upper edge of a pattern" do
      it "refuses 50,001 bytes with SQLite's message" do
        expect_raises(Engine::SQLError, /\ALIKE or GLOB pattern too complex\z/) { row_of("SELECT 'a' LIKE '#{"%" * 50_001}'") }
        expect_raises(Engine::SQLError, /\ALIKE or GLOB pattern too complex\z/) { row_of("SELECT 'a' GLOB '#{"*" * 50_001}'") }
      end
    end

    context "at the edge of the ESCAPE text (exactly one character)" do
      it "escapes with one ASCII character and with one two-byte character" do
        row_of("SELECT 'a%' LIKE 'a!%' ESCAPE '!', 'a%' LIKE 'aé%' ESCAPE 'é'").should eq([1_i64, 1_i64] of Engine::Value)
      end
    end

    context "just past the edges of the ESCAPE text" do
      it "refuses no character, two characters and a NUL with SQLite's message" do
        ["''", "'!!'", "char(0)"].each do |escape|
          expect_raises(Engine::SQLError, /\AESCAPE expression must be a single character\z/) do
            row_of("SELECT 'a' LIKE 'a' ESCAPE #{escape}")
          end
        end
      end
    end
  end

  describe "zeroblob()" do
    context "at the edges of the size (0 through 1,000,000,000 bytes)" do
      it "gives an empty blob at 0 and a blob of the limit at 1,000,000,000" do
        row_of("SELECT length(zeroblob(0)), length(zeroblob(1000000000))").should eq([0_i64, 1_000_000_000_i64] of Engine::Value)
      end
    end

    context "just past the edges of the size" do
      it "takes a negative size as 0" do
        row_of("SELECT length(zeroblob(-1)), typeof(zeroblob(-1))").should eq([0_i64, "blob"] of Engine::Value)
      end

      it "refuses 1,000,000,001 bytes with SQLITE_TOOBIG" do
        error = expect_raises(Engine::SQLError, /\Astring or blob too big\z/) { row_of("SELECT zeroblob(1000000001)") }
        error.result_code.should eq(Engine::SQLError::TOO_BIG)
      end
    end
  end

  describe "randomblob()" do
    context "at the lower edge of the size (1 byte)" do
      it "gives one byte for 1" do
        row_of("SELECT length(randomblob(1)), typeof(randomblob(1))").should eq([1_i64, "blob"] of Engine::Value)
      end
    end

    context "just past the lower edge of the size" do
      it "gives one byte for 0 and for a negative size" do
        row_of("SELECT length(randomblob(0)), length(randomblob(-3))").should eq([1_i64, 1_i64] of Engine::Value)
      end
    end

    context "at the upper edge of the size (1,000,000,000 bytes, #295)" do
      it "gives a blob of the limit" do
        row_of("SELECT length(randomblob(1000000000))").should eq([1_000_000_000_i64] of Engine::Value)
      end
    end

    context "just past the upper edge of the size (#295)" do
      it "refuses 1,000,000,001 bytes with SQLITE_TOOBIG" do
        error = expect_raises(Engine::SQLError, /\Astring or blob too big\z/) { row_of("SELECT randomblob(1000000001)") }
        error.result_code.should eq(Engine::SQLError::TOO_BIG)
      end
    end
  end
end
