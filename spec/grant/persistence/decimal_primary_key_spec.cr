require "../../spec_helper"
require "../../../src/grant/composite_primary_key"

# Every call that names a row by a decimal primary key, on rows whose keys have
# the same digits at another place: 0.20 and 20.00 at scale 2. SQLite stores a
# key of up to 18 digits as a whole number, so 20.00 is 2000 there, and a call
# that hands over the bare amount would reach 0.20.
DECIMAL_KEY_CASES = [[12, 0, "2 15 20 150"], [12, 4, "0.0020 1.5000 20.0000 15000.0000"], [18, 2, "0.20 1.50 20.00 150.00"], [19, 2, "0.20 1.50 20.00 150.00"], [38, 2, "0.20 1.50 20.00 150.00"]]

{% begin %}
  {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}
  {% for shape in DECIMAL_KEY_CASES %}
    {% precision = shape[0]; scale = shape[1]; tag = "#{precision}s#{scale}".id %}
    class KeyOwner{{ tag }} < Grant::Base
      connection {{ adapter }}
      table key_owners_{{ tag }}
      column code : Grant::Decimal128, primary: true, precision: {{ precision }}, scale: {{ scale }}, auto: false
      column label : String?
      column hits : Int32 = 0
      column updated_at : Time?
      validates_uniqueness_of :label
      has_many :key_notes, class_name: KeyNote{{ tag }}, foreign_key: :owner_code, primary_key: :code, dependent: :destroy
      has_many :key_tags, class_name: KeyTag{{ tag }}, foreign_key: :owner_code, primary_key: :code, dependent: :nullify
      has_many :key_ends, class_name: KeyEnd{{ tag }}, through: :key_notes
      has_many :end_notes, class_name: KeyNote{{ tag }}, through: :key_ends, source: :notes
      has_one :first_end, class_name: KeyEnd{{ tag }}, through: :key_notes_{{ tag }}, source: :key_end, foreign_key: :owner_code, primary_key: :code
    end

    class KeyNote{{ tag }} < Grant::Base
      connection {{ adapter }}
      table key_notes_{{ tag }}
      column id : Int64, primary: true, auto: false
      column owner_code : Grant::Decimal128?, precision: {{ precision }}, scale: {{ scale }}
      belongs_to :key_owner, class_name: KeyOwner{{ tag }}, foreign_key: :owner_code, primary_key: :code, optional: true
      column key_end_id : Int64?
      belongs_to :key_end, class_name: KeyEnd{{ tag }}, foreign_key: :key_end_id
    end

    class KeyTag{{ tag }} < Grant::Base
      connection {{ adapter }}
      table key_tags_{{ tag }}
      column id : Int64, primary: true, auto: false
      column owner_code : Grant::Decimal128?, precision: {{ precision }}, scale: {{ scale }}
    end

    class KeyEnd{{ tag }} < Grant::Base
      connection {{ adapter }}
      table key_ends_{{ tag }}
      column id : Int64, primary: true, auto: false
      column label : String?
      has_many :notes, class_name: KeyNote{{ tag }}, foreign_key: :key_end_id
    end
  {% end %}

  class KeyEntry < Grant::Base
    include Grant::STI
    connection {{ adapter }}
    table key_entries
    column code : Grant::Decimal128, primary: true, precision: 18, scale: 2, auto: false
    column type : String
  end

  class ChangedKeyEntry < KeyEntry
  end

  class KeyPointer < Grant::Base
    connection {{ adapter }}
    table key_pointers
    column id : Int64, primary: true
    belongs_to :subject, polymorphic: true, foreign_key: subject_id : String?, optional: true
  end

  class KeyPair < Grant::Base
    include Grant::CompositePrimaryKey

    connection {{ adapter }}
    table key_pairs
    column price : Grant::Decimal128, primary: true, precision: 12, scale: 2, auto: false
    column place : Int64, primary: true, auto: false
    column label : String?
    composite_primary_key price, place
  end
{% end %}

