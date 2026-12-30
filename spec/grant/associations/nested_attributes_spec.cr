require "../../spec_helper"
require "../../support/statement_recorder"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class NatAuthor < Grant::Base
    connection {{ adapter_literal }}
    table nat_authors
    column id : Int64, primary: true
    column name : String?

    has_many :nat_posts, class_name: NatPost, foreign_key: :nat_author_id, index_errors: true
    has_many :nat_notes, class_name: NatNote, foreign_key: :nat_author_id
    has_one :nat_profile, class_name: NatProfile, foreign_key: :nat_author_id

    accepts_nested_attributes_for nat_posts : NatPost,
      allow_destroy: true,
      reject_if: ->(attrs : Hash(String, Grant::Columns::Type)) { attrs["title"]?.to_s.starts_with?("skip") },
      limit: 5
    accepts_nested_attributes_for nat_notes : NatNote, reject_if: :untitled?
    accepts_nested_attributes_for nat_profile : NatProfile, update_only: true
    enable_nested_saves

    def untitled?(attrs : Hash(String, Grant::Columns::Type)) : Bool
      attrs["text"]?.to_s.blank?
    end
  end

  class NatPost < Grant::Base
    connection {{ adapter_literal }}
    table nat_posts
    column id : Int64, primary: true
    column nat_author_id : Int64?
    column title : String?
    column body : String?
    validates_presence_of :title
    validates_presence_of :body
  end

  class NatNote < Grant::Base
    connection {{ adapter_literal }}
    table nat_notes
    column id : Int64, primary: true
    column nat_author_id : Int64?
    column text : String?
  end

  class NatProfile < Grant::Base
    connection {{ adapter_literal }}
    table nat_profiles
    column id : Int64, primary: true
    column nat_author_id : Int64?
    column bio : String?
    column label : String?
  end

  class NatPublisher < Grant::Base
    connection {{ adapter_literal }}
    table nat_publishers
    column id : Int64, primary: true
    column name : String?
    has_many :nat_leaflets, class_name: NatLeaflet, foreign_key: :nat_publisher_id, validate: false
    validates_presence_of :name
  end

  class NatBook < Grant::Base
    connection {{ adapter_literal }}
    table nat_books
    column id : Int64, primary: true
    column nat_publisher_id : Int64?
    column title : String?

    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, optional: true
    accepts_nested_attributes_for nat_publisher : NatPublisher, allow_destroy: true, reject_if: :all_blank
  end

  # The same with `enable_nested_saves`, and with children beside the parent.
  class NatMagazine < Grant::Base
    connection {{ adapter_literal }}
    table nat_magazines
    column id : Int64, primary: true
    column title : String?

    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, optional: true
    has_many :nat_articles, class_name: NatArticle, foreign_key: :nat_magazine_id
    has_one :nat_cover, class_name: NatCover, foreign_key: :nat_magazine_id
    has_many :covers, class_name: NatCover, foreign_key: :nat_magazine_id
    accepts_nested_attributes_for covers : NatCover
    accepts_nested_attributes_for nat_publisher : NatPublisher, allow_destroy: true
    accepts_nested_attributes_for nat_articles : NatArticle, allow_destroy: true
    accepts_nested_attributes_for nat_cover : NatCover
    enable_nested_saves
  end

  class NatAutoMagazine < Grant::Base
    connection {{ adapter_literal }}
    table nat_magazines
    column id : Int64, primary: true
    column title : String?
    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, optional: true, autosave: true
    has_many :nat_articles, class_name: NatArticle, foreign_key: :nat_magazine_id, autosave: true
    has_one :nat_cover, class_name: NatCover, foreign_key: :nat_magazine_id, autosave: true
    accepts_nested_attributes_for nat_articles : NatArticle
    accepts_nested_attributes_for nat_cover : NatCover
    accepts_nested_attributes_for nat_publisher : NatPublisher
    enable_nested_saves
  end

  # Exercises the generated methods directly, as in the manual guide.
  class NatManualMagazine < Grant::Base
    connection {{ adapter_literal }}
    table nat_magazines
    column id : Int64, primary: true
    column title : String?
    has_many :nat_articles, class_name: NatArticle, foreign_key: :nat_magazine_id
    has_one :nat_cover, class_name: NatCover, foreign_key: :nat_magazine_id
    accepts_nested_attributes_for nat_articles : NatArticle
    accepts_nested_attributes_for nat_cover : NatCover

    # Tries each association once and reports both results.
    def store_children : {Bool, Bool}
      {save_nested_nat_articles, save_nested_nat_cover}
    end
  end

  class NatArticle < Grant::Base
    class_property? refusing = false
    before_save :refuse
    before_destroy :refuse
    class_property refused : NatArticle?
    column tags : Array(String)?, converter: Grant::Converters::Json(Array(String), String), column_type: "TEXT"

    # Lets the first article through during a partial save.
    private def refuse : Nil
      return unless NatArticle.refusing? && title != "Lead"
      NatArticle.refused = self
      abort!("refused")
    end

    connection {{ adapter_literal }}
    table nat_articles
    column id : Int64, primary: true
    column nat_magazine_id : Int64?
    column title : String?
  end

  class NatCover < Grant::Base
    connection {{ adapter_literal }}
    table nat_covers
    column id : Int64, primary: true
    belongs_to :nat_magazine, class_name: NatMagazine, foreign_key: nat_magazine_id : Int64?
    column color : String?
    class_property? refusing = false
    before_save :refuse

    # Refuses a write after required-owner validation.
    private def refuse : Nil
      abort!("refused") if NatCover.refusing?
    end
  end

  class NatLeaflet < Grant::Base
    connection {{ adapter_literal }}
    table nat_leaflets
    column id : Int64, primary: true
    column title : String?

    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, optional: true
    accepts_nested_attributes_for nat_publisher : NatPublisher, allow_destroy: true, update_only: true
    enable_nested_saves
  end

  # A parent that must exist, on an association that saves nothing by itself.
  class NatPoster < Grant::Base
    connection {{ adapter_literal }}
    table nat_posters
    column id : Int64, primary: true
    column title : String?

    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, autosave: false
    accepts_nested_attributes_for nat_publisher : NatPublisher
    enable_nested_saves
  end

  # NatPoster again: without nested attributes, and both with `validate: true`.
  {% for name, nested in {NatPlainPoster: false, NatCheckedPoster: true, NatPlainCheckedPoster: false} %}
    class {{ name.id }} < Grant::Base
      connection {{ adapter_literal }}
      table nat_posters
      column id : Int64, primary: true
      column title : String?

      belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, autosave: false{% if name != "NatPlainPoster" %}, validate: true{% end %}
      {% if nested %}
        accepts_nested_attributes_for nat_publisher : NatPublisher
        enable_nested_saves
      {% end %}
    end
  {% end %}

  # NatLeaflet with a key of two columns, which has its own `reload`.
  class NatEdition < Grant::Base
    include Grant::CompositePrimaryKey
    connection {{ adapter_literal }}
    table nat_editions
    column region_id : Int64, primary: true, auto: false
    column number : Int64, primary: true, auto: false
    composite_primary_key region_id, number

    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, optional: true, autosave: false
    accepts_nested_attributes_for nat_publisher : NatPublisher, update_only: true
    enable_nested_saves
  end

  # Two parents, and a callback that may give the first one.
  class NatJournal < Grant::Base
    connection {{ adapter_literal }}
    table nat_journals
    column id : Int64, primary: true
    column title : String?

    belongs_to :nat_publisher, class_name: NatPublisher, foreign_key: nat_publisher_id : Int64?, optional: true
    belongs_to :nat_printer, class_name: NatPublisher, foreign_key: nat_printer_id : Int64?, optional: true
    accepts_nested_attributes_for nat_publisher : NatPublisher, update_only: true
    accepts_nested_attributes_for nat_printer : NatPublisher, update_only: true
    enable_nested_saves

    before_update :take_house_publisher
    property house_publisher_id : Int64?

    def take_house_publisher : Nil
      if id = house_publisher_id
        self.nat_publisher_id = id
      end
    end
  end
{% end %}

private def nat_publishers : Array({Int64?, String?})
  NatPublisher.order(:id).map { |publisher| {publisher.id, publisher.name} }
end

NAT_NOT_ASSOCIATED = "Nested record is not associated with this record"

NAT_NOT_FOUND = "Associated record not found for update_only nested attributes"

private def nat_errors(record : Grant::Base) : Array({String, String})
  record.errors.map { |error| {error.field.to_s, error.message.to_s} }
end

# What the save of a new *poster* with this *publisher* answers, reports and
# stores: the posters with whether they point at the publisher, and the names
# of the publishers.
private def nat_outcome(poster : T, publisher : NatPublisher) : {Bool, Array({String, String}), Array(Bool), Array(String?)} forall T
  poster.nat_publisher = publisher
  answer = poster.save
  errors = nat_errors(poster)
  posters = T.order(:id).map { |stored| !publisher.id.nil? && stored.nat_publisher_id == publisher.id }
  {answer, errors, posters, nat_publishers.map(&.last)}
end

# The outcome for one model alone in the tables.
private def nat_outcome_alone(poster : T, &) : {Bool, Array({String, String}), Array(Bool), Array(String?)} forall T
  NatPoster.clear
  NatPublisher.clear
  nat_outcome(poster, yield)
end

# A stored publisher, then changed in memory only.
private def nat_changed_publisher(name : String) : NatPublisher
  publisher = NatPublisher.create!(name: "Acme")
  publisher.name = name
  publisher
end

private def nat_marked_publisher : NatPublisher
  publisher = NatPublisher.create!(name: "Acme")
  publisher.mark_for_destruction
  publisher
