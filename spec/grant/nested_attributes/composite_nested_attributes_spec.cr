require "../../support/test_connection"
require "../../support/composite_sql_recorder"

# Issue #766: nested attributes on associations whose foreign key has two or
# three columns, on the adapter of the run. The rules stand at the top of
# src/grant/nested_attributes/ownership.cr; the walk over all states is in
# submission_owner_walk_spec.cr.
module CompositeNested
  alias Fields = Hash(String, Grant::Columns::Type)

  # A key of two texts, never stored.
  class Shelf < Grant::Base
    connection sqlite
    table composite_nested_shelves
    column room : String, primary: true, auto: false
    column place : String, primary: true, auto: false
    include Grant::CompositePrimaryKey
    composite_primary_key room, place
  end

  {% begin %}
    {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}

    # A foreign key of one column that is a part of the record's own key.
    class Slot < Grant::Base
      connection {{ adapter }}
      table composite_nested_slots
      column box_id : Int64, primary: true, auto: false
      column place : Int64, primary: true, auto: false
      column sku : String?
      include Grant::CompositePrimaryKey
      composite_primary_key box_id, place
    end

    class Box < Grant::Base
      connection {{ adapter }}
      table composite_nested_boxes
      column id : Int64, primary: true
      column sku : String?
      has_many :slots, class_name: Slot, foreign_key: :box_id
      accepts_nested_attributes_for slots : Slot
      enable_nested_saves
    end
  {% end %}

  {% for size, columns in {"Two" => %w(shop_id order_no), "Three" => %w(shop_id year order_no)} %}
    {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}
    module {{ size.id }}
      KEY = {{ columns }}

      class Line < Grant::Base
        connection {{ adapter }}
        table composite_nested_lines_{{ size.downcase.id }}
        column id : Int64, primary: true
        {% for column in columns %}
          column {{ column.id }} : Int64?
        {% end %}
        column sku : String?
        belongs_to :order, class_name: Order, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        accepts_nested_attributes_for order : Order, allow_destroy: true, reject_if: :all_blank
        enable_nested_saves
        validates_length_of :sku, maximum: 8, allow_nil: true
      end

      # A record with a key of several columns of its own, one of them NOT NULL
      # and shared with the key that it links to.
      class Label < Grant::Base
        connection {{ adapter }}
        table composite_nested_labels_{{ size.downcase.id }}
        {% for column in columns %}
          column {{ column.id }} : Int64, primary: true, auto: false
        {% end %}
        column place : Int64, primary: true, auto: false
        column sku : String?
        include Grant::CompositePrimaryKey
        composite_primary_key {{ columns.map(&.id).splat }}, place
      end

      class Order < Grant::Base
        connection {{ adapter }}
        table composite_nested_orders_{{ size.downcase.id }}
        {% for column in columns %}
          column {{ column.id }} : Int64, primary: true, auto: false
        {% end %}
        column sku : String?
        include Grant::CompositePrimaryKey
        composite_primary_key {{ columns.map(&.id).splat }}
        has_many :lines, class_name: Line, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        has_many :labels, class_name: Label, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        has_one :first_line, class_name: Line, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        has_one :big_line, ->{ where(sku: "big") }, class_name: Line, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        accepts_nested_attributes_for big_line : Line
        accepts_nested_attributes_for lines : Line, allow_destroy: true, reject_if: :all_blank
        accepts_nested_attributes_for labels : Label, allow_destroy: true
        accepts_nested_attributes_for first_line : Line, allow_destroy: true, reject_if: :all_blank
        enable_nested_saves
        validates_length_of :sku, maximum: 8, allow_nil: true
      end

      # The same tables with update_only.
      class Receipt < Grant::Base
        connection {{ adapter }}
        table composite_nested_orders_{{ size.downcase.id }}
        {% for column in columns %}
          column {{ column.id }} : Int64, primary: true, auto: false
        {% end %}
        column sku : String?
        include Grant::CompositePrimaryKey
        composite_primary_key {{ columns.map(&.id).splat }}
        has_one :line, class_name: Line, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        accepts_nested_attributes_for line : Line, update_only: true, allow_destroy: true
        enable_nested_saves
      end

      class Slip < Grant::Base
        connection {{ adapter }}
        table composite_nested_lines_{{ size.downcase.id }}
        column id : Int64, primary: true
        {% for column in columns %}
          column {{ column.id }} : Int64?
        {% end %}
        column sku : String?
        belongs_to :order, class_name: Order, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }
        accepts_nested_attributes_for order : Order, update_only: true
        enable_nested_saves
      end

      # An order that is known by columns other than its primary key.
      class Draft < Grant::Base
        connection {{ adapter }}
        table composite_nested_drafts_{{ size.downcase.id }}
        column id : Int64, primary: true
        {% for column in columns %}
          column {{ column.id }} : Int64?
        {% end %}
        has_many :lines, class_name: Line, foreign_key: { {{ columns.map(&.id.symbolize).splat }} }, primary_key: { {{ columns.map(&.id.symbolize).splat }} }
        accepts_nested_attributes_for lines : Line
        enable_nested_saves
      end

      # The key of all ones, with a 9 in each column that *shared* leaves out.
      def self.key(shared : Int32 = (1 << KEY.size) - 1) : Fields
        KEY.each_with_index.to_h { |column, index| {column, (shared.bit(index) == 1 ? 1_i64 : 9_i64).as(Grant::Columns::Type)} }
      end

      # Every set of key columns that another owner can share, but not all.
      def self.each_other(& : Fields ->) : Nil
        ((1 << KEY.size) - 1).times { |shared| yield key(shared) }
      end

      def self.stored(model : T.class, fields : Fields, sku : String? = nil) : T forall T
        record = T.new
        record.set_attributes(fields.merge({"sku" => sku}))
        record.save!
        record
      end

      def self.link(record : Grant::Base) : Array(Grant::Columns::Type)
        KEY.map { |column| record.read_attribute(column) }
      end

      # All orders and lines as text, to see that nothing else changed.
      def self.rows : Array(String)
        (Order.all.to_a.map { |order| "order #{link(order)} #{order.sku}" } +
          Line.all.to_a.map { |line| "line #{line.id} #{link(line)} #{line.sku}" }).sort
      end

      def self.with_tables(& : ->) : Nil
        TestConnection.ensure_registered
        {% for model in %w(Line Label Order Draft) %}
          {{ model.id }}.migrator.drop_and_create
        {% end %}
        yield
      ensure
        {% for model in %w(Line Label Order Draft) %}
          {{ model.id }}.migrator.drop
        {% end %}
      end
    end
  {% end %}