private macro key_rows(owner)
  {{ owner }}.all.to_a.map { |row| "#{row.code}=#{row.label}/#{row.hits}" }.sort!
end

private macro prepare_keys(tag, codes)
  KeyOwner{{ tag.id }}.clear
  KeyNote{{ tag.id }}.clear
  KeyTag{{ tag.id }}.clear
  KeyEnd{{ tag.id }}.clear
  [{{ codes.splat }}].each_with_index do |code, index|
    id = index.to_i64 + 1
    amount = Grant::Decimal128.parse(code)
    KeyOwner{{ tag.id }}.create!(code: amount, label: code)
    KeyEnd{{ tag.id }}.create!(id: id, label: code)
    KeyNote{{ tag.id }}.create!(id: id, owner_code: amount, key_end_id: id)
    KeyTag{{ tag.id }}.create!(id: id, owner_code: amount)
  end
end

# What SQLite holds in the key column: a whole number up to 18 digits.
private def physical_keys(adapter : Grant::Adapter::Base, table : String) : Array(String)
  adapter.open(&.query_all("SELECT CAST(code AS TEXT) FROM #{table}", as: String)).sort!
end

describe "a decimal primary key on #{CURRENT_ADAPTER}" do
  describe "#create_sql" do
    it "uses the declared precision and scale in every primary key type" do
      list_of_mismatches = [] of String
      {% for shape in DECIMAL_KEY_CASES %}
        {% owner = "KeyOwner#{shape[0]}s#{shape[1]}".id %}
        expected = case CURRENT_ADAPTER
                   when "pg"    then "NUMERIC({{ shape[0] }}, {{ shape[1] }})"
                   when "mysql" then "DECIMAL({{ shape[0] }}, {{ shape[1] }})"
                   else              {{ shape[0] <= 18 ? "INTEGER" : "TEXT" }}
                   end
        column = {{ owner }}.quote("code")
        sql = {{ owner }}.migrator.create_sql
        list_of_mismatches << sql unless sql.includes?("#{column} #{expected} PRIMARY KEY")
      {% end %}
      list_of_mismatches.should be_empty
    end

    context "at the boundary of integer storage" do
      it "stores the last cent of an 18-digit key exactly" do
        KeyOwner18s2.migrator.drop_and_create
        key = Grant::Decimal128.parse("9999999999999999.99")
        KeyOwner18s2.create!(code: key, label: "last")
        KeyOwner18s2.find_by!(label: "last").code.should eq(key)
      ensure
        KeyOwner18s2.migrator.drop
      end
    end

    context "just past the boundary of integer storage" do
      it "keeps the first 19-digit key out of the narrower column" do
        KeyOwner19s2.migrator.drop_and_create
        key = Grant::Decimal128.parse("10000000000000000.00")
        KeyOwner19s2.create!(code: key, label: "first")
        KeyOwner19s2.find_by!(label: "first").code.should eq(key)
        rejected = KeyOwner18s2.new(code: key)
        rejected.valid?.should be_false
        rejected.errors.map(&.message).should contain("KeyOwner18s2#code has precision 18 and scale 2 (16 digits before the point), and 10000000000000000.00 does not fit")
      ensure
        KeyOwner19s2.migrator.drop
      end
    end
  end

  {% for shape in DECIMAL_KEY_CASES %}
    {% tag = "#{shape[0]}s#{shape[1]}".id; owner = "KeyOwner#{tag}".id; note = "KeyNote#{tag}".id; tagged = "KeyTag#{tag}".id; codes = shape[2].split(" ") %}
    context "of {{ shape[0] }} digits with {{ shape[1] }} decimals" do
      before_all do
        {% for name in %w[Owner Note Tag End] %}Key{{ name.id }}{{ tag }}.migrator.drop_and_create
        {% end %}
      end

      before_each { prepare_keys({{ tag.stringify }}, [{{ codes.splat }}]) }

      after_all do
        {% for name in %w[Owner Note Tag End] %}Key{{ name.id }}{{ tag }}.migrator.drop
        {% end %}
      end

      context "looking up a single key" do
        it "finds the amount by its text" do
          {{ owner }}.find({{ codes[2] }}).try(&.label).should eq({{ codes[2] }})
        end

        context "with missing or malformed text" do
          it "treats malformed and absent keys as missing" do
            {{ owner }}.find("abc").should be_nil
            {{ owner }}.find("").should be_nil
            {{ owner }}.find("21").should be_nil
            expect_raises(Grant::Querying::NotFound, "No {{ owner }} found where code = abc") { {{ owner }}.find!("abc") }
          end
        end

        context "with a whole amount" do
          it "finds the same row by an integer and its decimal spelling" do
            {{ owner }}.find!(20).label.should eq({{ codes[2] }})
            {{ owner }}.find!(20_i64).label.should eq({{ codes[2] }})
            {{ owner }}.find(21).should be_nil
            {{ owner }}.find!("20").label.should eq({{ codes[2] }})
            {{ owner }}.find!(20).label.should eq({{ codes[2] }})
          end
        end
      end

      if CURRENT_ADAPTER == "sqlite"
        it "stores each key in the units of its column" do
          stored = [{{ codes.splat }}].map { |code| {{ shape[0] <= 18 }} ? code.delete('.').to_i64.to_s : code }
          physical_keys({{ owner }}.adapter, "key_owners_{{ tag }}").should eq(stored.sort!)
        end
      end

      {% for code, index in codes %}
        context "row {{ code.id }}" do
          {% others = codes.reject { |item| item == code } %}
          {% rest = others.map { |item| "#{item.id}=#{item.id}/0" } %}

          it "creates and imports the next key" do
            fresh = Grant::Decimal128.parse({{ code }}) + Grant::Decimal128.parse("1").rescale({{ shape[1] }})
            both = key_rows({{ owner }}).push("#{fresh}=new/0").sort!
            {{ owner }}.create!(code: fresh, label: "new")
            key_rows({{ owner }}).should eq(both)
            {{ owner }}.find!(fresh.to_s).destroy
            key_rows({{ owner }}).should eq([{{ rest.splat }}].push("{{ code.id }}={{ code.id }}/0").sort!)
            {{ owner }}.import([{{ owner }}.new(code: fresh, label: "new")])
            key_rows({{ owner }}).should eq(both)
          end

          it "refuses the same key twice" do
            expect_raises(Grant::RecordNotSaved, /UNIQUE constraint failed|duplicate key|Duplicate entry/) { {{ owner }}.create!(code: Grant::Decimal128.parse({{ code }}), label: "again") }
            key_rows({{ owner }}).should eq([{{ rest.splat }}].push("{{ code.id }}={{ code.id }}/0").sort!)
          end

          it "finds the same key by value, relation, list, reload and lock" do
            key = Grant::Decimal128.parse({{ code }})
            {{ owner }}.find!({{ code }}).label.should eq({{ code }})
            {{ owner }}.find(value: {{ code }}).try(&.label).should eq({{ code }})
            {{ owner }}.all.find!({{ code }}).label.should eq({{ code }})
            {{ owner }}.find([{{ code }}]).map(&.label).should eq([{{ code }}])
            {{ owner }}.find_by!(code: key).label.should eq({{ code }})
            {{ owner }}.exists?({{ code }}).should be_true
            {{ owner }}.exists?(code: key).should be_true
            {{ owner }}.where(code: key).to_a.map(&.label).should eq([{{ code }}])
            {{ owner }}.where(code: [key]).to_a.map(&.label).should eq([{{ code }}])
            {{ owner }}.find!({{ code }}).reload.label.should eq({{ code }})
            {{ owner }}.transaction { {{ owner }}.find_by!(label: {{ code }}).lock!.label.should eq({{ code }}) }
          end

          {% for write in [
                            {"update!", "row.update!(label: \"changed\")", "changed/0"},
                            {"save", "row.label = \"changed\"; row.save", "changed/0"},
                            {"update_column", "row.update_column(:label, \"changed\")", "changed/0"},
                            {"update_columns", "row.update_columns(label: \"changed\")", "changed/0"},
                            {"increment!", "row.increment!(:hits)", "#{code.id}/1"},
                          ] %}
            it "changes the row with {{ write[0].id }}" do
              row = {{ owner }}.find_by!(label: {{ code }})
              {{ write[1].id }}
              key_rows({{ owner }}).should eq([{{ rest.splat }}].push("{{ code.id }}={{ write[2].id }}").sort!)
            end
          {% end %}

          it "changes the row with the counter calls and touch" do
            {{ owner }}.increment_counter(:hits, {{ code }}).should eq(1)
            key_rows({{ owner }}).should eq([{{ rest.splat }}].push("{{ code.id }}={{ code.id }}/1").sort!)
            {{ owner }}.update_counters({{ code }}, {"hits" => 2}).should eq(1)
            key_rows({{ owner }}).should eq([{{ rest.splat }}].push("{{ code.id }}={{ code.id }}/3").sort!)
            {{ owner }}.update_all(updated_at: Time.utc(2020, 1, 1))
            {{ owner }}.find_by!(label: {{ code }}).touch
            key_rows({{ owner }}).should eq([{{ rest.splat }}].push("{{ code.id }}={{ code.id }}/3").sort!)
            {{ owner }}.all.to_a.select { |row| row.updated_at.try { |time| time.year > 2020 } }.map(&.label).should eq([{{ code }}])
          end

          {% for removal in [
                              {"destroy", "OWNER.find_by!(label: CODE).destroy"},
                              {"delete", "OWNER.find_by!(label: CODE).delete"},
                              {"delete by its key", "OWNER.delete(CODE)"},
                              {"destroy_by", "OWNER.destroy_by(code: Grant::Decimal128.parse(CODE))"},
                              {"delete_by", "OWNER.delete_by(code: Grant::Decimal128.parse(CODE))"},
                            ] %}
            it "removes the row with {{ removal[0].id }}" do
              {{ removal[1].gsub(/OWNER/, owner.stringify).gsub(/CODE/, code.stringify).id }}
              key_rows({{ owner }}).should eq([{{ rest.splat }}].sort!)
            end
          {% end %}

          it "destroys and nullifies its dependents" do
            {{ owner }}.find_by!(label: {{ code }}).destroy
            {{ note }}.order(id: :asc).to_a.map(&.owner_code.to_s).should eq({{ others }})
            {{ tagged }}.order(id: :asc).to_a.map(&.owner_code.to_s).should eq({{ codes.map { |item| item == code ? "" : item } }})
          end

          it "filters notes by one owner or a list of owners" do
            row = {{ owner }}.find_by!(label: {{ code }})
            {{ note }}.where(key_owner: row).to_a.map(&.id).should eq([{{ index + 1 }}])
            {{ note }}.where(key_owner: nil).to_a.should be_empty
            {{ note }}.where(key_owner: [row, nil]).to_a.map(&.id).should eq([{{ index + 1 }}])
            other = {{ owner }}.find_by!(label: {{ others.first }})
            {{ note }}.where(key_owner: [row, other]).to_a.map(&.owner_code.to_s).sort!.should eq([{{ code }}, {{ others.first }}].sort!)
          end

          it "reads its associations" do
            row = {{ owner }}.find_by!(label: {{ code }})
            row.key_notes.map(&.id).should eq([{{ index + 1 }}])
            row.key_notes.all("LIMIT 1").map(&.id).should eq([{{ index + 1 }}])
            row.key_ends.all("LIMIT 1").map(&.label).should eq([{{ code }}])
            row.end_notes.map(&.id).should eq([{{ index + 1 }}])
            row.key_notes.where(id: {{ index + 1 }}_i64).count.should eq(1)
            row.key_ends.map(&.label).should eq([{{ code }}])
            row.key_ends.where(label: {{ code }}).to_a.size.should eq(1)
            row.first_end.try(&.label).should eq({{ code }})
            {{ owner }}.joins(:key_notes).where("key_notes_{{ tag }}.id = ?", {{ index + 1 }}).to_a.map(&.label).should eq([{{ code }}])
            {{ owner }}.where(code: {{ note }}.where(id: {{ index + 1 }}_i64).select(:owner_code)).to_a.map(&.label).should eq([{{ code }}])
            row.key_notes.delete_all
            {{ note }}.order(id: :asc).to_a.compact_map(&.owner_code).map(&.to_s).should eq({{ others }})
          end

          it "is valid beside itself and refuses the label of another row" do
            {{ owner }}.find_by!(label: {{ code }}).valid?.should be_true
            row = {{ owner }}.find_by!(label: {{ code }})
            row.label = {{ others.first }}
            row.valid?.should be_false
          end
        end
      {% end %}

      {% for size in [1, 2, 3] %}
        it "walks every row once in batches of {{ size }}" do
          {% for walk in [
                           "find_each(batch_size: #{size}) { |row| note.call(row) }",
                           "in_batches(of: #{size}) { |batch| batch.select.each { |row| note.call(row) } }",
                           "find_in_batches(batch_size: #{size}) { |batch| batch.each { |row| note.call(row) } }",
                         ] %}
            seen = [] of String
            note = ->(row : {{ owner }}) do
              seen << row.label.to_s
              raise "the walk repeats its rows: #{seen}" if seen.size > {{ codes.size }}
            end
            {{ owner }}.all.{{ walk.id }}
            seen.sort.should eq([{{ codes.splat }}].sort)
          {% end %}
        end
      {% end %}
    end
  {% end %}

  describe "#find" do
    before_all { KeyOwner18s2.migrator.drop_and_create }
    after_all { KeyOwner18s2.migrator.drop }

    it "distinguishes keys with the same digits at different scales" do
      KeyOwner18s2.create!(code: Grant::Decimal128.parse("20.00"), label: "large")
      KeyOwner18s2.create!(code: Grant::Decimal128.parse("0.20"), label: "small")
      KeyOwner18s2.find!("20.00").label.should eq("large")
      KeyOwner18s2.find!("0.20").label.should eq("small")
    end

    context "at the boundary of the declared scale" do
      it "finds a key with a trailing zero" do
        KeyOwner18s2.create!(code: Grant::Decimal128.parse("1.01"), label: "cent")
        KeyOwner18s2.find!("1.010").label.should eq("cent")
      end
    end

    context "just past the boundary of the declared scale" do
      it "refuses to round away a nonzero digit" do
        KeyOwner18s2.find("1.011").should be_nil
        expect_raises(Grant::Querying::NotFound, "No KeyOwner18s2 found where code = 1.011") { KeyOwner18s2.find!("1.011") }
      end
    end
  end

  it "creates the larger key beside a smaller one stored with the same digits" do
    KeyOwner18s2.migrator.drop_and_create
    KeyOwner18s2.create!(code: Grant::Decimal128.parse("20.00"), label: "large")
    key_rows(KeyOwner18s2).should eq(["20.00=large/0"])
    KeyOwner18s2.create!(code: Grant::Decimal128.parse("0.20"), label: "small")
    key_rows(KeyOwner18s2).should eq(["0.20=small/0", "20.00=large/0"])
  ensure
    KeyOwner18s2.migrator.drop
  end

  it "passes ordinary keys through without allocating per call" do
    KeyEnd18s2.__stored_key("id", Int64::MAX).should eq(Int64::MAX)
    KeyEnd18s2.__stored_key("id", nil).should be_nil
    KeyPair.__stored_key("place", Int64::MIN).should eq(Int64::MIN)
    calls = 1000_u16
    GC.collect
    before = GC.stats.total_bytes
    calls.times { KeyEnd18s2.__stored_key("id", 1_i64) }
    (GC.stats.total_bytes - before).should be < calls
  end

  it "touches only the requested decimal key through polymorphic dispatch" do
    KeyOwner18s2.migrator.drop_and_create
    begin
      %w[0.20 20.00].each do |text|
        KeyOwner18s2.create!(code: Grant::Decimal128.parse(text), label: text)
      end
      KeyOwner18s2.all.update_all(updated_at: Time.utc(2001, 1, 1))
      Grant::Polymorphic.touch_target(KeyOwner18s2.polymorphic_name, 20_i64, [] of String)
      KeyOwner18s2.order(:label).to_a.map { |row| row.updated_at.try { |time| time.year > 2001 } }.should eq([false, true])
    ensure
      KeyOwner18s2.migrator.drop
    end
  end

  it "matches a polymorphic String key against a decimal target on preload" do
    KeyPointer.migrator.drop_and_create
    KeyOwner19s2.migrator.drop_and_create
    begin
      KeyOwner19s2.create!(code: Grant::Decimal128.new(20), label: "large")
      KeyOwner19s2.create!(code: Grant::Decimal128.parse("0.20"), label: "small")
      %w[20 0.200 bad].each do |text|
        KeyPointer.create!(subject_type: KeyOwner19s2.polymorphic_name, subject_id: text)
      end
      pointers = KeyPointer.preload(:subject).order(:id).to_a
      pointers.map { |pointer| pointer.subject.try(&.read_attribute("label")) }.should eq(["large", "small", nil])
    ensure
      KeyPointer.migrator.drop
      KeyOwner19s2.migrator.drop
    end
  end

  describe "#becomes!" do
    it "changes only the requested row's type" do
      KeyEntry.migrator.drop_and_create
      small = KeyEntry.create!(code: Grant::Decimal128.parse("0.20"))
      large = KeyEntry.create!(code: Grant::Decimal128.parse("20.00"))
      large.becomes!(ChangedKeyEntry).code.should eq(large.code)
      large.type.should eq("ChangedKeyEntry")
      KeyEntry.find_by!(code: small.code).type.should eq("KeyEntry")
      KeyEntry.find_by!(code: large.code).type.should eq("ChangedKeyEntry")
    ensure
      KeyEntry.migrator.drop
    end

    context "at the boundary before the first save" do
      it "changes the new instance in memory" do
        KeyEntry.new(code: Grant::Decimal128.parse("20.00")).becomes!(ChangedKeyEntry).new_record?.should be_true
      end
    end

    context "just past the boundary after the first save" do
      it "refuses a direct change to the type column" do
        KeyEntry.migrator.drop_and_create
        entry = KeyEntry.create!(code: Grant::Decimal128.parse("20.00"))
        expect_raises(Grant::STI::ImmutableTypeError, "Cannot change the inheritance column 'type' from 'KeyEntry' to 'ChangedKeyEntry' on a persisted KeyEntry. Use #becomes! to change a record's STI type.") do
          entry.write_attribute("type", "ChangedKeyEntry")
        end
        KeyEntry.find!("20.00").type.should eq("KeyEntry")
      ensure
        KeyEntry.migrator.drop
      end
    end
  end

  describe "#validate_composite_key_uniqueness" do
    before_each do
      KeyPair.migrator.drop_and_create
      {"0.20", "20.00"}.each { |price| KeyPair.create!(price: Grant::Decimal128.parse(price), place: 1_i64, label: price) }
    end

    after_each { KeyPair.migrator.drop }

    context "at the boundary of a unique pair" do
      it "accepts a different amount in the same place" do
        KeyPair.new(price: Grant::Decimal128.parse("2000.00"), place: 1_i64).valid?.should be_true
      end
    end

    context "just past the boundary of a unique pair" do
      it "refuses the same pair twice" do
        KeyPair.new(price: Grant::Decimal128.parse("20.00"), place: 1_i64, label: "again").valid?.should be_false
      end
    end

    it "matches each part of a tuple and keeps the requested order" do
      keys = [{"20", 1_i64}, {"1.011", 1_i64}, {"0.200", 1_i64}, {"20.0", 1_i64}]
      KeyPair.all.find_keys(keys).map(&.label).should eq(["20.00", "0.20", "20.00"])
      expect_raises(Grant::Querying::NotFound, "(1.011, 1)") { KeyPair.all.find_keys!(keys) }
      {Grant::Query::TupleStrategy::RowValue, Grant::Query::TupleStrategy::OrExpansion}.each do |strategy|
        KeyPair.all.where_keys(keys.first(2), strategy).to_a.map(&.label).should eq(["20.00"])
        KeyPair.all.where_not_tuples({:price, :place}, keys.first(2), strategy).to_a.map(&.label).should eq(["0.20"])
      end
    end

    it "excludes only the named pair" do
      pair = KeyPair.find_by!(label: "20.00")
      KeyPair.all.excluding(pair).to_a.map(&.label).should eq(["0.20"])
      KeyPair.all.without([pair]).to_a.map(&.label).should eq(["0.20"])
    end

    it "updates and destroys only the matching pair" do
      pair = KeyPair.find_by!(label: "20.00")
      pair.price.to_s.should eq("20.00")
      pair.update!(label: "changed")
      KeyPair.all.to_a.compact_map(&.label).sort!.should eq(["0.20", "changed"])
      pair.destroy
      KeyPair.all.to_a.map(&.label).should eq(["0.20"])
    end
  end

  if CURRENT_ADAPTER == "sqlite"
    it "links the child to the new parent and then to the corrected parent" do
      KeyOwner18s2.migrator.drop_and_create
      KeyNote18s2.migrator.drop_and_create
      KeyTag18s2.migrator.drop_and_create
      KeyOwner18s2.adapter.open do |db|
        db.exec "INSERT INTO key_owners_18s2 (code, label, hits) VALUES (21, 'old', 0)"
        db.exec "INSERT INTO key_notes_18s2 (id, owner_code) VALUES (1, 2100)"
      end
      old = KeyOwner18s2.find_by!(label: "old")
      old.code.to_s.should eq("0.21")
      KeyOwner18s2.find("21.00").should be_nil
      KeyOwner18s2.find!("0.21").label.should eq("old")
      KeyOwner18s2.find_by(code: Grant::Decimal128.parse("21.00")).should be_nil
      KeyOwner18s2.find_by!(code: old.code).label.should eq("old")
      old.key_notes.map(&.id).should be_empty
      expect_raises(Grant::RecordNotSaved, "UNIQUE constraint failed: key_owners_18s2.code") do
        KeyOwner18s2.create!(code: old.code, label: "small")
      end
      key_rows(KeyOwner18s2).should eq(["0.21=old/0"])

      KeyOwner18s2.create!(code: Grant::Decimal128.parse("21.00"), label: "second")
      key_rows(KeyOwner18s2).should eq(["0.21=old/0", "21.00=second/0"])
      KeyOwner18s2.find!("21.00").key_notes.map(&.id).should eq([1])

      KeyOwner18s2.find!("21.00").delete
      key_rows(KeyOwner18s2).should eq(["0.21=old/0"])
      KeyOwner18s2.adapter.open { |db| db.exec "UPDATE key_owners_18s2 SET code = 2100 WHERE code = 21" }
      KeyOwner18s2.find("0.21").should be_nil
      KeyOwner18s2.find!("21.00").label.should eq("old")
      corrected = KeyOwner18s2.find_by!(code: Grant::Decimal128.parse("21.00"))
      corrected.label.should eq("old")
      corrected.key_notes.map(&.id).should eq([1])
      key_rows(KeyOwner18s2).should eq(["21.00=old/0"])
      KeyNote18s2.count.should eq(1)
    ensure
      KeyOwner18s2.migrator.drop
      KeyNote18s2.migrator.drop
      KeyTag18s2.migrator.drop
    end
  end
end
