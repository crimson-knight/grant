require "../../spec_helper"
require "../../support/crystal_compiler"
require "../../support/test_connection"

# The same name stands here, in the parent model and in the model, each time
# with its own number, so a sum shows which of them the column was given.
DECIMAL_FORM_SCALE  = 4
DECIMAL_FORM_SCALES = {"two" => 2}

def decimal_form_places : Int32
  2
end

def decimal_form_digits : Int32
  3
end

module DecimalScaleForms
  AROUND = 3

  module Shared
    FROM_MODULE = 3

    def self.places : Int32
      3
    end
  end

  # Settings of the app, asked in several ways.
  module Settings
    record Holder, places : Int32

    def self.scale_for(name : String) : Int32
      name == "price" ? 2 : 3
    end

    def self.scale(*, kind : Symbol) : Int32
      kind == :price ? 2 : 3
    end

    def self.same(places : Int32) : Int32
      places
    end
  end

  # Ways to write `scale:` that 0.32.6 compiles: the scale, the places that the
  # sum keeps, and whether it asks the record. The row takes the same places in
  # each case. Only a scale that asks the record is refused by `update_counters`.
  FORMS = [
    {"2", 2, false},
    {"2_i64", 2, false},
    {"DECIMAL_FORM_SCALE", 2, false},
    {"WIDE", 3, false},
    {"LATER", 4, false},
    {"::DECIMAL_FORM_SCALE", 4, false},
    {"FROM_PARENT", 3, false},
    {"FROM_MODULE", 3, false},
    {"AROUND", 3, false},
    {"Name::SCALE", 3, false},
    {"Places::Four.value", 4, false},
    {"DECIMAL_FORM_SCALE + 1", 3, false},
    {"Name::SCALE.clamp(0, 2)", 2, false},
    {"Shared.places", 3, false},
    {"Row.places", 2, false},
    {"self.class.places + 1", 3, false},
    {"DECIMAL_FORM_SCALE, precision: FROM_PARENT", 2, false},
    {"FROM_PARENT, converter: ::Grant::Converters::Decimal", 3, false},
    {"FROM_PARENT, converter: DecimalScaleForms::StoredAsText", 3, false},
    # Text that looks like the record and is not.
    {"DECIMAL_FORM_SCALES[\"two\"]", 2, false},
    {"MINE[\"two\"]", 2, false},
    {"MINE[\"@digits\"]", 3, false},
    {"Settings.scale_for(\"price\")", 2, false},
    {"Settings.scale(kind: :price)", 2, false},
    {"@@places", 3, false},
    {"LIST.first", 1, false},
    {"LIST.find! { |n| n > 1 }", 2, false},
    {"LIST.find!(&.>(1))", 2, false},
    {"LIST.first.try { |digits| digits + 1 }", 2, false},
    {"Settings.same(Settings.same(LIST.last))", 3, false},
    {"[1].map(&->Settings.same(Int32)).first", 1, false},
    # The model has a class method of the same name, which a record does not call.
    {"decimal_form_places", 2, false},
    {"::decimal_form_places", 2, false},
    {"Settings.same(decimal_form_places)", 2, false},
    # A method of the model stands in front of the one at the top level.
    {"decimal_form_digits", 2, true},
    {"::decimal_form_digits", 3, false},
    # The record that looks like something else.
    {"(two = 2; two += 1; two)", 3, false},
    {"(2 unless WIDE < 2).not_nil!", 2, false},
    {"places", 4, true},
    {"itself.digits", 2, true},
    {"Settings.same(Settings.same(digits))", 2, true},
  ]

  # One way to write each part of `Grant::Bulk::DecimalScale::PARTS`. In a part
  # that holds an expression, only that part asks the record.
  PARTS = [
    {"NumberLiteral", "3", 3, false},
    {"StringLiteral", "\"3\".to_i", 3, false},
    {"CharLiteral", "'3'.to_i", 3, false},
    {"SymbolLiteral", "Settings.scale(kind: :other)", 3, false},
    {"BoolLiteral", "(true ? 3 : 2)", 3, false},
    {"NilLiteral", "(nil || 3)", 3, false},
    {"Nop", "((if WIDE > 2; 3; end) || 2)", 3, false},
    {"Path", "::DecimalScaleForms::AROUND", 3, false},
    {"Generic", "Array(Int32).new(3, 0).size", 3, false},
    {"SizeOf", "(sizeof(Int32) - 1)", 3, false},
    {"ClassVar", "(@@places + 1)", 4, false},
    {"RegexLiteral.source", "(\"2\" =~ /\#{digits}/ ? 2 : 3)", 2, true},
    {"StringInterpolation.expressions", "\"\#{digits}\".to_i", 2, true},
    {"ArrayLiteral.elements", "[digits].first", 2, true},
    {"TupleLiteral.elements", "{digits}.first", 2, true},
    {"NamedTupleLiteral.values", "{two: digits}[:two]", 2, true},
    {"HashLiteral.keys", "{digits => 1}.first_key", 2, true},
    {"HashLiteral.values", "{1 => digits}[1]", 2, true},
    {"RangeLiteral.begin", "(digits..4).begin", 2, true},
    {"RangeLiteral.end", "(1..digits).end", 2, true},
    {"InstanceVar.record", "(@id.nil? ? 2 : 2)", 2, true},
    {"ReadInstanceVar.obj", "Settings::Holder.new(digits).@places", 2, true},
    {"Var.self", "self.digits", 2, true},
    {"Call.name", "digits", 2, true},
    {"Call.receiver", "digits.abs", 2, true},
    {"Call.args", "Settings.same(digits)", 2, true},
    {"Call.named_args", "Settings.same(places: digits)", 2, true},
    {"NamedArgument.value", "Settings.same(places: digits.abs)", 2, true},
    {"Call.block", "LIST.map { digits }.first", 2, true},
    {"Block.body", "LIST.map { |n| n + digits }.first", 3, true},
    {"Call.block_arg", "LIST.map(&add_one).first", 2, true},
    {"ProcLiteral.body", "->{ digits }.call", 2, true},
    {"ProcPointer.name", "[1].map(&->twice(Int32)).first", 2, true},
    {"ProcPointer.obj", "[1].map(&->self.twice(Int32)).first", 2, true},
    {"Next.exp", "[1].map { next digits }.first", 2, true},
    {"Break.exp", "([1].each { break digits } || 3)", 2, true},
    {"Splat.exp", "Settings.same(*{digits})", 2, true},
    {"DoubleSplat.exp", "Settings.same(**{places: digits})", 2, true},
    {"Expressions.expressions", "(WIDE; digits)", 2, true},
    {"Assign.target", "(@scratch = 2)", 2, true},
    {"Assign.value", "(two = digits)", 2, true},
    {"If.cond", "(digits > 1 ? 2 : 3)", 2, true},
    {"If.then", "(WIDE > 2 ? digits : 3)", 2, true},
    {"If.else", "(WIDE < 2 ? 3 : digits)", 2, true},
    {"While.cond", "(while digits < 2; end; 2)", 2, true},
    {"While.body", "(while WIDE < 2; digits; end; 2)", 2, true},
    {"Case.cond", "(case digits when 2 then 2 else 3 end)", 2, true},
    {"Case.whens", "(case 2 when digits then 2 else 3 end)", 2, true},
    {"Case.else", "(case 2 when 3 then 3 else digits end)", 2, true},
    {"When.conds", "(case 2 when 3, digits then 2 else 3 end)", 2, true},
    {"When.body", "(case 2 when 2 then digits else 3 end)", 2, true},
    {"And.left", "((digits > 1 && WIDE > 2) ? 2 : 3)", 2, true},
    {"And.right", "((WIDE > 2 && digits > 1) ? 2 : 3)", 2, true},
    {"Or.left", "((digits > 1 || WIDE < 2) ? 2 : 3)", 2, true},
    {"Or.right", "((WIDE < 2 || digits > 1) ? 2 : 3)", 2, true},
    {"Not.exp", "(!(digits > 1) ? 3 : 2)", 2, true},
    {"IsA.receiver", "(digits.is_a?(Int32) ? 2 : 3)", 2, true},
    {"RespondsTo.receiver", "(digits.responds_to?(:abs) ? 2 : 3)", 2, true},
    {"Cast.obj", "digits.as(Int32)", 2, true},
    {"NilableCast.obj", "(digits.as?(Int32) || 3)", 2, true},
    {"ExceptionHandler.body", "(begin; digits; rescue; 3; end)", 2, true},
    {"ExceptionHandler.rescues", "(begin; \"x\".to_i; rescue; digits; end)", 2, true},
    {"ExceptionHandler.else", "(begin; 1; rescue; 3; else; digits; end)", 2, true},
    {"ExceptionHandler.ensure", "(begin; 2; ensure; digits; end)", 2, true},
    {"Rescue.body", "(begin; \"x\".to_i; rescue ArgumentError; digits; end)", 2, true},
  ]

  alias StoredAsText = Grant::Converters::Decimal

  AMOUNT = "0.12673"
  # 1 + AMOUNT and 1 - AMOUNT with this many places.
  SUMS        = {1 => "1.1", 2 => "1.13", 3 => "1.127", 4 => "1.1267"}
  DIFFERENCES = {1 => "0.9", 2 => "0.87", 3 => "0.873", 4 => "0.8733"}

  # Makes the table. Its columns hold more places than any scale here, so what
  # a row keeps is Grant's doing and not the table's.
  class TableMaker < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_scale_form_rows
    column id : Int64, primary: true
    column state : String?
    column fixed : Grant::Decimal128?, precision: 10, scale: 2
    column handed_down : BigDecimal?, precision: 20, scale: 10
    column amount_of_the_model : BigDecimal?, precision: 20, scale: 10
    column by_state : BigDecimal?, precision: 20, scale: 10
    column by_class : BigDecimal?, precision: 20, scale: 10
    {% for form, index in FORMS %}
      column form_{{ index }} : BigDecimal?, precision: 20, scale: 10
    {% end %}
    {% for form, index in PARTS %}
      column part_{{ index }} : BigDecimal?, precision: 20, scale: 10
    {% end %}
  end

  abstract class Parent < Grant::Base
    DECIMAL_FORM_SCALE = 3
    FROM_PARENT        = 3

    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    column id : Int64, primary: true
    table decimal_scale_form_rows
    column handed_down : BigDecimal?, scale: DECIMAL_FORM_SCALE
    column by_class : BigDecimal?, scale: self.class.places

    def self.places : Int32
      4
    end
  end

  # No model inherits from it.
  abstract class Heirless < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table decimal_scale_form_rows
    column id : Int64, primary: true
    column handed_down : BigDecimal?, scale: 3
  end

  class Row < Parent
    include Shared

    DECIMAL_FORM_SCALE =     2
    WIDE               = 3_i64
    MINE               = {"two" => 2, "@digits" => 3}
    LIST               = [1, 2, 3]

    @@places = 3

    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    @scratch : Int32 = 0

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

    def self.decimal_form_places : Int32
      4
    end

    def places : Int32
      4
    end

    def digits : Int32
      2
    end

    def decimal_form_digits : Int32
      2
    end

    def twice(number : Int32) : Int32
      number * 2
    end

    def add_one : Proc(Int32, Int32)
      ->(n : Int32) { n + 1 }
    end

    table decimal_scale_form_rows
    column fixed : Grant::Decimal128?, precision: 10, scale: 2, converter: ::Grant::Converters::Decimal128Column(10, 2)
    # `increment!` reads the types of all columns, and this one has its name
    # from the model.
    column state : State?, converter: Grant::Converters::Enum(DecimalScaleForms::Row::State, String)
    column amount_of_the_model : Amount?, scale: DECIMAL_FORM_SCALE
    column by_state : BigDecimal?, scale: (@state.try(&.closed?) ? 3 : 1)
    {% for form, index in FORMS %}
      column form_{{ index }} : BigDecimal?, scale: {{ form[0].id }}
    {% end %}
    {% for form, index in PARTS %}
      column part_{{ index }} : BigDecimal?, scale: {{ form[1].id }}
    {% end %}

    LATER = 4
  end

  class CoarseRow < Row
    table decimal_scale_form_rows

    def self.places : Int32
      1
    end
  end

  class FineRow < Row
    table decimal_scale_form_rows

    def self.places : Int32
      3
    end
  end

  # A row whose *column* holds 1.
  def self.start(column : String) : Int64
    id = TableMaker.create!(state: "Open").id!
    TableMaker.where(id: id).update_all("#{column} = 1")
    id
  end

  # What the record and the row hold after AMOUNT was added to 1, and what they
  # hold after it was taken away from 1.
  def self.with_a_record(model : M.class, column : String) : Array(BigDecimal) forall M
    amount = BigDecimal.new(AMOUNT)
    {amount, -amount}.flat_map do |by|
      row = model.find!(start(column))
      by > 0 ? row.increment!(column, by) : row.decrement!(column, -by)
      [row, TableMaker.find!(row.id!)].map(&.read_attribute(column).as(BigDecimal))
    end.to_a
  end

  # What `with_a_record` answers for a scale of *places*.
  def self.rounded_to(places : Int32) : Array(BigDecimal)
    [SUMS[places], SUMS[places], DIFFERENCES[places], DIFFERENCES[places]].map { |text| BigDecimal.new(text) }
  end

  # What the row holds after AMOUNT was added to 1 without a record, and the
  # error, if there was one, with "..." for the text of the scale.
  def self.without_a_record(model : M.class, column : String) : {BigDecimal, String?} forall M
    id = start(column)
    begin
      model.update_counters(id, {column => BigDecimal.new(AMOUNT)})
    rescue refused : ArgumentError
      error = refused.message.to_s.sub(/\(`scale: .*`\)/, "(...)")
    end
    raise "the state of the row has changed" unless model.find!(id).state.try(&.open?)
    {TableMaker.find!(id).read_attribute(column).as(BigDecimal), error}
  end

  # What `without_a_record` answers for a scale of *places*, or for one that asks the record.
  def self.rounded_or_refused(column : String, places : Int32, asks : Bool = false) : {BigDecimal, String?}
    return {BigDecimal.new(SUMS[places]), nil} unless asks
    {BigDecimal.new(1), "The scale of #{column} asks the record (...), so DecimalScaleForms::Row cannot round it for a row alone. Call increment! or decrement! on the record"}
  end

  ROOT = File.expand_path("../../..", __DIR__)

  # What the compiler says about `update_counters` with a scale of *form*.
  def self.compiler_answer(form : String) : String
    source = File.tempfile("decimal_scale_forms", ".cr", dir: ROOT) do |file|
      file.puts <<-CRYSTAL
        require "./src/grant/big_decimal"
        require "./src/grant"
        require "./src/adapter/sqlite"

        class Item < Grant::Base
          macro places_by_macro
            2
          end

          connection sqlite
          table items
          column id : Int64, primary: true
          column price : BigDecimal?, scale: #{form}
        end

        Item.update_counters(1_i64, {"price" => 1})
        CRYSTAL
    end
    errors = IO::Memory.new
    status = Process.run(spec_crystal_compiler, ["build", "--no-codegen", "--no-color", source.path], error: errors, chdir: ROOT)
    status.success? ? "compiles" : errors.to_s
  ensure
    source.try(&.delete)
  end
