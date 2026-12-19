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
    it "rounds a typical value to two decimal places" do
      row_of("SELECT round(3.14159, 2)").should eq([3.14] of Engine::Value)
    end

    context "at the boundary: digits (0 and 30)" do
      it "rounds to a whole number at 0 digits and to the 30th decimal place at 30" do
        row_of("SELECT round(2.5, 0), round(1.6e-30, 30), round(1.6e-30, 29)").should eq([3.0, 2.0e-30, 0.0] of Engine::Value)
      end
    end

    context "just past the boundary: digits (-1, 31 and 1000)" do
      it "takes a negative count as 0 and a count past 30 as 30" do
        row = row_of("SELECT round(2.5, -1), round(1.6e-30, 31), round(1.6e-30, 1000)")
        row.should eq([3.0, 2.0e-30, 2.0e-30] of Engine::Value)
        row[1].should_not eq(1.6e-30)
      end
    end
  end

  describe ".like" do
    it "matches a typical pattern with both wildcards" do
      row_of("SELECT 'grant' LIKE 'g_a%', 'grant' GLOB 'g?a*'").should eq([1_i64, 1_i64] of Engine::Value)
    end

    context "at the boundary: pattern size (0 and 50,000 bytes)" do
      it "matches only empty text with an empty pattern" do
        row_of("SELECT '' LIKE '', 'a' LIKE '', '' GLOB '', 'a' GLOB ''").should eq([1_i64, 0_i64, 1_i64, 0_i64] of Engine::Value)
      end

      it "matches with a pattern of exactly 50,000 bytes" do
        like_pattern = "%" * 50_000
        glob_pattern = "*" * 50_000
        row_of("SELECT 'a' LIKE '#{like_pattern}', 'a' GLOB '#{glob_pattern}'").should eq([1_i64, 1_i64] of Engine::Value)
      end
    end

    context "just past the boundary: pattern size (50,001 bytes)" do
      it "refuses 50,001 bytes with SQLite's message" do
        like_pattern = "%" * 50_001
        glob_pattern = "*" * 50_001
        expect_raises(Engine::SQLError, /\ALIKE or GLOB pattern too complex\z/) { row_of("SELECT 'a' LIKE '#{like_pattern}'") }
        expect_raises(Engine::SQLError, /\ALIKE or GLOB pattern too complex\z/) { row_of("SELECT 'a' GLOB '#{glob_pattern}'") }
      end
    end

    context "at the boundary: ESCAPE text (exactly one character)" do
      it "escapes with one ASCII character and with one two-byte character" do
        row_of("SELECT 'a%' LIKE 'a!%' ESCAPE '!', 'a%' LIKE 'aé%' ESCAPE 'é'").should eq([1_i64, 1_i64] of Engine::Value)
      end
    end

    context "just past the boundary: ESCAPE text (no character, two characters and a NUL)" do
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
    it "gives a typical blob of zero bytes" do
      row_of("SELECT hex(zeroblob(4))").should eq(["00000000"] of Engine::Value)
    end

    context "at the boundary: size (0 and 1,000,000,000 bytes)" do
      it "gives an empty blob at 0 and a blob of the limit at 1,000,000,000" do
        row_of("SELECT length(zeroblob(0)), length(zeroblob(1000000000))").should eq([0_i64, 1_000_000_000_i64] of Engine::Value)
      end
    end

    context "just past the boundary: size (-1, NULL, text and the Int64 extremes)" do
      it "takes a negative size, NULL, text and Int64::MIN as 0" do
        row_of("SELECT length(zeroblob(-1)), typeof(zeroblob(-1)), length(zeroblob(NULL)), length(zeroblob('')), length(zeroblob(-9223372036854775808))")
          .should eq([0_i64, "blob", 0_i64, 0_i64, 0_i64] of Engine::Value)
      end

      it "refuses 1,000,000,001 bytes, 2,147,483,648 bytes and Int64::MAX with SQLITE_TOOBIG" do
        ["1000000001", "2147483648", "9223372036854775807"].each do |size|
          error = expect_raises(Engine::SQLError, /\Astring or blob too big\z/) { row_of("SELECT zeroblob(#{size})") }
          error.result_code.should eq(Engine::SQLError::TOO_BIG)
        end
      end
    end
  end

  describe "randomblob()" do
    it "gives a typical blob of the size asked" do
      row_of("SELECT length(randomblob(16)), typeof(randomblob(16))").should eq([16_i64, "blob"] of Engine::Value)
    end

    context "at the boundary: size (1 and 1,000,000,000 bytes, #295)" do
      it "gives one byte for 1" do
        row_of("SELECT length(randomblob(1)), typeof(randomblob(1))").should eq([1_i64, "blob"] of Engine::Value)
      end

      it "gives a blob of the limit" do
        row_of("SELECT length(randomblob(1000000000))").should eq([1_000_000_000_i64] of Engine::Value)
      end
    end

    context "just past the boundary: size (0, negatives, NULL, text, and past the limit, #295)" do
      it "gives one byte for 0, a negative size, NULL, empty text and Int64::MIN" do
        row_of("SELECT length(randomblob(0)), length(randomblob(-3)), length(randomblob(NULL)), length(randomblob('')), length(randomblob(-9223372036854775808))")
          .should eq([1_i64, 1_i64, 1_i64, 1_i64, 1_i64] of Engine::Value)
      end

      it "refuses 1,000,000,001 bytes, 2,147,483,648 bytes and Int64::MAX with SQLITE_TOOBIG before any narrowing to Int32" do
        ["1000000001", "2147483648", "9223372036854775807"].each do |size|
          error = expect_raises(Engine::SQLError, /\Astring or blob too big\z/) { row_of("SELECT randomblob(#{size})") }
          error.result_code.should eq(Engine::SQLError::TOO_BIG)
        end
      end
    end
  end
end
