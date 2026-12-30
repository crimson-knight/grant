require "../../spec_helper"
require "../../../src/grant/sharding"

# Issue #771: a model finds the constants of `Grant::Base` and of the modules it
# includes before the app's own classes. A class that Grant alone needs, put into
# such a module, hides the app's class of that name in every model.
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

  # The other names that reached a model after 0.32.6. An app may use each of
  # them for a model of its own.
  module ClassNameApp
    {% others = %w(Arrival DecimalImportRow Key Operation Policy Rules Start) %}
    {% for name in others %}
      class {{ name.id }} < Grant::Base
        connection {{ adapter_literal }}
        table class_name_{{ name.underscore.id }}
        column id : Int64, primary: true
        column title : String?
        belongs_to :holder, class_name: Holder, optional: true
      end
    {% end %}

    class Holder < Grant::Base
      connection {{ adapter_literal }}
      table class_name_holders
      column id : Int64, primary: true
      {% for name in others %}
        has_many :app_{{ name.underscore.id }}, class_name: {{ name.id }}, foreign_key: :holder_id
        belongs_to :main_{{ name.underscore.id }}, class_name: {{ name.id }}, optional: true
      {% end %}

      # The names as ordinary constants of a model's own methods.
      def own_classes : Array(String)
        [{{ others.map { |name| "#{name.id}.name".id }.splat }}]
      end

      def self.own_classes : Array(String)
        [{{ others.map { |name| "#{name.id}.name".id }.splat }}]
      end
    end
  end

  # Two models that use the macros and the modules an app adds to a model.
  class ClassNameEveryMacro < Grant::Base
    include Grant::Locking::Optimistic
    include Grant::Sharding::Model
    connection {{ adapter_literal }}
    table class_name_every_macro
    column id : Int64, primary: true
    column title : String?
    column parent_id : Int64?
    has_many :children, class_name: ClassNameEveryMacro, foreign_key: :parent_id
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
  # Every constant of Grant that a model finds by its short name. The names in
  # 0.32.6 stay, because apps may use them.
  LISTED = %w(
    Grant::Associations::HasOneWriter
    Grant::Associations::OwnerNotSaved
    Grant::Associations::RestrictError
    Grant::Associations::TARGET_ALIAS_SEQUENCE
    Grant::Associations::ThroughChain
    Grant::Associations::ThroughChainError
    Grant::Associations::ThroughWriteError
    Grant::Associations::ThroughWriter
    Grant::AttributeApi::TypeCasters
    Grant::Attributes::ClassMethods
    Grant::Base::DirtyValue
    Grant::Callbacks::Abort
    Grant::Callbacks::AROUND_CALLBACK_NAMES
    Grant::Callbacks::CALLBACK_EVENTS
    Grant::Callbacks::CALLBACK_NAMES
    Grant::Callbacks::UnknownEventError
    Grant::Columns::ClassMethods
    Grant::Columns::SupportedArrayTypes
    Grant::Columns::Type
    Grant::Columns::VirtualAttributeRegistry
    Grant::CommitCallbacks::ACTION_CREATE
    Grant::CommitCallbacks::ACTION_DESTROY
    Grant::CommitCallbacks::ACTION_UPDATE
    Grant::CommitCallbacks::COMMIT_CALLBACK_BITS
    Grant::CommitCallbacks::Contribution
    Grant::CommitCallbacks::Deferred
    Grant::CompositePrimaryKey::CompositeKey
    Grant::CompositePrimaryKey::Transactions
    Grant::CompositePrimaryKey::Validation
    Grant::ConnectionManagement::ClassMethods
    Grant::ConnectionManagement::ConnectionContext
    Grant::ConnectionManagement::PoolClassMethods
    Grant::ConnectionManagement::ReplicaLagTracker
    Grant::DelegatedType::TypeNotSetError
    Grant::DelegatedType::UnknownTypeError
    Grant::Dirty::ClassMethods
    Grant::Dirty::Unfiltered
    Grant::Dirty::UNFILTERED
    Grant::EagerLoading::ClassMethods
    Grant::Encryption::Model::ClassMethods
    Grant::EnumAttributes::Validations
    Grant::Integration::ClassMethods
    Grant::JsonStoreAccessor::JSON_COLUMNS
    Grant::Locking::Optimistic::Declaration
    Grant::Locking::Optimistic::Declaration::ClassMethods
    Grant::Locking::Optimistic::StaleObjectError
    Grant::Locking::Pessimistic::ClassMethods
    Grant::Migrator::ClassMethods
    Grant::Migrator::Migrator
    Grant::Normalization::ClassMethods
    Grant::Polymorphic::PolymorphicProxy
    Grant::Polymorphic::REGISTERED_TYPES
    Grant::Querying::ClassMethods
    Grant::Querying::IdValue
    Grant::Querying::MissingPrimaryKeyError
    Grant::Querying::MissingWhereClauseError
    Grant::Querying::NotFound
    Grant::Querying::NotUnique
    Grant::Querying::ScopedRawSqlError
    Grant::Readonly::ClassMethods
    Grant::Scoping::ClassMethods
    Grant::Scoping::RelationEntry
    Grant::Scoping::ScopeEntry
    Grant::Scoping::UnscopedEntry
    Grant::Select::Container
    Grant::Sharding::Model::ClassMethods
    Grant::SignedId::ClassMethods
    Grant::STI::ClassMethods
    Grant::STI::ImmutableTypeError
    Grant::STI::InstanceMethods
    Grant::STI::REGISTERED_TYPES
    Grant::STI::SubclassNotFound
    Grant::STI::TypeCastingError
    Grant::Tables::ClassMethods
    Grant::Timestamps::BlockScopes
    Grant::Timestamps::ClassMethods
    Grant::Timestamps::CREATED_COLUMNS
    Grant::Timestamps::UPDATED_COLUMNS
    Grant::Transaction::AbortedError
    Grant::Transaction::ClassMethods
    Grant::Transaction::Handle
    Grant::Transaction::InvalidSavepointNameError
    Grant::Transaction::IsolationLevel
    Grant::Transaction::NotOpenError
    Grant::Transaction::Options
    Grant::Transaction::PreservedIOError
    Grant::Transaction::ReadOnlyError
    Grant::Transaction::Rollback
    Grant::Transaction::SavepointMarker
    Grant::Transaction::SerializationError
    Grant::Transaction::TenantBlockOpenError
    Grant::Transaction::TransactionState
    Grant::Transactions::ClassMethods
    Grant::Validators::BuiltIn
    Grant::Validators::VALID_CONTEXTS
    Grant::ValueObjects::AggregationMeta
    Grant::ValueObjects::ClassMethods
    Grant::ValueObjects::ValueObjectError
  )

  # What the macros define inside of the model itself.
  LISTED_IN_THE_MODEL = %w(
    AROUND_CALLBACKS
    BuildNamedScopeRelation
    CALLBACKS
    ENCRYPTION_CALLBACK_REGISTERED
    GRANT_ATTRIBUTE_ALIASES
    GRANT_READONLY_ATTRIBUTES
    GRANT_SECURE_TOKEN_COLUMNS
  )

  # The compiler's answer. The constants of the standard library change with the
  # Crystal version, so that only Grant's modules are read.
  def self.found : Array(String)
    {% begin %}
      {% names = [] of Nil %}
      {% for model in [ClassNameEveryMacro, ClassNameSti] %}
        {% for parent in model.ancestors.select(&.name.starts_with?("Grant::")) %}
          {% for name in parent.constants %}{% names << "#{parent.name(generic_args: false)}::#{name}" %}{% end %}
        {% end %}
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
      "#{name} is new in every model and hides an app's class named #{name.split("::").last}. " \
      "Move it to a module that no model includes, such as Grant::NestedSubmission. " \
      "If apps have to find it there, add it to the list in #{__FILE__} and give the reason in the pull request."
    end
    lines.concat((listed - found).map { |name| "#{name} is gone. Remove it from the list in #{__FILE__}." })
    lines.join('\n') unless lines.empty?
  end
