require "spec"
require "../../../../src/grant/sqlite_engine"

# The limits the query compiler enforces while it turns a statement into
# producers: hexadecimal literals, likelihood()'s probability, ORDER BY and
# GROUP BY column numbers, json_each()'s arguments and the row budget of a
# recursive common table expression.

private alias Engine = Grant::SQLiteEngine

# A session on a new database held in memory.
private def empty_session : Engine::Query::Session
  Engine::Query::Session.new(Engine::Database.open(":memory:", read_write: true, file_system: Engine::MemoryFileSystem.new))
end

# Every row *sql* gives on a new database.
private def rows_of(sql : String) : Array(Array(Engine::Value))
  query = empty_session.prepare(sql)
  rows = [] of Array(Engine::Value)
  while query.step
    rows << query.row.dup
  end
  rows
end

# A recursive count from 1 to *last*, and how many rows it gave.
private def recursive_count(last : Int64) : String
  "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < #{last}) SELECT count(*) FROM c"
end

describe Engine::Query::Compiler do
  describe "#literal_integer" do
    context "at the edges of a hexadecimal literal (1 through 16 digits)" do
      it "reads one digit and sixteen digits as a 64-bit pattern" do
        rows_of("SELECT 0x1, 0xFFFFFFFFFFFFFFFF, -0x8000000000000000").should eq([[1_i64, -1_i64, Int64::MIN] of Engine::Value])
      end
    end

    context "at the upper edge of a hexadecimal literal with leading zeros (#294)" do
      it "counts only the significant digits" do
        rows_of("SELECT 0x00000000000000001, 0x0000000000000000000FFFFFFFFFFFFFFFF, 0x000").should eq([[1_i64, -1_i64, 0_i64] of Engine::Value])
        expect_raises(Engine::SQLError, /\Ahex literal too big: 0x00010000000000000000\z/) { rows_of("SELECT 0x00010000000000000000") }
      end
    end

    context "just past the upper edge of a hexadecimal literal" do
      it "refuses seventeen significant digits with SQLite's message" do
        expect_raises(Engine::SQLError, /\Ahex literal too big: 0x10000000000000000\z/) { rows_of("SELECT 0x10000000000000000") }
      end
    end
  end

  describe "#compile_expression" do
    context "at the edges of likelihood()'s probability (0.0 through 1.0)" do
      it "passes its first argument through" do
        rows_of("SELECT likelihood(7, 0.0), likelihood(8, 1.0)").should eq([[7_i64, 8_i64] of Engine::Value])
      end
    end

    context "just past the edges of likelihood()'s probability" do
      it "refuses a probability above 1.0, a negative one and an integer with SQLite's message" do
        ["1.0000001", "-0.1", "1"].each do |probability|
          expect_raises(Engine::SQLError, /\Asecond argument to likelihood\(\) must be a constant between 0\.0 and 1\.0\z/) do
            rows_of("SELECT likelihood(7, #{probability})")
          end
        end
      end
    end
  end

  describe "#compile" do
    context "at the edges of an ORDER BY or GROUP BY column number (1 through the result width)" do
      it "orders and groups by the first and the last column" do
        rows_of("SELECT 2, 1 UNION ALL SELECT 1, 2 ORDER BY 1").should eq([[1_i64, 2_i64] of Engine::Value, [2_i64, 1_i64] of Engine::Value])
        rows_of("SELECT 2, 1 UNION ALL SELECT 1, 2 ORDER BY 2").should eq([[2_i64, 1_i64] of Engine::Value, [1_i64, 2_i64] of Engine::Value])
        rows_of("SELECT 1, 2 GROUP BY 1").should eq([[1_i64, 2_i64] of Engine::Value])
        rows_of("SELECT 1, 2 GROUP BY 2").should eq([[1_i64, 2_i64] of Engine::Value])
      end
    end

    context "just past the edges of an ORDER BY or GROUP BY column number" do
      it "refuses column 0 and one past the width with SQLite's message" do
        expect_raises(Engine::SQLError, /\A1st ORDER BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 ORDER BY 0") }
        expect_raises(Engine::SQLError, /\A1st ORDER BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 ORDER BY 3") }
        expect_raises(Engine::SQLError, /\A1st GROUP BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 GROUP BY 0") }
        expect_raises(Engine::SQLError, /\A2nd GROUP BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 GROUP BY 1, 3") }
      end
    end

    context "at the upper edge of json_each()'s arguments (2)" do
      it "reads the document under the path" do
        rows_of("SELECT value FROM json_each('{\"a\": [5, 6]}', '$.a')").should eq([[5_i64] of Engine::Value, [6_i64] of Engine::Value])
      end
    end

    context "just past the upper edge of json_each()'s arguments" do
      it "refuses a third argument with SQLite's message" do
        expect_raises(Engine::SQLError, /\Atoo many arguments on json_each\(\) - max 2\z/) { rows_of("SELECT * FROM json_each('[1]', '$', 1)") }
      end
    end

    context "at the upper edge of a recursive query's rows (RECURSIVE_ROW_BUDGET, 10,000,000)" do
      it "gives every row up to the budget" do
        Engine::Query::Compiler::RECURSIVE_ROW_BUDGET.should eq(10_000_000_i64)
        rows_of(recursive_count(10_000_000_i64)).should eq([[10_000_000_i64] of Engine::Value])
      end
    end

    context "just past the upper edge of a recursive query's rows" do
      it "refuses the row past the budget" do
        expect_raises(Engine::SQLError, /\Arecursive query produced more than 10000000 rows\z/) { rows_of(recursive_count(10_000_001_i64)) }
      end
    end
  end
end