end

describe "nested attributes" do
  before_all do
    NatAuthor.migrator.drop_and_create
    NatPost.migrator.drop_and_create
    NatNote.migrator.drop_and_create
    NatProfile.migrator.drop_and_create
    NatPublisher.migrator.drop_and_create
    NatBook.migrator.drop_and_create
    NatMagazine.migrator.drop_and_create
    NatArticle.migrator.drop_and_create
    NatCover.migrator.drop_and_create
    NatLeaflet.migrator.drop_and_create
    NatPoster.migrator.drop_and_create
    NatEdition.migrator.drop_and_create
    NatJournal.migrator.drop_and_create
  end

  before_each do
    NatPost.clear
    NatNote.clear
    NatProfile.clear
    NatBook.clear
    NatMagazine.clear
    NatArticle.clear
    NatCover.clear
    NatLeaflet.clear
    NatPoster.clear
    NatEdition.clear
    NatJournal.clear
    NatAuthor.clear
    NatPublisher.clear
  end

  describe "reject_if" do
    it "accepts a proc" do
      author = NatAuthor.new(name: "a")
      author.nat_posts_attributes = [
        {title: "skip me", body: "x"},
        {title: "keep me", body: "y"},
      ]

      validation = StatementRecorder.statements { author.valid?.should be_true }
      StatementRecorder.count(validation, "SELECT", "nat_posts").should eq(0)
      write = StatementRecorder.statements { author.save.should be_true }
      StatementRecorder.count(write, "SELECT", "nat_posts").should eq(0)
      NatPost.where(nat_author_id: author.id).select.map(&.title.to_s).should eq(["keep me"])
    end

    it "accepts the name of an instance method" do
      author = NatAuthor.new(name: "a")
      author.nat_notes_attributes = [{text: ""}, {text: "real"}]

      author.save.should be_true
      NatNote.where(nat_author_id: author.id).select.map(&.text.to_s).should eq(["real"])
    end
  end

  describe "submitted ids" do
    it "raises Grant::RecordNotFound for an id outside the association" do
      author = NatAuthor.create!(name: "a")
      other = NatAuthor.create!(name: "b")
      foreign = NatPost.create!(nat_author_id: other.id, title: "theirs", body: "b")

      message = "Couldn't find NatPost with id=#{foreign.id} for NatAuthor with id=#{author.id}"
      error = expect_raises(Grant::RecordNotFound, message) do
        author.nat_posts_attributes = [{id: foreign.id, title: "hijacked"}]
      end
      error.message.should eq(message)
      NatPost.find!(foreign.id).title.should eq("theirs")
    end

    it "raises for an id that does not exist at all" do
      author = NatAuthor.create!(name: "a")

      message = "Couldn't find NatPost with id=999999 for NatAuthor with id=#{author.id}"
      error = expect_raises(Grant::RecordNotFound, message) do
        author.nat_posts_attributes = [{id: 999_999, title: "ghost"}]
      end
      error.message.should eq(message)
    end

    it "resolves all ids with one IN query" do
      author = NatAuthor.create!(name: "a")
      posts = Array.new(3) { |i| NatPost.create!(nat_author_id: author.id, title: "p#{i}", body: "b") }
      author = NatAuthor.find!(author.id)

      statements = StatementRecorder.statements do
        author.nat_posts_attributes = posts.map { |post| {id: post.id, title: "edited #{post.title}"} }
      end

      StatementRecorder.count(statements, "SELECT", "nat_posts").should eq(1)
      validation = StatementRecorder.statements { author.valid?.should be_true }
      StatementRecorder.count(validation, "SELECT", "nat_posts").should eq(1)
      write = StatementRecorder.statements { author.save(validate: false).should be_true }
      StatementRecorder.count(write, "SELECT", "nat_posts").should eq(1)
      NatPost.where(nat_author_id: author.id).select.map(&.title.to_s).sort!.should eq(["edited p0", "edited p1", "edited p2"])
    end

    it "does not load the whole association to save an update" do
      author = NatAuthor.create!(name: "a")
      target = NatPost.create!(nat_author_id: author.id, title: "t", body: "b")
      5.times { |i| NatPost.create!(nat_author_id: author.id, title: "other #{i}", body: "b") }
      author = NatAuthor.find!(author.id)

      author.nat_posts_attributes = [{id: target.id, title: "changed"}]
      statements = StatementRecorder.statements { author.save.should be_true }

      StatementRecorder.count(statements, "SELECT", "nat_posts").should eq(2)
      statements.count { |sql| sql.includes?("nat_posts") && sql.upcase.includes?(" IN (") }.should eq(2)
      NatPost.find!(target.id).title.should eq("changed")
    end
  end

  describe "validation" do
    it "validates an updated record against its stored values" do
      author = NatAuthor.create!(name: "a")
      post = NatPost.create!(nat_author_id: author.id, title: "t", body: "kept")

      author.nat_posts_attributes = [{id: post.id, title: "only the title"}]

      author.valid?.should be_true
      author.save.should be_true
      NatPost.find!(post.id).body.should eq("kept")
    end

    it "keys errors by position with index_errors: true" do
      author = NatAuthor.new(name: "a")
      author.nat_posts_attributes = [
        {title: "fine", body: "b"},
        {title: "", body: "b"},
      ]

      author.valid?.should be_false
      author.errors["nat_posts[1].title"].should eq(["can't be blank"])
    end

    it "keys errors by association name otherwise" do
      author = NatAuthor.new(name: "a")
      author.nat_profile_attributes = {bio: "hi"}
      author.valid?.should be_true
    end
  end

  describe "_destroy" do
    it "destroys the record with allow_destroy" do
      author = NatAuthor.create!(name: "a")
      post = NatPost.create!(nat_author_id: author.id, title: "t", body: "b")

      author.nat_posts_attributes = [{id: post.id, _destroy: "1"}]
      author.save.should be_true

      NatPost.find(post.id).should be_nil
      author.nat_posts.to_a.should be_empty
    end
  end

  describe "belongs_to" do
    it "builds the parent and saves it before the child" do
      book = NatBook.new(title: "Guide")
      book.nat_publisher_attributes = {name: "Acme"}

      book.save.should be_true

      publisher = NatPublisher.find_by(name: "Acme").should_not be_nil
      book.nat_publisher_id.should eq(publisher.id)
      NatBook.find!(book.id).nat_publisher_id.should eq(publisher.id)
    end

    it "updates the existing parent when its id is given" do
      publisher = NatPublisher.create!(name: "Old")
      book = NatBook.create!(title: "Guide", nat_publisher_id: publisher.id)

      book = NatBook.find!(book.id)
      book.nat_publisher_attributes = {id: publisher.id, name: "New"}
      book.save.should be_true

      NatPublisher.find!(publisher.id).name.should eq("New")
      NatPublisher.count.should eq(1)
    end

    it "ignores all-blank attributes" do
      book = NatBook.new(title: "Guide")
      book.nat_publisher_attributes = {name: ""}

      book.save.should be_true
      NatPublisher.count.should eq(0)
      book.nat_publisher_id.should be_nil
    end

    it "carries the parent's validation errors onto the child" do
      publisher = NatPublisher.create!(name: "P")
      book = NatBook.create!(title: "Two", nat_publisher_id: publisher.id)

      book = NatBook.find!(book.id)
      book.nat_publisher_attributes = {id: publisher.id, name: ""}

      book.save.should be_false
      book.errors["nat_publisher.name"].should eq(["can't be blank"])
      NatPublisher.find!(publisher.id).name.should eq("P")
    end

    it "raises Grant::RecordNotFound for an id that is not the current parent" do
      mine = NatPublisher.create!(name: "mine")
      theirs = NatPublisher.create!(name: "theirs")
      book = NatBook.create!(title: "Guide", nat_publisher_id: mine.id)

      book = NatBook.find!(book.id)
      message = "Couldn't find NatPublisher with id=#{theirs.id} for NatBook with id=#{book.id}"
      error = expect_raises(Grant::RecordNotFound, message) do
        book.nat_publisher_attributes = {id: theirs.id, name: "hijacked"}
      end
      error.message.should eq(message)
      NatPublisher.find!(theirs.id).name.should eq("theirs")
    end

    it "destroys the parent with _destroy and allow_destroy" do
      publisher = NatPublisher.create!(name: "gone")
      book = NatBook.create!(title: "Guide", nat_publisher_id: publisher.id)

      book = NatBook.find!(book.id)
      book.nat_publisher_attributes = {id: publisher.id, _destroy: true}
      book.save.should be_true

      NatPublisher.find(publisher.id).should be_nil
      NatBook.find!(book.id).nat_publisher_id.should be_nil
    end
  end

  describe "belongs_to with enable_nested_saves" do
    it "stores one parent for a new record, and none when it is saved again" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}

      magazine.save.should be_true
      magazine.save.should be_true
      magazine.update(title: "Monthly").should be_true

      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
      NatMagazine.find!(magazine.id).nat_publisher_id.should eq(magazine.nat_publisher_id)
    end

    it "stores one parent for a saved record" do
      magazine = NatMagazine.find!(NatMagazine.create!(title: "Weekly").id)
      magazine.nat_publisher_attributes = {name: "Acme"}

      magazine.save.should be_true

      nat_publishers.should eq([{NatMagazine.find!(magazine.id).nat_publisher_id, "Acme"}])
    end

    it "updates the parent when its id is given" do
      publisher = NatPublisher.create!(name: "Acme")
      magazine = NatMagazine.find!(NatMagazine.create!(title: "Weekly", nat_publisher_id: publisher.id).id)
      magazine.nat_publisher_attributes = {id: publisher.id, name: "Zenith"}

      magazine.save.should be_true

      nat_publishers.should eq([{publisher.id, "Zenith"}])
    end

    it "destroys the parent without an error on the record" do
      publisher = NatPublisher.create!(name: "Acme")
      magazine = NatMagazine.find!(NatMagazine.create!(title: "Weekly", nat_publisher_id: publisher.id).id)
      magazine.nat_publisher_attributes = {id: publisher.id, _destroy: true}

      magazine.save.should be_true

      magazine.errors.should be_empty
      nat_publishers.should be_empty
      NatMagazine.find!(magazine.id).nat_publisher_id.should be_nil
    end

    it "stores nothing for an invalid parent and names its error once" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: ""}

      magazine.save.should be_false

      magazine.errors["nat_publisher.name"].should eq(["can't be blank"])
      magazine.errors.size.should eq(1)
      nat_publishers.should be_empty
      NatMagazine.count.should eq(0)
    end

    it "saves has_many and has_one records beside the parent" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}
      magazine.nat_articles_attributes = [{title: "One"}, {title: "Two"}]
      magazine.nat_cover_attributes = {color: "red"}

      magazine.save.should be_true

      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
      NatArticle.order(:id).map { |article| {article.nat_magazine_id, article.title} }.should eq([{magazine.id, "One"}, {magazine.id, "Two"}])
      NatCover.order(:id).map { |cover| {cover.nat_magazine_id, cover.color} }.should eq([{magazine.id, "red"}])
    end

    it "updates a parent that took attributes also with autosave: false" do
      poster = NatPoster.create!(title: "Large", nat_publisher_id: NatPublisher.create!(name: "Acme").id)
      poster.nat_publisher_attributes = {id: poster.nat_publisher_id, name: "Zenith"}

      poster.save.should be_true

      nat_publishers.should eq([{poster.nat_publisher_id, "Zenith"}])
    end

    it "stores one required parent, also with autosave: false on the association" do
      poster = NatPoster.new(title: "Large")
      poster.nat_publisher_attributes = {name: "Acme"}

      poster.save.should be_true

      nat_publishers.should eq([{NatPoster.find!(poster.id).nat_publisher_id, "Acme"}])
    end

    it "leaves a parent given as a record alone with autosave: false" do
      publisher = NatPublisher.create!(name: "Acme")
      poster = NatPoster.new(title: "Large")
      poster.nat_publisher_attributes = {name: "Zenith"}
      poster.nat_publisher = publisher
      publisher.name = "Changed"

      poster.save.should be_true
      nat_publishers.should eq([{poster.nat_publisher_id, "Acme"}])

      poster.nat_publisher = NatPublisher.new(name: "New")
      poster.save.should be_false
      poster.errors["base"].should eq(["nat_publisher must exist"])
      nat_publishers.should eq([{publisher.id, "Acme"}])
    end

    it "stores one parent for a new record with update_only" do
      leaflet = NatLeaflet.new(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}

      leaflet.save.should be_true

      leaflet.errors.should be_empty
      nat_publishers.should eq([{leaflet.nat_publisher_id, "Acme"}])
    end

    it "updates and destroys the parent without its id with update_only" do
      publisher = NatPublisher.create!(name: "Acme")
      leaflet = NatLeaflet.find!(NatLeaflet.create!(title: "Small", nat_publisher_id: publisher.id).id)

      leaflet.nat_publisher_attributes = {name: "Zenith"}
      leaflet.save.should be_true
      nat_publishers.should eq([{publisher.id, "Zenith"}])

      leaflet.nat_publisher_attributes = {_destroy: true}
      leaflet.save.should be_true
      leaflet.errors.should be_empty
      nat_publishers.should be_empty
    end

    it "reports a missing parent with update_only until a parent is given" do
      leaflet = NatLeaflet.find!(NatLeaflet.create!(title: "Small").id)

      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.save
      leaflet.errors["nat_publisher"].should eq(["Associated record not found for update_only nested attributes"])

      leaflet.nat_publisher_attributes = {_destroy: true}
      leaflet.save
      leaflet.errors["nat_publisher"].should eq(["Nested record is not associated with this record"])
      nat_publishers.should be_empty

      leaflet.nat_publisher = NatPublisher.create!(name: "Acme")
      leaflet.nat_publisher_attributes = {name: "Zenith"}
      leaflet.save.should be_true
      leaflet.errors.should be_empty
      nat_publishers.should eq([{leaflet.nat_publisher_id, "Zenith"}])
    end

    it "takes an invalid parent given as a record with autosave: false as without nested attributes" do
      expected = {true, [] of {String, String}, [true], ["Acme"] of String?}

      nat_outcome_alone(NatPlainPoster.new(title: "Large")) { nat_changed_publisher("") }.should eq(expected)
      nat_outcome_alone(NatPoster.new(title: "Large")) { nat_changed_publisher("") }.should eq(expected)
    end

    it "calls that parent invalid with validate: true, as without nested attributes" do
      expected = {false, [{"nat_publisher", "is invalid"}], [] of Bool, ["Acme"] of String?}

      nat_outcome_alone(NatPlainCheckedPoster.new(title: "Large")) { nat_changed_publisher("") }.should eq(expected)
      nat_outcome_alone(NatCheckedPoster.new(title: "Large")) { nat_changed_publisher("") }.should eq(expected)
    end

    it "takes a changed or marked parent given as a record with autosave: false as without nested attributes" do
      expected = {true, [] of {String, String}, [true], ["Acme"] of String?}

      nat_outcome_alone(NatPlainCheckedPoster.new(title: "Large")) { nat_changed_publisher("Zenith") }.should eq(expected)
      nat_outcome_alone(NatCheckedPoster.new(title: "Large")) { nat_changed_publisher("Zenith") }.should eq(expected)
      nat_outcome_alone(NatPlainPoster.new(title: "Large")) { nat_marked_publisher }.should eq(expected)
      nat_outcome_alone(NatPoster.new(title: "Large")) { nat_marked_publisher }.should eq(expected)
    end

    it "takes a new parent given as a record with autosave: false as without nested attributes" do
      missing = [{"base", "nat_publisher must exist"}]
      nat_outcome_alone(NatPlainPoster.new(title: "Large")) { NatPublisher.new(name: "") }.should eq({false, missing, [] of Bool, [] of String?})
      nat_outcome_alone(NatPoster.new(title: "Large")) { NatPublisher.new(name: "") }.should eq({false, missing, [] of Bool, [] of String?})

      plain = nat_outcome_alone(NatPlainCheckedPoster.new(title: "Large")) { NatPublisher.new(name: "") }
      plain[1].should contain({"nat_publisher", "is invalid"})
      nat_outcome_alone(NatCheckedPoster.new(title: "Large")) { NatPublisher.new(name: "") }.should eq(plain)
    end

    it "names the errors of a submitted parent with autosave: false and validate: true" do
      poster = NatCheckedPoster.new(title: "Large")
      poster.nat_publisher_attributes = {name: ""}

      poster.save.should be_false

      nat_errors(poster).should eq([{"nat_publisher.name", "can't be blank"}])
      nat_publishers.should be_empty
    end

    it "reports a missing parent on every save until a record is given" do
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      2.times do
        leaflet.save.should be_true
        nat_errors(leaflet).should eq([{"nat_publisher", NAT_NOT_FOUND}])
      end

      publisher = NatPublisher.create!(name: "Zenith")
      leaflet.nat_publisher = publisher
      leaflet.save.should be_true
      leaflet.errors.should be_empty
      NatLeaflet.find!(leaflet.id).nat_publisher_id.should eq(publisher.id)
    end

    it "reports a missing parent until nil is given" do
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.nat_publisher = nil

      leaflet.save.should be_true

      leaflet.errors.should be_empty
      nat_publishers.should be_empty
    end

    it "reports a missing parent until other attributes are submitted" do
      publisher = NatPublisher.create!(name: "Zenith")
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      message = "Couldn't find NatPublisher with id=#{publisher.id} for NatLeaflet with id=#{leaflet.id}"
      error = expect_raises(Grant::RecordNotFound, message) do
        leaflet.nat_publisher_attributes = {id: publisher.id, name: "Acme"}
      end
      error.message.should eq(message)

      leaflet.save.should be_true

      leaflet.errors.should be_empty
      nat_publishers.should eq([{publisher.id, "Zenith"}])
    end

    it "reports a missing parent until the foreign key gets a new value" do
      publisher = NatPublisher.create!(name: "Zenith")
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.nat_publisher_id = publisher.id
      leaflet.nat_publisher_id = nil
      leaflet.save.should be_true
      nat_errors(leaflet).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      leaflet.nat_publisher_id = publisher.id
      leaflet.save.should be_true
      leaflet.errors.should be_empty

      leaflet.nat_publisher_id = nil
      leaflet.save.should be_true
      leaflet.errors.should be_empty
      nat_publishers.should eq([{publisher.id, "Zenith"}])
    end

    it "reports a missing parent until a callback of the save gives the foreign key" do
      publisher = NatPublisher.create!(name: "Zenith")
      journal = NatJournal.create!(title: "Monthly")
      journal.nat_publisher_attributes = {name: "Acme"}
      journal.save.should be_true
      nat_errors(journal).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      journal.house_publisher_id = publisher.id
      journal.save.should be_true

      journal.errors.should be_empty
      NatJournal.find!(journal.id).nat_publisher_id.should eq(publisher.id)
    end

    it "reports each of two missing parents until the record is reloaded" do
      journal = NatJournal.create!(title: "Monthly")
      journal.nat_publisher_attributes = {name: "Acme"}
      journal.nat_printer_attributes = {name: "Acme"}
      journal.save.should be_true
      nat_errors(journal).should eq([{"nat_publisher", NAT_NOT_FOUND}, {"nat_printer", NAT_NOT_FOUND}])

      journal.nat_printer_id = NatPublisher.create!(name: "Zenith").id
      journal.save.should be_true
      nat_errors(journal).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      journal.reload
      journal.save.should be_true
      journal.errors.should be_empty
    end

    it "reports a missing parent until the key of a destroyed parent is replaced" do
      leaflet = NatLeaflet.create!(title: "Small", nat_publisher_id: NatPublisher.create!(name: "Acme").id)
      leaflet.nat_publisher_attributes = {_destroy: true}
      leaflet.save.should be_true
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.save.should be_true
      nat_errors(leaflet).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      publisher = NatPublisher.create!(name: "Zenith")
      leaflet.nat_publisher_id = publisher.id
      leaflet.save.should be_true

      leaflet.errors.should be_empty
      NatLeaflet.find!(leaflet.id).nat_publisher_id.should eq(publisher.id)
    end

    it "reports a missing parent until the key is replaced and the parent read again" do
      publisher = NatPublisher.create!(name: "Zenith")
      {% for read_again in ["reload_nat_publisher", "reload_association(:nat_publisher)", "reset_nat_publisher"] %}
        leaflet = NatLeaflet.create!(title: "Small")
        leaflet.nat_publisher_attributes = {name: "Acme"}
        leaflet.{{ read_again.id }}
        leaflet.save.should be_true
        nat_errors(leaflet).should eq([{"nat_publisher", NAT_NOT_FOUND}])

        leaflet.nat_publisher_id = publisher.id
        leaflet.{{ read_again.id }}
        leaflet.save.should be_true
        leaflet.errors.should be_empty
        NatLeaflet.find!(leaflet.id).nat_publisher_id.should eq(publisher.id)
      {% end %}
      nat_publishers.should eq([{publisher.id, "Zenith"}])
    end

    it "keeps a foreign key that is given after a save destroyed the parent" do
      publisher = NatPublisher.create!(name: "Zenith")
      leaflet = NatLeaflet.create!(title: "Small", nat_publisher_id: NatPublisher.create!(name: "Acme").id)
      leaflet.nat_publisher_attributes = {_destroy: true}
      leaflet.save.should be_true
      leaflet.nat_publisher_id = publisher.id

      2.times do
        leaflet.save.should be_true
        NatLeaflet.find!(leaflet.id).nat_publisher_id.should eq(publisher.id)
      end
      nat_publishers.should eq([{publisher.id, "Zenith"}])
    end

    it "reports a missing parent until the key is replaced, also when the save destroys the new parent" do
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.nat_publisher_id = NatPublisher.create!(name: "Zenith").id
      new_publisher = leaflet.reload_nat_publisher.should_not be_nil
      new_publisher.mark_for_destruction

      leaflet.save.should be_true

      leaflet.errors.should be_empty
      leaflet.nat_publisher_id.should be_nil
      nat_publishers.should be_empty
    end

    it "reports a missing parent until a new publisher takes the record as its child" do
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.save.should be_true
      nat_errors(leaflet).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      publisher = NatPublisher.new(name: "Zenith")
      publisher.nat_leaflets << leaflet
      leaflet.save.should be_true

      leaflet.errors.should be_empty
      NatLeaflet.find!(leaflet.id).nat_publisher_id.should eq(publisher.id)
      nat_publishers.should eq([{publisher.id, "Zenith"}])
    end

    it "forgets a missing and a submitted parent when the record is locked" do
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.with_lock { nil }
      leaflet.nat_publisher_nested_attributes.should be_nil
      leaflet.save.should be_true
      leaflet.errors.should be_empty

      poster = NatPoster.create!(title: "Large", nat_publisher_id: NatPublisher.create!(name: "Acme").id)
      poster.nat_publisher_attributes = {id: poster.nat_publisher_id, name: "Zenith"}
      publisher = poster.nat_publisher
      poster.with_lock { nil }
      poster.nat_publisher = publisher
      poster.save.should be_true
      nat_publishers.should eq([{poster.nat_publisher_id, "Acme"}])
    end

    it "reports a missing parent also after the save has written the key of the parent it holds" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}
      magazine.nat_publisher_attributes = {id: "", _destroy: true}

      NatMagazine.transaction do
        magazine.save.should be_true
        nat_errors(magazine).should eq([{"nat_publisher", "Nested record is not associated with this record"}])
        raise Grant::Transaction::Rollback.new
      end
      2.times do
        magazine.save.should be_true
        nat_errors(magazine).should eq([{"nat_publisher", "Nested record is not associated with this record"}])
      end

      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
    end

    it "reports a missing parent until the record is reloaded" do
      leaflet = NatLeaflet.create!(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.save.should be_true
      nat_errors(leaflet).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      leaflet.reload

      leaflet.nat_publisher_nested_attributes.should be_nil
      leaflet.save.should be_true
      leaflet.errors.should be_empty
      nat_publishers.should be_empty
    end

    it "forgets a submitted parent with reload" do
      poster = NatPoster.create!(title: "Large", nat_publisher_id: NatPublisher.create!(name: "Acme").id)
      poster.nat_publisher_attributes = {id: poster.nat_publisher_id, name: "Zenith"}
      publisher = poster.nat_publisher

      poster.reload
      poster.nat_publisher = publisher
      poster.save.should be_true

      nat_publishers.should eq([{poster.nat_publisher_id, "Acme"}])
    end

    it "forgets a missing and a submitted parent with the reload of a composite key" do
      edition = NatEdition.create!(region_id: 1_i64, number: 2_i64)
      edition.nat_publisher_attributes = {name: "Acme"}
      edition.save.should be_true
      nat_errors(edition).should eq([{"nat_publisher", NAT_NOT_FOUND}])

      edition.reload
      edition.save.should be_true
      edition.errors.should be_empty

      publisher = NatPublisher.create!(name: "Acme")
      edition.nat_publisher = publisher
      edition.nat_publisher_attributes = {name: "Zenith"}
      edition.reload
      edition.nat_publisher = publisher
      edition.save.should be_true
      nat_publishers.should eq([{publisher.id, "Acme"}])
    end

    it "stores one parent through save! and update!" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}

      magazine.save!.should be_true
      magazine.update!(title: "Monthly").should be_true

      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
    end

    it "raises from save! for an invalid parent and stores nothing" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: ""}

      message = "Validation failed: Nat publisher name can't be blank"
      error = expect_raises(Grant::RecordInvalid, message) { magazine.save! }
      error.message.should eq(message)
      nat_publishers.should be_empty
      NatMagazine.count.should eq(0)
    end

    it "stores nothing while it only validates" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: ""}
      magazine.valid?.should be_false
      magazine.valid?.should be_false
      magazine.errors["nat_publisher.name"].should eq(["can't be blank"])

      magazine.nat_publisher_attributes = {name: "Acme"}
      magazine.valid?.should be_true
      magazine.valid?.should be_true
      nat_publishers.should be_empty

      magazine.save.should be_true
      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
    end

    it "stores one parent when the record is saved again after a rollback" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}

      NatMagazine.transaction do
        magazine.save.should be_true
        raise Grant::Transaction::Rollback.new
      end
      nat_publishers.should be_empty
      NatMagazine.count.should eq(0)

      magazine.save.should be_true
      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
      NatMagazine.find!(magazine.id).nat_publisher_id.should eq(magazine.nat_publisher_id)
    end

    it "stores one parent on a connection held by with_connection" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}

      NatMagazine.adapter.with_connection { |_| magazine.save.should be_true }

      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
      NatMagazine.adapter.active_checkouts.should eq(0)
    end

    it "links the parent that was given last, as attributes or as a record" do
      stored = NatPublisher.create!(name: "Stored")

      first = NatMagazine.new(title: "Attributes last")
      first.nat_publisher = stored
      first.nat_publisher_attributes = {name: "Acme"}
      first.save.should be_true
      nat_publishers.should eq([{stored.id, "Stored"}, {first.nat_publisher_id, "Acme"}])

      second = NatMagazine.new(title: "Record last")
      second.nat_publisher_attributes = {name: "Zenith"}
      second.nat_publisher = stored
      second.save.should be_true
      second.nat_publisher_id.should eq(stored.id)
      nat_publishers.should eq([{stored.id, "Stored"}, {first.nat_publisher_id, "Acme"}])
    end

    it "stores only the last of two submissions before one save" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}
      magazine.nat_publisher_attributes = {name: "Zenith"}

      magazine.save.should be_true

      nat_publishers.should eq([{magazine.nat_publisher_id, "Zenith"}])
    end

    it "keeps a parent that is submitted again after _destroy" do
      publisher = NatPublisher.create!(name: "Acme")
      magazine = NatMagazine.find!(NatMagazine.create!(title: "Weekly", nat_publisher_id: publisher.id).id)
      magazine.nat_publisher_attributes = {id: publisher.id, _destroy: true}
      magazine.nat_publisher_attributes = {id: publisher.id, name: "Zenith"}

      magazine.save.should be_true

      nat_publishers.should eq([{publisher.id, "Zenith"}])
      magazine.nat_publisher_id.should eq(publisher.id)
    end

    it "forgets a new parent that is destroyed before it is saved" do
      leaflet = NatLeaflet.new(title: "Small")
      leaflet.nat_publisher_attributes = {name: "Acme"}
      leaflet.nat_publisher_attributes = {_destroy: true}

      leaflet.save.should be_true

      leaflet.errors.should be_empty
      leaflet.nat_publisher.should be_nil
      nat_publishers.should be_empty
    end

    it "treats a destroyed parent as missing" do
      publisher = NatPublisher.create!(name: "Acme")
      leaflet = NatLeaflet.create!(title: "Small", nat_publisher_id: publisher.id)
      leaflet.nat_publisher_attributes = {_destroy: true}
      leaflet.save.should be_true

      leaflet.nat_publisher_attributes = {name: "Zenith"}
      leaflet.save
      leaflet.errors["nat_publisher"].should eq(["Associated record not found for update_only nested attributes"])
      message = "Couldn't find NatPublisher with id=#{publisher.id} for NatLeaflet with id=#{leaflet.id}"
      error = expect_raises(Grant::RecordNotFound, message) do
        leaflet.nat_publisher_attributes = {id: publisher.id, name: "Zenith"}
      end
      error.message.should eq(message)
      nat_publishers.should be_empty
      leaflet.nat_publisher_id.should be_nil
    end

    it "reports _destroy with a blank id" do
      magazine = NatMagazine.create!(title: "Weekly")
      magazine.nat_publisher_attributes = {id: "", _destroy: true}

      magazine.save

      magazine.errors["nat_publisher"].should eq(["Nested record is not associated with this record"])
      nat_publishers.should be_empty
    end

    it "stores an invalid parent once with validate: false" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: ""}

      magazine.save(validate: false).should be_true

      nat_publishers.should eq([{magazine.nat_publisher_id, ""}])
    end
  end

  describe "a record that is saved again" do
    it "stores a new has_many and a new has_one record once beside a missing parent" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {id: "", _destroy: true}
      magazine.nat_articles_attributes = [{title: "Lead"}]
      magazine.nat_cover_attributes = {color: "blue"}

      3.times do
        magazine.save
        nat_errors(magazine).should eq([{"nat_publisher", NAT_NOT_ASSOCIATED}])
      end

      NatArticle.all.map(&.title).should eq(["Lead"])
      NatCover.all.map(&.color).should eq(["blue"])
      magazine.nat_articles_nested_attributes.should be_nil
      magazine.nat_cover_nested_attributes.should be_nil
      magazine.nat_publisher_nested_attributes.should eq([{"id" => "", "_destroy" => true}])
    end

    it "destroys a has_many record once beside a missing parent" do
      magazine = NatMagazine.create!(title: "Weekly")
      article = NatArticle.create!(title: "Lead", nat_magazine_id: magazine.id)
      magazine.nat_publisher_attributes = {id: "", _destroy: true}
      magazine.nat_articles_attributes = [{id: article.id, _destroy: true}]

      2.times do
        magazine.save
        nat_errors(magazine).should eq([{"nat_publisher", NAT_NOT_ASSOCIATED}])
      end

      NatArticle.count.should eq(0)
    end

    it "links a parent that is corrected before the second save, with one has_many record" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {id: "", _destroy: true}
      magazine.nat_articles_attributes = [{title: "Lead"}]
      magazine.save

      magazine.nat_publisher_attributes = {name: "Acme"}
      magazine.save.should be_true

      magazine.errors.should be_empty
      nat_publishers.should eq([{magazine.nat_publisher_id, "Acme"}])
      NatArticle.all.map { |article| {article.title, article.nat_magazine_id} }.should eq([{"Lead", magazine.id}])
      magazine.nested_attributes_data.should be_empty
    end

    it "leaves nothing to store after every association succeeded" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "Acme"}
      magazine.nat_articles_attributes = [{title: "Lead"}, {title: "Review"}]
      magazine.nat_cover_attributes = {color: "blue"}

      magazine.save.should be_true

      magazine.nested_attributes_data.should be_empty
      magazine.save.should be_true
      {NatPublisher.count, NatArticle.count, NatCover.count}.should eq({1, 2, 1})
    end

    {:destroy, :update}.each do |operation|
      {:reload, :reset}.each do |refresh|
        {:moved, :deleted, :unchanged}.each do |change|
          it "checks membership on retry for #{operation} after #{refresh} with child #{change}" do
            owner = NatMagazine.create!(title: "One")
            other = NatMagazine.create!(title: "Two")
            article = NatArticle.create!(nat_magazine_id: owner.id, title: "Original")
            owner.reload_nat_articles
            owner.nat_articles_attributes = [{id: article.id, title: "Edited", _destroy: operation == :destroy}]
            NatArticle.refusing = true
            owner.save
            nat_errors(owner).should eq([{"nat_articles.base", "refused"}])
            NatArticle.refusing = false

            if change == :moved
              article.nat_magazine_id = other.id
              article.save.should be_true
            elsif change == :deleted
              article.destroy.should be_true
            end
            refresh == :reload ? owner.reload_nat_articles : owner.reset_association(:nat_articles)
            owner.save

            if change == :unchanged
              owner.errors.should be_empty
              owner.nat_articles_nested_attributes.should be_nil
              NatArticle.all.map(&.title).should eq(operation == :destroy ? [] of String : ["Edited"])
            else
              message = operation == :destroy ? NAT_NOT_ASSOCIATED : "Record with id #{article.id} is not associated with this record"
              nat_errors(owner).should eq([{"nat_articles", message}])
              owner.nat_articles_nested_attributes.should eq([{"id" => article.id, "title" => "Edited", "_destroy" => operation == :destroy}])
              if change == :moved
                NatArticle.all.map { |row| {row.nat_magazine_id, row.title} }.should eq([{other.id, "Original"}])
              else
                NatArticle.count.should eq(0)
              end
            end
          ensure
            NatArticle.refusing = false
          end
        end
      end
    end

    {true, false}.each do |persisted|
      it "retries a required owner creation with a stored sibling (persisted #{persisted})" do
        owner = NatMagazine.new(title: "Weekly")
        owner.save.should be_true if persisted
        owner.nat_articles_attributes = [{title: "Lead"}]
        owner.nat_cover_attributes = {color: "blue"}
        NatCover.refusing = true
        owner.save
        nat_errors(owner).should eq([{"nat_cover.base", "refused"}])
        NatArticle.all.map(&.title).should eq(["Lead"])
        NatCover.count.should eq(0)

        NatCover.refusing = false
        owner.save
        owner.errors.should be_empty
        NatCover.all.map { |cover| {cover.nat_magazine_id, cover.color} }.should eq([{owner.id, "blue"}])
        NatArticle.all.map(&.title).should eq(["Lead"])
      ensure
        NatCover.refusing = false
      end
    end

    {:association, :data}.each do |reader|
      {:append, :remove, :replace, :reorder, :edit}.each do |change|
        it "isolates reader edits through #{reader} on #{change} between saves" do
          owner = NatMagazine.create!(title: "Weekly")
          owner.nat_articles_attributes = [{title: "Lead"}, {title: "Hold"}, {title: "Last"}]
          NatArticle.refusing = true
          owner.save
          NatArticle.all.map(&.title).should eq(["Lead"])
          NatArticle.refusing = false
          copy = reader == :data ? owner.nested_attributes_data["nat_articles"] : owner.nat_articles_nested_attributes
          raise "missing pending articles" unless copy
          extra = {"title" => "Other"} of String => Grant::Columns::Type
          case change
          when :append  then copy << extra
          when :remove  then copy.delete_at(0)
          when :replace then copy[1] = extra
          when :reorder then copy.reverse!
          when :edit    then copy[1]["title"] = "Other"
          end
          owner.save
          owner.errors.should be_empty
          NatArticle.order(:id).map(&.title).should eq(["Lead", "Hold", "Last"])
          owner.nested_attributes_data.should be_empty
        ensure
          NatArticle.refusing = false
        end
      end
    end

    it "retries both notes after rolling back a partially stored submission" do
      owner = NatMagazine.create!(title: "Weekly")
      owner.nat_articles_attributes = [{title: "Lead"}, {title: "Hold"}]
      NatArticle.refusing = true
      NatMagazine.transaction do
        owner.save
        nat_errors(owner).should eq([{"nat_articles.base", "refused"}])
        NatArticle.all.map(&.title).should eq(["Lead"])
        raise Grant::Transaction::Rollback.new
      end
      NatArticle.count.should eq(0)
      NatArticle.refusing = false
      owner.save.should be_true
      NatArticle.order(:id).map(&.title).should eq(["Lead", "Hold"])
    ensure
      NatArticle.refusing = false
    end

    it "shows only pending copies and replaces them through the setter" do
      owner = NatMagazine.create!(title: "Weekly")
      owner.nat_articles_nested_attributes.should be_nil
      owner.nested_attributes_data.should be_empty
      owner.nat_articles_attributes = [{title: "Lead"}, {title: "Hold"}]
      NatArticle.refusing = true
      owner.save
      NatArticle.refusing = false
      owner.nat_articles_nested_attributes.should eq([{"title" => "Hold"}])
      owner.nested_attributes_data.should eq({"nat_articles" => [{"title" => "Hold"}]})
      owner.nat_articles_attributes = [{title: "Replacement"}]
      owner.save.should be_true
      NatArticle.order(:id).map(&.title).should eq(["Lead", "Replacement"])
      owner.nested_attributes_data.should be_empty
    ensure
      NatArticle.refusing = false
    end

    it "uses the reloaded singular member and checks again before a write without validation" do
      owner = NatMagazine.create!(title: "One")
      other = NatMagazine.create!(title: "Two")
      cover = NatCover.create!(nat_magazine_id: owner.id, color: "blue")
      unchecked = NatMagazine.find!(owner.id)
      unchecked.nat_cover_attributes = {id: cover.id, color: "red"}
      owner.reload_nat_cover
      owner.nat_cover_attributes = {id: cover.id, color: "red"}
      NatCover.refusing = true
      owner.save
      nat_errors(owner).should eq([{"nat_cover.base", "refused"}])
      NatCover.refusing = false
      cover.nat_magazine_id = other.id
      cover.save.should be_true
      owner.reload_nat_cover.should be_nil

      unchecked.save(validate: false)
      nat_errors(unchecked).should eq([{"nat_cover", "Record with id #{cover.id} is not associated with this record"}])
      statements = StatementRecorder.statements { owner.save }
      StatementRecorder.count(statements, "SELECT", "nat_covers").should eq(0)
      nat_errors(owner).should eq([{"nat_cover", "Record with id #{cover.id} is not associated with this record"}])
      NatCover.all.map { |row| {row.nat_magazine_id, row.color} }.should eq([{other.id, "blue"}])
      owner.reset_nat_cover
      owner.save
      nat_errors(owner).should eq([{"nat_cover", "Record with id #{cover.id} is not associated with this record"}])
    ensure
      NatCover.refusing = false
    end

    it "stores nothing for attributes that are all rejected" do
      author = NatAuthor.new(name: "a")
      author.nat_notes_attributes = [{text: ""}]

      author.save.should be_true

      author.nested_attributes_data.should be_empty
      NatNote.count.should eq(0)
    end
  end

  describe "replacing a parent before its transaction ends" do
    {% for model in [NatMagazine, NatAutoMagazine] %}
      it "commits only the outer parent after a second save rolls back on {{ model }}", tags: "panel700" do
        original = NatPublisher.create!(name: "Original")
        owner = {{ model }}.create!(title: "Weekly", nat_publisher_id: original.id)
        owner.nat_publisher_attributes = {name: "First"}
        first = owner.nat_publisher.should_not be_nil
        {{ model }}.transaction do
          owner.save.should be_true
          {{ model }}.transaction(requires_new: true) do
            owner.nat_publisher_attributes = {name: "Second"}
            owner.save.should be_true
            NatPublisher.find!({{ model }}.find!(owner.id).nat_publisher_id).name.should eq("Second")
            raise Grant::Transaction::Rollback.new
          end
          owner.nat_publisher.should_not(be_nil).name.should eq("Second")
          {{ model }}.find!(owner.id).nat_publisher_id.should eq(first.id)
        end
        owner.nat_publisher_attributes = [] of Hash(String, String)
        owner.nat_publisher.should be(first)
        owner.save.should be_true
        {{ model }}.find!(owner.id).nat_publisher_id.should eq(first.id)
        nat_publishers.should eq([{original.id, "Original"}, {first.id, "First"}])
      end

      {:new, :update, :partial}.each do |form|
        {:outer, :twice, :released, :savepoint, :commit, :caller}.each do |ending|
          it "cancels the second form on {{ model }} after #{form} #{ending}", tags: "panel700" do
            original = NatPublisher.create!(name: "Original")
            owner = {{ model }}.create!(title: "Weekly", nat_publisher_id: original.id)
            held = owner.reload_nat_publisher.should_not be_nil
            caller = NatPublisher.create!(name: "Caller") if ending == :caller
            first = nil
            second = nil
            submit = -> {
              if form == :new
                owner.nat_publisher_attributes = {name: "First"}
              else
                owner.nat_publisher_attributes = {id: original.id, name: "Discarded"}
              end
              if form == :partial
                owner.nat_cover_attributes = {color: "Blue"}
                NatCover.refusing = true
              end
              first = owner.nat_publisher.should_not be_nil
              owner.save.should be_true
              if form == :partial
                nat_errors(owner).should eq([{"nat_cover.base", "refused"}])
                owner.nat_cover_nested_attributes.should eq([{"color" => "Blue"}])
              else
                owner.errors.should be_empty
              end
              linked = {{ model }}.find!(owner.id).nat_publisher_id
              NatPublisher.find!(linked).name.should eq(form == :new ? "First" : "Discarded")
            }
            replace = -> {
              owner.nat_publisher = caller if caller
              owner.nat_publisher_attributes = {name: "Second"}
              second = owner.nat_publisher.should_not be_nil
              if ending == :twice
                owner.save.should be_true
                NatPublisher.find!({{ model }}.find!(owner.id).nat_publisher_id).name.should eq("Second")
              end
              raise Grant::Transaction::Rollback.new unless ending == :commit
            }
            {{ model }}.transaction do
              if ending == :savepoint
                {{ model }}.transaction(requires_new: true) do
                  submit.call
                  replace.call
                end
              else
                if ending == :released
                  {{ model }}.transaction(requires_new: true) { submit.call }
                else
                  submit.call
                end
                replace.call
              end
            end

            owner.nat_publisher.should be(second)
            owner.nat_publisher.should_not(be_nil).name.should eq("Second")
            unless ending == :commit
              NatPublisher.find!(original.id).name.should eq("Original")
              {{ model }}.find!(owner.id).nat_publisher_id.should eq(original.id)
            end
            owner.nat_publisher_attributes = [] of Hash(String, String)
            target = ending == :commit ? first : (caller || held)
            restored = owner.nat_publisher
            restored.should be(target)
            restored_name = restored.try(&.name)
            NatCover.refusing = false
            owner.save.should be_true
            owner.errors.should be_empty
            linked = {{ model }}.find!(owner.id).nat_publisher_id
            wanted = [{original.id, ending == :commit && form != :new ? "Discarded" : "Original"}]
            wanted << {caller.id, "Caller"} if caller
            wanted << {first.try(&.id), "First"} if form == :new && ending == :commit
            {restored_name, nat_publishers, linked}.should eq({target.try(&.name), wanted, target.try(&.id)})
            if form == :partial
              NatCover.all.map { |cover| {cover.nat_magazine_id, cover.color} }.should eq([{owner.id, "Blue"}])
            end
          ensure
            NatCover.refusing = false
          end
        end
      end
    {% end %}

    it "accepts one parent and refuses two distinct hashes before replacing either reader", tags: "panel700" do
      original = NatPublisher.create!(name: "Original")
      owner = NatMagazine.create!(title: "Weekly", nat_publisher_id: original.id)
      owner.nat_publisher_nested_attributes.should be_nil
      owner.nested_attributes_data.should be_empty
      owner.nat_publisher_attributes = [{name: "Kept"}]
      staged = owner.nat_publisher.should_not be_nil
      message = "Maximum 1 record is allowed. Got 2 records instead."
      error = expect_raises(ArgumentError, "Maximum 1 record is allowed. Got 2 records instead.") do
        owner.nat_publisher_attributes = [{name: "First"}, {name: "Second"}]
      end
      error.message.should eq(message)
      owner.nat_publisher.should be(staged)
      owner.nat_publisher_nested_attributes.should eq([{"name" => "Kept"}])
      owner.nested_attributes_data.should eq({"nat_publisher" => [{"name" => "Kept"}]})
      NatMagazine.find!(owner.id).nat_publisher_id.should eq(original.id)
      nat_publishers.should eq([{original.id, "Original"}])
      owner.save.should be_true
      owner.nat_publisher_nested_attributes.should be_nil
      owner.nested_attributes_data.should be_empty
      NatMagazine.find!(owner.id).nat_publisher_id.should eq(staged.id)
      nat_publishers.should eq([{original.id, "Original"}, {staged.id, "Kept"}])
    end

    it "counts accepted parent hashes after filtering", tags: "panel700" do
      owner = NatBook.new(title: "Daily")
      owner.nat_publisher_attributes = [{name: ""}, {name: "Only"}]
      owner.nat_publisher_nested_attributes.should eq([{"name" => "Only"}])
      owner.nested_attributes_data.should eq({"nat_publisher" => [{"name" => "Only"}]})
      owner.save.should be_true
      nat_publishers.should eq([{NatBook.find!(owner.id).nat_publisher_id, "Only"}])
    end
  end

  describe "parent cancellation across a save" do
    {% for model in [NatMagazine, NatAutoMagazine] %}
      {:update, :replacement, :mixed}.each do |form|
        {:outer, :savepoint, :commit}.each do |ending|
          {:cancel, :retry, :during, :second}.each do |next_step|
            next if ending == :commit && next_step != :cancel
            it "keeps the parent for {{ model }} #{form} #{ending} #{next_step}", tags: "parent700" do
              parent = NatPublisher.create!(name: "Original")
              owner = {{ model }}.create!(title: "Weekly", nat_publisher_id: parent.id)
              if form == :replacement
                owner.nat_publisher_attributes = {name: "NewPub"}
              else
                owner.nat_publisher_attributes = {id: parent.id, name: "Discarded"}
              end
              if form == :mixed
                owner.nat_cover_attributes = {color: "Blue"}
                NatCover.refusing = true
              end
              nat_publishers.should eq([{parent.id, "Original"}])
              attempt = -> {
                owner.save.should be_true
                if form == :mixed
                  nat_errors(owner).should eq([{"nat_cover.base", "refused"}])
                else
                  owner.errors.should be_empty
                end
                linked = {{ model }}.find!(owner.id).nat_publisher_id
                NatPublisher.find!(linked).name.should eq(form == :replacement ? "NewPub" : "Discarded")
                owner.nat_publisher_attributes = [] of Hash(String, String) if next_step == :during
                raise Grant::Transaction::Rollback.new unless ending == :commit
              }
              {{ model }}.transaction do
                if ending == :savepoint
                  {{ model }}.transaction(requires_new: true) { attempt.call }
                else
                  attempt.call
                end
              end
              unless ending == :commit
                nat_publishers.should eq([{parent.id, "Original"}])
                {{ model }}.find!(owner.id).nat_publisher_id.should eq(parent.id)
              end
              NatCover.refusing = false
              owner.nat_publisher_attributes = {name: "Second"} if next_step == :second
              if next_step == :cancel || next_step == :second
                owner.nat_publisher_attributes = [] of Hash(String, String)
              end
              owner.save.should be_true
              owner.errors.should be_empty
              linked = {{ model }}.find!(owner.id).nat_publisher_id
              if ending == :commit || next_step == :retry
                if form == :replacement
                  nat_publishers.should eq([{parent.id, "Original"}, {linked, "NewPub"}])
                else
                  linked.should eq(parent.id)
                  nat_publishers.should eq([{parent.id, "Discarded"}])
                end
              else
                linked.should eq(parent.id)
                nat_publishers.should eq([{parent.id, "Original"}])
              end
              NatCover.all.map(&.color).should eq(form == :mixed ? ["Blue"] : [] of String)
            ensure
              NatCover.refusing = false
            end
          end
        end
      end

      it "cancels a later submission back to the caller on {{ model }}", tags: "parent700" do
        parent = NatPublisher.create!(name: "Original")
        caller = NatPublisher.create!(name: "Caller")
        owner = {{ model }}.create!(title: "Weekly", nat_publisher_id: parent.id)
        owner.nat_publisher_attributes = {id: parent.id, name: "First"}
        {{ model }}.transaction do
          owner.save.should be_true
          owner.nat_publisher = caller
          owner.nat_publisher_attributes = {id: caller.id, name: "Second"}
          raise Grant::Transaction::Rollback.new
        end
        owner.nat_publisher.should_not(be_nil).name.should eq("Second")
        owner.nat_publisher_attributes = [] of Hash(String, String)
        owner.save.should be_true
        {{ model }}.find!(owner.id).nat_publisher_id.should eq(caller.id)
        nat_publishers.should eq([{parent.id, "Original"}, {caller.id, "Caller"}])
      end

      {:caller, :submission}.each do |change|
        it "keeps the later #{change} on {{ model }} after rollback", tags: "parent700" do
          parent = NatPublisher.create!(name: "Original")
          other = NatPublisher.create!(name: "Caller")
          owner = {{ model }}.create!(title: "Weekly", nat_publisher_id: parent.id)
          owner.nat_publisher_attributes = {id: parent.id, name: "First"}
          {{ model }}.transaction do
            owner.save.should be_true
            if change == :caller
              owner.nat_publisher = other
            else
              owner.nat_publisher_attributes = {name: "Second"}
            end
            raise Grant::Transaction::Rollback.new
          end
          owner.save.should be_true
          linked = {{ model }}.find!(owner.id).nat_publisher_id
          NatPublisher.find!(linked).name.should eq(change == :caller ? "Caller" : "Second")
          NatPublisher.find!(parent.id).name.should eq("Original")
        end
      end

      {% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
        {:insert, :update}.each do |operation|
          it "cancels after SQLite refuses the owner #{operation} on {{ model }}", tags: "parent700" do
            NatMagazine.adapter.open(&.exec("CREATE UNIQUE INDEX nat_unique_title ON nat_magazines (title)"))
            parent = NatPublisher.create!(name: "Original")
            {{ model }}.create!(title: "Taken")
            owner = {{ model }}.new(title: "Weekly", nat_publisher_id: parent.id)
            owner.save.should be_true if operation == :update
            owner.title = "Taken"
            owner.nat_publisher_attributes = {id: parent.id, name: "Discarded"}
            owner.save.should be_false
            nat_errors(owner).map(&.last).first.should contain("UNIQUE constraint failed: nat_magazines.title")
            NatPublisher.find!(parent.id).name.should eq("Original")
            owner.nat_publisher_attributes = [] of Hash(String, String)
            owner.title = "Allowed"
            owner.save.should be_true
            {{ model }}.find!(owner.id).nat_publisher_id.should eq(parent.id)
            NatPublisher.find!(parent.id).name.should eq("Original")
          ensure
            NatMagazine.adapter.open(&.exec("DROP INDEX IF EXISTS nat_unique_title"))
          end
        end
      {% end %}
    {% end %}

    it "accepts a caller key equal to a rolled-back autosave key", tags: "parent700" do
      magazine = NatMagazine.new(title: "Weekly")
      magazine.nat_publisher_attributes = {name: "First"}
      magazine.nat_publisher_attributes = {id: "", _destroy: true}
      saved_key = nil
      NatMagazine.transaction do
        magazine.save.should be_true
        saved_key = magazine.nat_publisher_id
        nat_errors(magazine).should eq([{"nat_publisher", NAT_NOT_ASSOCIATED}])
        raise Grant::Transaction::Rollback.new
      end
      magazine.nat_publisher_id.should be_nil
      key = saved_key.should_not be_nil
      NatPublisher.create!(id: key, name: "Given")
      magazine.nat_publisher_id = key
      magazine.reload_nat_publisher
      magazine.save.should be_true
      magazine.errors.should be_empty
      NatMagazine.find!(magazine.id).nat_publisher_id.should eq(key)
    end

    it "reports a missing parent again when the callback key rolls back", tags: "parent700" do
      publisher = NatPublisher.create!(name: "House")
      journal = NatJournal.create!(title: "Monthly")
      journal.nat_publisher_attributes = {name: "Missing"}
      journal.house_publisher_id = publisher.id
      NatJournal.transaction do
        journal.save.should be_true
        journal.errors.should be_empty
        NatJournal.find!(journal.id).nat_publisher_id.should eq(publisher.id)
        raise Grant::Transaction::Rollback.new
      end
      journal.house_publisher_id = nil
      journal.save.should be_true
      NatJournal.find!(journal.id).nat_publisher_id.should be_nil
      nat_errors(journal).should eq([{"nat_publisher", NAT_NOT_FOUND}])
    end
  end

  describe "mixed associations" do
    it "retries both manual writers after one refusal and rollback", tags: "parent700" do
      owner = NatManualMagazine.create!(title: "Manual")
      owner.nat_articles_attributes = {title: "Lead"}
      owner.nat_cover_attributes = {color: "Blue"}
      submitted = owner.nested_attributes_data
      NatCover.refusing = true
      NatManualMagazine.transaction do
        owner.store_children.should eq({true, false})
        nat_errors(owner).should eq([{"nat_cover.base", "refused"}])
        {NatArticle.count, NatCover.count}.should eq({1, 0})
        owner.nested_attributes_data.keys.should eq(["nat_cover"])
        raise Grant::Transaction::Rollback.new
      end
      {NatArticle.count, NatCover.count}.should eq({0, 0})
      owner.nested_attributes_data.should eq(submitted)
      NatCover.refusing = false
      owner.errors.clear
      owner.store_children.should eq({true, true})
      owner.nested_attributes_data.should be_empty
      owner.store_children.should eq({true, true})
      NatArticle.all.map { |article| {article.nat_magazine_id, article.title} }.should eq([{owner.id, "Lead"}])
      NatCover.all.map { |cover| {cover.nat_magazine_id, cover.color} }.should eq([{owner.id, "Blue"}])
    ensure
      NatCover.refusing = false
    end

    {true, false}.each do |article_refused|
      {:rollback, :savepoint, :commit, :replace, :during}.each do |ending|
        it "keeps the mixed submission through #{ending} with article refusal #{article_refused}" do
          owner = NatMagazine.create!(title: "Weekly")
          owner.nat_articles_attributes = [{title: "Article"}]
          owner.nat_cover_attributes = {color: "Blue"}
          NatArticle.refusing = article_refused
          NatCover.refusing = !article_refused
          failed = article_refused ? "nat_articles" : "nat_cover"
          attempt = -> {
            owner.save(validate: false)
            nat_errors(owner).should eq([{"#{failed}.base", "refused"}])
            {NatArticle.count, NatCover.count}.should eq(article_refused ? {0, 1} : {1, 0})
            if ending == :during
              owner.nat_articles_attributes = [{title: "Replacement"}]
            end
            raise Grant::Transaction::Rollback.new unless ending == :commit
          }
          NatMagazine.transaction do
            if ending == :savepoint
              NatMagazine.transaction(requires_new: true) { attempt.call }
              NatMagazine.count.should eq(1)
            else
              attempt.call
            end
          end
          if ending == :commit
            owner.nested_attributes_data.keys.should eq([failed])
          else
            {NatArticle.count, NatCover.count}.should eq({0, 0})
            owner.nested_attributes_data.keys.sort!.should eq(["nat_articles", "nat_cover"])
          end
          NatArticle.refusing = NatCover.refusing = false
          owner.nat_articles_attributes = [{title: "Replacement"}] if ending == :replace
          owner.errors.clear
          owner.save(validate: false).should be_true
          expected = ending == :replace || ending == :during ? "Replacement" : "Article"
          NatArticle.all.map(&.title).should eq([expected])
          NatCover.all.map(&.color).should eq(["Blue"])
          owner.nested_attributes_data.should be_empty
        ensure
          NatArticle.refusing = NatCover.refusing = false
        end
      end
    end
  end

  describe "isolated nested validation" do
    {true, false}.each do |loaded|
      {% for owner_type in [NatMagazine, NatAutoMagazine] %}
        {% for item in [{"nat_cover", NatCover, "color"}, {"nat_articles", NatArticle, "title"}] %}
          {% association = item[0] %}
          {% child = item[1] %}
          {% field = item[2] %}
          {% for replacement in ["empty", "update", "retry", "discard"] %}
            it "isolates {{ owner_type }} {{ association.id }} {{ replacement.id }} loaded=#{loaded}" do
              owner = {{ owner_type }}.create!(title: "Weekly")
              child = {{ child }}.create!(nat_magazine_id: owner.id, {{ field.id }}: "Original")
              if loaded
                {% if association == "nat_articles" %}
                  held = owner.reload_nat_articles.records_for_ids([child.id] of Grant::Columns::Type).first
                {% else %}
                  held = owner.reload_nat_cover
                {% end %}
              end
              owner.{{ association.id }}_attributes = {id: child.id, {{ field.id }}: "Pending"}
              validation = StatementRecorder.statements { owner.valid?.should be_true }
              StatementRecorder.count(validation, "SELECT", {{ association == "nat_cover" ? "nat_covers" : "nat_articles" }}).should eq(loaded ? 0 : 1)
              held.{{ field.id }}.should eq("Original") if held
              {% if replacement == "retry" || replacement == "discard" %}
                {{ child }}.refusing = true
                owner.save
                nat_errors(owner).should eq([{"{{ association.id }}.base", "refused"}])
                {{ child }}.find!(child.id).{{ field.id }}.should eq("Original")
                {{ child }}.refusing = false
              {% end %}
              {% if replacement == "empty" || replacement == "discard" %}
                owner.{{ association.id }}_attributes = [] of Hash(String, String)
                expected = "Original"
              {% elsif replacement == "update" %}
                owner.{{ association.id }}_attributes = {id: child.id, {{ field.id }}: "Corrected"}
                expected = "Corrected"
              {% else %}
                expected = "Pending"
              {% end %}
              owner.save.should be_true
              owner.errors.should be_empty
              {{ child }}.find!(child.id).{{ field.id }}.should eq(expected)
            ensure
              {{ child }}.refusing = false
            end
          {% end %}
        {% end %}

        it "isolates {{ owner_type }} publisher loaded=#{loaded}" do
          parent = NatPublisher.create!(name: "Original")
          owner = {{ owner_type }}.create!(title: "Weekly", nat_publisher_id: parent.id)
          held = owner.reload_nat_publisher if loaded
          owner.nat_publisher_attributes = {id: parent.id, name: "Pending"}
          owner.valid?.should be_true
          owner.nat_publisher_attributes = [] of Hash(String, String)
          owner.save.should be_true
          NatPublisher.find!(parent.id).name.should eq("Original")
          held.name.should eq("Original") if held
        end
      {% end %}
    end

    {% for owner_type in [NatBook, NatPoster, NatAutoMagazine] %}
      it "cancels only unsaved parent changes on {{ owner_type }}" do
        parent = NatPublisher.create!(name: "Original")
        owner = {{ owner_type }}.create!(title: "Weekly", nat_publisher_id: parent.id)
        held = owner.reload_nat_publisher.should_not be_nil
        owner.nat_publisher_attributes = {id: parent.id, name: "Discarded"}
        owner.valid?.should be_true
        held.name.should eq("Original")
        owner.nat_publisher_attributes = [] of Hash(String, String)
        owner.save.should be_true
        NatPublisher.find!(parent.id).name.should eq("Original")
        owner.nat_publisher_attributes = {id: parent.id, name: "Saved"}
        owner.save.should be_true
        owner.nat_publisher_attributes = [] of Hash(String, String)
        owner.save.should be_true
        {{ owner_type }}.find!(owner.id).nat_publisher_id.should eq(parent.id)
        NatPublisher.find!(parent.id).name.should eq("Saved")
      end
    {% end %}

    it "keeps application edits on a loaded collection member" do
      owner = NatAuthor.create!(name: "One")
      post = NatPost.create!(nat_author_id: owner.id, title: "Old", body: "Stored")
      owner.reload_nat_posts
      held = owner.nat_posts.records_for_ids([post.id] of Grant::Columns::Type).first
      held.body = "Application"
      owner.nat_posts_attributes = {id: post.id, title: "New"}
      owner.valid?.should be_true
      owner.save.should be_true
      NatPost.find!(post.id).body.should eq("Application")
    end

    it "leaves application edits on a loaded singular record to its owner" do
      owner = NatAuthor.create!(name: "One")
      profile = NatProfile.create!(nat_author_id: owner.id, bio: "Stored")
      held = owner.reload_nat_profile.should_not be_nil
      held.bio = "Application"
      owner.nat_profile_attributes = {id: profile.id, label: "Nested"}
      owner.valid?.should be_true
      owner.save.should be_true
      NatProfile.find!(profile.id).bio.should eq("Stored")
      held.bio.should eq("Application")
    end
  end

  describe "mutable submissions" do
    {:input, :association, :data, :child}.each do |route|
      it "protects a submitted array from edits through #{route}" do
        owner = NatMagazine.create!(title: "Weekly")
        tags = ["original"]
        owner.nat_articles_attributes = [{title: "Lead", tags: ["lead"]}, {title: "Hold", tags: tags}]
        copy = case route
               when :association then owner.nat_articles_nested_attributes.should_not(be_nil)[1]["tags"]
               when :data        then owner.nested_attributes_data["nat_articles"][1]["tags"]
               else                   tags
               end
        copy.should be_a(Array(String))
        copy << "extra" if copy.is_a?(Array(String)) && route != :child
        owner.nat_articles_nested_attributes.should_not(be_nil).last["tags"].should eq(["original"])
        NatArticle.refusing = true
        owner.save
        nat_errors(owner).should eq([{"nat_articles.base", "refused"}])
        NatArticle.all.map(&.title).should eq(["Lead"])
        if route == :child
          refused = NatArticle.refused.should_not be_nil
          refused.tags.should_not(be_nil) << "extra"
        end
        owner.nat_articles_nested_attributes.should_not(be_nil).last["tags"].should eq(["original"])
        NatArticle.refusing = false
        owner.save.should be_true
        NatArticle.order(:id).map(&.tags).should eq([["lead"], ["original"]])
      ensure
        NatArticle.refusing = false
        NatArticle.refused = nil
      end
    end
  end

  {% for item in [{"nat_articles", NatArticle, "title"}, {"nat_cover", NatCover, "color"}] %}
    {% association = item[0] %}
    {% child = item[1] %}
    {% field = item[2] %}
    {:foreign, :unknown, :several}.each do |kind|
      it "preserves pending {{ association.id }} after a refused replacement, kind=#{kind}" do
        owner = NatMagazine.create!(title: "One")
        other = NatMagazine.create!(title: "Two")
        mine = {{ child }}.create!(nat_magazine_id: owner.id, {{ field.id }}: "Old")
        foreign = {{ child }}.create!(nat_magazine_id: other.id, {{ field.id }}: "Other")
        owner.{{ association.id }}_attributes = {id: mine.id, {{ field.id }}: "Pending"}
        ids = [kind == :unknown ? 999_999_i64 : foreign.id]
        ids << 999_999_i64 if kind == :several
        message = "Couldn't find {{ child }} with id=#{ids.join(", ")} for NatMagazine with id=#{owner.id}"
        error = expect_raises(Grant::RecordNotFound, message) do
          owner.{{ association.id }}_attributes = ([mine.id] + ids).map { |id| {id: id, {{ field.id }}: "Rejected"} }
        end
        error.message.should eq(message)
        owner.save.should be_true
        {{ child }}.find!(mine.id).{{ field.id }}.should eq("Pending")
        {{ child }}.find!(foreign.id).{{ field.id }}.should eq("Other")
      end
    end
  {% end %}

  it "stores the second submission under its own id after a refused removal" do
    owner = NatMagazine.create!(title: "Weekly")
    first = NatArticle.create!(nat_magazine_id: owner.id, title: "First")
    second = NatArticle.create!(nat_magazine_id: owner.id, title: "Second")
    owner.nat_articles_attributes = {id: first.id, _destroy: true}
    NatArticle.refusing = true
    owner.save
    nat_errors(owner).should eq([{"nat_articles.base", "refused"}])
    NatArticle.refusing = false
    owner.nat_articles_attributes = {id: second.id, title: "Edited"}
    owner.save.should be_true
    NatArticle.order(:id).map(&.title).should eq(["First", "Edited"])
  ensure
    NatArticle.refusing = false
  end

  it "refuses a missing or malformed form and preserves pending work" do
    owner = NatMagazine.create!(title: "One")
    owner.nat_articles_attributes = {title: "Pending"}
    {nil, "invalid"}.each do |input|
      message = "Nested attributes must be an Array, Hash, or NamedTuple"
      error = expect_raises(ArgumentError, message) { owner.nat_articles_attributes = input }
      error.message.should eq(message)
    end
    owner.save.should be_true
    NatArticle.all.map(&.title).should eq(["Pending"])
  end

  {1_u8, 10_u8}.each do |amount|
    it "counts required owner lookups for #{amount} creations" do
      owner = NatMagazine.create!(title: "Weekly")
      owner.covers_attributes = Array.new(amount.to_i) { |index| {color: "Blue #{index}"} }
      validation = StatementRecorder.statements { owner.valid?.should be_true }
      write = StatementRecorder.statements { owner.save(validate: false).should be_true }
      NatCover.count.should eq(amount)
      StatementRecorder.count(validation, "SELECT", "nat_magazines").should eq(amount)
      StatementRecorder.count(write, "SELECT", "nat_magazines").should eq(amount)
    end
  end

  describe "limit" do
    it "stores as many records as the limit" do
      author = NatAuthor.new(name: "a")
      author.nat_posts_attributes = (1..5).map { |i| {title: "p#{i}", body: "b"} }
      author.save.should be_true
      NatPost.where(nat_author_id: author.id).count.should eq(5)
    end

    it "raises for more records than the limit" do
      author = NatAuthor.new(name: "a")
      error = expect_raises(ArgumentError, "Maximum 5 records are allowed. Got 6 records instead.") do
        author.nat_posts_attributes = (1..6).map { |i| {title: "p#{i}", body: "b"} }
      end
      error.message.should eq("Maximum 5 records are allowed. Got 6 records instead.")
    end
  end
end
