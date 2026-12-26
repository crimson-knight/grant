require "../../../spec_helper"
require "../../../support/sqlite_engine/query_oracle"

module JsonSubtypeSpec
  alias Query = Grant::SQLiteEngine::Query
  # json.c's JSON_SUBTYPE.
  JSON = 74_u8

  # A session in which *list_of_statements* ran.
  def self.session(list_of_statements : Array(String) = [] of String) : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_statements.each { |sql| SQLiteQueryOracle.engine_query(session, sql).error.should be_nil }
    session
  end

  # The one value of *sql*'s first row, after *list_of_statements*.
  def self.value_of(sql : String, list_of_statements : Array(String) = [] of String) : Grant::SQLiteEngine::Value
    outcome = SQLiteQueryOracle.engine_query(session(list_of_statements), sql)
    outcome.error.should be_nil
    outcome.list_of_rows.first.first
  end
end

describe Grant::SQLiteEngine::Query::AggregateFunctions::MinMaxAccumulator do
  describe "#step_with_subtypes" do
    it "keeps the subtype of the best value, before, at and after the step that replaces it" do
      best = Grant::SQLiteEngine::Query::AggregateFunctions::MinMaxAccumulator.new(Grant::SQLiteEngine::Collation::Binary, maximum: true)
      best.subtype.should eq(0_u8)
      best.step_with_subtypes(["[1]"] of Grant::SQLiteEngine::Value, [JsonSubtypeSpec::JSON])
      best.subtype.should eq(JsonSubtypeSpec::JSON)
      best.step_with_subtypes(["[0]"] of Grant::SQLiteEngine::Value, [0_u8])
      best.subtype.should eq(JsonSubtypeSpec::JSON)
      best.step_with_subtypes(["[2]"] of Grant::SQLiteEngine::Value, [0_u8])
      best.subtype.should eq(0_u8)
      best.step_with_subtypes(["[3]"] of Grant::SQLiteEngine::Value, [JsonSubtypeSpec::JSON])
      best.reset
      best.subtype.should eq(0_u8)
    end

    context "at the boundary of an equal value" do
      it "keeps the first value's subtype" do
        best = Grant::SQLiteEngine::Query::AggregateFunctions::MinMaxAccumulator.new(Grant::SQLiteEngine::Collation::Binary, maximum: false)
        best.step_with_subtypes(["[1]"] of Grant::SQLiteEngine::Value, [JsonSubtypeSpec::JSON])
        best.step_with_subtypes(["[1]"] of Grant::SQLiteEngine::Value, [0_u8])
        best.subtype.should eq(JsonSubtypeSpec::JSON)
      end
    end

    context "just past the boundary, with only NULLs" do
      it "has no value and no subtype" do
        best = Grant::SQLiteEngine::Query::AggregateFunctions::MinMaxAccumulator.new(Grant::SQLiteEngine::Collation::Binary, maximum: true)
        best.step_with_subtypes([nil] of Grant::SQLiteEngine::Value, [0_u8])
        best.finish.should be_nil
        best.subtype.should eq(0_u8)
      end

      it "keeps no subtype for a leading NULL that comes with one" do
        best = Grant::SQLiteEngine::Query::AggregateFunctions::MinMaxAccumulator.new(Grant::SQLiteEngine::Collation::Binary, maximum: true)
        best.step_with_subtypes([nil] of Grant::SQLiteEngine::Value, [JsonSubtypeSpec::JSON])
        best.finish.should be_nil
        best.subtype.should eq(0_u8)
        best.step_with_subtypes(["[1]"] of Grant::SQLiteEngine::Value, [JsonSubtypeSpec::JSON])
        best.subtype.should eq(JsonSubtypeSpec::JSON)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::SubtypedRows do
  describe "#add" do
    it "remembers a row's subtype by the row itself, not by its values" do
      rows = Grant::SQLiteEngine::Query::SubtypedRows.new
      marked = ["[1]"] of Grant::SQLiteEngine::Value
      rows.add(marked, JsonSubtypeSpec::JSON)
      rows.subtype_of(marked).should eq(JsonSubtypeSpec::JSON)
      rows.subtype_of(["[1]"] of Grant::SQLiteEngine::Value).should eq(0_u8)
    end

    context "at the boundary, a row of no subtype" do
      it "reads as none" do
        rows = Grant::SQLiteEngine::Query::SubtypedRows.new
        plain = ["[1]"] of Grant::SQLiteEngine::Value
        rows.add(plain, 0_u8)
        rows.subtype_of(plain).should eq(0_u8)
      end
    end

    context "just past the boundary, after clear" do
      it "has forgotten the row" do
        rows = Grant::SQLiteEngine::Query::SubtypedRows.new
        marked = ["[1]"] of Grant::SQLiteEngine::Value
        rows.add(marked, JsonSubtypeSpec::JSON)
        rows.clear
        rows.subtype_of(marked).should eq(0_u8)
        rows.subtype_of(marked).should_not eq(JsonSubtypeSpec::JSON)
      end
    end
  end

  describe "#subtype_of" do
    it "gives the subtype of a row that was added" do
      rows = Grant::SQLiteEngine::Query::SubtypedRows.new
      marked = ["[1]"] of Grant::SQLiteEngine::Value
      rows.add(marked, 1_u8)
      rows.subtype_of(marked).should eq(1_u8)
    end

    context "at the boundary, the largest subtype" do
      it "keeps all eight bits" do
        rows = Grant::SQLiteEngine::Query::SubtypedRows.new
        marked = ["[1]"] of Grant::SQLiteEngine::Value
        rows.add(marked, UInt8::MAX)
        rows.subtype_of(marked).should eq(UInt8::MAX)
      end
    end

    context "just past the boundary, a row never added" do
      it "gives none" do
        subtype = Grant::SQLiteEngine::Query::SubtypedRows.new.subtype_of([] of Grant::SQLiteEngine::Value)
        subtype.should eq(0_u8)
        subtype.should_not eq(JsonSubtypeSpec::JSON)
      end
    end
  end
