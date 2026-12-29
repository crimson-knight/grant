require "../../spec_helper"

# A condition hands an operator Grant has no name for to the database as it is
# written, so `:ilike` works where the database has it. A name the database does
# not have either is refused there, and Grant raises `Grant::StatementInvalid`.
# The form that sends a long IN list as one array (#552) has no operator, so
# `:in_one_array` is such a name as well, in every method and on every database.
class UnknownOperatorItem < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table unknown_operator_items
  column id : Int64, primary: true
end

# The three methods that take an operator, each with *operator* and *value*.
private def conditions(operator : Symbol, value : Grant::Columns::Type) : Array(Grant::Query::Builder(UnknownOperatorItem))
  first = UnknownOperatorItem.where(id: 1_i64)
  [UnknownOperatorItem.where(:id, operator, value), first.and(:id, operator, value), first.or(:id, operator, value)]
end

describe "Grant::Query::Builder" do
  before_all { UnknownOperatorItem.migrator.drop_and_create }

  before_each do
    UnknownOperatorItem.clear
    UnknownOperatorItem.create!(id: 1_i64)
    UnknownOperatorItem.create!(id: 2_i64)
  end

  describe "an operator Grant has no name for" do
    it "goes to the database as it is written" do
      conditions(:>=, 2_i64).map(&.order(:id).ids).should eq([[2_i64], [] of Int64, [1_i64, 2_i64]])
    end

    it "is refused by the database, :in_one_array like any other name, for one value and for a list" do
      {2_i64, [1_i64, 2_i64], ["1", "2"], [Time.utc(2026, 12, 22)]}.each do |value|
        # Both names have 12 letters: MySQL quotes the statement up to a length.
        conditions(:in_one_array, value).zip(conditions(:in_two_lists, value)) do |query, other|
          error = expect_raises(Grant::StatementInvalid) { query.to_a }
          error.sql.to_s.should contain(" in_one_array ")
          unknown = expect_raises(Grant::StatementInvalid) { other.to_a }
          error.message.should eq(unknown.message.to_s.gsub("in_two_lists", "in_one_array"))
        end
      end
    end

    it "takes no nil: ArgumentError before any statement" do
      conditions(:in_one_array, nil).each do |query|
        expect_raises(ArgumentError, "Operator :in_one_array does not support nil values") { query.to_a }
      end
    end

    it "is refused in a group: ArgumentError before any statement" do
      query = UnknownOperatorItem.where(id: 1_i64)
      expect_raises(ArgumentError, "Unsupported operator in OR clause: in_one_array") do
        query.or(&.where(:id, :in_one_array, [2_i64]))
      end
      expect_raises(ArgumentError, "Unsupported operator in NOT clause: in_one_array") do
        query.not(&.where(:id, :in_one_array, [2_i64]))
      end
    end
  end
end
