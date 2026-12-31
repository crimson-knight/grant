require "../../spec_helper"
require "../../../src/grant/sharding"

# Issue #771: a model finds the constants of `Grant::Base` and of the modules it
# includes before the app's own classes. A class that Grant alone needs, put into
# such a module, hides the app's class of that name in every model.
#
# The body of a callback is written out in the methods of `Grant::Transactions`,
# so that its names are looked up in `Grant` too. `dependent:` puts the app's
# class into such a body.
module ClassNames
  # The names that Grant took after 0.32.6 and gave back. An app may use each of
  # them for a model of its own.
  GIVEN_BACK = %w(
    Arrival AutosaveCall DecimalImportRow Entry Key MoneyWrite NestedSubmission
    Operation Policy Rules Start TransactionStart
  )

  # Each place of *source* where Grant writes out a model that it found itself
  # without `::` in front of the name. In Grant's own code the name can then
  # mean a class of Grant.
  def self.models_without_colons(source : String) : Array(String)
    found = %w(@type)
    source.scan(/(?:\bfor (\w+)(?:, \w+)? in|\b(\w+) =) [^\n]*?\b(?:all_)?(?:subclasses|includers|superclass)\b/) do |match|
      found << (match[1]? || match[2])
    end
    model = found.uniq!.map { |name| Regex.escape(name) }.join('|')
    # A list of models gives one with `first`, `last` or an index.
    written = /\{\{(?:[^}"]*[?:(] *)?-? *(?:#{model})(?:\.(?:first|last|class|resolve|name|id)|\[\d+\])*(?: *: *[^}]*)? *-?\}\}/
    source.lines.compact_map do |line|
      # Texts and full names are fine, so they go first.
      code = line.gsub(/"(?:\\.|\{\{.*?\}\}|[^"\\])*"/, "\"\"").gsub(/::\\?\{\{/, "")
      line.strip if code.matches?(written) && !code.lstrip.starts_with?('#')
    end
  end

  # What each block of a model found under the names, in the order of the blocks.
  class_getter notes = [] of {String, Array(String)}

  # An app writes its classes into a block. This writes all of them.
  macro note(block)
    ::ClassNames.notes << { {{ block }}, [{{ ::ClassNames::GIVEN_BACK.map { |name| "#{name.id}.name".id }.splat }}] }
  end
end

# Classes that are no models, with names that Grant uses since 0.32.6 inside of
# `Grant::Counters` and `Grant::Query`.
enum KeySelection
  First
  Last
end

module DecimalColumn
  def self.to_db(value : String?) : Grant::Columns::Type
    value.try(&.upcase)
  end

  def self.from_rs(result : DB::ResultSet) : String?
    result.read(String?).try(&.downcase)
  end
end

struct DecimalStep
  getter title : String

  def initialize(@title : String)
  end

  def self.note : Nil
    ClassNames.notes << {"no model", [name]}
  end
end

struct DecimalReading
  include DB::Serializable
  getter id : Int64
end

struct LabeledReading(T)
  include DB::Serializable
  getter id : Int64
end

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  # `Entry` and `Journal` stand at the top level, as an app declares its models.
  class Entry < Grant::Base
    connection {{ adapter_literal }}
    table class_name_entries
    column id : Int64, primary: true
    column title : String?
    belongs_to :journal, optional: true
    belongs_to :parent_entry, class_name: Entry, optional: true
    belongs_to :holder, class_name: ClassNameHolder, optional: true
    belongs_to :owner, polymorphic: true, optional: true
    has_many :replies, class_name: Entry, foreign_key: :parent_entry_id
    has_many :bookmarks, class_name: ClassNameBookmark, foreign_key: :entry_id
  end

  class Journal < Grant::Base
    connection {{ adapter_literal }}
    table class_name_journals
    column id : Int64, primary: true
    column name : String?
    has_many :entries, class_name: Entry, foreign_key: :journal_id
    has_one :cover, class_name: Entry, foreign_key: :journal_id
    has_many :owned_entries, as: :owner, class_name: Entry
    has_one :owned_entry, as: :owner, class_name: Entry
    accepts_nested_attributes_for entries : Entry, allow_destroy: true
    enable_nested_saves

    def self.blank_entry : Entry
      Entry.new(title: "blank")
    end

    def titled(title : String) : Entry?
      Entry.find_by(journal_id: id, title: title)
    end
  end

  class ClassNameBookmark < Grant::Base
    connection {{ adapter_literal }}
    table class_name_bookmarks
    column id : Int64, primary: true
    belongs_to :entry
    belongs_to :class_name_reader, class_name: ClassNameReader
  end

  class ClassNameReader < Grant::Base
    connection {{ adapter_literal }}
    table class_name_readers
    column id : Int64, primary: true
    column name : String?
    has_many :bookmarks, class_name: ClassNameBookmark, foreign_key: :class_name_reader_id
    has_many :entries, class_name: Entry, through: :bookmarks
  end

  {% for name in ClassNames::GIVEN_BACK.reject { |given_back| given_back == "Entry" } %}
    class {{ name.id }} < Grant::Base
      connection {{ adapter_literal }}
      table class_name_{{ name.underscore.id }}
      column id : Int64, primary: true
      column title : String?
      belongs_to :holder, class_name: ClassNameHolder, optional: true
    end
  {% end %}

  class ClassNameHolder < Grant::Base
    connection {{ adapter_literal }}
    table class_name_holders
    column id : Int64, primary: true
    column title : String?
    {% for name in ClassNames::GIVEN_BACK %}
      has_many :app_{{ name.underscore.id }}, class_name: {{ name.id }}, foreign_key: :holder_id, dependent: :destroy
      belongs_to :main_{{ name.underscore.id }}, class_name: {{ name.id }}, optional: true
    {% end %}
    accepts_nested_attributes_for app_key : Key

    # The names as ordinary constants of a model's own methods.
    def own_classes : Array(String)
      [{{ ClassNames::GIVEN_BACK.map { |name| "#{name.id}.name".id }.splat }}]
    end

    def self.own_classes : Array(String)
      [{{ ClassNames::GIVEN_BACK.map { |name| "#{name.id}.name".id }.splat }}]
    end
  end

  # Every other place where Grant writes out a block or a class of the app.
  class ClassNameBlocks < Grant::Base
    include Grant::TokenFor
    connection {{ adapter_literal }}
    table class_name_blocks
    column id : Int64, primary: true
    column title : String?
    column shade : String?, converter: DecimalColumn
    column choice : KeySelection = KeySelection::Last, converter: Grant::Converters::Enum(KeySelection, String)
    column step_title : String?
    aggregation :step, DecimalStep, mapping: {step_title: :title}
    before_validation { ClassNames.note("before_validation") }
    validate("block") { |_record| ClassNames.note("validate"); true }
    before_save { ClassNames.note("before_save"); DecimalStep.note }
    after_create { ClassNames.note("after_create"); DecimalStep.note }
    before_destroy { ClassNames.note("before_destroy"); DecimalStep.note }
    before_destroy(if: ->(_block : ClassNameBlocks) { ClassNames.note("if"); true }) { ClassNames.note("before_destroy") }
    after_commit { ClassNames.note("after_commit") }
    validates_each(:title) { |_record, _field, _value| ClassNames.note("validates_each") }
    normalizes(:title) { |title| ClassNames.note("normalizes"); title.try(&.strip) }
    default_scope { tap { ClassNames.note("default_scope") } }
    scope :noted, -> { ClassNames.note("scope"); where(title: "noted") }
    generates_token_for :noted, expires_in: 15.minutes do
      title.tap { ClassNames.note("generates_token_for") }
    end
  end

  # Two models that use the macros and the modules an app adds to a model.
  class ClassNameEveryMacro < Grant::Base
    include Grant::Locking::Optimistic
    include Grant::TokenFor
    include Grant::Sharding::Model
    connection {{ adapter_literal }}
    table class_name_every_macro
    column id : Int64, primary: true
    column title : String?
    belongs_to :parent, class_name: ClassNameEveryMacro, optional: true
    has_many :children, class_name: ClassNameEveryMacro, foreign_key: :parent_id
    has_one :child, class_name: ClassNameEveryMacro, foreign_key: :parent_id
    aggregation :heading_step, DecimalStep, mapping: {title: :title}
    generates_token_for(:title) { title }
    has_secure_token :token
    encrypts :secret
    attr_readonly :title
    alias_attribute :heading, :title
    scope :titled, ->{ where(title: "titled") }
  end

  class ClassNameSti < Grant::Base
    include Grant::STI
    include Grant::CompositePrimaryKey
    connection {{ adapter_literal }}
    table class_name_sti
    column tenant_id : Int64, primary: true, auto: false
    column id : Int64, primary: true, auto: false
    column type : String?
    composite_primary_key tenant_id, id
  end
{% end %}

module ClassNames
  # Every name of Grant that an app's code meets before the app's own classes.
  # The names in 0.32.6 stay, because apps may use them. New since then are the
  # errors `Grant::DecimalReadError` and `Grant::TransactionConflictError`, for
  # apps to rescue, and five names inside of `Grant::Counters` and `Grant::Query`,
  # where Grant writes out no class of an app by its short name.
  LISTED = {{ read_file("#{__DIR__}/class_names.txt").lines }}

  # What the macros define inside of the model itself.
  LISTED_IN_THE_MODEL = %w(
    AROUND_CALLBACKS
    BuildNamedScopeRelation
    CALLBACKS
    ENCRYPTION_CALLBACK_REGISTERED
    GRANT_AGGREGATION_META_HEADING_STEP
    GRANT_ATTRIBUTE_ALIASES
    GRANT_READONLY_ATTRIBUTES
    GRANT_SECURE_TOKEN_COLUMNS
    TokenForDefinition
  )

  # The compiler's answer. Grant writes the code of an app into methods of the
  # modules that a model includes or extends, of its relations and of the
  # migrator. A name in there is looked up in that module, in what it includes
  # and in the modules around it, up to `Grant` itself. The constants of the
  # standard library change with the Crystal version and are left out.
  def self.found : Array(String)
    {% begin %}
      {% places = [] of Nil %}
      {% for type in [ClassNameEveryMacro, ClassNameSti, ClassNameEveryMacro::BuildNamedScopeRelation, Grant::Migrator::Migrator(ClassNameSti)] %}
        {% for place in [type] + type.ancestors + type.class.ancestors %}
          {% parts = place.name(generic_args: false).gsub(/(\(.*)?(\.class)?$/, "").split("::") %}
          {% if parts.first == "Grant" %}
            {% for part, index in parts %}{% places << parts[0..index].join("::") %}{% end %}
          {% end %}
        {% end %}
      {% end %}
      {% names = [] of Nil %}
      {% for place in places.uniq %}
        {% for name in parse_type(place).resolve.constants %}{% names << "#{place.id}::#{name}" %}{% end %}
      {% end %}
      {{ names.uniq.sort }}
    {% end %}
  end

  def self.found_in_the_model : Array(String)
    {% begin %}
      {% names = (ClassNameEveryMacro.constants + ClassNameSti.constants).map(&.stringify) %}
      # Each association numbers its own alias.
      {{ names.uniq.reject(&.starts_with?("GrantAssociationTarget")).sort }}
    {% end %}
  end

  # What to do about each difference, or nil when the lists agree.
  def self.advice(found : Array(String), listed : Array(String)) : String?
    lines = (found - listed).map do |name|
      "#{name} is new and hides an app's class named #{name.split("::").last} in the code of its models. " \
      "Move it to Grant::Bulk, where no code of an app is written out. " \
      "If it has to stand there, as an error that apps rescue, add it to #{__DIR__}/class_names.txt and give the reason in the pull request."
    end
    lines.concat((listed - found).map { |name| "#{name} is gone. Remove it from #{__DIR__}/class_names.txt." })
    lines.join('\n') unless lines.empty?
  end
end

describe "the class names of an app" do
  before_all do
    {% for model in [Entry, Journal, ClassNameBookmark, ClassNameReader] %}
      {{ model }}.migrator.drop_and_create
    {% end %}
    {% for name in ClassNames::GIVEN_BACK.reject { |given_back| given_back == "Entry" } + ["ClassNameHolder", "ClassNameBlocks"] %}
      {{ name.id }}.migrator.drop_and_create
    {% end %}
  end

  it "links a model named Entry through has_many, has_one and belongs_to" do
    journal = Journal.create!(name: "daily")
    first = Entry.create!(title: "first", journal_id: journal.id)
    reply = Entry.create!(title: "reply", parent_entry_id: first.id)
    journal.entries.map(&.id).should eq([first.id])
    journal.cover.try(&.id).should eq(first.id)
    first.journal.try(&.id).should eq(journal.id)
    first.replies.map(&.id).should eq([reply.id])
    reply.parent_entry.try(&.title).should eq("first")
  end

  it "saves a new Entry with its owner" do
    journal = Journal.new(name: "daily")
    journal.entries << Entry.new(title: "added")
    journal.save!
    journal.titled("added").try(&.journal_id).should eq(journal.id)
  end

  it "reaches a model named Entry through another model" do
    entry = Entry.create!(title: "marked")
    reader = ClassNameReader.create!(name: "Ada")
    ClassNameBookmark.create!(entry_id: entry.id, class_name_reader_id: reader.id)
    reader.entries.map(&.title).should eq(["marked"])
    entry.bookmarks.map(&.entry.try(&.title)).should eq(["marked"])
  end

  it "links a model named Entry by a polymorphic key" do
    journal = Journal.create!(name: "daily")
    entry = Entry.new(title: "owned")
    entry.owner = journal
    entry.save!
    journal.owned_entries.map(&.id).should eq([entry.id])
    journal.owned_entry.try(&.id).should eq(entry.id)
    Entry.find!(entry.id).owner.as?(Journal).try(&.id).should eq(journal.id)
  end

  it "writes, changes and deletes an Entry through nested attributes" do
    journal = Journal.new(name: "daily")
    journal.entries_attributes = [{"title" => "nested"}]
    journal.save!
    entry = journal.titled("nested").should_not be_nil
    journal.entries_attributes = [{"id" => entry.id, "title" => "changed"}]
    journal.save!
    Entry.find!(entry.id).title.should eq("changed")
    journal.entries_attributes = [{"id" => entry.id, "_destroy" => true}]
    journal.save!
    Entry.find(entry.id).should be_nil
  end

  it "finds Entry in the methods of a model" do
    Journal.blank_entry.should be_a(::Entry)
  end

  {% for name in ClassNames::GIVEN_BACK %}
    it "links and destroys a model named {{ name.id }}" do
      holder = ClassNameHolder.create!
      row = {{ name.id }}.create!(title: "row", holder_id: holder.id)
      other = {{ name.id }}.create!(title: "other")
      holder.main_{{ name.underscore.id }} = row
      holder.save!
      holder.app_{{ name.underscore.id }}.map(&.id).should eq([row.id])
      ClassNameHolder.find!(holder.id).main_{{ name.underscore.id }}.try(&.title).should eq("row")
      holder.destroy.should be_true
      {{ name.id }}.order(:id).map(&.id).should_not contain(row.id)
      {{ name.id }}.find(other.id).should_not be_nil
    end
  {% end %}

  it "finds the app's classes in the methods of a model" do
    ClassNameHolder.own_classes.should eq(ClassNames::GIVEN_BACK)
    ClassNameHolder.new.own_classes.should eq(ClassNames::GIVEN_BACK)
  end

  it "finds the app's classes in the blocks of a model" do
    ENV["GRANT_SIGNING_SECRET"] = "agentc-placeholder:class-names"
    ClassNames.notes.clear
    block = ClassNameBlocks.create!(title: "noted ")
    ClassNameBlocks.noted.map(&.id).should eq([block.id])
    block.generate_token_for(:noted).should_not be_empty
    block.destroy.should be_true
    no_model, blocks = ClassNames.notes.partition { |(name, _)| name == "no model" }
    no_model.should eq([{"no model", ["DecimalStep"]}] * 3)
    blocks.map(&.first).uniq!.sort!.should eq(
      %w(after_commit after_create before_destroy before_save before_validation default_scope
        generates_token_for if normalizes scope validate validates_each))
    blocks.map(&.last).uniq!.should eq([ClassNames::GIVEN_BACK])
  ensure
    ENV.delete("GRANT_SIGNING_SECRET")
  end

  it "finds the app's converter, enum and value object" do
    block = ClassNameBlocks.new(shade: "Red", step_title: "step")
    block.choice = KeySelection::First
    block.save!
    found = ClassNameBlocks.find!(block.id)
    {found.shade, found.choice, found.step.try(&.title)}.should eq({"red", KeySelection::First, "step"})
  end

  describe "#pluck_as" do
    it "plucks as the app's own type" do
      block = ClassNameBlocks.create!
      ClassNameBlocks.where(id: block.id).pluck_as(id: DecimalReading).map(&.first.id).should eq([block.id])
    end

    it "plucks as a type of the app with a capitalized key in its name" do
      block = ClassNameBlocks.create!
      ClassNameBlocks.where(id: block.id).pluck_as(id: LabeledReading(NamedTuple(Text: DecimalReading))).map(&.first.id).should eq([block.id])
    end

    context "at the boundary of the last row" do
      it "plucks an empty list of the app's own type" do
        block = ClassNameBlocks.create!
        rows = ClassNameBlocks.where(id: block.id! + 1).pluck_as(id: DecimalReading)
        rows.should eq([] of Tuple(DecimalReading))
      end
    end

    context "just past the boundary of the columns that the app's own type reads" do
      it "raises for the column that the type does not have" do
        block = ClassNameBlocks.create!
        expect_raises(DB::MappingException, /title/) do
          ClassNameBlocks.where(id: block.id).pluck_as(title: DecimalReading)
        end
      end
    end
  end
end

describe ClassNames do
  it "lists every constant that code of a model finds by its short name" do
    if advice = ClassNames.advice(ClassNames.found, ClassNames::LISTED)
      fail advice
    end
    if advice = ClassNames.advice(ClassNames.found_in_the_model, ClassNames::LISTED_IN_THE_MODEL)
      fail advice
    end
  end

  it "finds each model that Grant writes out by its full name" do
    root = File.expand_path("../../../src", __DIR__)
    places = Dir.glob("#{root}/**/*.cr").flat_map do |path|
      ClassNames.models_without_colons(File.read(path)).map { |line| "#{path.lchop(root)}: #{line}" }
    end
    places.should eq([] of String)
  end

  it "finds a model that is written out by its short name" do
    heirs = "{% heirs = @type.all_subclasses.reject(&.abstract?) %}\n"
    {
      "#{heirs}return {{ @type.abstract? ? heirs.first : \"self\".id }}.allocate",
      "#{heirs}{{ heirs.first }}.allocate",
      "{% for klass in Grant::Base.all_subclasses %}\n{{klass}}.table_name",
      "{{ @type.name.id }}.new",
      "record.as({{@type}})",
    }.each { |source| ClassNames.models_without_colons(source).should eq([source.lines.last]) }
  end

  it "accepts a full name, a text and what is no model" do
    {
      "{% for klass in Grant::Base.all_subclasses %}\n::{{klass}}.table_name",
      "record.as(::\\{{@type}})",
      "Log.error { \"{{@type}} raised\" }",
      "{{@type.name.stringify}}",
      "# {{ @type }}.new",
    }.each { |source| ClassNames.models_without_colons(source).should be_empty }
  end

  describe ".advice" do
    it "asks to shorten the list when a constant is gone" do
      ClassNames.advice([] of String, ["A::Old"]).to_s.should contain("A::Old is gone. Remove it")
    end

    context "at the boundary of two equal lists" do
      it "has nothing to say" do
        ClassNames.advice(["A::Kept"], ["A::Kept"]).should be_nil
      end
    end

    context "just past the boundary of two equal lists" do
      it "says what to do about a new and about a missing constant" do
        advice = ClassNames.advice(["A::Kept", "A::Fresh"], ["A::Kept", "A::Old"]).should_not be_nil
        advice.should contain("A::Fresh is new and hides an app's class named Fresh in the code of its models. Move it")
        advice.should contain("A::Old is gone. Remove it")
        advice.should_not contain("A::Kept")
      end
    end
  end
end
