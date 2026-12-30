require "../../spec_helper"
require "../../support/statement_recorder"

# The only shape inputs. Scale zero has no smaller scale, and an omitted
# declaration always means (18, 4). Each pair of declarations gets the same
# amounts, with expected coefficients calculated in last-place units.
module DecimalKeyWalk
  PRECISIONS     = [18, 19]
  SCALES         = [0, 2, 4]
  FOREIGN_SCALES = [0, 2, 4, 6]
  alias Key = Int32 | Int64 | String | Grant::Decimal128
  record Input, spelling : Key, units : Int128?

  def self.inputs(precision : UInt8, scale : UInt8) : Array(Input)
    unit = 10_i128 ** scale
    limit = 10_i128 ** precision
    last = "9" * (precision - scale).to_i
    last += "." + "9" * scale.to_i unless scale.zero?
    outside = (limit // unit).to_s
    extra = "20." + "0" * scale.to_i + "1"
    list = [20, 20_i64, "20", "20.00", "20.000", Grant::Decimal128.parse("20"), Grant::Decimal128.parse("20.00")] of Key
    list.map { |key| Input.new(key, 20 * unit) } + [
      Input.new("0.20", scale.zero? ? nil : unit // 5),
      Input.new("2000", 2000 * unit),
      Input.new(Int64::MAX, Int64::MAX.to_i128 * unit < limit ? Int64::MAX.to_i128 * unit : nil),
      Input.new(last, limit - 1_i128), Input.new(outside, nil),
      Input.new("-#{last}", 1_i128 - limit), Input.new("-#{outside}", nil),
      Input.new(extra, nil), Input.new("abc", nil), Input.new("", nil), Input.new("21", 21 * unit),
    ]
  end

  def self.rows(model : T.class) forall T
    model.all.to_a.map { |row| {row.code || raise("missing code"), row.label, row.hits} }.sort_by!(&.[0])
  end

  def self.walk(model : T.class, precision : UInt8, scale : UInt8) : Nil forall T
    list = inputs(precision, scale)
    amounts = list.compact_map(&.units).uniq!.reject { |units| units == 21 * 10_i128 ** scale }
    amounts.each do |units|
      model.create!(code: Grant::Decimal128.new(units, scale.to_i), label: units.to_s)
    end
    before = rows(model)
    before.map(&.[1]).should eq(amounts.sort.map(&.to_s))
    list.each do |entry|
      key = entry.spelling
      expected = entry.units.try { |units| units.to_s if amounts.includes?(units) }
      labels = [expected].compact
      others = before.compact_map(&.[1]).reject { |label| label == expected }.sort!
      model.find(key).try(&.label).should eq(expected)
      model.all.find(key).try(&.label).should eq(expected)
      model.find([key]).map(&.label).should eq(labels)
      model.exists?(key).should eq(!expected.nil?)
      model.find_by(code: key).try(&.label).should eq(expected)
      model.where(:code, :eq, key).to_a.map(&.label).should eq(labels)
      model.where(:code, :neq, key).to_a.compact_map(&.label).sort!.should eq(others)
      model.where(code: [key]).to_a.map(&.label).should eq(labels)
      model.where.not_in(:code, [key]).to_a.compact_map(&.label).sort!.should eq(others)
      if expected
        model.find!(key).label.should eq(expected)
        model.find!([key]).map(&.label).should eq(labels)
      else
        message = "No #{model.name} found where code = #{key}"
        expect_raises(Grant::Querying::NotFound, message) { model.find!(key) }
        expect_raises(Grant::Querying::NotFound, "missing: #{key})") { model.find!([key]) }
        expect_raises(Grant::Querying::NotFound, message) { model.update(key, label: "wrong") }
        expect_raises(Grant::Querying::NotFound, "No #{model.name} found for code in (#{key})") { model.update([key], [{"label" => "wrong"}]) }
        expect_raises(Grant::Querying::NotFound, message) { model.destroy(key) }
        rows(model).should eq(before)
      end

      left = before.reject { |row| row[1] == expected }
      changed = before.map { |row| row[1] == expected ? {row[0], "changed", row[2]} : row }
      affected = labels.size.to_i64
      model.transaction do
        model.increment_counter(:hits, key).should eq(affected)
        rows(model).should eq(before.map { |row| row[1] == expected ? {row[0], row[1], 1} : row })
        model.decrement_counter(:hits, key).should eq(affected)
        rows(model).should eq(before)
        model.update_counters(key, {"hits" => 2}).should eq(affected)
        rows(model).should eq(before.map { |row| row[1] == expected ? {row[0], row[1], 2} : row })
        raise Grant::Transaction::Rollback.new
      end
      model.transaction do
        model.delete(key).should eq(affected)
        rows(model).should eq(left)
        raise Grant::Transaction::Rollback.new
      end
      model.transaction do
        model.delete([key]).should eq(affected)
        rows(model).should eq(left)
        raise Grant::Transaction::Rollback.new
      end
      if expected
        model.transaction do
          model.update(key, label: "changed")
          rows(model).should eq(changed)
          raise Grant::Transaction::Rollback.new
        end
        model.transaction do
          model.update([key], [{"label" => "changed"}])
          rows(model).should eq(changed)
          raise Grant::Transaction::Rollback.new
        end
        model.transaction do
          row = model.find!(key)
          row.reload.label.should eq(expected)
          row.lock!.label.should eq(expected)
          row.touch
          rows(model).should eq(before)
          model.destroy(key)
          rows(model).should eq(left)
          raise Grant::Transaction::Rollback.new
        end
      end
      rows(model).should eq(before)
    end
    model.transaction do
      updated = model.update(["2000", "20.000"], [{"label" => "first"}, {"label" => "second"}])
      updated.map(&.label).should eq(["first", "second"])
      rows(model).should eq(before.map do |row|
        label = case row[0]
                when Grant::Decimal128.new(2000) then "first"
                when Grant::Decimal128.new(20)   then "second"
                else                                  row[1]
                end
        {row[0], label, row[2]}
      end)
      raise Grant::Transaction::Rollback.new
    end
    rows(model).should eq(before)
    model.find(["2000", "20.000", "abc", "20"]).map(&.code).should eq([2000, 20, 20].map { |whole| Grant::Decimal128.new(whole) })
  end
end

{% for precision in DecimalKeyWalk::PRECISIONS %}
  {% for scale in DecimalKeyWalk::SCALES %}
    {% tag = "#{precision}s#{scale}".id %}
    {% for kind in %w[Plain Family Tenant] %}
      class Lookup{{ kind.id }}{{ tag }} < Grant::Base
        connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
        table lookup_{{ kind.downcase.id }}_{{ tag }}
        column code : Grant::Decimal128, primary: true, precision: {{ precision }}, scale: {{ scale }}, auto: false
        column label : String?
        column hits : Int32 = 0
        column updated_at : Time?
        {% if kind == "Family" %}
          include Grant::STI
          column type : String
        {% elsif kind == "Tenant" %}
          column tenant_id : Int64?
          multitenant :tenant_id
        {% end %}
      end
    {% end %}
    class LookupChild{{ tag }} < LookupFamily{{ tag }}
    end

    describe "decimal keys at ({{ precision }}, {{ scale }}) on #{CURRENT_ADAPTER}" do
      {% for kind in %w[Plain Child Tenant] %}
        {% model = "Lookup#{kind.id}#{tag}".id; table_model = kind == "Child" ? "LookupFamily#{tag}".id : model %}
        it "matches exactly the representable key through {{ kind.id }} reads and writes" do
          {{ table_model }}.migrator.drop_and_create
          begin
            Grant::Tenant.with(71_i64) do
              DecimalKeyWalk.walk({{ model }}, {{ precision }}_u8, {{ scale }}_u8)
            end
          ensure
            {{ table_model }}.migrator.drop
          end
        end
      {% end %}
    end
  {% end %}
{% end %}

# Each owner has nine foreign columns. The unqualified one exercises
# the implicit declaration. A second hop uses a plain integer equality.
{% for precision in DecimalKeyWalk::PRECISIONS %}
  {% for scale in DecimalKeyWalk::SCALES %}
    {% tag = "#{precision}s#{scale}".id; owner = "WalkOwner#{tag}".id; note = "WalkNote#{tag}".id; endpoint = "WalkEnd#{tag}".id %}
    class {{ owner }} < Grant::Base
      connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
      table walk_owners_{{ tag }}
      column code : Grant::Decimal128, primary: true, precision: {{ precision }}, scale: {{ scale }}, auto: false
      column notes_count : Int32 = 0
      column updated_at : Time?
      has_many :notes, class_name: {{ note }}, foreign_key: :owner_code, primary_key: :code, dependent: :delete_all
      {% if precision == 18 && scale == 2 %}
        accepts_nested_attributes_for notes : WalkNote18s2, allow_destroy: true
        enable_nested_saves
        has_many :linked_owners, class_name: WalkOwner18s2, through: :notes, source: :owner
        has_many :linked_notes, class_name: WalkNote18s2, through: :linked_owners, source: :notes
      {% end %}
      has_one :single_note, class_name: {{ note }}, foreign_key: :owner_code, primary_key: :code
      has_many :ends, class_name: {{ endpoint }}, through: :notes, source: :endpoint
      has_many :back_notes, class_name: {{ note }}, through: :ends, source: :back
      has_one :first_end, class_name: {{ endpoint }}, through: :walk_notes_{{ tag }}, source: :endpoint, foreign_key: :owner_code, primary_key: :code
      {% for digits in DecimalKeyWalk::PRECISIONS %}
        {% for places in DecimalKeyWalk::FOREIGN_SCALES %}
          has_many :links_{{ digits }}s{{ places }}, class_name: {{ note }}, foreign_key: :fk_{{ digits }}s{{ places }}, primary_key: :code
        {% end %}
      {% end %}
    end

    class {{ note }} < Grant::Base
      connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
      table walk_notes_{{ tag }}
      column id : Grant::Decimal128, precision: 19, scale: 2, primary: true, auto: false
      column label : String?
      column owner_code : Grant::Decimal128?
      column endpoint_id : Int64?
      belongs_to :owner, class_name: {{ owner }}, foreign_key: :owner_code, primary_key: :code, optional: true, counter_cache: :notes_count, touch: true
      belongs_to :endpoint, class_name: {{ endpoint }}, foreign_key: :endpoint_id, optional: true
      {% for digits in DecimalKeyWalk::PRECISIONS %}
        {% for places in DecimalKeyWalk::FOREIGN_SCALES %}
          column fk_{{ digits }}s{{ places }} : Grant::Decimal128?, precision: {{ digits }}, scale: {{ places }}
        {% end %}
      {% end %}
    end

    class {{ endpoint }} < Grant::Base
      connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
      table walk_ends_{{ tag }}
      column id : Int64, primary: true, auto: false
      has_many :back, class_name: {{ note }}, foreign_key: :endpoint_id
    end

    describe "destination keys at ({{ precision }}, {{ scale }})" do
      before_all do
        {{ owner }}.migrator.drop_and_create
        {{ note }}.migrator.drop_and_create
        {{ endpoint }}.migrator.drop_and_create
        %w[0.20 20 2000].each_with_index do |text, index|
          amount = Grant::Decimal128.parse(text)
          {{ owner }}.create!(code: amount) unless index.zero? && {{ scale }} == 0
          {{ endpoint }}.create!(id: index.to_i64 + 1)
          row = {{ note }}.new(id: amount, owner_code: amount, endpoint_id: index.to_i64 + 1)
          {% for digits in DecimalKeyWalk::PRECISIONS %}
            {% for places in DecimalKeyWalk::FOREIGN_SCALES %}
              row.fk_{{ digits }}s{{ places }} = amount unless index.zero? && {{ places }} == 0
            {% end %}
          {% end %}
          row.save!
        end
      end
      after_all do
        {{ note }}.migrator.drop
        {{ endpoint }}.migrator.drop
        {{ owner }}.migrator.drop
      end

      it "binds each spelling in the units of the child column" do
        DecimalKeyWalk.inputs({{ precision }}_u8, {{ scale }}_u8).each do |input|
          unit = 10_i128 ** {{ scale }}
          expected = case input.units
                     when 20 * unit   then 2_i64
                     when 2000 * unit then 3_i64
                     when unit // 5   then 1_i64
                     end
          parent = {{ owner }}.find(input.spelling)
          parent.nil?.should eq(expected.nil?)
          next unless parent && expected
          parent.notes.count.should eq(1)
          parent.notes.exists?.should be_true
          parent.notes.where(endpoint_id: expected).count.should eq(1)
          parent.notes.all("LIMIT 5").map(&.endpoint_id).should eq([expected])
          parent.notes.to_a.map(&.endpoint_id).should eq([expected])
          parent.notes.find(input.spelling).try(&.endpoint_id).should eq(expected)
          parent.notes.find([input.spelling]).map(&.endpoint_id).should eq([expected])
          parent.notes.exists?(input.spelling).should be_true
          parent.notes.includes?(parent.notes.first!).should be_true
          parent.single_note.try(&.endpoint_id).should eq(expected)
          parent.ends.to_a.map(&.id).should eq([expected])
          parent.ends.all("LIMIT 5").map(&.id).should eq([expected])
          parent.back_notes.to_a.map(&.endpoint_id).should eq([expected])
          parent.first_end.try(&.id).should eq(expected)
          {{ note }}.where(owner: parent).to_a.map(&.endpoint_id).should eq([expected])
          {{ note }}.find!(input.spelling).owner.try(&.code).should eq(parent.code)
          {% for digits in DecimalKeyWalk::PRECISIONS %}
            {% for places in DecimalKeyWalk::FOREIGN_SCALES %}
              {% field = "links_#{digits}s#{places}".id %}
              matches = expected == 1 && {{ places }} == 0 ? [] of Int64 : [expected]
              parent.{{ field }}.to_a.map(&.endpoint_id).should eq(matches)
              parent.{{ field }}.all("LIMIT 5").map(&.endpoint_id).should eq(matches)
              parent.{{ field }}.count.should eq(matches.size)
            {% end %}
          {% end %}
        end
      end

      it "distributes preloaded children by amount and preserves the other owners on writes" do
        {{ owner }}.preload(:notes, :ends, :back_notes).to_a.each do |parent|
          parent.notes.map(&.id).should eq([parent.code])
          parent.back_notes.map(&.id).should eq([parent.code])
          parent.ends.map(&.id).should eq(parent.notes.map(&.endpoint_id))
        end
        {{ owner }}.includes(:notes).to_a.each { |parent| parent.notes.map(&.id).should eq([parent.code]) }
        {{ note }}.preload(:owner).to_a.each do |row|
          expected = row.endpoint_id == 1 && {{ scale }} == 0 ? nil : row.owner_code
          row.owner.try(&.code).should eq(expected)
        end
        before = {{ note }}.order(:endpoint_id).to_a.map { |row| {row.id, row.owner_code} }
        parent_keys = {{ owner }}.all.to_a.map(&.code)
        {{ owner }}.transaction do
          parent = {{ owner }}.find!("20")
          parent.notes_count.should eq(1)
          parent.notes.ids = ["20", "20.00"]
          {{ note }}.order(:endpoint_id).to_a.map { |row| {row.id, row.owner_code} }.should eq(before)
          parent.notes.delete(parent.notes.first!)
          {{ note }}.order(:endpoint_id).to_a.map { |row| {row.id, row.owner_code} }.should eq([before.first, before.last])
          parent.reload.notes_count.should eq(0)
          raise Grant::Transaction::Rollback.new
        end
        {{ owner }}.transaction do
          {{ owner }}.destroy(20)
          {{ owner }}.all.to_a.map(&.code).should eq(parent_keys.reject { |code| code == Grant::Decimal128.new(20) })
          {{ note }}.order(:endpoint_id).to_a.map { |row| {row.id, row.owner_code} }.should eq([before.first, before.last])
          raise Grant::Transaction::Rollback.new
        end
        {{ note }}.order(:endpoint_id).to_a.map { |row| {row.id, row.owner_code} }.should eq(before)
      end

      {% if precision == 18 && scale == 2 %}
        it "checks the column pair at the closing and inner hops of a through query" do
          parent = WalkOwner18s2.find!(20)
          if CURRENT_ADAPTER == "sqlite"
            message = "SQLite cannot compare WalkOwner18s2.code (precision 18, scale 2) with WalkNote18s2.owner_code (precision 18, scale 4). Give both columns the same declaration."
            expect_raises(Grant::DecimalKeyMismatch, message) { parent.linked_owners.to_a }
            reverse = "SQLite cannot compare WalkNote18s2.owner_code (precision 18, scale 4) with WalkOwner18s2.code (precision 18, scale 2). Give both columns the same declaration."
            expect_raises(Grant::DecimalKeyMismatch, reverse) { parent.linked_notes.to_a }
            expect_raises(Grant::DecimalKeyMismatch, message) { WalkNote18s2.joins(:owner).to_a }
            expect_raises(Grant::DecimalKeyMismatch, message) { WalkNote18s2.where.associated(:owner).to_a }
          else
            parent.linked_owners.to_a.map(&.code).should eq([parent.code])
            parent.linked_notes.to_a.map(&.endpoint_id).should eq([2])
          end
        end

        it "matches loaded IDs without accepting a missing sibling" do
          parent = WalkOwner18s2.find!(20)
          notes = parent.notes
          snapshot = Grant::LoadedAssociationCollection(WalkOwner18s2, WalkNote18s2).new(notes.to_a)
          snapshot.find("20").try(&.endpoint_id).should eq(2)
          snapshot.where(id: 20).to_a.map(&.endpoint_id).should eq([2])
          snapshot.find_by(id: "20.000").try(&.endpoint_id).should eq(2)
          notes.find_by(id: "20").try(&.endpoint_id).should eq(2)
          notes.find!(["20", "20.000"]).map(&.endpoint_id).should eq([2, 2])
          message = "Couldn't find all WalkNote18s2 with 'id': (20, 0.200) (found 1 results, but was looking for 2; missing: 0.200)"
          expect_raises(Grant::Querying::NotFound, message) { notes.find!(["20", "0.200"]) }
        end

        it "keeps an unsaved member apart from an amount no row can hold" do
          WalkOwner18s2.transaction do
            parent = WalkOwner18s2.find!(20)
            built = parent.notes.build(label: "draft")
            ["1.011", "bad", "20.001"].each do |key|
              parent.notes.find(key).should be_nil
              parent.notes.find([key]).should be_empty
              parent.notes.find_by(id: key).should be_nil
              parent.notes.records_for_ids([key] of Grant::Columns::Type).should be_empty
              expect_raises(Grant::Querying::NotFound, "missing: #{key})") { parent.notes.find!([key]) }
              [{"id" => key, "label" => "stolen"}, {"id" => key, "_destroy" => "true"}].each do |entry|
                message = "Couldn't find WalkNote18s2 with id=#{key} for WalkOwner18s2 with code=20.00"
                expect_raises(Grant::RecordNotFound, message) { parent.notes_attributes = [entry] }
              end
            end
            built.label.should eq("draft")
            built.marked_for_destruction?.should be_false
            parent.notes.find("20").try(&.endpoint_id).should eq(2)
            raise Grant::Transaction::Rollback.new
          end
        end

        it "keeps two drafts with refused amounts apart from every amount no row can hold" do
          WalkOwner18s2.transaction do
            parent = WalkOwner18s2.find!(20)
            refused = ["1.011", "1.012"]
            drafts = refused.map { |key| parent.notes.build({"id" => key, "label" => key}) }
            drafts << parent.notes.build(label: "draft")
            drafts.first(2).each(&.errors.size.should eq(1))
            refused.each do |key|
              parent.notes.find(key).should be_nil
              [{"id" => key, "label" => "stolen"}, {"id" => key, "_destroy" => "true"}].each do |entry|
                message = "Couldn't find WalkNote18s2 with id=#{key} for WalkOwner18s2 with code=20.00"
                expect_raises(Grant::RecordNotFound, message) { parent.notes_attributes = [entry] }
              end
            end
            parent.notes.find(refused).should be_empty
            expect_raises(Grant::Querying::NotFound, "missing: 1.011, 1.012)") { parent.notes.find!(refused) }
            drafts.map(&.label).should eq(["1.011", "1.012", "draft"])
            drafts.none?(&.marked_for_destruction?).should be_true
            (refused + [nil, "20"]).map { |key| WalkNote18s2.__key_identity(key) }.uniq.size.should eq(4)
            raise Grant::Transaction::Rollback.new
          end
        end

        it "finds a key given as money, and a missing value in loaded members" do
          price = Grant::Money.new("20", "USD")
          WalkOwner18s2.find(price).try(&.code).should eq(Grant::Decimal128.new(20))
          WalkOwner18s2.where(code: [price]).count.should eq(1)
          parent = WalkOwner18s2.find!(price)
          parent.notes.to_a.size.should eq(1)
          parent.notes.find_by(label: nil).try(&.endpoint_id).should eq(2)
          parent.notes.find_by(owner_code: nil).should be_nil
        end

        it "names each amount no row can hold when several are given" do
          notes = WalkOwner18s2.find!(20).notes
          expect_raises(Grant::RecordNotFound, "Couldn't find WalkNote18s2 with id 1.011, 1.012") { notes.ids = ["1.011", "1.012"] }
          WalkNote18s2.where(owner_code: 20).count.should eq(1)
        end

        it "resolves a submitted ID before validation, update and destruction" do
          WalkOwner18s2.transaction do
            parent = WalkOwner18s2.find!(20)
            parent.notes.to_a
            parent.notes_attributes = [{id: "20", label: "changed"}]
            parent.save!
            WalkNote18s2.order(:endpoint_id).to_a.map(&.label).should eq([nil, "changed", nil])
            parent = WalkOwner18s2.find!(20)
            parent.notes_attributes = [{id: "20.000", _destroy: true}]
            parent.save!
            WalkNote18s2.order(:endpoint_id).to_a.map(&.endpoint_id).should eq([1, 3])
            raise Grant::Transaction::Rollback.new
          end
        end

        it "distinguishes an impossible lookup from an explicit NULL and refuses lossy assignment" do
          WalkNote18s2.transaction do
            note = WalkNote18s2.find!(20)
            note.owner_code = nil
            note.save!
            WalkNote18s2.where(owner_code: nil).to_a.map(&.endpoint_id).should eq([2])
            WalkNote18s2.where(owner_code: "bad").to_a.should be_empty
            WalkNote18s2.where(owner_code: ["bad", nil]).to_a.map(&.endpoint_id).should eq([2])
            WalkNote18s2.where(owner: "bad").to_a.should be_empty
            WalkNote18s2.where(owner: "2000").to_a.map(&.endpoint_id).should eq([3])
            WalkNote18s2.where(:id, :in, ["bad", "20"]).to_a.map(&.endpoint_id).should eq([2])
            WalkNote18s2.where(:id, :nin, ["20", "bad"]).order(:endpoint_id).to_a.map(&.endpoint_id).should eq([1, 3])
            WalkNote18s2.where(endpoint_id: 1_i64).or(:id, :in, ["20"]).order(:endpoint_id).to_a.map(&.endpoint_id).should eq([1, 2])
            WalkNote18s2.find_by(owner_code: "bad").should be_nil
            WalkNote18s2.where(id: "20").or(:id, :eq, "abc").to_a.map(&.endpoint_id).should eq([2])
            message = "WalkNote18s2#owner_code has scale 4, and 20.00001 has more fractional digits; round it first (Grant never rounds)"
            expect_raises(Grant::DecimalColumnError, message) { note.owner_code = Grant::Decimal128.parse("20.00001") }
            note.owner_code.should be_nil
            raise Grant::Transaction::Rollback.new
          end
        end
      {% end %}

      it "refuses only SQLite comparisons of incompatible stored columns" do
        if CURRENT_ADAPTER == "sqlite" && ({{ precision }} > 18 || {{ scale }} != 4)
          message = "SQLite cannot compare {{ owner }}.code (precision {{ precision }}, scale {{ scale }}) with {{ note }}.owner_code (precision 18, scale 4). Give both columns the same declaration."
          expect_raises(Grant::DecimalKeyMismatch, message) { {{ owner }}.joins(:notes).to_a }
          expect_raises(Grant::DecimalKeyMismatch, message) { {{ owner }}.left_joins(:notes).to_a }
          expect_raises(Grant::DecimalKeyMismatch, message) { {{ owner }}.where.associated(:notes).to_a }
          expect_raises(Grant::DecimalKeyMismatch, message) { {{ owner }}.includes(:notes).where("walk_notes_{{ tag }}.endpoint_id": 2_i64).to_a }
          expect_raises(Grant::DecimalKeyMismatch, message) { {{ owner }}.reset_counters(20, :notes) }
        else
          {{ owner }}.joins(:notes).to_a.size.should eq({{ owner }}.count)
          {{ owner }}.left_joins(:notes).to_a.size.should eq({{ owner }}.count)
          {{ owner }}.where.associated(:notes).to_a.size.should eq({{ owner }}.count)
          {{ owner }}.includes(:notes).where("walk_notes_{{ tag }}.endpoint_id": 2_i64).to_a.map(&.code).should eq([Grant::Decimal128.new(20)])
          {{ owner }}.reset_counters(20, :notes)
          {{ owner }}.find!(20).notes_count.should eq(1)
        end
      end
    end
  {% end %}
{% end %}

class DefaultWideKey < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table default_wide_keys
  column code : Grant::Decimal128 = Grant::Decimal128.parse("20"), primary: true, auto: false, precision: 38, scale: 2
  column label : String?
end

describe "a wide decimal primary key with a default" do
  it "stores the default at column scale and deletes the freshly read row" do
    DefaultWideKey.migrator.drop_and_create
    begin
      DefaultWideKey.create!(label: "default")
      DefaultWideKey.find!("20.00").label.should eq("default")
      DefaultWideKey.first!.destroy.should be_true
      DefaultWideKey.count.should eq(0)
    ensure
      DefaultWideKey.migrator.drop
    end
  end
end

describe "ordinary lookup costs" do
  it "keeps an integer list in one SELECT with repeated and absent IDs" do
    WalkEnd18s2.migrator.drop_and_create
    begin
      WalkEnd18s2.create!(id: 20_i64)
      queries = StatementRecorder.statements do
        WalkEnd18s2.find([20, 21, 20]).map(&.id).should eq([20_i64, 20_i64])
      end
      StatementRecorder.count(queries, "SELECT", "walk_ends_18s2").should eq(1)
    ensure
      WalkEnd18s2.migrator.drop
    end
  end
end