end

describe "The scale of a BigDecimal column" do
  before_all do
    TestConnection.ensure_registered
    DecimalScaleForms::TableMaker.migrator.drop_and_create
  end
  after_all { DecimalScaleForms::TableMaker.migrator.drop }

  DecimalScaleForms::FORMS.each_with_index do |(scale, places, asks), index|
    it "adds with #{places} places for `scale: #{scale}`#{", which asks the record" if asks}" do
      DecimalScaleForms.with_a_record(DecimalScaleForms::Row, "form_#{index}").should eq(DecimalScaleForms.rounded_to(places))
      DecimalScaleForms.without_a_record(DecimalScaleForms::Row, "form_#{index}").should eq(DecimalScaleForms.rounded_or_refused("form_#{index}", places, asks))
    end
  end

  DecimalScaleForms::PARTS.each_with_index do |(part, scale, places, asks), index|
    it "judges #{part} in `scale: #{scale}`" do
      DecimalScaleForms.with_a_record(DecimalScaleForms::Row, "part_#{index}").should eq(DecimalScaleForms.rounded_to(places))
      DecimalScaleForms.without_a_record(DecimalScaleForms::Row, "part_#{index}").should eq(DecimalScaleForms.rounded_or_refused("part_#{index}", places, asks))
    end
  end

  it "has a form for every part that Grant judges" do
    parts = Grant::Bulk::DecimalScale::PARTS.flat_map { |kind, names| names.empty? ? [kind] : names.map { |name| "#{kind}.#{name}" } }
    DecimalScaleForms::PARTS.map(&.first).sort!.should eq(parts.sort)
  end

  it "asks each model for `self.class.places`, not the one that declares the column" do
    column = "form_#{DecimalScaleForms::FORMS.index! { |form| form[0] == "self.class.places + 1" }}"
    DecimalScaleForms.with_a_record(DecimalScaleForms::CoarseRow, column).should eq(DecimalScaleForms.rounded_to(2))
    DecimalScaleForms.with_a_record(DecimalScaleForms::Row, column).should eq(DecimalScaleForms.rounded_to(3))
    DecimalScaleForms.with_a_record(DecimalScaleForms::FineRow, column).should eq(DecimalScaleForms.rounded_to(4))
    # Each model alone, and as one of several that the program chooses from.
    DecimalScaleForms.without_a_record(DecimalScaleForms::CoarseRow, column).should eq(DecimalScaleForms.rounded_or_refused(column, 2))
    DecimalScaleForms.without_a_record(DecimalScaleForms::FineRow, column).should eq(DecimalScaleForms.rounded_or_refused(column, 4))
    {DecimalScaleForms::CoarseRow => 2, DecimalScaleForms::Row => 3, DecimalScaleForms::FineRow => 4}.each do |model, places|
      DecimalScaleForms.without_a_record(model, column).should eq(DecimalScaleForms.rounded_or_refused(column, places))
    end
  end

  it "asks the record that is counted, not another one" do
    amount = BigDecimal.new(DecimalScaleForms::AMOUNT)
    {"Open" => "1.1", "Closed" => "1.127"}.each do |state, sum|
      id = DecimalScaleForms.start("by_state")
      DecimalScaleForms::TableMaker.where(id: id).update_all("state = '#{state}'")
      row = DecimalScaleForms::Row.find!(id)
      row.increment!(:by_state, amount)
      row.by_state.should eq(BigDecimal.new(sum))
      DecimalScaleForms::TableMaker.find!(id).by_state.should eq(BigDecimal.new(sum))
    end
  end

  it "rounds a row for an abstract model, unless its models can give other scales" do
    amount = BigDecimal.new(DecimalScaleForms::AMOUNT)
    id = DecimalScaleForms.start("handed_down")
    DecimalScaleForms::Parent.update_counters(id, {"handed_down" => amount})
    DecimalScaleForms::TableMaker.find!(id).handed_down.should eq(BigDecimal.new(DecimalScaleForms::SUMS[3]))

    DecimalScaleForms.with_a_record(DecimalScaleForms::Row, "by_class").should eq(DecimalScaleForms.rounded_to(2))
    DecimalScaleForms.without_a_record(DecimalScaleForms::Row, "by_class").should eq(DecimalScaleForms.rounded_or_refused("by_class", 2))
    expect_raises(ArgumentError, "The scale of by_class (`scale: self.class.places`) is not known for the abstract DecimalScaleForms::Parent. Call it on a model that inherits from it") do
      DecimalScaleForms::Parent.update_counters(id, {"by_class" => amount})
    end
    expect_raises(ArgumentError, "is not known for the abstract DecimalScaleForms::Heirless.") do
      DecimalScaleForms::Heirless.update_counters(id, {"handed_down" => amount})
    end
    DecimalScaleForms::TableMaker.find!(id).handed_down.should eq(BigDecimal.new(DecimalScaleForms::SUMS[3]))
  end

  it "keeps the scale of the parent model for a column declared there" do
    DecimalScaleForms.with_a_record(DecimalScaleForms::Row, "handed_down").should eq(DecimalScaleForms.rounded_to(3))
    DecimalScaleForms.without_a_record(DecimalScaleForms::Row, "handed_down").should eq(DecimalScaleForms.rounded_or_refused("handed_down", 3))
  end

  it "compiles and adds for a column whose type has its name from the model" do
    DecimalScaleForms.with_a_record(DecimalScaleForms::Row, "amount_of_the_model").should eq(DecimalScaleForms.rounded_to(2))
    DecimalScaleForms.without_a_record(DecimalScaleForms::Row, "amount_of_the_model").should eq(DecimalScaleForms.rounded_or_refused("amount_of_the_model", 2))
  end

  it "knows Grant's own converter of an exact column by its full name" do
    DecimalScaleForms::Row.__decimal_declaration("fixed").should eq(DecimalScaleForms::TableMaker.__decimal_declaration("fixed"))
    DecimalScaleForms::Row.__decimal_declaration("fixed").kind.fixed?.should be_true
  end

  it "stops the build for a scale that Grant cannot judge" do
    {
      "(alignof(Int32) - 2)" => "it holds `alignof(Int32)` (AlignOf)",
      "places_by_macro"      => "it finds no method `places_by_macro`",
    }.each do |form, reason|
      answer = DecimalScaleForms.compiler_answer(form)
      answer.should contain("Grant cannot tell whether `scale: ")
      answer.should contain("of Item#price asks the record: #{reason}. Give the scale as a number, a constant or a class method")
    end
    DecimalScaleForms.compiler_answer("[2].first").should eq("compiles")
  end
end
