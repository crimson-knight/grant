require "../../spec_helper"

# MySQL permits 65 digits and 30 decimal places. Grant limits precision to
# 38 digits. All four backends must refuse both invalid inputs before SQL.
DECIMAL_KEY_DATABASES = {
  "sqlite" => {whole: "integer", default: "integer", widest: "text",
               fraction: Grant::RecordInvalid, overflow: Grant::RecordInvalid,
               old: "integer", duplicate: "table \"existing_decimal_keys\" already exists"},
  "pg" => {whole: "numeric(18,0)", default: "numeric(18,4)", widest: "numeric(38,30)",
           fraction: Grant::RecordInvalid, overflow: Grant::RecordInvalid,
           old: "numeric", duplicate: "relation \"existing_decimal_keys\" already exists"},
  "mysql" => {whole: "decimal(18,0)", default: "decimal(18,4)", widest: "decimal(38,30)",
              fraction: Grant::RecordInvalid, overflow: Grant::RecordInvalid,
              old: "decimal(10,0)", duplicate: "Table 'existing_decimal_keys' already exists"},
}

MIGRATED_DECIMAL_KEYS = [
  {model: "WholeKey", title: "scale zero", precision: 18, scale: 0,
   last: "999999999999999999", neighbor: "999999999999999998",
   fraction: "0.1", overflow: "1000000000000000000",
   kind: :whole},
  {model: "DefaultKey", title: "the default 18 digits and four decimal places", precision: 18, scale: 4,
   last: "99999999999999.9999", neighbor: "99999999999999.9998",
   fraction: "0.00001", overflow: "100000000000000",
   kind: :default},
  {model: "WidestKey", title: "Grant's 38 digits and MySQL's 30 decimal places", precision: 38, scale: 30,
   last: "99999999.999999999999999999999999999999", neighbor: "99999999.999999999999999999999999999998",
   fraction: "0.0000000000000000000000000000001", overflow: "100000000",
   kind: :widest},
]

{% for shape in MIGRATED_DECIMAL_KEYS %}
  class {{ shape[:model].id }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table migrated_{{ shape[:model].underscore.id }}
    {% if shape[:kind] == :default %}
      column code : Grant::Decimal128, primary: true, auto: false
    {% else %}
      column code : Grant::Decimal128, primary: true, auto: false, precision: {{ shape[:precision] }}, scale: {{ shape[:scale] }}
    {% end %}
    column label : String
  end
{% end %}

class ExistingDecimalKey < Grant::Base
  connects_to database: "decimal_key_startup"
  table existing_decimal_keys
  column code : Grant::Decimal128, primary: true, auto: false, precision: 38, scale: 30
  column label : String
end

# Read the live catalog each time so an old cache entry cannot mask a change.
private def key_column_type(adapter : Grant::Adapter::Base, table : String) : String
  adapter.catalog_columns(table).first.sql_type.downcase.delete(' ')
end

private def stored_key_rows(adapter : Grant::Adapter::Base, table : String) : Array(Tuple(String, String))
  text = CURRENT_ADAPTER == "mysql" ? "CHAR" : "TEXT"
  adapter.open do |db|
    db.query_all("SELECT CAST(code AS #{text}), label FROM #{table} ORDER BY label", as: {String, String})
  end
end

describe "a table created for a decimal primary key" do
  {% for shape in MIGRATED_DECIMAL_KEYS %}
    {% model = shape[:model].id; database = DECIMAL_KEY_DATABASES[env("CURRENT_ADAPTER") || "sqlite"] %}
    context "with {{ shape[:title].id }}" do
      before_each do
        {{ model }}.migrator.drop_and_create
        {{ model }}.create!(code: Grant::Decimal128.parse({{ shape[:neighbor] }}), label: "neighbor")
        {{ model }}.create!(code: Grant::Decimal128.parse({{ shape[:last] }}), label: "last")
      end

      after_each { {{ model }}.migrator.drop }

      it "keeps the last two keys distinct through lookup, update and deletion" do
        expected = {{ database[shape[:kind]] }}
        key_column_type({{ model }}.adapter, {{ model }}.table_name).should eq(expected)
        {{ model }}.find_by!(label: "last").code.to_s.should eq({{ shape[:last] }})
        {{ model }}.find_by!(label: "neighbor").code.to_s.should eq({{ shape[:neighbor] }})
        last = {{ model }}.find!({{ shape[:last] }})
        last.label.should eq("last")
        last.update!(label: "changed")
        {{ model }}.find!({{ shape[:last] }}).label.should eq("changed")
        {{ model }}.find!({{ shape[:neighbor] }}).label.should eq("neighbor")
        last.delete
        {{ model }}.find({{ shape[:last] }}).should be_nil
        {{ model }}.all.to_a.map { |row| {row.code.to_s, row.label} }.should eq([{ {{ shape[:neighbor] }}, "neighbor" }])
      end

      {% for fault in [:fraction, :overflow] %}
        {% value = shape[fault] %}
        {% if fault == :fraction %}
          {% reason = "has scale #{shape[:scale]}, and #{value.id} has more fractional digits; round it first (Grant never rounds)" %}
        {% else %}
          {% places = shape[:precision] - shape[:scale] %}
          {% reason = "has precision #{shape[:precision]} and scale #{shape[:scale]} (#{places} digits before the point), and #{value.id} does not fit" %}
        {% end %}
        it "refuses one extra {{ fault == :fraction ? "decimal place".id : "integer digit".id }} and leaves both rows intact" do
          before = stored_key_rows({{ model }}.adapter, {{ model }}.table_name)
          message = "Validation failed: Code {{ model }}#code {{ reason.id }}"
          error = expect_raises({{ database[fault] }}, message) do
            {{ model }}.create!(code: Grant::Decimal128.parse({{ value }}), label: "outside")
          end
          error.message.should eq(message)
          stored_key_rows({{ model }}.adapter, {{ model }}.table_name).should eq(before)
        end
      {% end %}
    end
  {% end %}
end

describe "an existing decimal primary key" do
  it "keeps the original column and row at connection startup and on repeated create" do
    setup = WholeKey.adapter
    table = "existing_decimal_keys"
    database = DECIMAL_KEY_DATABASES[CURRENT_ADAPTER]
    original = database[:old]
    setup.open do |db|
      db.exec "CREATE TABLE #{table} (code #{original} PRIMARY KEY, label VARCHAR(20))"
      db.exec "INSERT INTO #{table} VALUES (21, 'old')"
    end
    key_column_type(setup, table).should eq(original)
    stored_key_rows(setup, table).should eq([{"21", "old"}])
    ExistingDecimalKey.establish_connection(url: ADAPTER_URL, adapter: setup.class)
    begin
      adapter = ExistingDecimalKey.adapter
      key_column_type(adapter, table).should eq(original)
      stored_key_rows(adapter, table).should eq([{"21", "old"}])
      ExistingDecimalKey.migrator.create(if_not_exists: true)
      key_column_type(adapter, table).should eq(original)
      stored_key_rows(adapter, table).should eq([{"21", "old"}])
      expect_raises(Grant::StatementInvalid, database[:duplicate]) { ExistingDecimalKey.migrator.create }
      key_column_type(adapter, table).should eq(original)
      stored_key_rows(adapter, table).should eq([{"21", "old"}])
    ensure
      ExistingDecimalKey.remove_connection.should be_true
    end
  ensure
    WholeKey.adapter.open { |db| db.exec "DROP TABLE IF EXISTS existing_decimal_keys" }
  end
end
