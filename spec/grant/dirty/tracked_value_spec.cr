require "json"
require "../../spec_helper"

# The value that change tracking keeps, for every kind of column.
#
# The rules, in the words an app can rely on:
RULE_STORED_FORM = "change tracking answers with the value as it is stored"
RULE_NO_ERROR    = "a write that reached the database raises no error afterward"
RULE_CLEAN       = "after a direct write the record has no change left to save"

enum TrackedMood
  Calm
  Loud
end

{% begin %}
  class TrackedRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table tracked_rows

    column id : Int64, primary: true
    column tiny : Int8?
    column small : Int16?
    column limited : Int32?, limit: 2
    column whole : Int32?
    column large : Int64?
    column ratio : Float64?
    column price : BigDecimal?, precision: 15, scale: 2
    column exact : Grant::Decimal128?, precision: 20, scale: 2
    column mood : TrackedMood?, column_type: "TEXT", converter: Grant::Converters::Enum(TrackedMood, String)
    column ref : UUID?, column_type: "TEXT", converter: Grant::Converters::Uuid(String)
    column doc : JSON::Any?
    column label : String?
  end
{% end %}

# A small key has no converter, and change tracking has no place for its type.
{% begin %}
  class TrackedSmallKeyRow < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table tracked_small_key_rows

    column id : Int16, primary: true, auto: false
    column label : String?
  end
{% end %}

private FIRST_REF  = "00000000-0000-4000-8000-000000000001"
private SECOND_REF = "00000000-0000-4000-8000-000000000002"

private def tracked(value) : String
  "#{value.class} #{value.inspect}"
end

# What *value* is and says, or the error that the block raises.
private def answer(& : -> _) : String
  tracked(yield)
rescue error
  "#{error.class}: #{error.message}"
end

private def stored_row : TrackedRow
  row = TrackedRow.create!(
    tiny: 5_i8, small: 5_i16, limited: 5, whole: 5, large: 5_i64, ratio: 5.0,
    price: BigDecimal.new("5"), exact: Grant::Decimal128.new(5), mood: TrackedMood::Loud,
    ref: UUID.new(FIRST_REF), doc: JSON.parse(%({"a":1})), label: "five"
  )
  TrackedRow.find!(row.id!)
end

private def exact_form(number : Int32) : Grant::StoredDecimal
  Grant::StoredDecimal.new(Grant::Decimal128.parse("#{number}.00"), false)
end

