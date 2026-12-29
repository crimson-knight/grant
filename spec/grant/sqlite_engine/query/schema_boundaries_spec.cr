require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"
require "../../../support/sqlite_engine/prepared_statement_scenarios"

# Compares the refusal text as well as the rows and final database state.
private def schema_result(sql : String, setup : Array(String) = [] of String) : String?
  directory = File.tempname("schema-boundary")
  pair = SQLiteWriteOracle::Pair.new(directory, "case")
  begin
    setup.each { |statement| pair.step(statement).should be_nil }
    reference = pair.c_step(sql)
    result = pair.engine_step(sql)
    result.outcome.error.should eq(reference.outcome.error)
    result.outcome.list_of_rows.should eq(reference.outcome.list_of_rows) unless result.outcome.error
    pair.file_difference.should be_nil
    result.outcome.error
  ensure
    pair.close
    FileUtils.rm_rf(directory)
  end
end

private def scalar(depth : UInt8) : String
  "(SELECT " * depth + "1" + ")" * depth
end

private def chain(depth : UInt16) : String
  columns = (1_u16..depth).join(",") { |index| "x#{index} AS (x#{index - 1})" }
  "CREATE TABLE t(x0,#{columns})"
end

private def during_write(ddl : String) : Array(String)
  steps = ["CREATE TABLE a(x)", "CREATE TABLE b(x)", "INSERT INTO a VALUES(1),(2)", "BEGIN",
           "keep w: UPDATE a SET x=x+1 RETURNING x", "step w", ddl, "reset w", "CREATE INDEX i ON a(x)", "COMMIT"]
  reference = PreparedStatementScenarios.answers(Grant::SQLite3::Engine::LibSQLite3Engine.new, steps, "DELETE")
  result = PreparedStatementScenarios.answers(Grant::SQLite3::Engine::GrantEngine.new, steps, "DELETE")
  result.should eq(reference)
  result
end

if SQLiteEngineReferenceLibrary.linked?
  describe Grant::SQLiteEngine::Query::Compiler do
    describe "#resolve_expression" do
      it "restores the height after each sibling SELECT" do
        schema_result("SELECT #{scalar(42_u8)}, #{scalar(42_u8)}").should be_nil
      end

      context "at the boundary of the cumulative height" do
        it "accepts 43 nested scalar SELECTs" do
          schema_result("SELECT #{scalar(43_u8)}").should be_nil
        end
      end

      context "just past the boundary of the cumulative height" do
        it "refuses 44 nested scalar SELECTs" do
          error = schema_result("SELECT #{scalar(44_u8)}")
          error.should_not be_nil
          error.should eq("Expression tree is too large (maximum depth 1000)")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::QueryContext do
    describe "#hides_outer_names?" do
      it "lets GROUP BY read an outer column" do
        schema_result("SELECT (SELECT count(*) FROM t GROUP BY outer_row.a) FROM t outer_row", ["CREATE TABLE t(a)", "INSERT INTO t VALUES(1)"]).should be_nil
      end

      context "at the boundary before LIMIT" do
        it "orders by an outer name" do
          schema_result("SELECT (SELECT a FROM t ORDER BY outer_row.a LIMIT 1) FROM t outer_row", ["CREATE TABLE t(a)", "INSERT INTO t VALUES(1)"]).should be_nil
        end
      end

      context "just past the boundary in LIMIT" do
        it "rejects that same outer name" do
          error = schema_result("SELECT (SELECT a FROM t LIMIT outer_row.a) FROM t outer_row", ["CREATE TABLE t(a)"])
          error.should_not be_nil
          error.should eq("no such column: outer_row.a")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::CheckGeneratedColumnsOfTable do
    describe "#loop_error" do
      it "resolves forward references" do
        schema_result("CREATE TABLE t(a, x AS (y), y AS (a))").should be_nil
      end

      context "at the boundary of 1000 virtual columns" do
        it "accepts the last dependency" do
          schema_result(chain(1000_u16)).should be_nil
        end
      end

      context "just past the boundary of 1000 virtual columns" do
        it "rejects a chain of 1001" do
          error = schema_result(chain(1001_u16))
          error.should_not be_nil
          error.should eq("generated columns nested too deep")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::Session do
    describe "#check_no_other_writer" do
      it "allows an unrelated schema change" do
        during_write("CREATE TABLE c(x)")[6].should eq("CREATE TABLE c(x) -> 101 [] []")
      end

      context "at the boundary on another root page" do
        it "accepts an index on the neighboring table" do
          during_write("CREATE INDEX j ON b(x)")[6].should eq("CREATE INDEX j ON b(x) -> 101 [] []")
        end
      end

      context "just past the boundary on the writer's root page" do
        it "refuses the index until reset and clears the error" do
          result = during_write("CREATE INDEX i ON a(x)")
          result[6].should_not eq(result[8])
          result[6].should eq("CREATE INDEX i ON a(x) -> 6/6 database table is locked [] []")
          result[7].should eq("reset w -> 0 not an error")
          result[8].should eq("CREATE INDEX i ON a(x) -> 101 [] []")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::WriteRun do
    describe "#enter_trigger" do
      setup = ["PRAGMA recursive_triggers=ON", "CREATE TABLE t(n)", "INSERT INTO t VALUES(0)"]
      it "runs the first trigger" do
        schema_result("UPDATE t SET n=1", setup + ["CREATE TRIGGER tr AFTER UPDATE ON t BEGIN SELECT 1; END"]).should be_nil
      end

      context "at the boundary of 1000 activations" do
        it "allows the final trigger" do
          schema_result("UPDATE t SET n=1", setup + ["CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE t SET n=n+1 WHERE n<1000; END"]).should be_nil
        end
      end

      context "just past the boundary of 1000 activations" do
        it "refuses activation 1001 and rolls the update back" do
          error = schema_result("UPDATE t SET n=1", setup + ["CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE t SET n=n+1 WHERE n<1001; END"])
          error.should_not be_nil
          error.should eq("triggers nested too deep")
        end
      end
    end
  end