end

describe "the class names of an app" do
  before_all do
    {% for model in [Entry, Journal, ClassNameBookmark, ClassNameReader] %}
      {{ model }}.migrator.drop_and_create
    {% end %}
    {% for name in ClassNameApp.constants %}
      ClassNameApp::{{ name }}.migrator.drop_and_create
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
    Entry.find!(entry.id).owner.should be_a(Journal)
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

  {% for name in ClassNameApp.constants.reject { |constant| constant == "Holder" } %}
    it "links a model named {{ name }}" do
      holder = ClassNameApp::Holder.create!
      row = ClassNameApp::{{ name }}.create!(title: "row", holder_id: holder.id)
      holder.main_{{ name.underscore }} = row
      holder.save!
      holder.app_{{ name.underscore }}.map(&.id).should eq([row.id])
      ClassNameApp::Holder.find!(holder.id).main_{{ name.underscore }}.try(&.title).should eq("row")
      ClassNameApp::Holder.own_classes.should contain("ClassNameApp::{{ name }}")
      holder.own_classes.should contain("ClassNameApp::{{ name }}")
    end
  {% end %}
end

describe ClassNames do
  it "lists every constant a model finds by its short name" do
    if advice = ClassNames.advice(ClassNames.found, ClassNames::LISTED)
      fail advice
    end
    if advice = ClassNames.advice(ClassNames.found_in_the_model, ClassNames::LISTED_IN_THE_MODEL)
      fail advice
    end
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
        advice.should contain("A::Fresh is new in every model and hides an app's class named Fresh. Move it")
        advice.should contain("A::Old is gone. Remove it")
        advice.should_not contain("A::Kept")
      end
    end
  end
end
