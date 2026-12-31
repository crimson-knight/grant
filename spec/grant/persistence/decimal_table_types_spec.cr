require "../../spec_helper"
require "../../support/test_connection"

# A model with two places over tables that an app made with other types.
module DecimalTableTypes
  # The type in the table, and whether Grant adds a fraction there. MySQL
  # stores a whole number then, and PostgreSQL takes no BigDecimal at all.
  {% if env("CURRENT_ADAPTER") == "pg" %}
    TYPES = [{"real", true}, {"double precision", true}, {"numeric", true}, {"numeric(30,4)", true}, {"smallint", false}, {"integer", false}, {"bigint", false}]
  {% elsif env("CURRENT_ADAPTER") == "mysql" %}
    TYPES = [{"FLOAT", true}, {"DOUBLE", true}, {"DECIMAL(65,30)", true}, {"DECIMAL(30,4)", true}, {"SMALLINT", false}, {"INT", false}, {"BIGINT", false}]
  {% else %}
    TYPES = [{"REAL", true}, {"FLOAT", true}, {"DOUBLE", true}, {"NUMERIC", true}, {"DECIMAL(30,4)", true}, {"INTEGER", true}, {"BIGINT", true}]
  {% end %}

  class Item < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_table_type_items
    column id : Int64, primary: true
    {% for type, index in TYPES %}
      column c{{ index }} : BigDecimal?, scale: 2, column_type: {{ type[0] }}
    {% end %}
  end

  # What the row keeps after *amount* was added to *start* in *column*.
  def self.add(call : String, column : String, start : String, amount : String) : BigDecimal?
    id = Item.create!.id!
    Item.where(id: id).update_all("#{column} = #{start}")
    count(call, id, column, BigDecimal.new(amount))
    Item.find!(id).read_attribute(column).as(BigDecimal?)
  end

  # Adds *by* through *call*.
  def self.count(call : String, id : Int64, column : String, by : BigDecimal) : Nil
    if call == "update_counters"
      Item.update_counters(id, {column => by})
    elsif call == "increment!"
      Item.find!(id).increment!(column, by)
    else
      Item.find!(id).decrement!(column, -by)
    end
  end
end

describe "A counter of a BigDecimal column with a scale, by the type in the table" do
  before_all do
    TestConnection.ensure_registered
    DecimalTableTypes::Item.migrator.drop_and_create
  end
  after_all { DecimalTableTypes::Item.migrator.drop }

  DecimalTableTypes::TYPES.each_with_index do |(type, takes_a_fraction), index|
    {"update_counters", "increment!", "decrement!"}.each do |call|
      if CURRENT_ADAPTER == "pg" && !takes_a_fraction
        it "leaves the row as it was with #{call} in a #{type} column" do
          item = DecimalTableTypes::Item.create!
          DecimalTableTypes::Item.where(id: item.id!).update_all("c#{index} = 1")
          expect_raises(Grant::StatementInvalid, "invalid input syntax for type") { DecimalTableTypes.count(call, item.id!, "c#{index}", BigDecimal.new(2)) }
          DecimalTableTypes::Item.find!(item.id!).read_attribute("c#{index}").should eq(BigDecimal.new(1))
        end
        next
      end

      it "adds whole amounts with #{call} in a #{type} column" do
        {"1" => "3", "-1" => "1", "NULL" => "2"}.each do |start, sum|
          DecimalTableTypes.add(call, "c#{index}", start, "2").should eq(BigDecimal.new(sum))
        end
      end

      next unless takes_a_fraction

      it "rounds half away from zero with #{call} in a #{type} column" do
        {
          {"1", "0.12673", "1.13"}, {"1", "0.005", "1.01"}, {"-1", "-0.005", "-1.01"}, {"NULL", "2.125", "2.13"},
          {"1.004", "0.004", "1.01"},
          # A sum in a floating-point type lies below the half in some of these.
          {"1.1", "0.005", "1.11"}, {"1.13", "0.005", "1.14"}, {"1.3", "0.005", "1.31"}, {"0.7", "0.005", "0.71"}, {"-1.1", "-0.005", "-1.11"}, {"-1.3", "-0.005", "-1.31"},
        }.each do |start, amount, sum|
          DecimalTableTypes.add(call, "c#{index}", start, amount).should eq(BigDecimal.new(sum))
        end
      end
    end

    next if CURRENT_ADAPTER == "pg" && !takes_a_fraction

    it "keeps every digit of a large whole number in a #{type} column" do
      # The last whole numbers before a type of four bytes leaves some out.
      large = {"real", "FLOAT"}.includes?(type) && CURRENT_ADAPTER != "sqlite" ? {"16777201", "16777203"} : {"8007199254740993", "8007199254740995"}
      large = {"2147483645", "2147483647"} if type == "INT"
      large = {"32765", "32767"} if type == "SMALLINT"
      {"update_counters", "increment!"}.each do |call|
        DecimalTableTypes.add(call, "c#{index}", large[0], "2").should eq(BigDecimal.new(large[1]))
      end
    end
  end

  unless CURRENT_ADAPTER == "sqlite"
    it "rounds once with an amount of more places than the column keeps" do
      {
        {"1", "0.00499999999999999999", "1"}, {"1", "0.004#{"9" * 40}", "1"}, {"1", "0.005#{"0" * 40}1", "1.01"}, {"NULL", "0.004#{"9" * 28}", "0"},
        {"-1.01", "0.005", "-1.01"}, {"-1.01", "0.005#{"0" * 40}1", "-1"}, {"-1.01", "0.004#{"9" * 40}", "-1.01"}, {"-1", "-0.005#{"0" * 40}1", "-1.01"},
        # More digits than a type of four bytes has.
        {"0", "1234.5649", "1234.56"}, {"0", "10000.0049", "10000"}, {"0", "1234567", "1234567"},
      }.each do |start, amount, sum|
        DecimalTableTypes::TYPES.each_with_index do |(type, takes_a_fraction), index|
          next unless takes_a_fraction
          column = "c#{index}"
          {"update_counters", "increment!"}.each { |call| DecimalTableTypes.add(call, column, start, amount).should eq(BigDecimal.new(sum)) }
        end
      end
    end
  end

  if CURRENT_ADAPTER == "mysql"
    it "refuses a sum that MySQL cannot hold" do
      column = "c#{DecimalTableTypes::TYPES.index!({"DOUBLE", true})}"
      # MySQL keeps 17 places while it adds, so 48 of the 65 digits are left.
      DecimalTableTypes.add("update_counters", column, "9e47", "2").should eq(BigDecimal.new("9e47"))
      item = DecimalTableTypes::Item.create!
      DecimalTableTypes::Item.where(id: item.id!).update_all("#{column} = 1e48")
      expect_raises(Grant::StatementInvalid, "Out of range") { DecimalTableTypes.count("update_counters", item.id!, column, BigDecimal.new(2)) }
      DecimalTableTypes::Item.find!(item.id!).read_attribute(column).should eq(BigDecimal.new("1e48"))
    end
  end
end