describe "The value that change tracking keeps" do
  before_all { TrackedRow.migrator.drop_and_create }

  it "keeps the rules for every kind of column and every call" do
    broken = [] of String
    cases = 0_u32
    # Each column, its second value, and both values as the setters store them.
    {% for fact in [
                     {"tiny", "6_i8", "5_i64", "6_i64"},
                     {"small", "6_i16", "5_i64", "6_i64"},
                     {"limited", "6", "5_i64", "6_i64"},
                     {"whole", "6", "5", "6"},
                     {"large", "6_i64", "5_i64", "6_i64"},
                     {"ratio", "6.0", "5.0", "6.0"},
                     {"price", "BigDecimal.new(\"6\")", "\"5.0\"", "\"6.0\""},
                     {"exact", "Grant::Decimal128.new(6)", "exact_form(5)", "exact_form(6)"},
                     {"mood", "TrackedMood::Calm", "\"Loud\"", "\"Calm\""},
                     {"ref", "UUID.new(SECOND_REF)", "FIRST_REF", "SECOND_REF"},
                     {"doc", "JSON.parse(%({\"a\":2}))", "%({\"a\":1})", "%({\"a\":2})"},
                     {"label", "\"six\"", "\"five\"", "\"six\""},
                   ] %}
      {% name = fact[0]; other = fact[1].id; first = fact[2].id; second = fact[3].id %}
      check = ->(rule : String, call : String, given : String, expected : String) do
        cases += 1
        broken << "#{rule}: #{call} of {{name.id}} gives #{given}, not #{expected}" unless given == expected
        nil
      end

      row = stored_row
      check.call(RULE_STORED_FORM, "attribute_in_database, unchanged,", answer { row.attribute_in_database({{name}}) }, tracked({{first}}))
      check.call(RULE_STORED_FORM, "attribute_previously_was, unchanged,", answer { row.attribute_previously_was({{name}}) }, tracked({{first}}))
      row.{{name.id}} = {{other}}
      check.call(RULE_STORED_FORM, "attribute_in_database, assigned,", answer { row.attribute_in_database({{name}}) }, tracked({{first}}))
      check.call(RULE_STORED_FORM, "changes, assigned,", answer { row.changes[{{name}}][1] }, tracked({{second}}))
      check.call(RULE_NO_ERROR, "clear_attribute_changes", answer { row.clear_attribute_changes([{{name}}]) }, tracked(nil))
      check.call(RULE_STORED_FORM, "attribute_in_database, cleared,", answer { row.attribute_in_database({{name}}) }, tracked({{second}}))
      check.call(RULE_CLEAN, "clear_attribute_changes", answer { row.changed? }, tracked(false))

      row = stored_row
      check.call(RULE_NO_ERROR, "attribute_will_change!", answer { row.attribute_will_change!({{name}}) }, tracked(nil))
      check.call(RULE_STORED_FORM, "changes, announced, before,", answer { row.changes[{{name}}][0] }, tracked({{first}}))
      check.call(RULE_STORED_FORM, "changes, announced, after,", answer { row.changes[{{name}}][1] }, tracked({{first}}))
      check.call(RULE_NO_ERROR, "a save of the announced change", answer { row.save }, tracked(true))
      check.call(RULE_CLEAN, "a save of the announced change", answer { row.changed? }, tracked(false))

      {% if %w(tiny small limited whole large ratio price).includes?(name) %}
        row = stored_row
        check.call(RULE_NO_ERROR, "increment!", answer { row.increment!({{name}}).{{name.id}} }, tracked({{other}}))
        check.call(RULE_STORED_FORM, "attribute_in_database, counted,", answer { row.attribute_in_database({{name}}) }, tracked({{second}}))
        check.call(RULE_CLEAN, "increment!", answer { row.changed? }, tracked(false))
        check.call(RULE_NO_ERROR, "the row after increment!", answer { TrackedRow.find!(row.id!).{{name.id}} == {{other}} }, tracked(true))
      {% end %}

      # `update_columns` takes the types of `Grant::Columns::Type`, which has no
      # enum and no JSON document.
      {% unless name == "mood" || name == "doc" %}
        row = stored_row
        check.call(RULE_NO_ERROR, "update_columns", answer { row.update_columns({{name.id}}: {{other}}) }, tracked(true))
        check.call(RULE_STORED_FORM, "attribute_in_database, updated,", answer { row.attribute_in_database({{name}}) }, tracked({{second}}))
        check.call(RULE_CLEAN, "update_columns", answer { row.changed? }, tracked(false))
        check.call(RULE_NO_ERROR, "the row after update_columns", answer { TrackedRow.find!(row.id!).{{name.id}} == {{other}} }, tracked(true))
      {% end %}
    {% end %}
    broken.should be_empty
    cases.should eq(212)
  end

  it "keeps an empty column as nil in every call" do
    row = TrackedRow.create!
    %w(tiny small limited price exact mood ref doc).each do |name|
      row.attribute_in_database(name).should be_nil
      row.attribute_will_change!(name)
      row.changes[name].should eq({nil, nil})
    end
    row.save.should be_true
    row.changed?.should be_false
  end

  it "keeps the text of a key whose type it has no place for" do
    TrackedSmallKeyRow.migrator.drop_and_create
    row = TrackedSmallKeyRow.new
    row.id = 5_i16
    row.label = "five"
    row.save.should be_true
    row.attribute_in_database("id").should eq("5")
    row.attribute_will_change!("id")
    row.changes["id"].should eq({"5", "5"})
    row.clear_attribute_changes(["id"])
    row.changed?.should be_false
  end

  # collar: none, it reads one value and changes nothing
  describe "#attribute_in_database" do
    it "answers with the stored text while the column is changed and after the save" do
      row = stored_row
      row.price = BigDecimal.new("6")
      row.attribute_in_database("price").should eq("5.0")
      row.save.should be_true
      row.attribute_in_database("price").should eq("6.0")
    end
  end

  # collar: none, it reads one value and changes nothing
  describe "#attribute_previously_was" do
    it "answers with the value before the last save, and with the current one before any save" do
      row = stored_row
      row.attribute_previously_was("price").should eq("5.0")
      row.price = BigDecimal.new("6")
      row.save.should be_true
      row.attribute_previously_was("price").should eq("5.0")
    end
  end

  # collar: none, a flag on a column has no bounds
  describe "#attribute_will_change!" do
    it "saves an edit made inside a JSON document" do
      row = stored_row
      row.attribute_will_change!("doc")
      row.doc.should_not be_nil
      row.doc.try { |doc| doc.as_h["a"] = JSON::Any.new(7_i64) }
      row.save.should be_true
      TrackedRow.find!(row.id!).doc.should eq(JSON.parse(%({"a":7})))
    end
  end

  # collar: none, forgetting a change has no bounds
  describe "#clear_attribute_changes" do
    it "forgets the named change, keeps the others and keeps the new value" do
      row = stored_row
      row.price = BigDecimal.new("6")
      row.tiny = 6_i8
      row.clear_attribute_changes(["price"])
      row.changes.keys.should eq(["tiny"])
      row.price.should eq(BigDecimal.new("6"))
    end
  end
end