end

{% for size in %w(Two Three) %}
  describe "nested attributes with a foreign key of {{ size.downcase.id }} columns (#766)" do
    around_each { |example| CompositeNested::{{ size.id }}.with_tables { example.run } }

    {% keys = "CompositeNested::#{size.id}".id %}

    describe "has_many" do
      it "stores the lines of a new and of a stored order with every key column" do
        order = {{ keys }}::Order.new
        order.set_attributes({{ keys }}.key)
        order.lines_attributes = [{sku: "new"}, {sku: ""}]
        order.save.should be_true
        order.lines_attributes = {sku: "later"}
        order.save.should be_true
        lines = {{ keys }}::Line.order(id: :asc).to_a
        lines.map(&.sku).should eq(["new", "later"])
        lines.map { |line| {{ keys }}.link(line) }.uniq!.should eq([{{ keys }}.key.values])
      end

      it "updates and destroys lines by id, read or loaded" do
        [false, true].each do |loaded|
          {{ keys }}::Order.clear
          order = {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key)
          kept, gone = %w(kept gone).map { |sku| {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key, sku) }
          order = {{ keys }}::Order.includes(:lines).first! if loaded
          order.lines_attributes = [{"id" => kept.id, "sku" => "edited"}, {"id" => gone.id, "_destroy" => true}]
          order.save.should be_true
          {{ keys }}::Line.all.to_a.map { |line| {line.id, line.sku} }.should eq([{kept.id, "edited"}])
          {{ keys }}::Line.clear
        end
      end

      it "reports an invalid line on the order and stores neither" do
        order = {{ keys }}::Order.new
        order.set_attributes({{ keys }}.key)
        order.lines_attributes = {sku: "far too long"}
        order.save.should be_false
        order.errors["lines.sku"].size.should eq(1)
        {{ keys }}.rows.should be_empty
      end

      it "finds records with a key of several columns by its text" do
        order = {{ keys }}::Order.new
        order.set_attributes({{ keys }}.key)
        order.labels_attributes = [{place: 1_i64, sku: "a"}, {place: 2_i64, sku: "b"}]
        order.save.should be_true
        first, second = {{ keys }}::Label.order(place: :asc).to_a
        order.labels_attributes = [{"id" => first.to_param, "sku" => "edited"}, {"id" => second.to_param, "_destroy" => "1"}]
        order.save.should be_true
        {{ keys }}::Label.all.to_a.map { |label| {label.place, label.sku} }.should eq([{1, "edited"}])
        expect_raises(Grant::RecordNotFound, /_no-place=1 for/) { order.labels_attributes = {id: 1_i64, sku: "x"} }
      end

      it "keeps a line out while a referenced column is empty" do
        draft = {{ keys }}::Draft.new
        draft.set_attributes({{ keys }}.key.merge({"order_no" => nil}))
        draft.lines_attributes = {sku: "waits"}
        draft.save
        draft.errors["lines"].should eq(["Nested record cannot be stored while the key of this record is incomplete"])
        {{ keys }}::Line.count.should eq(0)
        draft.order_no = 1_i64
        draft.save.should be_true
        {{ keys }}.link({{ keys }}::Line.first!).should eq({{ keys }}.key.values)
      end
    end

    describe "has_one" do
      it "stores, updates by id and destroys the line with every key column" do
        order = {{ keys }}::Order.new
        order.set_attributes({{ keys }}.key)
        order.first_line_attributes = {sku: ""}
        order.save.should be_true
        {{ keys }}::Line.count.should eq(0)
        order.first_line_attributes = {sku: "new"}
        order.save.should be_true
        line = {{ keys }}::Line.first!
        {{ keys }}.link(line).should eq({{ keys }}.key.values)
        order.first_line_attributes = {"id" => line.id.to_s, "sku" => "edited"}
        order.save.should be_true
        line.reload.sku.should eq("edited")
        order.first_line_attributes = {"id" => line.id, "_destroy" => true}
        order.save.should be_true
        {{ keys }}::Line.count.should eq(0)
      end

      it "finds only a line that the scope of the association lets in" do
        order = {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key)
        small, big = %w(small big).map { |sku| {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key, sku) }
        expect_raises(Grant::RecordNotFound) { order.big_line_attributes = {"id" => small.id, "sku" => "taken"} }
        order.big_line_attributes = {"id" => big.id, "sku" => "bigger"}
        order.save.should be_true
        {small.reload.sku, big.reload.sku}.should eq({"small", "bigger"})
      end

      it "updates only the order's own line with update_only" do
        {{ keys }}.each_other { |key| {{ keys }}.stored({{ keys }}::Line, key, "other") }
        receipt = {{ keys }}.stored({{ keys }}::Receipt, {{ keys }}.key)
        receipt.line_attributes = {sku: "none"}
        receipt.save
        receipt.errors["line"].should eq([Grant::NestedAttributes::NOTHING_TO_UPDATE])
        {{ keys }}::Line.where(sku: "none").count.should eq(0)
        own = {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key, "own")
        receipt = {{ keys }}::Receipt.first!
        receipt.line_attributes = {sku: "edited"}
        receipt.save.should be_true
        own.reload.sku.should eq("edited")
        {{ keys }}::Line.where(sku: "other").count.should eq((1 << {{ keys }}::KEY.size) - 1)
      end
    end

    describe "belongs_to" do
      it "stores a new order and gives the line every key column" do
        line = {{ keys }}::Line.new(sku: "line")
        line.order_attributes = {{ keys }}.key.merge({"sku" => "order"})
        line.save.should be_true
        {{ keys }}.link({{ keys }}::Line.first!).should eq({{ keys }}.key.values)
        {{ keys }}::Order.first!.sku.should eq("order")
      end

      it "stores neither when the submitted order is invalid, and no order of blanks" do
        line = {{ keys }}::Line.new(sku: "line")
        line.order_attributes = {{ keys }}.key.merge({"sku" => "far too long"})
        line.save.should be_false
        line.errors.should_not be_empty
        {{ keys }}.rows.should be_empty
        line = {{ keys }}::Line.new(sku: "line")
        line.order_attributes = {sku: ""}
        line.save.should be_true
        {{ keys }}::Order.count.should eq(0)
      end

      it "updates the order by id and destroys it" do
        {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "order")
        {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key, "line")
        line = {{ keys }}::Line.first!
        line.order_attributes = {"id" => {{ keys }}::Order.first!.to_param, "sku" => "edited"}
        line.save.should be_true
        {{ keys }}::Order.first!.sku.should eq("edited")
        line.order_attributes = {"id" => {{ keys }}::Order.first!.to_param, "_destroy" => true}
        line.save.should be_true
        {{ keys }}::Order.count.should eq(0)
        {{ keys }}.link({{ keys }}::Line.first!).compact.should be_empty
      end

      it "updates only a present order with update_only, and tells of a missing one" do
        {{ keys }}.each_other { |key| {{ keys }}.stored({{ keys }}::Order, key, "other") }
        slip = {{ keys }}.stored({{ keys }}::Slip, {{ keys }}.key)
        slip.order_attributes = {sku: "edited"}
        slip.save
        slip.errors["order"].should eq([Grant::NestedAttributes::NOTHING_TO_UPDATE])
        {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "own")
        slip = {{ keys }}::Slip.first!
        slip.order_attributes = {sku: "edited"}
        slip.save.should be_true
        {{ keys }}::Order.all.to_a.count { |order| order.sku == "edited" }.should eq(1)
        {{ keys }}::Order.where(sku: "other").count.should eq((1 << {{ keys }}::KEY.size) - 1)
      end

      it "saves no order that was given without attributes, as before" do
        order = {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "order")
        order.sku = "changed"
        line = {{ keys }}::Line.new(sku: "line")
        line.order = order
        line.save.should be_true
        {{ keys }}::Order.first!.sku.should eq("order")
      end

      it "gives the old link back on a reset, though the submitted order had a key" do
        {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "order")
        line = {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key)
        line.order_attributes = {{ keys }}.key(0).merge({"sku" => "new"})
        line.reset_order
        {{ keys }}.link(line).should eq({{ keys }}.key.values)
        # A key that the caller gave since stays.
        line.order_attributes = {{ keys }}.key(0).merge({"sku" => "new"})
        line.shop_id = 5_i64
        line.reset_order
        line.shop_id.should eq(5)
      end

      it "keeps a key or an order that the caller gave since, though it equals the submitted one" do
        {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "order")
        line = {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key)
        line.order_attributes = {{ keys }}.key(0).merge({"sku" => "new"})
        line.shop_id = 5_i64
        line.shop_id = 9_i64
        line.reset_order
        {{ keys }}.link(line).should eq({{ keys }}.key(0).values)
        line = {{ keys }}::Line.first!
        line.order_attributes = {{ keys }}.key(0).merge({"sku" => "new"})
        given = {{ keys }}::Order.new
        given.set_attributes({{ keys }}.key(0))
        line.order = given
        line.reset_order
        {{ keys }}.link(line).should eq({{ keys }}.key(0).values)
      end

      it "gives every column of the old link back when a save and a reset are rolled back" do
        {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "order")
        line = {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key)
        {{ keys }}::Line.transaction do
          line.order_attributes = {{ keys }}.key(0).merge({"sku" => "new"})
          line.save!
          line.reset_order
          raise Grant::Transaction::Rollback.new
        end
        {{ keys }}.link(line).should eq({{ keys }}.key.values)
        {{ keys }}::Order.count.should eq(1)
      end
    end

    it "leaves the records of an owner that shares some key columns alone" do
      {{ keys }}.each_other do |other_key|
        {{ keys }}::Order.clear
        {{ keys }}::Line.clear
        {{ keys }}.stored({{ keys }}::Order, {{ keys }}.key, "own")
        other_order = {{ keys }}.stored({{ keys }}::Order, other_key, "other")
        other = {{ keys }}.stored({{ keys }}::Line, other_key, "other")
        line = {{ keys }}.stored({{ keys }}::Line, {{ keys }}.key, "own")
        before = {{ keys }}.rows
        order = {{ keys }}::Order.where(sku: "own").first!

        [false, true].each do |loaded|
          order = {{ keys }}::Order.where(sku: "own").includes(:lines, :first_line).first! if loaded
          [{"id" => other.id, "sku" => "taken"}, {"id" => other.id, "_destroy" => true}].each do |fields|
            expect_raises(Grant::RecordNotFound) { order.lines_attributes = fields }
            expect_raises(Grant::RecordNotFound) { order.first_line_attributes = fields }
          end
        end
        [{"id" => other_order.to_param, "sku" => "taken"}, {"id" => other_order.to_param, "_destroy" => true}].each do |fields|
          expect_raises(Grant::RecordNotFound) { line.order_attributes = fields }
        end
        order.save.should be_true
        line.save.should be_true
        {{ keys }}.rows.should eq(before)

        # A new record with the key of a stored one takes nothing over.
        line.order_attributes = other_key.merge({"sku" => "taken"})
        (line.save rescue false).should be_false
        {{ keys }}.rows.should eq(before)
      end
    end
  end
{% end %}

