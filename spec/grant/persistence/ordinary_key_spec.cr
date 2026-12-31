require "../../spec_helper"
require "../../../src/grant/composite_primary_key"

# Each cell is the label returned, "-" for a miss or the exact exception type.
# SQLite is the reference for implicit SQL casts. Server adapters can reject
# parameters of another type before Grant receives any rows.
module OrdinaryKey
  # Rows follow the calls below. Arguments are native, Int32, Int64, text, uppercase UUID and UUID.
  PRESENT      = "member,member,member,member,member,member,member,parent,member,one,many,member,nested"
  MISSING      = "-,-,-,-,-,-,-,parent,member,Grant::Querying::NotFound,Grant::Querying::NotFound,Grant::RecordNotFound,Grant::RecordNotFound"
  UUID_IN_TEXT = "uuid,uuid,uuid,uuid,uuid,uuid,uuid,parent,member,one,many,uuid,nested"
  CAPITALS     = "member,-,-,-,-,-,-,parent,member,Grant::Querying::NotFound,Grant::Querying::NotFound,Grant::RecordNotFound,Grant::RecordNotFound"
  PAIR         = "pair,pair,pair,pair,1"
  NO_PAIR      = "-,-,-,pair,1"
  TYPES        = [String, Int16, Int32, Int64, UUID]
  UUID_TEXT    = "c20335c3-7f46-4126-aae9-f665434ad12b"

  def self.observe(&) : String
    yield || "-"
  rescue error : Grant::RecordNotFound | Grant::StatementInvalid | ArgumentError | TypeCastError
    error.class.name
  end

  def self.calls(model : T.class, owner : O, key : K) : Array(String) forall T, O, K
    result = [] of String
    result << observe { model.find(key).try(&.label) }
    result << observe { model.find([key]).first?.try(&.label) }
    result << observe { model.all.find_keys([{key}]).first?.try(&.label) }
    result << observe { model.all.find([key]).first?.try(&.label) }
    result << observe { owner.members.find(key).try(&.label) }
    list = owner.members
    list.to_a
    result << observe { list.find(key).try(&.label) }
    result << observe { list.find([key]).first?.try(&.label) }
    result << observe { model.preload(:parent).first!.parent.try(&.label) }
    result << observe { owner.class.preload(:members).first!.members.first?.try(&.label) }
    model.transaction do
      result << observe { model.all.update(key, {"label" => "one"}).label }
      raise Grant::Transaction::Rollback.new
    end
    model.transaction do
      result << observe { model.update([key], [{"label" => "many"}]).first?.try(&.label) }
      raise Grant::Transaction::Rollback.new
    end
    model.transaction do
      result << observe do
        owner.class.first!.members.ids = [key]
        owner.class.first!.members.first?.try(&.label)
      end
      raise Grant::Transaction::Rollback.new
    end
    model.transaction do
      result << observe do
        parent = owner.class.first!
        parent.members_attributes = [{id: key, label: "nested"}]
        parent.save!
        model.find(key).try(&.label)
      end
      raise Grant::Transaction::Rollback.new
    end
    result
  end
end

{% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
  {% for key_type in OrdinaryKey::TYPES %}
    {% owner = "PlainOwner#{key_type}".id; model = "PlainMember#{key_type}".id %}
    class {{ owner }} < Grant::Base
      connection sqlite
      table plain_owners_{{ key_type.stringify.downcase.id }}
      column id : Int64, primary: true
      column label : String?
      has_many :members, class_name: {{ model }}, foreign_key: :parent_id
      accepts_nested_attributes_for members : {{ model }}
      enable_nested_saves
    end
    class {{ model }} < Grant::Base
      connection sqlite
      table plain_members_{{ key_type.stringify.downcase.id }}
      column id : {{ key_type }}, primary: true, auto: false
      column label : String?
      column parent_id : Int64?
      belongs_to :parent, class_name: {{ owner }}, foreign_key: :parent_id, optional: true
    end
    describe "ordinary {{ key_type }} keys" do
      it "keeps the original results for every supported spelling" do
        {{ owner }}.migrator.drop_and_create
        {{ model }}.migrator.drop_and_create
        parent = {{ owner }}.create!(label: "parent")
        text = OrdinaryKey::UUID_TEXT
        uuid = UUID.new(text)
        {% if key_type.stringify == "UUID" %}
          native = uuid
        {% elsif key_type.stringify == "String" %}
          native = "5"
        {% else %}
          native = {{ key_type }}.new(5)
        {% end %}
        {{ model }}.create!(id: native, parent_id: parent.id, label: "member")
        {% if key_type.stringify == "String" %}
          {{ model }}.create!(id: text, parent_id: parent.id, label: "uuid")
        {% end %}
        results = [] of String
        results << OrdinaryKey.calls({{ model }}, parent, native).join(",")
        results << OrdinaryKey.calls({{ model }}, parent, 5).join(",")
        results << OrdinaryKey.calls({{ model }}, parent, 5_i64).join(",")
        results << OrdinaryKey.calls({{ model }}, parent, native.to_s).join(",")
        results << OrdinaryKey.calls({{ model }}, parent, text.upcase).join(",")
        results << OrdinaryKey.calls({{ model }}, parent, uuid).join(",")
        {% if key_type.stringify == "String" %}
          results.should eq([OrdinaryKey::PRESENT, OrdinaryKey::PRESENT, OrdinaryKey::PRESENT, OrdinaryKey::PRESENT, OrdinaryKey::MISSING, OrdinaryKey::UUID_IN_TEXT])
        {% elsif key_type.stringify == "UUID" %}
          results.should eq([OrdinaryKey::PRESENT, OrdinaryKey::MISSING, OrdinaryKey::MISSING, OrdinaryKey::PRESENT, OrdinaryKey::CAPITALS, OrdinaryKey::PRESENT])
        {% else %}
          results.should eq([OrdinaryKey::PRESENT, OrdinaryKey::PRESENT, OrdinaryKey::PRESENT, OrdinaryKey::PRESENT, OrdinaryKey::MISSING, OrdinaryKey::MISSING])
        {% end %}
      ensure
        {{ model }}.migrator.drop
        {{ owner }}.migrator.drop
      end
    end
  {% end %}

  {% for types in [[String, Int64], [Int64, String], [UUID, String]] %}
    {% model = "PlainPair#{types[0]}".id; child = "PlainPart#{types[0]}".id %}
    class {{ model }} < Grant::Base
      include Grant::CompositePrimaryKey
      connection sqlite
      table plain_pairs_{{ types[0].stringify.downcase.id }}
      column shop : {{ types[0] }}, primary: true, auto: false
      column code : {{ types[1] }}, primary: true, auto: false
      column label : String?
      composite_primary_key shop, code
      has_many :parts, class_name: {{ child }}, foreign_key: {:shop_ref, :code_ref}
    end
    class {{ child }} < Grant::Base
      connection sqlite
      table plain_parts_{{ types[0].stringify.downcase.id }}
      column id : Int64, primary: true
      column shop_ref : String?
      column code_ref : String?
      belongs_to :parent, class_name: {{ model }}, foreign_key: {:shop_ref, :code_ref}, primary_key: {:shop, :code}
    end
    describe "ordinary {{ types[0] }} and {{ types[1] }} parts" do
      it "matches mixed parts after SQL has returned the rows" do
        {{ model }}.migrator.drop_and_create
        {{ child }}.migrator.drop_and_create
        text = OrdinaryKey::UUID_TEXT
        uuid = UUID.new(text)
        {% if types[0].stringify == "String" %}
          native = {"1", 2_i64}
        {% elsif types[0].stringify == "Int64" %}
          native = {1_i64, "x"}
        {% else %}
          native = {uuid, "x"}
        {% end %}
        {{ model }}.create!(shop: native[0], code: native[1], label: "pair")
        {{ child }}.create!(shop_ref: native[0].to_s, code_ref: native[1].to_s)
        results = [] of String
        {native, {1, native[1]}, {1_i64, native[1]}, {native[0].to_s, native[1].to_s}, {text.upcase, native[1]}, {uuid, native[1]}}.each do |key|
          row = [] of String
          row << OrdinaryKey.observe { {{ model }}.find(key).try(&.label) }
          row << OrdinaryKey.observe { {{ model }}.find([key]).first?.try(&.label) }
          row << OrdinaryKey.observe { {{ model }}.all.find_keys([key]).first?.try(&.label) }
          row << OrdinaryKey.observe { {{ child }}.preload(:parent).first!.parent.try(&.label) }
          row << OrdinaryKey.observe { {{ model }}.preload(:parts).first!.parts.first.try(&.id.to_s) }
          results << row.join(",")
        end
        {% if types[0].stringify == "String" %}
          results.should eq([OrdinaryKey::PAIR, OrdinaryKey::PAIR, OrdinaryKey::PAIR, OrdinaryKey::PAIR, OrdinaryKey::NO_PAIR, OrdinaryKey::NO_PAIR])
        {% elsif types[0].stringify == "Int64" %}
          results.should eq([OrdinaryKey::PAIR, OrdinaryKey::PAIR, OrdinaryKey::PAIR, OrdinaryKey::PAIR, OrdinaryKey::NO_PAIR, OrdinaryKey::NO_PAIR])
        {% elsif types[0].stringify == "UUID" %}
          results.should eq([OrdinaryKey::PAIR, OrdinaryKey::NO_PAIR, OrdinaryKey::NO_PAIR, OrdinaryKey::PAIR, OrdinaryKey::NO_PAIR, OrdinaryKey::PAIR])
        {% end %}
      ensure
        {{ child }}.migrator.drop
        {{ model }}.migrator.drop
      end
    end
  {% end %}
{% end %}

class TextReference < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table text_references
  column id : Int64, primary: true
  column subject_id : String?
  column label : String?
end

{% for key_type in [Int16, Int32, Int64, UUID] %}
  class TextParent{{ key_type }} < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
    table text_parent_{{ key_type.stringify.downcase.id }}
    column id : {{ key_type }}, primary: true, auto: false
    has_many :links, class_name: TextReference, foreign_key: :subject_id
    accepts_nested_attributes_for links : TextReference
    enable_nested_saves
  end

  describe "nested creation with a {{ key_type }} parent" do
    it "writes the parent ID as text on the new child" do
      TextParent{{ key_type }}.migrator.drop_and_create
      TextReference.migrator.drop_and_create
      {% if key_type.stringify == "UUID" %}
        key = UUID.new(OrdinaryKey::UUID_TEXT)
      {% else %}
        key = {{ key_type }}.new(2)
      {% end %}
      parent = TextParent{{ key_type }}.create!(id: key)
      parent.links_attributes = [{label: "new"}]
      parent.save.should be_true
      TextReference.all.to_a.map(&.subject_id).should eq([key.to_s])
    ensure
      TextReference.migrator.drop
      TextParent{{ key_type }}.migrator.drop
    end
  end
{% end %}
