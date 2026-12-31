require "../../support/test_connection"

# Issues #757, #758, #759 and #760: when a submitted record belongs to which
# owner, and until when. The rules stand at the top of
# src/grant/nested_attributes/ownership.cr; the walk over all states is in
# submission_owner_walk_spec.cr. These are the examples of the issues and the
# neighbors, on the adapter of the run.
module SubmissionOwner
  {% begin %}
    {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

    class Pub < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_pubs
      column id : Int64, primary: true
      column name : String?
      column city : String?
    end

    class Note < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_notes
      column id : Int64, primary: true
      column book_id : Int64?
      column text : String?
      column page : String?
      before_save :refuse

      class_property? refusing = false

      private def refuse : Nil
        abort!("refused") if Note.refusing?
      end
    end

    class Cover < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_covers
      column id : Int64, primary: true
      column color : String?
      column size : String?
      belongs_to :book, class_name: Book, foreign_key: book_id : Int64?, optional: true
      before_save :refuse

      class_property? refusing = false

      private def refuse : Nil
        abort!("refused") if Cover.refusing?
      end
    end

    class Book < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_books
      column id : Int64, primary: true
      column title : String?
      belongs_to :pub, class_name: Pub, foreign_key: pub_id : Int64?, optional: true
      has_many :notes, class_name: Note, foreign_key: :book_id
      has_one :cover, class_name: Cover, foreign_key: :book_id, autosave: true
      accepts_nested_attributes_for pub : Pub, allow_destroy: true, reject_if: :all_blank
      accepts_nested_attributes_for notes : Note, allow_destroy: true, reject_if: :all_blank
      accepts_nested_attributes_for cover : Cover, update_only: true
      enable_nested_saves
    end

    # The same books, each with a key setter that an app wrote itself.
    {% for name in %w(UntypedBook UnionBook NarrowBook ListBook) %}
      class {{ name.id }} < Grant::Base
        connection {{ adapter_literal }}
        table submission_owner_books
        column id : Int64, primary: true
        column title : String?
        belongs_to :pub, class_name: Pub, foreign_key: pub_id : Int64?, optional: true

        {% if name == "UntypedBook" %}
          def pub_id=(value)
            self.pub_id = value.to_s.to_i64
          end
        {% elsif name == "UnionBook" %}
          def pub_id=(value : String | Int32)
            self.pub_id = value.to_i64
          end
        {% elsif name == "NarrowBook" %}
          def pub_id=(value : Int64)
            attribute_will_change!("pub_id")
            @pub_id = value
          end
        {% else %}
          def pub_id=(value : Array(T)) forall T
            self.pub_id = value.first.to_s.to_i64
          end
        {% end %}

        accepts_nested_attributes_for pub : Pub
        enable_nested_saves
      end
    {% end %}

    # A publisher that is known by a code, which the form gives.
    class CodePub < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_code_pubs
      column id : Int64, primary: true
      column code : String?
      column name : String?
    end

    class CodeBook < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_code_books
      column id : Int64, primary: true
      belongs_to :pub, class_name: CodePub, foreign_key: pub_code : String?, primary_key: :code, optional: true
      accepts_nested_attributes_for pub : CodePub, allow_destroy: true
      enable_nested_saves
      before_save :refuse

      class_property? refusing = false

      private def refuse : Nil
        abort!("refused") if CodeBook.refusing?
      end
    end

    # The same tables with `update_only` on the parent and on the list.
    class Leaflet < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_books
      column id : Int64, primary: true
      column title : String?
      belongs_to :pub, class_name: Pub, foreign_key: pub_id : Int64?, optional: true
      has_many :notes, class_name: Note, foreign_key: :book_id
      accepts_nested_attributes_for pub : Pub, update_only: true, allow_destroy: true
      accepts_nested_attributes_for notes : Note, update_only: true
      enable_nested_saves
    end

    # A child whose key the application sets.
    class Stamp < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_stamps
      column code : String, primary: true, auto: false
      column book_id : Int64?
      column text : String?
    end

    # The same tables with a `has_one` that is replaced, not updated.
    class Folder < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_books
      column id : Int64, primary: true
      column title : String?
      has_one :cover, class_name: Cover, foreign_key: :book_id
      has_many :stamps, class_name: Stamp, foreign_key: :book_id
      accepts_nested_attributes_for cover : Cover, allow_destroy: true
      accepts_nested_attributes_for stamps : Stamp, allow_destroy: true
      enable_nested_saves
    end

    # An owner of books, which take submissions of their own.
    class House < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_pubs
      column id : Int64, primary: true
      column name : String?
      has_many :books, class_name: Book, foreign_key: :pub_id
      accepts_nested_attributes_for books : Book
      enable_nested_saves
    end

    # Two classes in one table.
    class Print < Grant::Base
      include Grant::STI
      connection {{ adapter_literal }}
      table submission_owner_prints
      column id : Int64, primary: true
      column type : String
      belongs_to :pub, class_name: Pub, foreign_key: pub_id : Int64?, optional: true
      accepts_nested_attributes_for pub : Pub
      enable_nested_saves
    end

    class Poster < Print
    end

    # A record with a key of two columns.
    class Shelf < Grant::Base
      connection {{ adapter_literal }}
      table submission_owner_shelves
      column room : Int64, primary: true, auto: false
      column place : Int64, primary: true, auto: false
      column title : String?
      include Grant::CompositePrimaryKey
      composite_primary_key room, place
      belongs_to :pub, class_name: Pub, foreign_key: pub_id : Int64?, optional: true
      accepts_nested_attributes_for pub : Pub
      enable_nested_saves
    end
  {% end %}

  NOT_FOUND = "Associated record not found for update_only nested attributes"

  def self.create_tables : Nil
    {% for model in %w(Pub Note Cover Stamp Book Shelf Print CodePub CodeBook) %}
      {{ model.id }}.migrator.drop_and_create
    {% end %}
  end

  def self.drop_tables : Nil
    {% for model in %w(Pub Note Cover Stamp Book Shelf Print CodePub CodeBook) %}
      {{ model.id }}.migrator.drop
    {% end %}
  end

  def self.rolled_back(savepoint : Bool = false, & : ->) : Nil
    Book.transaction(requires_new: savepoint) do
      yield
      raise Grant::Transaction::Rollback.new
    end
  end

  def self.stored_book : Book
    Book.create!(title: "Book", pub_id: Pub.create!(name: "Original").id)
  end

  def self.stored_code_book : CodeBook
    CodeBook.create!(pub_code: CodePub.create!(code: "o", name: "Original").code)
  end

  # The stored link of *book*, and the codes and names of all publishers.
  def self.codes(book : CodeBook) : {String?, Array({String?, String?})}
    {CodeBook.find!(book.id).pub_code, CodePub.order(id: :asc).to_a.map { |pub| {pub.code, pub.name} }}
  end

  def self.link_of(book : Book | Leaflet) : String?
    Book.find!(book.id).pub.try(&.name)
  end

  def self.pubs : Array(String?)
    Pub.order(id: :asc).to_a.map(&.name)
  end

  def self.notes_of(book : Book | Leaflet) : Array(String?)
    Note.where(book_id: book.id).order(id: :asc).to_a.map(&.text)
  end

  def self.covers_of(book : Book | Folder) : Array(String?)
    Cover.where(book_id: book.id).order(id: :asc).to_a.map(&.color)
  end
end

describe "nested attributes: whose submission it is" do
  before_each do
    TestConnection.ensure_registered
    SubmissionOwner.create_tables
    SubmissionOwner::Note.refusing = false
    SubmissionOwner::Cover.refusing = false
    SubmissionOwner::CodeBook.refusing = false
  end

  after_all { SubmissionOwner.drop_tables }

  describe "reset of a submitted parent" do
    it "gives back the link the book had before the submission (#757)" do
      book = SubmissionOwner.stored_book
      book = SubmissionOwner::Book.find!(book.id)
      book.pub_attributes = {name: "Other"}
      book.reset_pub
      book.changed?.should be_false
      book.pub.try(&.name).should eq("Original")
      book.pub_nested_attributes.should be_nil
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Original")
      SubmissionOwner.pubs.should eq(["Original"])
    end

    it "gives back the link through reload_pub, reset_association and the association proxy" do
      {"reload_pub", "reset_association", "reload_association", "proxy"}.each do |way|
        book = SubmissionOwner.stored_book
        book.pub_attributes = {name: "Other"}
        case way
        when "reload_pub"         then book.reload_pub.try(&.name).should eq("Original")
        when "reset_association"  then book.reset_association(:pub)
        when "reload_association" then book.reload_association(:pub)
        else                           book.association(:pub).reset
        end
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq("Original")
      end
      SubmissionOwner.pubs.should eq(["Original"] * 4)
    end

    it "gives back the link through clear_loaded_associations, and reload reads the stored one" do
      book = SubmissionOwner.stored_book
      book.pub_attributes = {name: "Other"}
      book.clear_loaded_associations
      book.pub.try(&.name).should eq("Original")

      book.pub_id = nil
      book.pub_attributes = {name: "Other"}
      book.reload
      book.pub.try(&.name).should eq("Original")
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Original")
      SubmissionOwner.pubs.should eq(["Original"])
    end

    it "has the stored link after a reload, not an unsaved one of before the submission" do
      given = SubmissionOwner::Pub.create!(name: "Given")
      book = SubmissionOwner::Book.create!(title: "Book")
      {"reload", "lock!"}.each do |way|
        book.pub_id = given.id
        book.pub_attributes = {name: "Other"}
        way == "reload" ? book.reload : SubmissionOwner::Book.transaction { book.lock!(force: true) }
        book.pub_id.should be_nil
      end
      shelf = SubmissionOwner::Shelf.create!(room: 1_i64, place: 2_i64, title: "Shelf")
      shelf.pub_id = given.id
      shelf.pub_attributes = {name: "Other"}
      shelf.reload
      shelf.pub_id.should be_nil
    end

    it "leaves a book without a publisher without one" do
      book = SubmissionOwner::Book.create!(title: "Book")
      book.pub_attributes = {name: "Other"}
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.link_of(book).should be_nil
      SubmissionOwner.pubs.should be_empty
    end

    it "keeps a link that the caller set after the submission" do
      given = SubmissionOwner::Pub.create!(name: "Given")
      {"key", "record", "nil key", "nil record"}.each do |way|
        book = SubmissionOwner.stored_book
        book.pub_attributes = {name: "Other"}
        case way
        when "key"     then book.pub_id = given.id
        when "record"  then book.pub = given
        when "nil key" then book.pub_id = nil
        else                book.pub = nil
        end
        book.reset_pub
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq(way.starts_with?("nil") ? nil : "Given")
      end
    end

    it "gives back the first link after two submissions, and the stored one after a save" do
      book = SubmissionOwner.stored_book
      book.pub_attributes = {name: "One"}
      book.pub_attributes = {name: "Two"}
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Original")

      book.pub_attributes = {name: "Three"}
      book.save.should be_true
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Three")

      # The link of an earlier submission is history once it was stored.
      book.pub_id = nil
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.link_of(book).should be_nil
    end

    it "drops a submitted edit and a submitted removal of the stored publisher" do
      {({"name" => "Edited"} of String => Grant::Columns::Type), ({"_destroy" => true} of String => Grant::Columns::Type)}.each do |fields|
        book = SubmissionOwner.stored_book
        book.pub_attributes = fields.merge({"id" => book.pub_id.as(Grant::Columns::Type)})
        book.reset_pub
        book.pub_nested_attributes.should be_nil
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq("Original")
      end
    end

    it "gives back the key that stood beside a built publisher which a submission removed" do
      leaflet = SubmissionOwner::Leaflet.create!(title: "Leaflet")
      given = SubmissionOwner::Pub.create!(name: "Given")
      leaflet.pub = SubmissionOwner::Pub.new(name: "Built")
      leaflet.write_attribute("pub_id", given.id)
      leaflet.pub_attributes = {"_destroy" => true}
      leaflet.pub_id.should be_nil
      leaflet.reset_pub
      leaflet.save.should be_true
      SubmissionOwner.link_of(leaflet).should eq("Given")
      SubmissionOwner.pubs.should eq(["Given"])
    end

    it "gives the link back when the submission was saved, reset and rolled back" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.pub_attributes = {name: "Other"}
        book.save.should be_true
        book.reset_pub
      end
      book.pub_nested_attributes.should be_nil
      book.pub.try(&.name).should eq("Original")
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Original")
      SubmissionOwner.pubs.should eq(["Original"])
    end

    it "drops a saved submission at a reload, and a rollback leaves it dropped" do
      {true, false}.each do |read_again|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.pub_attributes = {name: "New"}
          book.save.should be_true
          book.reload
          book.pub.try(&.name).should eq("New") if read_again
        end
        book.nested_attributes_data.should be_empty
        book.pub.try(&.name).should eq("Original")
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq("Original")
        SubmissionOwner::Pub.where(name: "New").count.should eq(0)
      end
    end

    it "stores or drops the second publisher when the save of the first is rolled back" do
      {true, false}.each do |dropped|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.pub_attributes = {name: "First"}
          book.save.should be_true
          book.pub_attributes = {name: "Second"}
        end
        book.reset_pub if dropped
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq(dropped ? "Original" : "Second")
      end
      SubmissionOwner.pubs.should eq(["Original", "Original", "Second"])
    end

    it "keeps a publisher the caller gave after the save when that save is rolled back" do
      given = SubmissionOwner::Pub.create!(name: "Given")
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.pub_attributes = {name: "Other"}
        book.save.should be_true
        book.pub = given
      end
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Given")
      SubmissionOwner.pubs.should eq(["Given", "Original"])
    end

    it "gives back the link of a record with a key of two columns" do
      pub = SubmissionOwner::Pub.create!(name: "Original")
      shelf = SubmissionOwner::Shelf.create!(room: 1_i64, place: 2_i64, title: "Shelf", pub_id: pub.id)
      shelf.pub_attributes = {name: "Other"}
      shelf.reload
      shelf.pub_id.should eq(pub.id)
      shelf.pub_attributes = {name: "Other"}
      shelf.reset_pub
      shelf.save.should be_true
      SubmissionOwner::Shelf.find!({1_i64, 2_i64}).pub_id.should eq(pub.id)

      SubmissionOwner.rolled_back do
        shelf.pub_attributes = {name: "First"}
        shelf.save.should be_true
        shelf.pub_attributes = {id: shelf.pub_id, name: "Second"}
      end
      copy = shelf.clone
      copy.pub_id.should eq(pub.id)
      shelf.save.should be_true
      SubmissionOwner.pubs.should eq(["Original", "Second"])
      SubmissionOwner::Shelf.find!({1_i64, 2_i64}).pub.try(&.name).should eq("Second")
    end
  end

  describe "a key setter that the app wrote itself" do
    {% for name, value in {"UntypedBook" => "given.id.to_s", "UnionBook" => "given.id.to_s", "NarrowBook" => "given.id.should_not(be_nil)", "ListBook" => "[given.id]"} %}
      it "stores a submitted publisher, and keeps the key that the caller gives {{ name.id }}" do
        given = SubmissionOwner::Pub.create!(name: "Given")
        book = SubmissionOwner::{{ name.id }}.new(title: "Book")
        book.pub_attributes = {name: "New"}
        book.save.should be_true
        SubmissionOwner::{{ name.id }}.find!(book.id).pub.try(&.name).should eq("New")

        book.pub_attributes = {name: "Other"}
        book.pub_id = {{ value.id }}
        book.reset_pub
        book.save.should be_true
        SubmissionOwner::{{ name.id }}.find!(book.id).pub.try(&.name).should eq("Given")
        SubmissionOwner.pubs.should eq(["Given", "New"])
      end
    {% end %}
  end

  describe "a submitted publisher whose key is there before the save" do
    original = {"o", "Original"}

    it "is the link once it is saved, and leaves the link of before after a reset" do
      book = SubmissionOwner.stored_code_book
      book.pub_attributes = {code: "n", name: "New"}
      book.reset_pub
      book.changed?.should be_false
      book.save.should be_true
      SubmissionOwner.codes(book).should eq({"o", [original]})

      book.pub_attributes = {code: "n", name: "New"}
      book.save.should be_true
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.codes(book).should eq({"n", [original, {"n", "New"}]})
    end

    it "stays with the original after dup and clone" do
      book = SubmissionOwner.stored_code_book
      book.pub_attributes = {code: "n", name: "New"}
      {book.dup, book.clone}.each do |copy|
        copy.save.should be_true
        SubmissionOwner.codes(copy).should eq({"o", [original]})
      end
      book.save.should be_true
      SubmissionOwner.codes(book).should eq({"n", [original, {"n", "New"}]})
    end

    it "leaves the link of before when the save was refused" do
      book = SubmissionOwner.stored_code_book
      book.pub_attributes = {code: "n", name: "New"}
      SubmissionOwner::CodeBook.refusing = true
      book.save.should be_false
      SubmissionOwner::CodeBook.refusing = false
      book.dup.pub_code.should eq("o")
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.codes(book).should eq({"o", [original]})
    end

    it "keeps an edit after a reset and a rollback, also one that gives another code" do
      { {"n", {"name" => "Second"}}, {"m", {"name" => "Second", "code" => "m"}} }.each do |code, edit|
        {"save", "reset", "clone"}.each do |ending|
          SubmissionOwner::CodePub.clear
          book = SubmissionOwner.stored_code_book
          SubmissionOwner.rolled_back do
            book.pub_attributes = {code: "n", name: "First"}
            book.save.should be_true
            book.reset_pub
            book.pub_attributes = edit.merge({"id" => book.pub.try(&.id)})
          end
          book.reset_pub if ending == "reset"
          book = book.clone if ending == "clone"
          book.save.should be_true
          SubmissionOwner.codes(book).should eq(ending == "save" ? {code, [original, {code, "Second"}]} : {"o", [original]})
        end
      end
    end

    it "keeps another code that the caller set through the attributes" do
      SubmissionOwner::CodePub.create!(code: "g", name: "Given")
      book = SubmissionOwner.stored_code_book
      book.pub_attributes = {code: "n", name: "New"}
      book.set_attributes({"pub_code" => "g"})
      book.reset_pub
      book.save.should be_true
      SubmissionOwner.codes(book).first.should eq("g")
    end
  end

  describe "a rollback" do
    it "keeps the newest submitted edit of a new publisher (#758)" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.pub_attributes = {name: "First"}
        book.save
        book.pub_attributes = {id: book.pub_id, name: "Second"}
      end
      book.save.should be_true
      SubmissionOwner.pubs.should eq(["Original", "Second"])
      SubmissionOwner.link_of(book).should eq("Second")
      book.save.should be_true
      SubmissionOwner.pubs.should eq(["Original", "Second"])
    end

    it "keeps an edit that was saved before the rollback, and every field of several edits" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.pub_attributes = {name: "First", city: "Rome"}
        book.save
        book.pub_attributes = {id: book.pub_id, name: "Second"}
        book.save
        book.pub_attributes = {id: book.pub_id, city: "Oslo"}
      end
      book.save.should be_true
      SubmissionOwner.pubs.should eq(["Original", "Second"])
      SubmissionOwner::Pub.find_by!(name: "Second").city.should eq("Oslo")
    end

    it "keeps an edit of the saved publisher that was read again after a reset, without the edit that the reset dropped" do
      {true, false}.each do |saved|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.pub_attributes = {name: "First"}
          book.save.should be_true
          book.pub_attributes = {id: book.pub_id, name: "Dropped", city: "Dropped"}
          book.reset_pub
          book.pub_attributes = {id: book.pub_id, name: "Second"}
          book.save.should be_true if saved
        end
        2.times { book.save.should be_true }
        SubmissionOwner.link_of(book).should eq("Second")
        SubmissionOwner::Pub.where(name: "Second").to_a.map(&.city).should eq([nil])
        SubmissionOwner::Pub.clear
      end
    end

    it "keeps the saved edits, a removal and the caller's own link after a reset" do
      {"edit" => "Second", "removal" => nil, "other" => "Other"}.each do |way, name|
        other = SubmissionOwner::Pub.create!(name: "Given")
        book = SubmissionOwner::Book.create!(title: "Book")
        SubmissionOwner.rolled_back do
          book.pub_attributes = {name: "First"}
          book.save.should be_true
          book.pub_attributes = {id: book.pub_id, name: "Second"}
          book.save.should be_true
          book.reset_pub
          book.pub_id = other.id if way == "other"
          book.pub_attributes = way == "other" ? {"id" => other.id, "name" => "Other"} : {"id" => book.pub_id, "city" => "Paris"}
          book.pub_attributes = {"id" => book.pub_id, "_destroy" => true} if way == "removal"
        end
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq(name)
      end
      SubmissionOwner.pubs.should eq(["Given", "Second", "Given", "Other"])
    end

    it "keeps the edit when only a savepoint rolls back" do
      {true, false}.each do |saved|
        book = SubmissionOwner::Book.create!(title: "Book")
        SubmissionOwner::Book.transaction do
          SubmissionOwner.rolled_back(savepoint: true) do
            book.pub_attributes = {name: "First"}
            book.save
            book.pub_attributes = {id: book.pub_id, name: "Second"}
            book.save if saved
          end
          book.save.should be_true
        end
        SubmissionOwner.link_of(book).should eq("Second")
      end
      SubmissionOwner.pubs.should eq(["Second", "Second"])
    end

    it "keeps the edit through two rollbacks, one inside the other and one after the other" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.pub_attributes = {name: "First"}
        book.save
        SubmissionOwner.rolled_back(savepoint: true) do
          book.pub_attributes = {id: book.pub_id, name: "Second"}
          book.save
        end
      end
      SubmissionOwner.rolled_back { book.save.should be_true }
      book.save.should be_true
      SubmissionOwner.pubs.should eq(["Original", "Second"])
      SubmissionOwner.link_of(book).should eq("Second")
    end

    it "keeps the edit when the publisher was saved by itself" do
      book = SubmissionOwner.stored_book
      pub = book.pub!
      SubmissionOwner.rolled_back do
        pub.city = "Rome"
        book.pub = pub
        pub.save.should be_true
        book.pub_attributes = {id: pub.id, name: "Second"}
      end
      book.save.should be_true
      SubmissionOwner.link_of(book).should eq("Second")
      SubmissionOwner::Pub.find!(pub.id).city.should eq("Rome")
    end

    it "stores finished lists of children again, once" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.notes_attributes = [{text: "One"}, {text: "Two"}]
        book.save.should be_true
        book.notes_nested_attributes.should be_nil
      end
      SubmissionOwner.rolled_back { book.save.should be_true }
      book.save.should be_true
      book.save.should be_true
      SubmissionOwner.notes_of(book).should eq(["One", "Two"])
    end

    it "stores the list that replaced a finished one, and none after an empty one" do
      {true, false}.each do |emptied|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.notes_attributes = {text: "One"}
          book.save.should be_true
          if emptied
            book.notes_attributes = [] of Hash(String, String)
          else
            book.notes_attributes = {text: "Two"}
          end
        end
        book.save.should be_true
        SubmissionOwner.notes_of(book).should eq(emptied ? [] of String : ["Two"])
      end
    end

    it "changes and destroys a stored child again" do
      book = SubmissionOwner.stored_book
      kept = SubmissionOwner::Note.create!(book_id: book.id, text: "Old")
      gone = SubmissionOwner::Note.create!(book_id: book.id, text: "Gone")
      SubmissionOwner.rolled_back do
        book.notes_attributes = [{"id" => kept.id, "text" => "New"}, {"id" => gone.id, "_destroy" => true}]
        book.save.should be_true
      end
      SubmissionOwner.notes_of(book).should eq(["Old", "Gone"])
      book.save.should be_true
      SubmissionOwner.notes_of(book).should eq(["New"])
    end
  end

  describe "a rollback of a new child that was edited by its id" do
    it "stores the child of a list with its newest edit, once" do
      {true, false}.each do |saved|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.notes_attributes = {text: "First", page: "1"}
          book.save.should be_true
          book.notes_attributes = {id: SubmissionOwner::Note.first!.id, text: "Second"}
          book.save.should be_true if saved
        end
        book.notes_nested_attributes.should eq([{"text" => "Second", "page" => "1"}])
        2.times { book.save.should be_true }
        book.errors.should be_empty
        SubmissionOwner::Note.where(book_id: book.id).to_a.map { |note| {note.text, note.page} }.should eq([{"Second", "1"}])
        SubmissionOwner::Note.clear
      end
    end

    it "stores the child of a has_one with its newest edit, once" do
      {true, false}.each do |saved|
        folder = SubmissionOwner::Folder.create!(title: "Folder")
        SubmissionOwner.rolled_back do
          folder.cover_attributes = {color: "Red", size: "A4"}
          folder.save.should be_true
          folder.cover_attributes = {id: folder.cover!.id, color: "Blue"}
          folder.save.should be_true if saved
        end
        2.times { folder.save.should be_true }
        folder.errors.should be_empty
        SubmissionOwner::Cover.where(book_id: folder.id).to_a.map { |cover| {cover.color, cover.size} }.should eq([{"Blue", "A4"}])
        SubmissionOwner::Cover.clear
      end
    end

    it "does the same with update_only, with and without the id" do
      Indexable.each_cartesian([[true, false], [true, false]]) do |(saved, with_id)|
        book = SubmissionOwner::Book.new(title: "Book")
        SubmissionOwner.rolled_back do
          book.cover_attributes = {color: "Red", size: "A4"}
          book.save.should be_true
          book.cover_attributes = with_id ? {"id" => book.cover!.id, "color" => "Blue"} : {"color" => "Blue"}
          book.save.should be_true if saved
        end
        2.times { book.save.should be_true }
        book.errors.should be_empty
        SubmissionOwner::Cover.where(book_id: book.id).to_a.map { |cover| {cover.color, cover.size} }.should eq([{"Blue", "A4"}])
      end
    end

    it "edits the first child of a list with update_only" do
      {true, false}.each do |saved|
        leaflet = SubmissionOwner::Leaflet.new
        SubmissionOwner.rolled_back do
          leaflet.notes_attributes = [{text: "One", page: "1"}, {text: "Two", page: "2"}]
          leaflet.save.should be_true
          leaflet.notes_attributes = {text: "Edited"}
          leaflet.save.should be_true if saved
        end
        leaflet.save.should be_true
        leaflet.errors.should be_empty
        SubmissionOwner::Note.where(book_id: leaflet.id).order(id: :asc).to_a.map { |note| {note.text, note.page} }.should eq([{"Edited", "1"}, {"Two", "2"}])
      end
    end

    it "keeps the children beside it, the new ones and the edited ones" do
      book = SubmissionOwner.stored_book
      old = SubmissionOwner::Note.create!(book_id: book.id, text: "Old")
      SubmissionOwner.rolled_back do
        book.notes_attributes = [{"text" => "One"}, {"id" => old.id, "text" => "New"}, {"text" => "Two"}]
        book.save.should be_true
        two = SubmissionOwner::Note.find_by!(text: "Two")
        book.notes_attributes = [{"text" => "Three"}, {"id" => two.id, "text" => "Second"}]
      end
      book.save.should be_true
      book.errors.should be_empty
      SubmissionOwner.notes_of(book).should eq(["New", "One", "Second", "Three"])
    end

    it "keeps every field of several edits, in one list and in several" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.notes_attributes = {text: "First"}
        book.save.should be_true
        id = SubmissionOwner::Note.first!.id
        book.notes_attributes = [{"id" => id, "page" => "7"}, {"id" => id, "text" => "Second"}]
        book.save.should be_true
        book.notes_attributes = {id: id, text: "Third"}
        book.save.should be_true
        book.notes_attributes = {id: id, text: "Fourth"}
      end
      book.save.should be_true
      SubmissionOwner::Note.all.to_a.map { |note| {note.text, note.page} }.should eq([{"Fourth", "7"}])
    end

    it "keeps the edits of two children, one after the other, and a new child between them" do
      {true, false}.each do |saved|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.notes_attributes = [{text: "One", page: "1"}, {text: "Two", page: "2"}]
          book.save.should be_true
          one, two = SubmissionOwner::Note.where(book_id: book.id).order(id: :asc).to_a
          book.notes_attributes = {id: one.id, text: "First"}
          book.save.should be_true
          book.notes_attributes = {text: "Three", page: "3"}
          book.save.should be_true
          book.notes_attributes = {id: two.id, text: "Second"}
          book.save.should be_true if saved
        end
        2.times { book.save.should be_true }
        book.errors.should be_empty
        SubmissionOwner::Note.where(book_id: book.id).order(id: :asc).to_a.map { |note| {note.text, note.page} }.should eq([{"First", "1"}, {"Second", "2"}, {"Three", "3"}])
      end
    end

    it "updates a child that was there before, beside a new one, with every field of its edits" do
      book = SubmissionOwner.stored_book
      old = SubmissionOwner::Note.create!(book_id: book.id, text: "Old")
      SubmissionOwner.rolled_back do
        book.notes_attributes = {text: "New"}
        book.save.should be_true
        new_id = SubmissionOwner::Note.find_by!(text: "New").id
        book.notes_attributes = [{id: new_id, text: "Newer"}, {id: old.id, text: "Older"}]
        book.save.should be_true
        book.notes_attributes = [{id: new_id, page: "1"}, {id: old.id, page: "2"}]
      end
      book.save.should be_true
      book.errors.should be_empty
      notes = SubmissionOwner::Note.where(book_id: book.id).order(id: :asc).to_a
      notes.map { |note| {note.text, note.page} }.should eq([{"Older", "2"}, {"Newer", "1"}])
      notes.first.id.should eq(old.id)
    end

    it "stores only the newest list for a child that was there before" do
      book = SubmissionOwner.stored_book
      note = SubmissionOwner::Note.create!(book_id: book.id, text: "Old")
      SubmissionOwner.rolled_back do
        book.notes_attributes = {id: note.id, text: "New"}
        book.save.should be_true
        book.notes_attributes = {id: note.id, page: "7"}
      end
      book.save.should be_true
      SubmissionOwner::Note.all.to_a.map { |stored| {stored.id, stored.text, stored.page} }.should eq([{note.id, "Old", "7"}])
    end

    it "leaves a child that a partly refused form stored before the savepoint in place" do
      book = SubmissionOwner::Book.new(title: "Book")
      SubmissionOwner::Cover.refusing = true
      SubmissionOwner::Book.transaction do
        book.notes_attributes = [{text: "One", page: "1"}, {text: "Two", page: "2"}]
        book.cover_attributes = {color: "Red"}
        book.save.should be_true
        SubmissionOwner.rolled_back(savepoint: true) do
          book.notes_attributes = {id: SubmissionOwner::Note.find_by!(text: "One").id, text: "First"}
        end
        SubmissionOwner::Cover.refusing = false
        book.save.should be_true
        SubmissionOwner.notes_of(book).should eq(["First", "Two"])
        raise Grant::Transaction::Rollback.new
      end
      2.times { book.save.should be_true }
      SubmissionOwner::Note.where(book_id: book.id).order(id: :asc).to_a.map { |note| {note.text, note.page} }.should eq([{"First", "1"}, {"Two", "2"}])
      SubmissionOwner.covers_of(book).should eq(["Red"])
    end

    it "stores nothing for a child that was removed, and the children beside it" do
      {true, false}.each do |saved|
        book = SubmissionOwner.stored_book
        folder = SubmissionOwner::Folder.create!(title: "Folder")
        SubmissionOwner.rolled_back do
          book.notes_attributes = [{text: "One"}, {text: "Two"}]
          folder.cover_attributes = {color: "Red"}
          book.save.should be_true
          folder.save.should be_true
          book.notes_attributes = {"id" => SubmissionOwner::Note.find_by!(text: "One").id, "_destroy" => true}
          folder.cover_attributes = {"id" => folder.cover!.id, "_destroy" => "1"}
          book.save.should be_true if saved
          folder.save.should be_true if saved
        end
        book.save.should be_true
        folder.save.should be_true
        (book.errors.to_a + folder.errors.to_a).should be_empty
        SubmissionOwner.notes_of(book).should eq(["Two"])
        SubmissionOwner.covers_of(folder).should be_empty
      end
    end

    it "keeps the edit when only a savepoint rolls back, and when the transaction does too" do
      {true, false}.each do |all|
        book = SubmissionOwner.stored_book
        SubmissionOwner::Book.transaction do
          book.notes_attributes = {text: "First", page: "1"}
          book.save.should be_true
          SubmissionOwner.rolled_back(savepoint: true) do
            book.notes_attributes = {id: SubmissionOwner::Note.where(book_id: book.id).first!.id, text: "Second"}
            book.save.should be_true
          end
          SubmissionOwner.notes_of(book).should eq(["First"])
          book.save.should be_true
          SubmissionOwner.notes_of(book).should eq(["Second"])
          raise Grant::Transaction::Rollback.new if all
        end
        2.times { book.save.should be_true }
        SubmissionOwner::Note.where(book_id: book.id).to_a.map { |note| {note.text, note.page} }.should eq([{"Second", "1"}])
      end
    end

    it "keeps a child whose key the application sets" do
      folder = SubmissionOwner::Folder.create!(title: "Folder")
      SubmissionOwner.rolled_back do
        folder.stamps_attributes = {code: "A1", text: "First"}
        folder.save.should be_true
        folder.stamps_attributes = {id: "A1", text: "Second"}
      end
      2.times { folder.save.should be_true }
      folder.errors.should be_empty
      SubmissionOwner::Stamp.all.to_a.map { |stamp| {stamp.code, stamp.text} }.should eq([{"A1", "Second"}])
    end

    it "keeps the edit when the owner is read again, or its children, between the steps" do
      {"reload", "read", "reset"}.each do |way|
        book = SubmissionOwner.stored_book
        SubmissionOwner.rolled_back do
          book.notes_attributes = {text: "First"}
          book.save.should be_true
          case way
          when "reload" then book.reload
          when "read"   then book.notes.to_a.size.should eq(1)
          else               book.reset_notes
          end
          book.notes_attributes = {id: SubmissionOwner::Note.where(book_id: book.id).first!.id, text: "Second"}
          book.notes.to_a.size.should eq(1)
        end
        book.reload if way == "reload"
        book.save.should be_true
        SubmissionOwner.notes_of(book).should eq(["Second"])
      end
    end

    it "keeps an edited child and the one beside it through a second rollback" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.notes_attributes = [{text: "One"}, {text: "Two"}]
        book.save.should be_true
        book.notes_attributes = {id: SubmissionOwner::Note.find_by!(text: "One").id, text: "Edited"}
      end
      SubmissionOwner.rolled_back { book.save.should be_true }
      book.save.should be_true
      book.errors.should be_empty
      SubmissionOwner.notes_of(book).should eq(["Edited", "Two"])
    end

    it "stores the list that was submitted between two rollbacks, one inside the other and one after the other" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.notes_attributes = {text: "One"}
        book.save.should be_true
        SubmissionOwner.rolled_back(savepoint: true) do
          book.notes_attributes = {id: SubmissionOwner::Note.first!.id, text: "Edited"}
          book.save.should be_true
        end
        book.notes_attributes = {text: "Other"}
      end
      book.notes_nested_attributes.should eq([{"text" => "Other"}])
      SubmissionOwner.rolled_back { book.save.should be_true }
      book.notes_attributes = {text: "Newest"}
      SubmissionOwner.rolled_back { book.save.should be_true }
      book.save.should be_true
      SubmissionOwner.notes_of(book).should eq(["Newest"])
    end

    it "gives each record of a partly refused form once after a rollback" do
      book = SubmissionOwner.stored_book
      book.cover_attributes = {color: "Blue"}
      book.notes_attributes = [{text: "One"}, {text: "Two"}]
      SubmissionOwner.rolled_back do
        book.save.should be_true
        book.errors.map(&.message).should eq([SubmissionOwner::NOT_FOUND])
      end
      book.notes_nested_attributes.should eq([{"text" => "One"}, {"text" => "Two"}])
    end

    it "keeps a list that was stored while another part of the form was refused" do
      book = SubmissionOwner::Book.new(title: "Book")
      SubmissionOwner::Cover.refusing = true
      SubmissionOwner.rolled_back do
        book.notes_attributes = [{text: "One"}, {text: "Two"}]
        book.cover_attributes = {color: "Red"}
        book.save.should be_true
        book.errors.size.should eq(1)
        book.notes_attributes = {id: SubmissionOwner::Note.find_by!(text: "One").id, text: "Second"}
      end
      SubmissionOwner::Cover.refusing = false
      book.save.should be_true
      SubmissionOwner.notes_of(book).should eq(["Second", "Two"])
      SubmissionOwner.covers_of(book).should eq(["Red"])
    end
  end

  describe "an edit of a child that is gone" do
    it "makes the save answer false and say why, until another list is submitted" do
      {({"text" => "Second"} of String => Grant::Columns::Type) => "Record with id %s is not associated with this record",
       ({"_destroy" => true} of String => Grant::Columns::Type) => "Nested record is not associated with this record"}.each do |fields, message|
        {true, false}.each do |loaded|
          book = SubmissionOwner.stored_book
          id = nil
          SubmissionOwner.rolled_back do
            id = SubmissionOwner::Note.create!(book_id: book.id, text: "By hand").id
            book.notes.to_a if loaded
            book.notes_attributes = fields.merge({"id" => id.as(Grant::Columns::Type)})
          end
          book.title = "Changed"
          2.times do
            book.save.should be_false
            book.errors.map(&.to_s).should eq(["Notes #{message % id}", "nested notes attributes are valid"])
          end
          SubmissionOwner::Book.find!(book.id).title.should eq("Book")
          book.notes_attributes = [] of Hash(String, String)
          book.save.should be_true
          SubmissionOwner::Note.count.should eq(0)
        end
      end
    end

    it "says the same when the row of a removed child was used again by hand" do
      book = SubmissionOwner.stored_book
      SubmissionOwner.rolled_back do
        book.notes_attributes = {text: "One"}
        book.save.should be_true
        book.notes_attributes = {"id" => SubmissionOwner::Note.first!.id, "_destroy" => true}
        book.save.should be_true
        # SQLite gives the free key again, a server the next one.
        by_hand = SubmissionOwner::Note.create!(book_id: book.id, text: "By hand")
        book.notes_attributes = {id: by_hand.id, text: "Edited"}
      end
      book.save.should be_false
      book.errors.first.to_s.should contain("is not associated with this record")
      SubmissionOwner.notes_of(book).should be_empty
    end

    it "says the same for a has_one" do
      folder = SubmissionOwner::Folder.create!(title: "Folder")
      id = nil
      SubmissionOwner.rolled_back do
        id = SubmissionOwner::Cover.create!(book_id: folder.id, color: "By hand").id
        folder.cover_attributes = {id: id, color: "Blue"}
      end
      folder.save.should be_false
      folder.errors.map(&.message).should eq(["Record with id #{id} is not associated with this record", "nested cover attributes are valid"])
    end

    it "stores the edit of a child that a rollback left in place" do
      book = SubmissionOwner.stored_book
      note = SubmissionOwner::Note.create!(book_id: book.id, text: "Old")
      book.notes.to_a
      SubmissionOwner.rolled_back { book.notes_attributes = {id: note.id, text: "New"} }
      book.save.should be_true
      book.errors.should be_empty
      SubmissionOwner.notes_of(book).should eq(["New"])
    end
  end

  describe "update_only" do
    it "gives the child to an owner that is new again after a rollback (#759)" do
      book = SubmissionOwner::Book.new
      SubmissionOwner.rolled_back do
        book.save
        book.cover_attributes = {color: "Blue"}
      end
      book.save.should be_true
      book.errors.should be_empty
      SubmissionOwner.covers_of(book).should eq(["Blue"])
      book.save.should be_true
      SubmissionOwner.covers_of(book).should eq(["Blue"])
    end

    it "reports the missing child of a stored owner" do
      book = SubmissionOwner::Book.create!(title: "Book")
      book.cover_attributes = {color: "Blue"}
      2.times do
        book.save.should be_true
        book.errors.map(&.message).should eq([SubmissionOwner::NOT_FOUND])
      end
      SubmissionOwner::Cover.count.should eq(0)
    end

    it "still gives the child to an owner whose first save refused it" do
      book = SubmissionOwner::Book.new
      book.cover_attributes = {color: "Blue"}
      SubmissionOwner::Cover.refusing = true
      book.save.should be_true
      book.errors.size.should eq(1)
      SubmissionOwner::Cover.refusing = false
      book.save.should be_true
      book.errors.should be_empty
      SubmissionOwner.covers_of(book).should eq(["Blue"])
    end

    it "still gives the edited child to an owner whose first save refused it" do
      book = SubmissionOwner::Book.new(title: "Book")
      book.cover_attributes = {color: "Blue", size: "A4"}
      SubmissionOwner::Cover.refusing = true
      book.save
      SubmissionOwner::Cover.refusing = false
      SubmissionOwner.rolled_back do
        book.save.should be_true
        book.cover_attributes = {color: "Red"}
      end
      book.save.should be_true
      book.errors.should be_empty
      SubmissionOwner::Cover.where(book_id: book.id).to_a.map { |cover| {cover.color, cover.size} }.should eq([{"Red", "A4"}])
    end

    it "treats a list and a parent the same way" do
      leaflet = SubmissionOwner::Leaflet.new
      SubmissionOwner.rolled_back do
        leaflet.save
        leaflet.notes_attributes = {text: "One"}
        leaflet.pub_attributes = {name: "Other"}
        leaflet.save.should be_true
        leaflet.errors.map(&.message).should eq([SubmissionOwner::NOT_FOUND] * 2)
      end
      leaflet.save.should be_true
      leaflet.errors.should be_empty
      SubmissionOwner.notes_of(leaflet).should eq(["One"])
      SubmissionOwner.link_of(leaflet).should eq("Other")
      leaflet.save.should be_true
      SubmissionOwner.pubs.should eq(["Other"])
    end
  end

  describe "dup and clone" do
    it "leave the original its notes (#760)" do
      book = SubmissionOwner.stored_book
      book.notes_attributes = {text: "One"}
      copy = book.dup
      copy.notes_nested_attributes.should be_nil
      copy.save.should be_true
      book.save.should be_true
      SubmissionOwner.notes_of(book).should eq(["One"])
      SubmissionOwner.notes_of(copy).should be_empty
    end

    it "keep both lists apart when either is replaced, emptied or saved" do
      {"dup", "clone"}.each do |way|
        book = SubmissionOwner.stored_book
        book.notes_attributes = {text: "One"}
        copy = way == "dup" ? book.dup : book.clone
        copy.notes_attributes = {text: "Copy"}
        book.notes_nested_attributes.should eq([{"text" => "One"}])
        book.notes_attributes = {text: "Two"}
        copy.notes_nested_attributes.should eq([{"text" => "Copy"}])
        copy.notes_attributes = [] of Hash(String, String)
        copy.save.should be_true
        book.notes_nested_attributes.should eq([{"text" => "Two"}])
        book.save.should be_true
        SubmissionOwner.notes_of(book).should eq(["Two"])
      end
    end

    it "have the link of before the submission, and leave the submitted publisher to the original" do
      {"dup", "clone"}.each do |way|
        book = SubmissionOwner.stored_book
        book.pub_attributes = {name: "Other #{way}"}
        copy = way == "dup" ? book.dup : book.clone
        copy.pub.try(&.name).should eq("Original")
        copy.save.should be_true
        SubmissionOwner::Pub.find_by(name: "Other #{way}").should be_nil
        SubmissionOwner.link_of(copy).should eq("Original")
        book.save.should be_true
        SubmissionOwner.link_of(book).should eq("Other #{way}")
      end
    end

    it "leave a submitted edit of the stored publisher to the original" do
      book = SubmissionOwner.stored_book
      book.pub_attributes = {id: book.pub_id, name: "Edited"}
      copy = book.clone
      copy.save.should be_true
      SubmissionOwner.pubs.should eq(["Original"])
      book.save.should be_true
      SubmissionOwner.pubs.should eq(["Edited"])
    end

    it "leave the submission to the original when becomes makes another class of it" do
      pub = SubmissionOwner::Pub.create!(name: "Original")
      print = SubmissionOwner::Print.create!(pub_id: pub.id)
      print.pub_attributes = {name: "Other"}
      print.becomes(SubmissionOwner::Poster).pub.try(&.name).should eq("Original")
      print.save.should be_true
      SubmissionOwner.pubs.should eq(["Original", "Other"])
    end

    it "leave a book that is written through its owner its own submission" do
      house = SubmissionOwner::House.find!(SubmissionOwner.stored_book.pub_id)
      book = house.books.to_a.first
      book.notes_attributes = {text: "Own"}
      house.books_attributes = {id: book.id, title: "New"}
      house.save.should be_true
      SubmissionOwner.notes_of(book).should eq(["Own"])
      SubmissionOwner::Book.find!(book.id).title.should eq("New")
    end

    it "leave a built note to the original" do
      book = SubmissionOwner.stored_book
      book.notes.build(text: "Built")
      copy = book.dup
      copy.save.should be_true
      book.save.should be_true
      SubmissionOwner.notes_of(copy).should be_empty
      SubmissionOwner.notes_of(book).should eq(["Built"])
    end
  end
end