end

if SQLiteEngineReferenceLibrary.linked?
  describe "SQLite 3.55 PRAGMA integers" do
    it "keeps the previous timeout on invalid text and overflow" do
      schema_result("PRAGMA busy_timeout='none'", ["PRAGMA busy_timeout=9"]).should be_nil
      schema_result("PRAGMA busy_timeout=2147483648", ["PRAGMA busy_timeout=9"]).should be_nil
      schema_result("PRAGMA busy_timeout='0x10'").should be_nil
      schema_result("PRAGMA busy_timeout='12ms'").should be_nil
      schema_result("PRAGMA busy_timeout=-1").should be_nil
    end

    it "keeps numeric synchronous levels separate from Boolean flags" do
      {"2", "256", "extra", "'0x2'"}.each do |level|
        schema_result("PRAGMA synchronous", ["PRAGMA synchronous=#{level}"]).should be_nil
      end
    end
  end
end

describe Grant::SQLiteEngine::TableDefinition do
  describe ".parse" do
    it "retains the literal supplying old records" do
      definition = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a DEFAULT ('x--y'))")
      definition.list_of_columns.first.default_value.should eq("x--y")
    end

    context "at the boundary of a signed parenthesized constant" do
      it "accepts nested parentheses around one signed number" do
        definition = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a DEFAULT ((-7)))")
        definition.list_of_columns.first.default_value.should eq(-7_i64)
      end
    end

    context "just past the boundary with a second operand" do
      it "retains the expression instead of treating it as one constant" do
        definition = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a DEFAULT (7+1))")
        definition.list_of_columns.first.default_value.should_not eq(7_i64)
        definition.list_of_columns.first.default_expression.should eq("(7+1)")
      end
    end
  end
end

if SQLiteEngineReferenceLibrary.linked?
  describe Grant::SQLiteEngine::Query::SchemaAlteration do
    describe ".constant_default" do
      setup = ["CREATE TABLE t(a)", "INSERT INTO t VALUES(1)"]
      it "accepts a literal on a populated table" do
        schema_result("ALTER TABLE t ADD b DEFAULT 7", setup).should be_nil
      end

      context "at the boundary of one parenthesized literal" do
        it "supplies a signed literal for existing rows" do
          schema_result("SELECT b FROM t", setup + ["ALTER TABLE t ADD b DEFAULT (-7)"]).should be_nil
        end
      end

      context "just past the boundary with an expression" do
        it "leaves the original table alone" do
          error = schema_result("ALTER TABLE t ADD b DEFAULT (7+1)", setup)
          error.should_not be_nil
          error.should eq("Cannot add a column with non-constant default")
        end
      end
    end
  end
end

