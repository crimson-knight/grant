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
private def recursive_count(last : UInt32) : String
  "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < #{last}) SELECT count(*) FROM c"
end

describe Grant::SQLiteEngine::Query::ExpressionCompiler do
  describe "#literal_integer" do
    it "reads a typical hexadecimal literal and a decimal one" do
      rows_of("SELECT 0xFF, 255").should eq([[255_i64, 255_i64] of Engine::Value])
    end

    context "at the boundary: hexadecimal literal digits (1 and 16)" do
      it "reads one digit and sixteen digits as a 64-bit pattern" do
        rows_of("SELECT 0x1, 0xFFFFFFFFFFFFFFFF, -0x8000000000000000").should eq([[1_i64, -1_i64, Int64::MIN] of Engine::Value])
      end
    end

    context "at the boundary: hexadecimal literal digits past leading zeros (#294)" do
      it "counts only the significant digits" do
        rows_of("SELECT 0x00000000000000001, 0x0000000000000000000FFFFFFFFFFFFFFFF, 0x000, 0x00000000000000000").should eq([[1_i64, -1_i64, 0_i64, 0_i64] of Engine::Value])
      end
    end

    context "just past the boundary: hexadecimal literal digits (17 significant digits)" do
      it "refuses seventeen significant digits, with or without leading zeros or a minus sign, with SQLite's message" do
        expect_raises(Engine::SQLError, /\Ahex literal too big: 0x00010000000000000000\z/) { rows_of("SELECT 0x00010000000000000000") }
        expect_raises(Engine::SQLError, /\Ahex literal too big: -0x00010000000000000000\z/) { rows_of("SELECT -0x00010000000000000000") }
        expect_raises(Engine::SQLError, /\Ahex literal too big: 0x10000000000000000\z/) { rows_of("SELECT 0x10000000000000000") }
        expect_raises(Engine::SQLError, /\Ahex literal too big: -0x10000000000000000\z/) { rows_of("SELECT -0x10000000000000000") }
      end
    end
  end

  describe "#compile_expression" do
    it "passes a typical likelihood() call's first argument through" do
      rows_of("SELECT likelihood('a', 0.5)").should eq([["a"] of Engine::Value])
    end

    context "at the boundary: likelihood()'s probability (0.0 and 1.0)" do
      it "passes its first argument through" do
        rows_of("SELECT likelihood(7, 0.0), likelihood(8, 1.0)").should eq([[7_i64, 8_i64] of Engine::Value])
      end
    end

    context "just past the boundary: likelihood()'s probability (1.0000001, -0.1 and the integer 1)" do
      it "refuses a probability above 1.0, a negative one and an integer with SQLite's message" do
        ["1.0000001", "-0.1", "1"].each do |probability|
          expect_raises(Engine::SQLError, /\Asecond argument to likelihood\(\) must be a constant between 0\.0 and 1\.0\z/) do
            rows_of("SELECT likelihood(7, #{probability})")
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Compiler do
  describe "#compile" do
    it "orders a typical three-row result by its second column" do
      rows_of("SELECT 'b', 2 UNION ALL SELECT 'a', 3 UNION ALL SELECT 'c', 1 ORDER BY 2").should eq(
        [["c", 1_i64] of Engine::Value, ["b", 2_i64] of Engine::Value, ["a", 3_i64] of Engine::Value])
    end

    it "reads a hexadecimal literal with leading zeros as an ORDER BY term and as a LIMIT (#294)" do
      rows_of("SELECT 2 UNION ALL SELECT 1 ORDER BY 0x00000000000000001").should eq([[1_i64] of Engine::Value, [2_i64] of Engine::Value])
      rows_of("SELECT 2 UNION ALL SELECT 1 LIMIT 0x00000000000000001").should eq([[2_i64] of Engine::Value])
    end

    context "at the boundary: ORDER BY or GROUP BY column number (1 and the result width)" do
      it "orders and groups by the first and the last column" do
        rows_of("SELECT 2, 1 UNION ALL SELECT 1, 2 ORDER BY 1").should eq([[1_i64, 2_i64] of Engine::Value, [2_i64, 1_i64] of Engine::Value])
        rows_of("SELECT 2, 1 UNION ALL SELECT 1, 2 ORDER BY 2").should eq([[2_i64, 1_i64] of Engine::Value, [1_i64, 2_i64] of Engine::Value])
        rows_of("SELECT 1, 2 GROUP BY 1").should eq([[1_i64, 2_i64] of Engine::Value])
        rows_of("SELECT 1, 2 GROUP BY 2").should eq([[1_i64, 2_i64] of Engine::Value])
      end
    end

    context "just past the boundary: ORDER BY or GROUP BY column number (0 and the width + 1)" do
      it "refuses column 0 and one past the width with SQLite's message" do
        expect_raises(Engine::SQLError, /\A1st ORDER BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 ORDER BY 0") }
        expect_raises(Engine::SQLError, /\A1st ORDER BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 ORDER BY 3") }
        expect_raises(Engine::SQLError, /\A1st GROUP BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 GROUP BY 0") }
        expect_raises(Engine::SQLError, /\A2nd GROUP BY term out of range - should be between 1 and 2\z/) { rows_of("SELECT 1, 2 GROUP BY 1, 3") }
      end
    end

    context "at the boundary: json_each() and json_tree() arguments (0 and 2)" do
      it "gives no row for no argument" do
        rows_of("SELECT * FROM json_each()").should be_empty
        rows_of("SELECT * FROM json_tree()").should be_empty
      end

      it "reads the document under the path with two arguments" do
        rows_of("SELECT value FROM json_each('{\"a\": [5, 6]}', '$.a')").should eq([[5_i64] of Engine::Value, [6_i64] of Engine::Value])
        rows_of("SELECT value FROM json_tree('{\"a\": [5]}', '$.a') WHERE type = 'integer'").should eq([[5_i64] of Engine::Value])
      end
    end

    context "just past the boundary: json_each() and json_tree() arguments (3)" do
      it "refuses a third argument with SQLite's message" do
        expect_raises(Engine::SQLError, /\Atoo many arguments on json_each\(\) - max 2\z/) { rows_of("SELECT * FROM json_each('[1]', '$', 1)") }
        expect_raises(Engine::SQLError, /\Atoo many arguments on json_tree\(\) - max 2\z/) { rows_of("SELECT * FROM json_tree('[1]', '$', 1)") }
      end
    end

    context "at the boundary: recursive query rows (0 and RECURSIVE_ROW_BUDGET, 10,000,000)" do
      it "gives no row when the first term gives none" do
        rows_of("WITH RECURSIVE c(x) AS (SELECT 1 WHERE 0 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c").should eq([[0_i64] of Engine::Value])
      end

      it "gives every row up to the budget" do
        Engine::Query::Compiler::RECURSIVE_ROW_BUDGET.should eq(10_000_000_i64)
        rows_of(recursive_count(10_000_000_u32)).should eq([[10_000_000_i64] of Engine::Value])
      end
    end

    context "just past the boundary: recursive query rows (10,000,001)" do
      it "refuses the row past the budget" do
        expect_raises(Engine::SQLError, /\Arecursive query produced more than 10000000 rows\z/) { rows_of(recursive_count(10_000_001_u32)) }
      end
    end
  end
end
