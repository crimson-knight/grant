require "../../spec_helper"
require "../../support/statement_recorder"
require "../../../src/grant/composite_primary_key"

# The third truth value survives every negation. An empty set has no
# comparisons and therefore has no unknown result, even for a NULL column.
# A nil in the set asks for the rows without a value.
private def selected_ids(amounts : Array(Grant::Decimal128) | Array(Grant::Decimal128?), negative : Bool) : Array(Int64)
  rows = [nil, Grant::Decimal128.new(20), Grant::Decimal128.parse("0.20")]
  selected = [] of Int64
  rows.each_with_index do |amount, index|
    truth = if amounts.empty?
              false
            elsif amount || amounts.includes?(nil)
              amounts.includes?(amount)
            end
    next if truth.nil?
    selected << index.to_i64 + 1 if truth != negative
  end
  selected
end

private record KeyCondition, operator : Symbol, value : Grant::Columns::Type, set : Array(Grant::Decimal128?), excludes : Bool do
  # The rows it is true for and the rows it is false for. A row in neither has
  # no value to compare.
  def true_ids : Array(Int64)
    selected_ids(set, excludes)
  end

  def false_ids : Array(Int64)
    selected_ids(set, !excludes)
  end
end

# Every operator with a list of each size, one amount, amounts the column
# cannot hold, and nil where the operator takes it.
private def key_conditions : Array(KeyCondition)
  twenty = Grant::Decimal128.new(20)
  misfit = Grant::Decimal128.parse("1.011")
  conditions = [] of KeyCondition
  {eq: false, in: false, neq: true, ltgt: true, nin: true}.each do |operator, negative|
    [[] of Grant::Decimal128, [twenty], [twenty, Grant::Decimal128.parse("0.20")], [misfit], [misfit, twenty]].each do |list|
      excludes = negative && (operator == :nin || !list.empty?)
      conditions << KeyCondition.new(operator, list, list.map(&.as(Grant::Decimal128?)), excludes)
    end
    {twenty, misfit}.each { |amount| conditions << KeyCondition.new(operator, amount, [amount] of Grant::Decimal128?, negative) }
    conditions << KeyCondition.new(operator, nil, [nil] of Grant::Decimal128?, negative) unless operator.in?(:in, :nin)
  end
  conditions
end

