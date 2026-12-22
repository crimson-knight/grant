require "../../../spec_helper"
require "../../../support/sqlite_engine/query_oracle"

module JsonSubtypeSpec
  alias Query = Grant::SQLiteEngine::Query
  # json.c's JSON_SUBTYPE.
  JSON = 74_u8

  def self.session : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
  end

  # The one value of *sql*'s first row.
  def self.value_of(sql : String) : Grant::SQLiteEngine::Value
    outcome = SQLiteQueryOracle.engine_query(session, sql)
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
        Grant::SQLiteEngine::Query::SubtypedRows.new.subtype_of([] of Grant::SQLiteEngine::Value).should_not eq(JsonSubtypeSpec::JSON)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Expr do
  describe "#value_with_subtype" do
    it "carries the JSON mark of a scalar subquery, a unary plus and a cast to text" do
      JsonSubtypeSpec.value_of("SELECT json_array((SELECT json('[1]')), +json('[2]'), CAST(json('[3]') AS TEXT))").should eq("[[1],[2],[3]]")
    end

    context "at the boundary, a subquery without a row" do
      it "is a plain NULL" do
        JsonSubtypeSpec.value_of("SELECT json_array((SELECT json('[1]') WHERE 0))").should eq("[null]")
      end
    end

    context "just past the boundary, a cast to anything but text" do
      it "gives a value without the mark" do
        JsonSubtypeSpec.value_of("SELECT subtype(CAST(json('5') AS INTEGER))").should_not eq(74_i64)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ScalarFunctions::CallContext do
  describe "#result_value" do
    it "hands over the argument with its subtype" do
      session = JsonSubtypeSpec.session
      context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session, [0_u8, JsonSubtypeSpec::JSON])
      context.result_value(["a", "[1]"] of Grant::SQLiteEngine::Value, 1).should eq("[1]")
      session.result_subtype.should eq(JsonSubtypeSpec::JSON)
    end

    context "at the boundary, a call that reads no subtypes" do
      it "hands over the argument alone" do
        session = JsonSubtypeSpec.session
        context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, session)
        context.result_value(["a"] of Grant::SQLiteEngine::Value, 0).should eq("a")
        session.result_subtype.should eq(0_u8)
      end
    end

    context "just past the boundary, an argument that is not there" do
      it "raises" do
        context = Grant::SQLiteEngine::Query::ScalarFunctions::CallContext.new(Grant::SQLiteEngine::Collation::Binary, JsonSubtypeSpec.session)
        expect_raises(IndexError) { context.result_value(["a"] of Grant::SQLiteEngine::Value, 1) }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ScalarFunctions do
  describe ".min_max" do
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
