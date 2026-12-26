require "../../spec_helper"

enum OneArrayColumnState
  Open
  Closed
end

# Stores a text its own way; Grant cannot tell what is in the column.
module OneArrayColumnConverter
  extend self

  def to_db(value : String?) : Grant::Columns::Type
    value
  end

  def from_rs(result : DB::ResultSet) : String?
    result.read(String?)
  end
end

# One column of every kind that a list of integers, texts or UUIDs can meet: first
# those that hold one such value or an exact decimal, then the others. The table
# is never created: the declaration alone decides.
class OneArrayColumnProbe < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table one_array_column_probes

  column id : Int64, primary: true
  column tiny : Int8?
  column small : Int16?
  column plain : Int32
  column limited : Int64?, limit: 4
  column code : String
  column country : String?, limit: 2, collation: "C"
  column token : UUID?
  column token_text : UUID?, converter: Grant::Converters::Uuid(String), column_type: "TEXT"
  column state : OneArrayColumnState?, converter: Grant::Converters::Enum(OneArrayColumnState, String)
  column state_number : OneArrayColumnState?, converter: Grant::Converters::Enum(OneArrayColumnState, Int32)
  column price : Grant::Decimal128?, precision: 12, scale: 2
  column total : Grant::Money?

  column tags : Array(String)?
  column scores : Array(Int32)?
  column tokens : Array(UUID)?
  column tag_text : String?, column_type: "TEXT[]"
  column tag_words : String?, column_type: "text array"
  column token_bytes : UUID?, converter: Grant::Converters::Uuid(Bytes)
  column state_bytes : OneArrayColumnState?, converter: Grant::Converters::Enum(OneArrayColumnState, Bytes)
  column custom : String?, converter: OneArrayColumnConverter
  column settings : JSON::Any?
  column ratio : Float64?
  column active : Bool?
  column seen_at : Time?
  column exact : BigDecimal?
  column payload : Bytes?
end

describe Grant::Columns::ClassMethods do
  describe "the columns PostgreSQL can compare with one array" do
    it "accepts the columns that hold one whole number, text, UUID or exact decimal, and no other" do
      OneArrayColumnProbe.fields.select { |name| OneArrayColumnProbe.__comparable_with_one_array?(name) }.should eq(
        ["id", "tiny", "small", "plain", "limited", "code", "country", "token", "token_text", "state", "state_number",
         "price", "total", "total_currency"])
    end

    it "refuses a name that is no column" do
      OneArrayColumnProbe.__comparable_with_one_array?("nobody").should be_false
      OneArrayColumnProbe.__comparable_with_one_array?("").should be_false
    end
  end
end