{% for digits in [18, 20] %}
  {% parent = "ConditionOwner#{digits}".id; kid = "ConditionChild#{digits}".id; sub = "ConditionSub#{digits}".id; mark = "ConditionMark#{digits}".id; label = "ConditionLabel#{digits}".id %}
  class {{ parent }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table condition_owners_{{ digits }}
    column code : Grant::Decimal128, primary: true, auto: false, precision: {{ digits }}, scale: 2
    has_many :children, class_name: {{ kid }}, primary_key: :code, foreign_key: :owner_code
    has_many :marks, class_name: {{ mark }}, as: :subject, primary_key: :code
    has_many :labels, class_name: {{ label }}, primary_key: :code, foreign_key: :owner_code
  end

  class {{ kid }} < Grant::Base
    include Grant::STI
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table condition_children_{{ digits }}
    column id : Int64, primary: true, auto: false
    column owner_code : Grant::Decimal128?, precision: {{ digits }}, scale: 2
    column type : String
    # The same three rows on an ordinary column: nil, 20 and 2.
    column number : Int64?
  end

  # What a condition selects by itself and after each step that can follow it.
  # An error counts as an answer, by its class.
  {% for column in %w[owner_code number] %}
    private def {{ column.id }}_answers_{{ digits }}(operator : Symbol, value : Grant::Columns::Type, twenty : Grant::Decimal128 | Int64) : Hash(String, String)
      condition = -> { {{ kid }}.where(:{{ column.id }}, operator, value) }
      {
        "nothing" => -> { condition.call },
        "rewhere" => -> { condition.call.rewhere({{ column.id }}: twenty) },
        "merge"   => -> { condition.call.merge({{ kid }}.where({{ column.id }}: twenty)) },
        "unscope" => -> { condition.call.unscope(where: :{{ column.id }}) },
        "invert"  => -> { condition.call.invert_where },
        "not"     => -> { {{ kid }}.all.not { |scope| scope.where(:{{ column.id }}, operator, value) } },
        "or"      => -> { {{ kid }}.where(id: 1_i64).or { |scope| scope.where(:{{ column.id }}, operator, value) } },
      }.transform_values do |relation|
        relation.call.order(:id).ids.to_s
      rescue error
        error.class.name
      end
    end
  {% end %}

  class {{ sub }} < {{ kid }}
  end

  class {{ mark }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table condition_marks_{{ digits }}
    column id : Int64, primary: true, auto: false
    belongs_to :subject, polymorphic: true, foreign_key: subject_id : Grant::Decimal128?, optional: true
  end

  # Has a column with the name of the owner's key.
  class {{ label }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table condition_labels_{{ digits }}
    column id : Int64, primary: true, auto: false
    column owner_code : Grant::Decimal128?, precision: {{ digits }}, scale: 2
    column code : String?
  end

  describe "a rejected condition at precision {{ digits }}" do
    before_all do
      {{ parent }}.migrator.drop_and_create
      {{ kid }}.migrator.drop_and_create
      {{ mark }}.migrator.drop_and_create
      {{ label }}.migrator.drop_and_create
      {{ sub }}.create!(id: 1_i64)
      %w[20 0.20].each_with_index do |text, index|
        amount = Grant::Decimal128.parse(text)
        owner = {{ parent }}.create!(code: amount)
        {{ sub }}.create!(id: index.to_i64 + 2, owner_code: amount, number: index.zero? ? 20_i64 : 2_i64)
        pointer = {{ mark }}.new(id: index.to_i64 + 1)
        pointer.subject = owner
        pointer.save!
        {{ label }}.create!(id: index.to_i64 + 1, owner_code: amount, code: "tag")
      end
    end

    after_all do
      {{ label }}.migrator.drop
      {{ mark }}.migrator.drop
      {{ kid }}.migrator.drop
      {{ parent }}.migrator.drop
    end

    it "answers an amount no row can hold without reading a row" do
      query = {{ kid }}.where(owner_code: "1.011").to_sql
      {% if env("CURRENT_ADAPTER") == "pg" || env("CURRENT_ADAPTER") == "mysql" %}
        plan = [] of String
        {{ kid }}.adapter.with_connection do |db|
          db.query("EXPLAIN #{ {{ env("CURRENT_ADAPTER") == "mysql" ? "FORMAT=TREE " : "" }} }#{query}") do |rows|
            rows.each { plan << rows.read(String) }
          end
        end
        plan.join('\n').should contain({{ env("CURRENT_ADAPTER") == "mysql" ? "Impossible WHERE" : "One-Time Filter: false" }})
      {% else %}
        # SQLite's plan names the table even when the constant NULL ends the
        # statement before the first row, so the form itself is checked here.
        query.should contain(%("owner_code" IS NULL AND NULL))
      {% end %}
    end

    # 38 nines fit a Decimal128 only without decimals, so scaling to the
    # column's two decimals overflows before the precision is compared.
    it "finds nothing for an amount that overflows while it is scaled" do
      huge = Grant::Decimal128.parse("9" * 38)
      expect_raises(Grant::Decimal128::OverflowError) { huge.rescale(2) }

      {{ parent }}.find(huge).should be_nil
      expect_raises(Grant::Querying::NotFound, "No {{ parent }} found where code = #{huge}") { {{ parent }}.find!(huge) }
      {{ parent }}.where(code: huge).to_a.should be_empty
      {{ parent }}.where(code: [huge, Grant::Decimal128.new(20)]).map(&.code).should eq([Grant::Decimal128.parse("20.00")])
    end

    it "keeps NULL unknown through inequality, a negated group, double negation and inversion" do
      rejected = Grant::Decimal128.parse("1.011")
      fit = Grant::Decimal128.new(20)
      lists = [[rejected], [rejected, Grant::Decimal128.parse("0.001")], [rejected, fit], [] of Grant::Decimal128, [fit]]
      lists.each do |values|
        {:in, :nin, :eq, :neq}.each do |op|
          scalar = op.in?(:eq, :neq)
          next if scalar && values.size != 1
          negative = op.in?(:neq, :nin)
          expected = selected_ids(values, negative)
          opposite = selected_ids(values, !negative)
          operand = scalar ? values.first : values
          relation = {{ kid }}.where(:owner_code, op, operand)
          relation.order(:id).ids.should eq(expected)
          relation.invert_where.order(:id).ids.should eq(opposite)
          relation.invert_where.invert_where.order(:id).ids.should eq(expected)
          {{ kid }}.all.not { |scope| scope.where(:owner_code, op, operand) }.order(:id).ids.should eq(opposite)
        end
        {{ kid }}.where(owner_code: values).order(:id).ids.should eq(selected_ids(values, false))
        {{ kid }}.where.not(owner_code: values).order(:id).ids.should eq(selected_ids(values, true))
        {{ kid }}.where.not_in(:owner_code, values).order(:id).ids.should eq(selected_ids(values, true))
      end
      {{ kid }}.where(owner_code: [fit, nil]).order(:id).ids.should eq([1, 2])
      {{ kid }}.where(owner_code: [rejected, nil]).ids.should eq([1])
      {{ kid }}.where.not(owner_code: [fit, nil]).ids.should eq([3])
      {{ kid }}.where.not(owner_code: rejected).order(:id).ids.should eq([2, 3])
      {{ kid }}.where.not(:owner_code, rejected).order(:id).ids.should eq([2, 3])
      {{ sub }}.where(owner_code: rejected).to_a.should be_empty
      {{ sub }}.where(owner_code: "1.011").to_a.should be_empty
      {{ sub }}.where(owner_code: [fit, rejected]).ids.should eq([2])
      {{ kid }}.exists?(owner_code: [fit, rejected]).should be_true
      # Beside another condition: false gives way to it, unknown stays unknown.
      {{ kid }}.where(id: 3_i64).or(owner_code: rejected).order(:id).ids.should eq([3])
      {{ kid }}.where(id: [1_i64, 2_i64]).where(owner_code: rejected).ids.should be_empty
      {{ kid }}.all.not { |scope| scope.where(id: 3_i64).or(owner_code: rejected) }.order(:id).ids.should eq([2])
      {{ kid }}.all.not { |scope| scope.where(id: 1_i64).where(owner_code: rejected) }.order(:id).ids.should eq([2, 3])
      {{ parent }}.find([rejected, fit]).map(&.code).should eq([fit])
      {{ kid }}.transaction do
        {{ kid }}.where.not(owner_code: rejected).delete_all
        {{ kid }}.all.ids.should eq([1])
        raise Grant::Transaction::Rollback.new
      end
    end

    # Every operator that takes a list, with a list and with one amount, after
    # AND and after OR.
    {% for op in %w[eq in neq ltgt nin] %}
      it "selects the same rows as a plain set for :{{ op.id }}" do
        misfit = Grant::Decimal128.parse("1.011")
        fit = Grant::Decimal128.new(20)
        small = Grant::Decimal128.parse("0.20")
        negative = {{ %w[neq ltgt nin].includes?(op) }}
        check = ->(relation : Grant::Query::Builder({{ kid }}), beside : Grant::Query::Builder({{ kid }}), expected : Array(Int64)) do
          relation.order(:id).ids.should eq(expected & [1_i64, 2_i64])
          beside.order(:id).ids.should eq((expected | [3_i64]).sort!)
          nil
        end

        [[misfit], [misfit, Grant::Decimal128.parse("0.001")], [misfit, fit], [fit], [fit, small], [] of Grant::Decimal128].each do |set|
          # An empty list after :neq and :ltgt selects no row, as on every other
          # column; that answer is to change for all columns together.
          excludes = negative && !(set.empty? && {{ op != "nin" }})
          expected = selected_ids(set, excludes)
          {set, set.map(&.to_s)}.each do |list|
            {{ kid }}.where(:owner_code, :{{ op.id }}, list).order(:id).ids.should eq(expected)
            check.call({{ kid }}.where(id: [1_i64, 2_i64]).and(:owner_code, :{{ op.id }}, list), {{ kid }}.where(id: 3_i64).or(:owner_code, :{{ op.id }}, list), expected)
            {{ kid }}.all.not { |scope| scope.where(:owner_code, :{{ op.id }}, list) }.order(:id).ids.should eq(selected_ids(set, !excludes))
            {% if op == "neq" %}
              {{ kid }}.where.not(:owner_code, list).order(:id).ids.should eq(expected)
            {% end %}
          end
        end

        {% unless %w[in nin].includes?(op) %}
          {misfit, fit}.each do |amount|
            check.call({{ kid }}.where(id: [1_i64, 2_i64]).and(:owner_code, :{{ op.id }}, amount), {{ kid }}.where(id: 3_i64).or(:owner_code, :{{ op.id }}, amount), selected_ids([amount], negative))
          end
        {% end %}
      end
    {% end %}

    # An ordinary column says what each list or single amount answers, alone and
    # after the next step. Where it refuses the list with an error, the rows are
    # calculated from the set.
    it "answers a list of every size as an Int64 column does" do
      twenty = Grant::Decimal128.new(20)
      two = [twenty, Grant::Decimal128.parse("0.20")]
      sizes = {
        {[] of Grant::Decimal128, { {[] of Grant::Decimal128, [] of String}, [] of Int64 } },
        {[twenty], { {[twenty], ["20"]}, [20_i64] } },
        {two, { {two, ["20.0", "0.2"]}, [20_i64, 2_i64] } },
        {[twenty], { {twenty, "20"}, 20_i64 } },
      }
      differences = [] of String
      {% for op in %w[eq in neq ltgt nin] %}
        sizes.each do |set, (amounts, numbers)|
          excludes = {{ %w[neq ltgt nin].includes?(op) }} && !(set.empty? && {{ op != "nin" }})
          rows = selected_ids(set, excludes)
          calculated = {
            "nothing" => rows,
            "invert"  => selected_ids(set, !excludes),
            "not"     => selected_ids(set, !excludes),
            "or"      => (rows | [1_i64]).sort!,
          }
          ordinary = number_answers_{{ digits }}(:{{ op.id }}, numbers, 20_i64)
          amounts.each do |amount|
            owner_code_answers_{{ digits }}(:{{ op.id }}, amount, twenty).each do |step, answer|
              expected = ordinary[step]
              expected = calculated[step].to_s unless expected.starts_with?('[')
              differences << "{{ op.id }} #{amount} #{step}: #{answer}, expected #{expected}" unless answer == expected
            end
          end
        end
      {% end %}
      differences.should eq([] of String)
    end

    # What the key condition needs must not change its neighbor in the block.
    it "answers beside each kind of condition in the same block" do
      neighbors = [
        { {:number, :eq, 20_i64}, [2_i64], [3_i64]},
        { {"number + 0", :lteq, 2_i64}, [3_i64], [2_i64]},
        { {:id, :in, 1_i64}, [1_i64], [2_i64, 3_i64]},
      ]
      differences = [] of String
      key_conditions.each do |key|
        neighbors.each do |(field, operator, value), true_ids, false_ids|
          {true, false}.each do |key_first|
            block = ->(scope : Grant::Query::Builder({{ kid }})) do
              if key_first
                scope.where(:owner_code, key.operator, key.value).where(field, operator, value)
              else
                scope.where(field, operator, value).where(:owner_code, key.operator, key.value)
              end
            end
            {
              "not" => { {{ kid }}.all.not { |scope| block.call(scope) }, key.false_ids | false_ids},
              "or"  => { {{ kid }}.where(id: 1_i64).or { |scope| block.call(scope) }, [1_i64] | (key.true_ids & true_ids)},
            }.each do |form, (relation, expected)|
              answer = relation.order(:id).ids
              differences << "#{form} #{key.operator} #{key.value} #{field} #{key_first}: #{answer}, expected #{expected.sort}" unless answer == expected.sort
            end
          end
        end
      end
      differences.should eq([] of String)
    end

    it "names the key's own table when a later join brings a column of the same name" do
      codes = {2_i64 => Grant::Decimal128.new(20), 3_i64 => Grant::Decimal128.parse("0.20")}
      checked = 0
      key_conditions.each do |key|
        next unless key.value.nil? || key.value.is_a?(Array) || key.operator == :ltgt
        relation = {{ parent }}.all.not { |scope| scope.where(:code, key.operator, key.value) }.joins(:labels)
        expected = (key.false_ids - [1_i64]).map { |id| codes[id] }.sort!
        relation.to_a.compact_map(&.code).sort!.should eq(expected)
        checked += 1
      end
      checked.should eq(30)
    end

    it "answers beside a joined column in the same block" do
      codes = {2_i64 => Grant::Decimal128.new(20), 3_i64 => Grant::Decimal128.parse("0.20")}
      differences = [] of String
      key_conditions.each do |key|
        block = ->(scope : Grant::Query::Builder({{ parent }})) do
          scope.where(:code, key.operator, key.value).where("condition_children_{{ digits }}.id", :gt, 2_i64)
        end
        {
          "not" => { {{ parent }}.joins(:children).not { |scope| block.call(scope) }, (key.false_ids | [2_i64]) - [1_i64]},
          "or"  => { {{ parent }}.joins(:children).where(code: codes[2_i64]).or { |scope| block.call(scope) }, [2_i64] | (key.true_ids & [3_i64])},
        }.each do |form, (relation, expected)|
          answer = relation.to_a.compact_map(&.code).sort!
          amounts = expected.map { |id| codes[id] }.sort!
          differences << "#{form} #{key.operator} #{key.value}: #{answer}, expected #{amounts}" unless answer == amounts
        end
      end
      differences.should eq([] of String)
    end

    it "selects the same rows as a plain set for a list with nil" do
      misfit = Grant::Decimal128.parse("1.011")
      fit = Grant::Decimal128.new(20)
      [[nil] of Grant::Decimal128?, [misfit, nil], [fit, nil], [misfit, fit, nil]].each do |set|
        inside = selected_ids(set, false)
        outside = selected_ids(set, true)
        {{ kid }}.where(owner_code: set).order(:id).ids.should eq(inside)
        {{ kid }}.where(id: [1_i64, 2_i64]).where(owner_code: set).order(:id).ids.should eq(inside & [1_i64, 2_i64])
        {{ kid }}.where(id: 3_i64).or(owner_code: set).order(:id).ids.should eq((inside | [3_i64]).sort!)
        {{ kid }}.where.not(owner_code: set).order(:id).ids.should eq(outside)
        {{ kid }}.where(id: [1_i64, 2_i64]).where.not(owner_code: set).order(:id).ids.should eq(outside & [1_i64, 2_i64])
        {{ kid }}.where.not_in(:owner_code, set).order(:id).ids.should eq(outside)
      end
    end

    it "retains the amount and column across scope operations" do
      bad = Grant::Decimal128.parse("1.011")
      good = Grant::Decimal128.new(20)
      scope = {{ kid }}.where(owner_code: bad)
      scope.scope_attributes["owner_code"].should eq(bad)
      scope.rewhere(owner_code: good).ids.should eq([2])
      scope.unscope(where: :owner_code).order(:id).ids.should eq([1, 2, 3])
      scope.merge({{ kid }}.where(owner_code: good)).ids.should eq([2])
      {{ kid }}.where(owner_code: good).merge(scope).ids.should be_empty
      scope.invert_where.unscope(where: :owner_code).order(:id).ids.should eq([1, 2, 3])
      {{ kid }}.where.not(owner_code: bad).rewhere(owner_code: good).ids.should eq([2])
      {{ kid }}.all.not { |query| query.where(owner_code: bad) }.unscope(where: :owner_code).count.should eq(3)
      {{ kid }}.where(id: 3_i64).or { |query| query.where(owner_code: [bad, good]) }.order(:id).ids.should eq([2, 3])
      scope.only(:where).ids.should be_empty
      scope.except(:where).order(:id).ids.should eq([1, 2, 3])
      scope.or({{ kid }}.where(id: 3_i64)).ids.should eq([3])
      scope.where_fields.size.should eq(1)
      scope.to_sql.should contain("owner_code")
      scope.cache_key.should_not eq({{ kid }}.all.cache_key)
    end

    it "rejects creation before a row can lose its foreign key" do
      bad = Grant::Decimal128.parse("1.011")
      scope = {{ kid }}.where(owner_code: bad)
      before = {{ kid }}.order(:id).to_a.map { |row| {row.id, row.owner_code} }
      message = "rounding would drop a nonzero digit"
      expect_raises(Grant::Decimal128::InexactError, message) { scope.first_or_create(id: 90_i64) }
      expect_raises(Grant::Decimal128::InexactError, message) { scope.first_or_initialize(id: 91_i64) }
      expect_raises(Grant::Decimal128::InexactError, message) { scope.build(id: 92_i64) }
      expect_raises(Grant::Decimal128::InexactError, message) { scope.create(id: 93_i64) }
      expect_raises(Grant::Decimal128::InexactError, message) { {{ kid }}.find_or_create_by(owner_code: bad, id: 94_i64) }
      expect_raises(Grant::Decimal128::InexactError, message) { {{ kid }}.find_or_create_by!(owner_code: bad, id: 95_i64) }
      expect_raises(Grant::Decimal128::InexactError, message) { {{ kid }}.find_or_initialize_by(owner_code: bad, id: 96_i64) }
      large = {{ kid }}.where(owner_code: Grant::Decimal128.new(10_i64 ** {{ digits - 2 }}))
      large.create(id: 97_i64).errors.map(&.to_s).join.should contain("has precision {{ digits }} and scale 2")
      expect_raises(Grant::RecordInvalid, "has precision {{ digits }} and scale 2") { large.create!(id: 97_i64) }
      scope.build(id: 98_i64, owner_code: Grant::Decimal128.new(20)).owner_code.should eq(Grant::Decimal128.new(20))
      {{ kid }}.order(:id).to_a.map { |row| {row.id, row.owner_code} }.should eq(before)
    end

    it "agrees on polymorphic subjects and their inverse across scales" do
      expected = [Grant::Decimal128.new(20), Grant::Decimal128.parse("0.20")]
      {% for route in ["all", "preload(:subject)", "includes(:subject)"] %}
        {{ mark }}.{{ route.id }}.order(:id).to_a.map { |pointer| pointer.subject.as?({{ parent }}).try(&.code) }.should eq(expected)
      {% end %}
      {{ parent }}.preload(:marks).to_a.each do |owner|
        owner.marks.map(&.subject_id).should eq([owner.code])
      end
    end

    it "keeps one statement for a join with matching declarations" do
      sql = StatementRecorder.statements { {{ parent }}.joins(:children).to_a.size.should eq(2) }
      StatementRecorder.count(sql, "SELECT", "condition_owners_{{ digits }}").should eq(1)
    end
  end
{% end %}

class FineOwner < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table fine_owners
  column code : Grant::Decimal128, primary: true, auto: false, precision: 18, scale: 4
  # An ordinary amount that shares its name with the foreign key of CoarseChild.
  column owner_code : Grant::Decimal128?, precision: 18, scale: 2
  column reference : Grant::Decimal128?, precision: 18, scale: 2
  has_many :referrers, class_name: CoarseChild, primary_key: :reference, foreign_key: :reference_code
  has_many :children, class_name: CoarseChild, primary_key: :code, foreign_key: :owner_code
  has_many :impossible_children, -> { where(owner_code: Grant::Decimal128.parse("1.011")) }, class_name: CoarseChild, primary_key: :code, foreign_key: :owner_code
end

class CoarseChild < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table coarse_children
  column id : Int64, primary: true, auto: false
  column owner_code : Grant::Decimal128?, precision: 18, scale: 2
  column reference_code : Grant::Decimal128?, precision: 18, scale: 2
  # No association names this amount.
  column price : Grant::Decimal128?, precision: 20, scale: 2
  belongs_to :owner, class_name: FineOwner, foreign_key: :owner_code, primary_key: :code, optional: true
end

describe "an amount that only the owner's column can hold" do
  before_all do
    FineOwner.migrator.drop_and_create
    CoarseChild.migrator.drop_and_create
    {"20", "0.20", "1.011"}.each { |text| FineOwner.create!(code: Grant::Decimal128.parse(text)) }
    CoarseChild.create!(id: 1_i64)
    CoarseChild.create!(id: 2_i64, owner_code: Grant::Decimal128.new(20))
    CoarseChild.create!(id: 3_i64, owner_code: Grant::Decimal128.parse("0.20"))
  end

  after_all do
    CoarseChild.migrator.drop
    FineOwner.migrator.drop
  end

  it "reads an amount as a key only on the model and column an association names" do
    FineOwner.where(code: Grant::Decimal128.new(20)).update_all(reference: Grant::Decimal128.parse("7.50"))
    FineOwner.where(reference: "7.500").map(&.code).should eq([Grant::Decimal128.new(20)])
    FineOwner.where(reference: "bad").to_a.should be_empty
    CoarseChild.where(owner_code: "bad").to_a.should be_empty
    expect_raises(Grant::Decimal128::ParseError, "is not a decimal number") { FineOwner.where(owner_code: "bad").to_a }
  end

  it "keeps the condition of an association scope beside a raw clause" do
    owner = FineOwner.find!("20")
    owner.children.all("AND id > 0").map(&.id).should eq([2])
    owner.impossible_children.all("AND id > 0").should be_empty
    owner.impossible_children.to_a.should be_empty
  end

  it "matches set values in a negated list after or" do
    impossible = [Grant::Decimal128.parse("1.011")]
    CoarseChild.where(id: 2_i64).or_in!(:owner_code, impossible).order(:id).ids.should eq([2])
    CoarseChild.where(id: 2_i64).or_in!(:owner_code, impossible, negated: true).order(:id).ids.should eq([2, 3])
  end

  it "keeps NULL unknown when a record's key does not fit" do
    owner = FineOwner.find!("1.011")
    CoarseChild.where(owner: owner).ids.should be_empty
    CoarseChild.where(owner: [owner]).ids.should be_empty
    CoarseChild.where.not(owner: owner).order(:id).ids.should eq([2, 3])
    CoarseChild.all.not { |scope| scope.where(owner: [owner]) }.order(:id).ids.should eq([2, 3])
  end

  {% for column in %w[owner_code price] %}
    it "reports text that does not fit {{ column.id }} on the new record, whichever way it is built" do
      amount = Grant::Decimal128.parse("1.011")
      {"1.011" => "has more fractional digits", "1#{"0" * 20}" => "does not fit"}.each do |text, reason|
        scope = CoarseChild.where(id: 91_i64)
        records = [
          scope.build({{ column.id }}: text),
          scope.create({{ column.id }}: text),
          scope.create({ "{{ column.id }}" => text } of Symbol | String => Grant::Columns::Type),
          scope.first_or_create({{ column.id }}: text),
          scope.first_or_initialize({{ column.id }}: text),
          scope.create_with({{ column.id }}: text).create(id: 91_i64),
          scope.create_with({{ column.id }}: text).first_or_create(id: 91_i64),
          scope.find_or_create_by({{ column.id }}: text),
          scope.find_or_initialize_by({{ column.id }}: text),
          scope.create_or_find_by({{ column.id }}: text),
          scope.where({{ column.id }}: text).create(id: 91_i64),
          CoarseChild.find_or_create_by(id: 91_i64, {{ column.id }}: text),
          CoarseChild.find_or_initialize_by(id: 91_i64, {{ column.id }}: text),
          CoarseChild.create(id: 91_i64, {{ column.id }}: text),
        ]
        records.each do |record|
          record.persisted?.should be_false
          record.errors.map(&.to_s).join.should contain(reason)
        end
        expect_raises(Grant::RecordInvalid, reason) { scope.create!({{ column.id }}: text) }
        expect_raises(Grant::RecordInvalid, reason) { scope.first_or_create!({{ column.id }}: text) }
        expect_raises(Grant::RecordInvalid, reason) { scope.find_or_create_by!({{ column.id }}: text) }
        expect_raises(Grant::RecordInvalid, reason) { CoarseChild.find_or_create_by!(id: 91_i64, {{ column.id }}: text) }
      end
      CoarseChild.where(id: 91_i64).create({{ column.id }}: amount).errors.size.should eq(1)
      CoarseChild.create_with({{ column.id }}: amount).create(id: 91_i64).errors.size.should eq(1)
      expect_raises(Grant::Decimal128::InexactError) { CoarseChild.where(id: 91_i64).find_or_create_by({{ column.id }}: amount) }
      expect_raises(Grant::Decimal128::InexactError) { CoarseChild.where({{ column.id }}: amount).create(id: 91_i64) }
      CoarseChild.order(:id).ids.should eq([1, 2, 3])
    end
  {% end %}

  # A money column refuses the amount in the condition itself. A decimal column
  # reads it as a value no row holds, so the creation has to refuse it.
  {% for column in %w[owner_code price] %}
    {% for road in ["where(#{column.id}: money).create(id: 92_i64)", "where(id: 92_i64).find_or_create_by(#{column.id}: money)", "find_or_create_by(id: 92_i64, #{column.id}: money)"] %}
      it "refuses to round money given to {{ road.id }}" do
        money = Grant::Money.new("1.011", "USD")
        expect_raises(Grant::Decimal128::InexactError, "rounding would drop a nonzero digit") { CoarseChild.{{ road.id }} }
        CoarseChild.order(:id).ids.should eq([1, 2, 3])
      end
    {% end %}
  {% end %}
end

# The first owner is found by its decimal key. The second one is found by an
# integer, and its children name its decimal column.
{% for shape in [[18, "code"], [20, "id"]] %}
  {% digits = shape[0]; key = shape[1]; owner = "NestedKeyOwner#{digits}".id; item = "NestedKeyItem#{digits}".id %}
  class {{ owner }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table nested_key_owners_{{ digits }}
    {% if key == "id" %}
      column id : Int64, primary: true, auto: false
      column code : Grant::Decimal128, precision: {{ digits }}, scale: 2
    {% else %}
      column code : Grant::Decimal128, primary: true, auto: false, precision: {{ digits }}, scale: 2
    {% end %}
    has_many :items, class_name: {{ item }}, primary_key: :code, foreign_key: :owner_code
    accepts_nested_attributes_for items : {{ item }}
    enable_nested_saves
  end

  class {{ item }} < Grant::Base
    class_getter validated_keys = [] of Grant::Decimal128?
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table nested_key_items_{{ digits }}
    column id : Int64, primary: true
    column owner_code : Grant::Decimal128?, precision: {{ digits }}, scale: 2
    column label : String?
    validate "the key is recorded" do |item|
      validated_keys << item.owner_code
      true
    end
  end

  describe "a new child in the nested attributes of a decimal key at precision {{ digits }}" do
    before_each do
      {{ owner }}.migrator.drop_and_create
      {{ item }}.migrator.drop_and_create
      {{ owner }}.create!({% if key == "id" %}id: 7_i64, {% end %}code: Grant::Decimal128.new(20))
      {{ item }}.validated_keys.clear
    end

    after_each do
      {{ item }}.migrator.drop
      {{ owner }}.migrator.drop
    end

    it "is validated with the key of its owner" do
      parent = {{ owner }}.first!
      parent.items_attributes = [{label: "new"}]
      parent.valid?.should be_true
      {{ item }}.validated_keys.should eq([Grant::Decimal128.parse("20.00")])
    end

    it "is stored with the key of its owner in the form of its column" do
      parent = {{ owner }}.first!
      parent.items_attributes = [{label: "new"}]
      parent.save!
      stored = {{ item }}.adapter.with_connection do |db|
        db.query_one("SELECT CAST(owner_code AS {{ (env("CURRENT_ADAPTER") == "mysql" ? "CHAR" : "TEXT").id }}) FROM nested_key_items_{{ digits }}", as: String)
      end
      stored.should eq(CURRENT_ADAPTER == "sqlite" && {{ digits }} == 18 ? "2000" : "20.00")
      {{ owner }}.first!.items.to_a.map(&.label).should eq(["new"])
    end
  end
{% end %}

class MixedPricePair < Grant::Base
  include Grant::CompositePrimaryKey
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table mixed_price_pairs
  column shop : String, primary: true, auto: false
  column code : Grant::Decimal128, precision: 18, scale: 2, primary: true, auto: false
  composite_primary_key shop, code
end

describe "a decimal in the second part of a composite key" do
  it "preserves the ordinary part and excludes only the inexact tuple" do
    MixedPricePair.migrator.drop_and_create
    bad = Grant::Decimal128.parse("1.011")
    MixedPricePair.create!(shop: "1", code: Grant::Decimal128.new(20))
    MixedPricePair.find(shop: "1", code: bad).should be_nil
    MixedPricePair.where(code: bad).to_a.should be_empty
    MixedPricePair.all.find_keys([{"1", "1.011"}, {"1", "20.000"}]).map(&.shop).should eq(["1"])
    if CURRENT_ADAPTER == "sqlite"
      MixedPricePair.all.find_keys([{1, "20"}]).map(&.shop).should eq(["1"])
    end
  ensure
    MixedPricePair.migrator.drop
  end
end

{% for pair in [[18, 20], [20, 18]] %}
  {% parent = "WholeOwner#{pair[0]}".id; child = "WholeChild#{pair[0]}".id %}
  class {{ parent }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table whole_owners_{{ pair[0] }}
    column code : Grant::Decimal128, precision: {{ pair[0] }}, scale: 0, primary: true, auto: false
    has_many :children, class_name: {{ child }}, primary_key: :code, foreign_key: :owner_code
    has_many :linked, class_name: {{ parent }}, through: :children, source: :owner
    has_many :back_links, class_name: {{ child }}, through: :linked, source: :children
  end

  class {{ child }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table whole_children_{{ pair[0] }}
    column id : Int64, primary: true, auto: false
    column owner_code : Grant::Decimal128?, precision: {{ pair[1] }}, scale: 0
    belongs_to :owner, class_name: {{ parent }}, foreign_key: :owner_code, primary_key: :code, optional: true
  end

  describe "whole keys from {{ pair[0] }} digits to {{ pair[1] }}" do
    it "joins adjacent whole numbers exactly beyond floating-point precision" do
      {{ parent }}.migrator.drop_and_create
      {{ child }}.migrator.drop_and_create
      amounts = %w[20 9007199254740992 9007199254740993 999999999999999998 999999999999999999].map { |text| Grant::Decimal128.parse(text) }
      amounts.each_with_index do |amount, index|
        {{ parent }}.create!(code: amount)
        {{ child }}.create!(id: index.to_i64 + 1, owner_code: amount)
      end
      {{ child }}.create!(id: 6_i64)
      {{ child }}.where.missing(:owner).ids.should eq([6])
      {{ child }}.where.associated(:owner).order(:id).ids.should eq([1, 2, 3, 4, 5])
      {{ parent }}.where.has(:children).count.should eq(5)
      {{ child }}.left_joins(:owner).order(:id).to_a.map(&.id).should eq([1, 2, 3, 4, 5, 6])
      amounts.each_with_index do |amount, index|
        id = index.to_i64 + 1
        {{ parent }}.joins(:children).where("whole_children_{{ pair[0] }}.id = ?", id).to_a.map(&.code).should eq([amount])
        owner = {{ parent }}.find!(amount)
        owner.linked.to_a.map(&.code).should eq([amount])
        owner.back_links.to_a.map(&.id).should eq([id])
      end
    ensure
      {{ child }}.migrator.drop
      {{ parent }}.migrator.drop
    end
  end
{% end %}