if SQLiteEngineReferenceLibrary.linked?
  describe "Schema operations with more than one target" do
    it "reindexes an index and a table of the same name in different schemas" do
      setup = ["CREATE TABLE t(x)", "CREATE INDEX i ON t(x)", "CREATE TEMP TABLE i(y)", "PRAGMA query_only=1"]
      schema_result("REINDEX temp.i", setup).should be_nil
      schema_result("REINDEX i", setup).should eq("attempt to write a readonly database")
    end

    it "checks a STRICT default against existing rows after conversion" do
      setup = ["CREATE TABLE t(a INT) STRICT"]
      schema_result("ALTER TABLE t ADD b INT DEFAULT 'x'", setup).should be_nil
      setup << "INSERT INTO t VALUES(1)"
      schema_result("ALTER TABLE t ADD b INT DEFAULT '2'", setup).should be_nil
      schema_result("ALTER TABLE t ADD b INT DEFAULT 'x'", setup).should eq("type mismatch on DEFAULT")
      schema_result("ALTER TABLE t ADD b INT AS ('x')", setup).should eq("constraint failed")
      schema_result("ALTER TABLE t ADD b INT AS (NULL) NOT NULL", setup).should eq("NOT NULL constraint failed")
    end
  end

  # These statements are new in SQLite 3.55.0 (#715). Until the engine runs them, each is refused before it writes.
  describe "Statements that are new in SQLite 3.55.0" do
    {
      "ALTER TABLE p ALTER COLUMN b SET NOT NULL"                                         => %(near "ALTER": syntax error),
      "ALTER TABLE p ALTER COLUMN b DROP NOT NULL"                                        => %(near "ALTER": syntax error),
      "ALTER TABLE p ADD CONSTRAINT positive CHECK(a > 0)"                                => %(near "CONSTRAINT": syntax error),
      "ALTER TABLE p DROP CONSTRAINT positive"                                            => %(near "CONSTRAINT": syntax error),
      "ALTER TABLE p ADD CHECK(a > 0)"                                                    => %(near "CHECK": syntax error),
      "REINDEX EXPRESSIONS"                                                               => "unable to identify the object to be reindexed",
      "CREATE TEMP TRIGGER wide AFTER INSERT ON p BEGIN INSERT INTO aux.q VALUES(1); END" => "qualified table names are not allowed on INSERT, UPDATE, and DELETE statements within triggers",
    }.each do |sql, message|
      it "refuses #{sql} and leaves the file and the next write as they were" do
        directory = File.tempname("new-statement")
        pair = SQLiteWriteOracle::Pair.new(directory, "case")
        begin
          ["CREATE TABLE p(a, b)", "CREATE INDEX i ON p(a + 1)", "INSERT INTO p VALUES(1, 2)",
           "ATTACH ':memory:' AS aux", "CREATE TABLE aux.q(x)"].each { |step| pair.step(step).should be_nil }
          pair.engine_step(sql).outcome.error.should eq(message)
          pair.file_difference.should be_nil
          pair.step("INSERT INTO p VALUES(-1, NULL)").should be_nil
          pair.file_difference.should be_nil
        ensure
          pair.close
          FileUtils.rm_rf(directory)
        end
      end
    end
  end

  describe "Nested trigger preparation on an empty table" do
    it "compiles 1000 distinct programs, refuses the next and prepares again after a drop" do
      directory = File.tempname("trigger-depth")
      pair = SQLiteWriteOracle::Pair.new(directory, "chain")
      begin
        columns = (0_u16..1001_u16).join(",") { |index| "c#{index}" }
        pair.c_step("BEGIN").outcome.error.should be_nil
        pair.c_step("CREATE TABLE t(#{columns})").outcome.error.should be_nil
        (0_u16..1000_u16).each do |index|
          pair.c_step("CREATE TRIGGER tr#{index} AFTER UPDATE OF c#{index} ON t BEGIN UPDATE t SET c#{index + 1}=1; END").outcome.error.should be_nil
        end
        pair.c_step("COMMIT").outcome.error.should be_nil
        pair.copy_c_file_to_engine
        pair.step("UPDATE t SET c1=1").should be_nil
        sql = "UPDATE t SET c0=1"
        pair.c_step(sql).outcome.error.should eq("triggers nested too deep")
        pair.engine_step(sql).outcome.error.should eq("triggers nested too deep")
        pair.step("DROP TRIGGER tr1000").should be_nil
        pair.step(sql).should be_nil
      ensure
        pair.close
        FileUtils.rm_rf(directory)
      end
    end
  end
end
