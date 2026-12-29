require "spec"
require "../../../../src/grant/sqlite_engine"

# What C settles of an AND or OR before the statement runs.
private module ConstantConditionFixture
  alias SQL = Grant::SQLiteEngine::SQL
  alias Condition = Grant::SQLiteEngine::Query::ConstantCondition

  def self.expression(sql : String) : SQL::Expression
    SQL::Parser.parse("DELETE FROM t WHERE #{sql}").as?(SQL::Delete).try(&.where) || raise "expected a condition: #{sql}"
  end

  def self.simplified(sql : String) : String
    Condition.simplified(expression(sql)) { false }.to_sql
  end

  def self.dropped?(sql : String) : Bool
    value = expression(sql)
    value.is_a?(SQL::BinaryOperation) ? Condition.dropped_by_parser?(value) : raise "expected AND or OR: #{sql}"
  end
end

private alias Fixture = ConstantConditionFixture

describe Grant::SQLiteEngine::Query::ConstantCondition do
  describe ".simplified" do
    it "is the side that decides" do
      {"a AND 0" => "0", "0 AND a" => "0", "a OR 1" => "1", "a AND 1" => "a", "a OR 0" => "a", "TRUE AND a" => "a", "(a AND 0) OR b" => "b",
       "a IN () OR b" => "b", "b AND a NOT IN ()" => "b"}.each do |sql, expected|
        Fixture.simplified(sql).should eq(expected), sql
      end
    end

    it "keeps a bound name even in a nested condition" do
      value = Fixture.expression("(FaLsE OR a) AND 1")
      Fixture::Condition.simplified(value, &.column.same?("false")).to_sql.should contain("FaLsE")
      Fixture::Condition.simplified(value) { false }.to_sql.should eq("a")
    end

    context "at the boundary: the largest number of 32 bits" do
      it "counts as true" do
        Fixture.simplified("2147483647 OR a").should eq("2147483647")
        Fixture.simplified("0x7fffffff AND a").should eq("a")
      end
    end

    context "just past the boundary: a longer number, a REAL, NULL or a string" do
      it "is the whole condition" do
        ["2147483648 OR a", "0.0 AND a", "NULL AND a", "'0' AND a", "a AND b", "a IN (1) OR b"].each do |sql|
          value = Fixture.expression(sql)
          Fixture::Condition.simplified(value) { false }.should be(value), sql
        end
        Fixture.simplified("NULL AND a").should_not eq("NULL")
      end
    end
  end

  describe ".dropped_by_parser?" do
    it "is true for an AND with 0" do
      Fixture.dropped?("a AND 0").should be_true
    end

    context "at the boundary: the 0 stands in an inner AND" do
      it "is true" do
        Fixture.dropped?("a AND (b AND 0)").should be_true
        Fixture.dropped?("a AND abs(b) IN ()").should be_true
      end
    end

    context "just past the boundary: a function is called, or an OR holds the 0" do
      it "is false" do
        ["abs(a) AND 0", "a LIKE b AND 0", "current_time AND 0", "a OR 0", "a AND (b OR 0)", "a AND 1", "a AND b NOT IN ()", "abs(a) AND b IN ()"].each { |sql| Fixture.dropped?(sql).should be_false, sql }
      end
    end
  end
end
