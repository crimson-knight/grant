require "../../spec_helper"
require "../../support/statement_recorder"

# The only shape inputs. Scale zero has no smaller scale, and an omitted
# declaration always means (18, 4). Each pair of declarations gets the same
# amounts, with expected coefficients calculated in last-place units.
module DecimalKeyWalk
  PRECISIONS = [18, 19]
  SCALES     = [0, 2, 4]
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
      Input.new(last, limit - 1), Input.new(outside, nil),
      Input.new("-#{last}", 1 - limit), Input.new("-#{outside}", nil),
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