end

# Every expression and producer that hands on a mark.
describe "JSON marks on Grant's engine" do
  describe "#value_with_subtype" do
    it "carries the mark of a subquery, +, a cast to text, nullif, max and an aggregate" do
      JsonSubtypeSpec.value_of("SELECT json_array((SELECT json('[1]')), +json('[2]'), CAST(json('[3]') AS TEXT), nullif(json('[4]'), 1), max(json('[5]'), ''))")
        .should eq("[[1],[2],[3],[4],[5]]")
      JsonSubtypeSpec.value_of("SELECT json_array(max(json('[6]')))").should eq("[[6]]")
    end

    context "at the boundary, a subquery without a row" do
      it "is a plain NULL" do
        JsonSubtypeSpec.value_of("SELECT json_array((SELECT json('[1]') WHERE 0))").should eq("[null]")
      end
    end

    context "just past the boundary, a cast to anything but text" do
      it "gives a value without the mark" do
        subtype = JsonSubtypeSpec.value_of("SELECT subtype(CAST(json('5') AS INTEGER))")
        subtype.should eq(0_i64)
        subtype.should_not eq(74_i64)
      end
    end
  end

  describe "#keep_subtype" do
    it "keeps the mark of an aggregate's best value for the function that reads it" do
      JsonSubtypeSpec.value_of("SELECT json_array(max(json(j))) FROM t", ["CREATE TABLE t(j TEXT)", "INSERT INTO t VALUES ('[1]'), ('[2]')"]).should eq("[[2]]")
    end

    context "at the boundary, a single row" do
      it "keeps its mark" do
        JsonSubtypeSpec.value_of("SELECT json_array(min(json('[1]')))").should eq("[[1]]")
      end
    end

    context "just past the boundary, a best value without the mark" do
      it "gives text" do
        text = JsonSubtypeSpec.value_of("SELECT json_array(max(column1)) FROM (VALUES ('[1]'), ('[2]'))")
        text.should eq(%(["[2]"]))
        text.should_not eq("[[2]]")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Compiler do
  describe "#compile" do
    # The mark of the one value of *sql*, a scalar subquery's SELECT.
    kept = ->(sql : String) do
      JsonSubtypeSpec.value_of("SELECT subtype((#{sql}))", ["CREATE TABLE t(id INTEGER PRIMARY KEY, j TEXT)", "INSERT INTO t VALUES (1, '[1]'), (2, '[2]')"])
    end

    it "keeps the mark where C holds the value in a register whatever its plan" do
      ["SELECT json('[1]')", "SELECT json(j) FROM t", "SELECT DISTINCT json(j) FROM t LIMIT 1", "SELECT json_group_array(j) FROM t ORDER BY 1",
       "SELECT json_group_array(j) FROM t GROUP BY id", "VALUES (json('[1]'))", "SELECT json(j) FROM t UNION ALL SELECT json('[2]')"].each do |sql|
        kept.call(sql).should eq(74_i64)
      end
    end

    context "at the boundary: an ORDER BY over the one row of an aggregate, or over a table" do
      it "keeps the mark for the aggregate only" do
        kept.call("SELECT max(json(j)) FROM t ORDER BY 1").should eq(74_i64)
        kept.call("SELECT json(j) FROM t ORDER BY id").should eq(0_i64)
      end
    end

    context "just past the boundary: rows sorted, joined, grouped or compared" do
      it "gives text" do
        ["SELECT json(j) FROM t ORDER BY j", "SELECT json(a.j) FROM t AS a JOIN t AS b", "SELECT json(j) FROM t GROUP BY json(j)",
         "SELECT json('[1]') UNION SELECT json('[1]')", "VALUES (json('[1]')), (1)", "SELECT x FROM (SELECT json(j) AS x FROM t)"].each do |sql|
          mark = kept.call(sql)
          mark.should eq(0_i64)
          mark.should_not eq(74_i64)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  key = "json_array(nullif(json(doc), 'x'))"
  # An index that calls a function keeps the values of its table text, so the
  # generated columns are tried without one.
  setup = ["CREATE TABLE t(id INTEGER PRIMARY KEY, doc TEXT, s TEXT AS (#{key}) STORED, v TEXT AS (#{key}) VIRTUAL)"]
  index = "CREATE INDEX part ON t(id) WHERE #{key} = '[\"[1]\"]'"
  table_and_run = ->(list_of_statements : Array(String)) do
    session = JsonSubtypeSpec.session(list_of_statements)
    {session.write_table("t") || raise("no table t"), JsonSubtypeSpec::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)}
  end

  describe "#compute_generated" do
    it "nests JSON in a STORED column and keeps the text in a VIRTUAL one" do
      table, run = table_and_run.call(setup)
      row = [1_i64, "[1]", nil, nil] of Grant::SQLiteEngine::Value
      run.compute_generated(table, row, 1_i64)
      row.should eq([1_i64, "[1]", "[[1]]", %(["[1]"])] of Grant::SQLiteEngine::Value)
    end

    context "at the boundary: nothing to nest" do
      it "gives the same value in both" do
        table, run = table_and_run.call(setup)
        row = [1_i64, nil, nil, nil] of Grant::SQLiteEngine::Value
        run.compute_generated(table, row, 1_i64)
        row.should eq([1_i64, nil, "[null]", "[null]"] of Grant::SQLiteEngine::Value)
      end
    end

    context "just past the boundary: a document that is not JSON" do
      it "raises" do
        table, run = table_and_run.call(setup)
        expect_raises(Grant::SQLiteEngine::Query::SQLError, "malformed JSON") { run.compute_generated(table, [1_i64, "[", nil, nil] of Grant::SQLiteEngine::Value, 1_i64) }
      end
    end
  end

  describe "#index_includes?" do
    it "reads the WHERE of a partial index with the value as text" do
      table, run = table_and_run.call(setup + [index])
      run.index_includes?(table, table.list_of_indexes.first.layout, [1_i64, "[1]", nil, nil] of Grant::SQLiteEngine::Value, 1_i64).should be_true
    end

    context "at the boundary: another document" do
      it "leaves the row out" do
        table, run = table_and_run.call(setup + [index])
        run.index_includes?(table, table.list_of_indexes.first.layout, [1_i64, "[2]", nil, nil] of Grant::SQLiteEngine::Value, 1_i64).should be_false
      end
    end

    context "just past the boundary: a WHERE that is NULL" do
      it "does not hold the row" do
        table, run = table_and_run.call(setup + [index])
        included = run.index_includes?(table, table.list_of_indexes.first.layout, [1_i64, nil, nil, nil] of Grant::SQLiteEngine::Value, 1_i64)
        included.should be_false
        included.should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ScalarFunctions::CallContext do
  describe "#result_value" do
    it "hands over the argument with its subtype" do
      session = JsonSubtypeSpec.session
      context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session, [0_u8, JsonSubtypeSpec::JSON])
      context.result_value(["a", "[1]"] of Grant::SQLiteEngine::Value, 1_u16).should eq("[1]")
      session.result_subtype.should eq(JsonSubtypeSpec::JSON)
    end

    context "at the boundary, a call that reads no subtypes" do
      it "hands over the argument alone" do
        session = JsonSubtypeSpec.session
        context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session)
        context.result_value(["a"] of Grant::SQLiteEngine::Value, 0_u16).should eq("a")
        session.result_subtype.should eq(0_u8)
      end
    end

    context "just past the boundary, an argument that is not there" do
      it "raises" do
        context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, JsonSubtypeSpec.session)
        expect_raises(IndexError, "Index out of bounds") { context.result_value(["a"] of Grant::SQLiteEngine::Value, 1_u16) }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ScalarFunctions do
  describe ".min_max" do
    it "takes as many arguments as a call may have, with the last one's subtype" do
      session = JsonSubtypeSpec.session
      count = Grant::SQLiteEngine::SQL::Limits::MAX_FUNCTION_ARGUMENTS
      arguments = Array(Grant::SQLiteEngine::Value).new(count) { |index| index.to_i64 }
      list_of_subtypes = Array(UInt8).new(count) { |index| index == count - 1 ? JsonSubtypeSpec::JSON : 0_u8 }
      context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session, list_of_subtypes)
      Grant::SQLiteEngine::Query::ScalarFunctions.min_max(arguments, context, maximum: true).should eq(999_i64)
      session.result_subtype.should eq(JsonSubtypeSpec::JSON)
    end

    it "returns the largest argument with its subtype" do
      session = JsonSubtypeSpec.session
      context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session, [JsonSubtypeSpec::JSON, 0_u8])
      Grant::SQLiteEngine::Query::ScalarFunctions.min_max(["[1]", "[0]"] of Grant::SQLiteEngine::Value, context, maximum: true).should eq("[1]")
      session.result_subtype.should eq(JsonSubtypeSpec::JSON)
    end

    context "at the boundary of equal arguments" do
      it "takes the subtype of the first for max and of the last for min" do
        session = JsonSubtypeSpec.session
        context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session, [JsonSubtypeSpec::JSON, 0_u8])
        equal = ["[1]", "[1]"] of Grant::SQLiteEngine::Value
        Grant::SQLiteEngine::Query::ScalarFunctions.min_max(equal, context, maximum: true)
        session.result_subtype.should eq(JsonSubtypeSpec::JSON)
        Grant::SQLiteEngine::Query::ScalarFunctions.min_max(equal, context, maximum: false)
        session.result_subtype.should eq(0_u8)
      end
    end

    context "just past the boundary, with a NULL argument" do
      it "is NULL without a subtype" do
        session = JsonSubtypeSpec.session
        context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session, [JsonSubtypeSpec::JSON, 0_u8])
        Grant::SQLiteEngine::Query::ScalarFunctions.min_max(["[1]", nil] of Grant::SQLiteEngine::Value, context, maximum: true).should be_nil
        session.result_subtype.should eq(0_u8)
      end
    end
  end
end
