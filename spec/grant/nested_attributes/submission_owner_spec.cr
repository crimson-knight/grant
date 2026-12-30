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
    {% for model in %w(Pub Note Cover Book Shelf Print) %}
      {{ model.id }}.migrator.drop_and_create
    {% end %}
  end

  def self.drop_tables : Nil
    {% for model in %w(Pub Note Cover Book Shelf Print) %}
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

  def self.link_of(book : Book | Leaflet) : String?
    Book.find!(book.id).pub.try(&.name)
  end

  def self.pubs : Array(String?)
    Pub.order(id: :asc).to_a.map(&.name)
  end

  def self.notes_of(book : Book | Leaflet) : Array(String?)
    Note.where(book_id: book.id).order(id: :asc).to_a.map(&.text)
  end

  def self.covers_of(book : Book) : Array(String?)
    Cover.where(book_id: book.id).order(id: :asc).to_a.map(&.color)
  end
end

describe "nested attributes: whose submission it is" do
  before_each do
    TestConnection.ensure_registered
    SubmissionOwner.create_tables
    SubmissionOwner::Note.refusing = false
    SubmissionOwner::Cover.refusing = false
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