describe Grant::CompositeAssociation do
  describe ".give_key" do
    it "gives a key of three parts in the order of the columns" do
      line = CompositeNested::Three::Line.new
      Grant::CompositeAssociation.give_key(line, CompositeNested::Three::KEY, [1_i64, 2_i64, 3_i64] of Grant::Columns::Type).should be_true
      {line.shop_id, line.year, line.order_no}.should eq({1, 2, 3})
    end

    context "at the boundary of a whole key" do
      it "gives every part, converted to the type of its column" do
        line = CompositeNested::Two::Line.new
        Grant::CompositeAssociation.give_key(line, ["shop_id", "order_no"], ["7", 8] of Grant::Columns::Type).should be_true
        CompositeNested::Two.link(line).should eq([7, 8])
      end
    end

    context "just past the boundary, with a part missing" do
      it "gives nothing" do
        line = CompositeNested::Two::Line.new
        order = CompositeNested::Two::Order.new(shop_id: 1_i64)
        values = Grant::CompositeAssociation.key_values(order, ["shop_id", "order_no"])
        Grant::CompositeAssociation.give_key(line, ["shop_id", "order_no"], values).should be_false
        CompositeNested::Two.link(line).should eq([nil, nil])
      end
    end
  end
end

describe Grant::CompositeCollection do
  describe "#records_for_ids" do
    it "gives only the owner's own records, read or loaded" do
      CompositeNested::Two.with_tables do
        order = CompositeNested::Two.stored(CompositeNested::Two::Order, CompositeNested::Two.key)
        own = CompositeNested::Two.stored(CompositeNested::Two::Line, CompositeNested::Two.key)
        ids = [own.id] of Grant::Columns::Type
        CompositeNested::Two.each_other { |key| ids << CompositeNested::Two.stored(CompositeNested::Two::Line, key).id }
        order.lines.records_for_ids(ids).map(&.id).should eq([own.id])
        CompositeNested::Two::Order.includes(:lines).first!.lines.records_for_ids(ids).map(&.id).should eq([own.id])
      end
    end

    context "at the boundary of an empty list" do
      it "gives nothing" do
        CompositeNested::Two.with_tables do
          order = CompositeNested::Two.stored(CompositeNested::Two::Order, CompositeNested::Two.key)
          CompositeNested::Two.stored(CompositeNested::Two::Line, CompositeNested::Two.key)
          order.lines.records_for_ids([] of Grant::Columns::Type).should be_empty
        end
      end
    end

    context "just past the boundary, for an owner that lacks a part of its key" do
      it "gives nothing" do
        CompositeNested::Two.with_tables do
          line = CompositeNested::Two.stored(CompositeNested::Two::Line, CompositeNested::Two.key)
          order = CompositeNested::Two::Order.new(shop_id: 1_i64)
          order.lines.records_for_ids([line.id] of Grant::Columns::Type).should be_empty
        end
      end
    end
  end
