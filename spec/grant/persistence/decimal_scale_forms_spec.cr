require "../../spec_helper"
require "../../support/test_connection"

# The same name stands here, in the parent model and in the model, each time
# with its own number, so a sum shows which of them the column was given.
DECIMAL_FORM_SCALE = 4

module DecimalScaleForms
  AROUND = 3

  module Shared
    FROM_MODULE = 3

    def self.places : Int32
      3
    end
  end

  # Every way to write `scale:` that 0.32.6 compiles, with the places that the
  # sum keeps. `row: nil` marks a scale that asks the record: the record rounds
  # to its places, and the row takes the amount as it is.
  FORMS = [
    {column: "number", type: "BigDecimal", scale: "2", record: 2, row: 2},
    {column: "wide_number", type: "BigDecimal", scale: "2_i64", record: 2, row: 2},
    {column: "model_constant", type: "BigDecimal", scale: "DECIMAL_FORM_SCALE", record: 2, row: 2},
    {column: "wide_constant", type: "BigDecimal", scale: "WIDE", record: 3, row: 3},
    {column: "later_constant", type: "BigDecimal", scale: "LATER", record: 4, row: 4},
    {column: "top_level_constant", type: "BigDecimal", scale: "::DECIMAL_FORM_SCALE", record: 4, row: 4},
    {column: "parent_constant", type: "BigDecimal", scale: "FROM_PARENT", record: 3, row: 3},
    {column: "module_constant", type: "BigDecimal", scale: "FROM_MODULE", record: 3, row: 3},
    {column: "around_constant", type: "BigDecimal", scale: "AROUND", record: 3, row: 3},
    {column: "named_constant", type: "BigDecimal", scale: "Name::SCALE", record: 3, row: 3},
    {column: "enum_value", type: "BigDecimal", scale: "Places::Four.value", record: 4, row: 4},
    {column: "sum", type: "BigDecimal", scale: "DECIMAL_FORM_SCALE + 1", record: 3, row: 3},
    {column: "choice", type: "BigDecimal", scale: "(WIDE > 2 ? 4 : 3)", record: 4, row: 4},
    {column: "call_on_a_value", type: "BigDecimal", scale: "Name::SCALE.clamp(0, 2)", record: 2, row: 2},
    {column: "call_on_a_module", type: "BigDecimal", scale: "Shared.places", record: 3, row: 3},
    {column: "call_on_the_model", type: "BigDecimal", scale: "Row.places", record: 2, row: 2},
    {column: "call_on_its_class", type: "BigDecimal", scale: "self.class.places + 1", record: 3, row: 3},
    {column: "asks_a_variable", type: "BigDecimal", scale: "(@id.nil? ? 2 : 2)", record: 2, row: nil},
    {column: "asks_a_method", type: "BigDecimal", scale: "digits", record: 2, row: nil},
    {column: "asks_self", type: "BigDecimal", scale: "self.digits", record: 2, row: nil},
    {column: "with_precision", type: "BigDecimal", scale: "DECIMAL_FORM_SCALE, precision: FROM_PARENT", record: 2, row: 2},
    {column: "with_converter", type: "BigDecimal", scale: "FROM_PARENT, converter: ::Grant::Converters::Decimal", record: 3, row: 3},
    {column: "with_a_converter_alias", type: "BigDecimal", scale: "FROM_PARENT, converter: DecimalScaleForms::StoredAsText", record: 3, row: 3},
    {column: "with_a_type_of_the_model", type: "Amount", scale: "DECIMAL_FORM_SCALE", record: 2, row: 2},
  ]

  alias StoredAsText = Grant::Converters::Decimal

  AMOUNT = "0.12673"
  # 1 + AMOUNT with this many places; nil keeps them all.
  SUMS = {2 => "1.13", 3 => "1.127", 4 => "1.1267", nil => "1.12673"}

  # Makes the table, with the scales as numbers: PostgreSQL and MySQL round to
  # the scale of the table.
  class TableMaker < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_scale_form_rows
    column id : Int64, primary: true
    column state : String?
    column fixed : Grant::Decimal128?, precision: 10, scale: 2
    column handed_down : BigDecimal?, precision: 20, scale: 3
    {% for form in FORMS %}
      column {{ form[:column].id }} : BigDecimal?, precision: 20, scale: {{ form[:row] || 10 }}
    {% end %}
  end

  abstract class Parent < Grant::Base
    DECIMAL_FORM_SCALE = 3
    FROM_PARENT        = 3

    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    column id : Int64, primary: true
    column handed_down : BigDecimal?, scale: DECIMAL_FORM_SCALE
  end

  class Row < Parent
    include Shared

    DECIMAL_FORM_SCALE =     2
    WIDE               = 3_i64

    alias Amount = BigDecimal

    enum State
      Open
      Closed
    end

    enum Places
      Four = 4
    end

    module Name
      SCALE = 3
    end

    def self.places : Int32
      2
    end

    def digits : Int32
      2
    end

    table decimal_scale_form_rows
    column fixed : Grant::Decimal128?, precision: 10, scale: 2, converter: ::Grant::Converters::Decimal128Column(10, 2)
    # `increment!` reads the types of all columns, and this one has its name
    # from the model.
    column state : State?, converter: Grant::Converters::Enum(DecimalScaleForms::Row::State, String)
    {% for form in FORMS %}
      column {{ form[:column].id }} : {{ form[:type].id }}?, scale: {{ form[:scale].id }}
    {% end %}

    LATER = 4
  end

  def self.sum(places : Int32?) : BigDecimal
    BigDecimal.new(SUMS[places])
  end

  # Adds AMOUNT to 1 in both ways and compares the record and the row.
  def self.check(column : String, record places : Int32, row row_places : Int32?) : Nil
    amount = BigDecimal.new(AMOUNT)
    id = TableMaker.create!(state: "Open").id!
    TableMaker.where(id: id).update_all("#{column} = 1")

    row = Row.find!(id)
    row.increment!(column, amount)
    row.read_attribute(column).should eq(sum(places))
    TableMaker.find!(id).read_attribute(column).should eq(sum(row_places))

    TableMaker.where(id: id).update_all("#{column} = 1")
    Row.update_counters(id, {column => amount})
    TableMaker.find!(id).read_attribute(column).should eq(sum(row_places))
    Row.find!(id).state.should eq(Row::State::Open)
  end
end

describe "The scale of a BigDecimal column" do
  before_all do
    TestConnection.ensure_registered
    DecimalScaleForms::TableMaker.migrator.drop_and_create
  end
  after_all { DecimalScaleForms::TableMaker.migrator.drop }

  DecimalScaleForms::FORMS.each do |form|
    it "compiles and adds with #{form[:row] || "no"} places for `#{form[:type]}, scale: #{form[:scale]}`" do
      DecimalScaleForms::Row.__decimal_scale(form[:column]).should eq(form[:row])
      DecimalScaleForms.check(form[:column], record: form[:record], row: form[:row])
    end
  end

  it "keeps the scale of the parent model for a column declared there" do
    DecimalScaleForms::Row.__decimal_scale("handed_down").should eq(3)
    DecimalScaleForms.check("handed_down", record: 3, row: 3)
  end

  it "knows Grant's own converter of an exact column by its full name" do
    DecimalScaleForms::Row.__decimal_declaration("fixed").should eq(DecimalScaleForms::TableMaker.__decimal_declaration("fixed"))
    DecimalScaleForms::Row.__decimal_declaration("fixed").kind.fixed?.should be_true
  end
end