end

describe Grant::NestedAttributes do
  it "names a record with a key of two columns by both, under a foreign key of one column" do
    TestConnection.ensure_registered
    CompositeNested::Slot.migrator.drop_and_create
    CompositeNested::Box.migrator.drop_and_create
    box = CompositeNested::Box.new
    box.slots_attributes = [{place: 1_i64, sku: "a"}, {place: 2_i64, sku: "b"}]
    box.save.should be_true
    box.slots_attributes = {"id" => "#{box.id}-2", "sku" => "edited"}
    box.save.should be_true
    CompositeNested::Slot.order(place: :asc).to_a.map(&.sku).should eq(["a", "edited"])
    expect_raises(Grant::RecordNotFound, /box_id-place=#{box.id} for/) { box.slots_attributes = {"id" => box.id, "sku" => "x"} }
  ensure
    CompositeNested::Slot.migrator.drop
    CompositeNested::Box.migrator.drop
  end

  it "names no record by a text that two keys share" do
    records = { {"a-b", "c"}, {"a", "b-c"}, {"a", "b"} }.map { |room, place| CompositeNested::Shelf.new(room: room, place: place) }.to_a
    records.map { |record| Grant::NestedAttributes.key_text(record) }.should eq(["a-b-c", "a-b-c", "a-b"])
    Grant::NestedAttributes.named(records, ["a-b-c", "a-b"] of Grant::Columns::Type).should eq([records[2]])
    Grant::NestedAttributes.key_text(CompositeNested::Shelf.new(room: "a")).should eq("")
  end
end
