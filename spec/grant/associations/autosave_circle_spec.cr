require "../../spec_helper"

# Issue #698: two records that hold each other are validated and saved, each
# once. `autosave_circle_walk_spec.cr` goes through every combination of options;
# these are the everyday ones, on the database under test.
{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class AcsPublisher < Grant::Base
    connection {{ adapter_literal }}
    table acs_publishers
    column id : Int64, primary: true
    column name : String?
    validates_presence_of :name
    has_many :acs_books, class_name: AcsBook, foreign_key: :acs_publisher_id
    has_one :acs_license, class_name: AcsLicense, foreign_key: :acs_publisher_id
  end

  class AcsBook < Grant::Base
    connection {{ adapter_literal }}
    table acs_books
    column id : Int64, primary: true
    column title : String?
    validates_presence_of :title
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, autosave: true
    has_one :acs_cover, class_name: AcsCover, foreign_key: :acs_book_id, autosave: true
  end

  class AcsCover < Grant::Base
    connection {{ adapter_literal }}
    table acs_covers
    column id : Int64, primary: true
    column title : String?
    validates_presence_of :title
    belongs_to :acs_book, class_name: AcsBook, foreign_key: acs_book_id : Int64?, optional: true
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, optional: true, autosave: true
    has_many :acs_stickers, class_name: AcsSticker, foreign_key: :acs_cover_id
  end

  class AcsSticker < Grant::Base
    connection {{ adapter_literal }}
    table acs_stickers
    column id : Int64, primary: true
    column acs_cover_id : Int64?
    column text : String?
    validates_presence_of :text
  end

  class AcsLicense < Grant::Base
    connection {{ adapter_literal }}
    table acs_licenses
    column id : Int64, primary: true
    column code : String?
    validates_presence_of :code
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, optional: true
    accepts_nested_attributes_for acs_publisher : AcsPublisher
  end

  class AcsTicket < Grant::Base
    connection {{ adapter_literal }}
    table acs_tickets
    column id : Int64, primary: true
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, autosave: false
  end

  class AcsPerson < Grant::Base
    connection {{ adapter_literal }}
    table acs_people
    column id : Int64, primary: true
    column name : String?
    validates_presence_of :name
    belongs_to :acs_mentor, class_name: AcsPerson, foreign_key: acs_mentor_id : Int64?, optional: true, autosave: true
    has_many :acs_students, class_name: AcsPerson, foreign_key: :acs_mentor_id, autosave: true
  end

  class AcsDepot < Grant::Base
    connection {{ adapter_literal }}
    table acs_depots
    column id : Int64, primary: true
    column name : String?
    has_one :acs_shelf, class_name: AcsShelf, foreign_key: :acs_depot_id, autosave: true
    has_many :acs_crates, class_name: AcsCrate, foreign_key: :acs_depot_id, autosave: true
  end

  class AcsShelf < Grant::Base
    connection {{ adapter_literal }}
    table acs_shelves
    column id : Int64, primary: true
    before_save :rename_the_depot
    belongs_to :acs_depot, class_name: AcsDepot, foreign_key: acs_depot_id : Int64?, autosave: true

    private def rename_the_depot : Nil
      acs_depot!.name = "Depot with a shelf"
    end
  end

  class AcsCrate < Grant::Base
    connection {{ adapter_literal }}
    table acs_crates
    column id : Int64, primary: true
    before_save :rename_the_depot
    belongs_to :acs_depot, class_name: AcsDepot, foreign_key: acs_depot_id : Int64?, autosave: true

    private def rename_the_depot : Nil
      acs_depot!.name = "Depot with a crate"
    end
  end

  # Each save leaves a change behind, five times at most.
  class AcsSinger < Grant::Base
    connection {{ adapter_literal }}
    table acs_singers
    column id : Int64, primary: true
    column acs_singer_id : Int64?
    column verses : Int32 = 0
    after_save :add_a_verse
    has_one :acs_reply, class_name: AcsSinger, foreign_key: :acs_singer_id, autosave: true
    has_many :acs_echoes, class_name: AcsSinger, foreign_key: :acs_singer_id, autosave: true

    private def add_a_verse : Nil
      self.verses += 1 if verses < 5
    end
  end

  class AcsPartner < Grant::Base
    connection {{ adapter_literal }}
    table acs_partners
    column id : Int64, primary: true
    column name : String?
    validates_presence_of :name
    belongs_to :acs_partner, class_name: AcsPartner, foreign_key: acs_partner_id : Int64?, optional: true, autosave: false
    has_many :acs_partners, class_name: AcsPartner, foreign_key: :acs_partner_id, autosave: false, validate: false
    validates_associated :acs_partner, :acs_partners, :acs_friends, :acs_visitors

    property acs_friends = [] of AcsPartner
    property acs_visitors = Grant::LoadedAssociationCollection(AcsPartner, AcsPartner).new([] of AcsPartner)
    getter copies = [] of AcsPartner
    after_validation :keep_a_copy

    private def keep_a_copy : Nil
      @copies << dup if @copies.empty?
    end
  end
{% end %}

private def publisher_and_book(name : String? = "Zenith", title : String? = "Small") : {AcsPublisher, AcsBook}
  publisher = AcsPublisher.new(name: name)
  book = AcsBook.new(title: title)
  publisher.acs_books << book
  book.acs_publisher = publisher
  {publisher, book}
end

# *second* has no name and leads to *first*, which leads back to *second*. The
# answers and the errors of both: *first* is asked, then *second*, and once more
# in turn after *second* got a name.
private def answers_in_turn(first : AcsPartner, second : AcsPartner) : Array({Bool, Array(String), Array(String)})
  answers = [{first.valid?, first.errors.map(&.to_s), second.errors.map(&.to_s)}]
  answers << {second.valid?, first.errors.map(&.to_s), second.errors.map(&.to_s)}
  second.name = "Two"
  answers << {second.valid?, first.errors.map(&.to_s), second.errors.map(&.to_s)}
  answers << {first.valid?, first.errors.map(&.to_s), second.errors.map(&.to_s)}
end

private def one_invalid_partner(named : String) : Array({Bool, Array(String), Array(String)})
  none = [] of String
  blank = ["Name can't be blank"]
  [{false, [named], blank}, {false, none, blank}, {true, none, none}, {true, none, none}]
end

private def one_publisher_with_its_book : Nil
  AcsPublisher.count.should eq(1)
  AcsBook.all.to_a.map(&.acs_publisher_id).should eq([AcsPublisher.first!.id])
end

describe "records that hold each other" do
  before_all do
    {% for model in [AcsPublisher, AcsBook, AcsCover, AcsSticker, AcsLicense, AcsPerson, AcsPartner, AcsDepot, AcsShelf, AcsCrate, AcsSinger, AcsTicket] %}
      {{model}}.migrator.drop_and_create
    {% end %}
  end

  before_each do
    {% for model in [AcsPublisher, AcsBook, AcsCover, AcsSticker, AcsLicense, AcsPerson, AcsPartner, AcsDepot, AcsShelf, AcsCrate, AcsSinger, AcsTicket] %}
      {{model}}.clear
    {% end %}
  end

  describe "has_many, and belongs_to with autosave: true" do
    it "saves both from the owner" do
      publisher, _ = publisher_and_book
      publisher.save.should be_true
      one_publisher_with_its_book
    end

    it "saves both from the child" do
      _, book = publisher_and_book
      book.save.should be_true
      one_publisher_with_its_book
    end

    it "saves both with save!, from either side" do
      publisher, _ = publisher_and_book
      publisher.save!.should be_true
      one_publisher_with_its_book
      AcsBook.clear
      AcsPublisher.clear

      _, book = publisher_and_book
      book.save!.should be_true
      one_publisher_with_its_book
    end

    it "names an invalid child once on the owner, and stores nothing" do
      publisher, book = publisher_and_book(title: nil)
      publisher.valid?.should be_false
      publisher.errors.map(&.to_s).should eq(["Acs books is invalid"])
      book.errors.map(&.to_s).should eq(["Title can't be blank"])
      publisher.save.should be_false
      publisher.errors.map(&.to_s).should eq(["Acs books is invalid"])
      AcsPublisher.count.should eq(0)
      AcsBook.count.should eq(0)
    end

    it "names an invalid owner once on the child, and stores nothing" do
      publisher, book = publisher_and_book(name: nil)
      book.valid?.should be_false
      book.errors["acs_publisher.name"].should eq(["can't be blank"])
      book.errors.size.should eq(1)
      book.save.should be_false
      expect_raises(Grant::RecordInvalid, "Validation failed") { book.save! }
      publisher.new_record?.should be_true
      AcsPublisher.count.should eq(0)
      AcsBook.count.should eq(0)
    end

    it "saves a change of one from the other, again and again" do
      publisher, book = publisher_and_book
      publisher.save!
      publisher.name = "Meridian"
      book.save.should be_true
      AcsPublisher.first!.name.should eq("Meridian")
      publisher.name = "Zenith"
      book.save.should be_true
      AcsPublisher.first!.name.should eq("Zenith")
    end
  end

  describe "has_one, and belongs_to with nested attributes" do
    it "saves both from either side" do
      publisher = AcsPublisher.new(name: "Zenith")
      license = AcsLicense.new(code: "Z-1")
      publisher.acs_license = license
      license.acs_publisher = publisher
      publisher.save.should be_true
      AcsPublisher.count.should eq(1)
      AcsLicense.all.to_a.map(&.acs_publisher_id).should eq([publisher.id])

      publisher = AcsPublisher.new(name: "Meridian")
      license = AcsLicense.new(code: "M-1")
      publisher.acs_license = license
      license.acs_publisher = publisher
      license.save.should be_true
      AcsPublisher.count.should eq(2)
      AcsLicense.find_by!(code: "M-1").acs_publisher_id.should eq(publisher.id)
    end
  end

  describe "a record that belongs to itself" do
    it "is stored once and points at itself" do
      person = AcsPerson.new(name: "Ada")
      person.acs_mentor = person
      person.valid?.should be_true
      person.save.should be_true
      AcsPerson.all.to_a.map(&.acs_mentor_id).should eq([person.id])
    end

    it "is refused once when it is invalid" do
      person = AcsPerson.new
      person.acs_mentor = person
      person.save.should be_false
      person.errors.map(&.to_s).should eq(["Name can't be blank"])
      AcsPerson.count.should eq(0)
    end
  end

  describe "a circle of three models" do
    it "is stored whole from each of them" do
      3.times do |saved_from|
        publisher, book = publisher_and_book
        cover = AcsCover.new(title: "Blue")
        book.acs_cover = cover
        cover.acs_publisher = publisher

        saved = case saved_from
                when 0 then publisher.save
                when 1 then book.save
                else        cover.save
                end
        saved.should be_true
        one_publisher_with_its_book
        AcsCover.all.to_a.map { |found| {found.acs_book_id, found.acs_publisher_id} }.should eq([{book.id, publisher.id}])

        AcsCover.clear
        AcsBook.clear
        AcsPublisher.clear
      end
    end
  end

  describe "a parent that is stored after it was assigned" do
    it "gives its key to a child that must have a parent" do
      publisher = AcsPublisher.new(name: "Zenith")
      book = AcsBook.new(title: "Small")
      book.acs_publisher = publisher
      publisher.save!
      book.acs_publisher_id.should be_nil
      book.save.should be_true
      one_publisher_with_its_book
    end

    it "gives its key to a child that is stored already, and to one that may have no parent" do
      publisher = AcsPublisher.new(name: "Zenith")
      cover = AcsCover.create!(title: "Blue")
      cover.acs_publisher = publisher
      publisher.save!
      cover.save!
      AcsCover.first!.acs_publisher_id.should eq(publisher.id)
    end

    it "keeps its key to itself with autosave: false" do
      first = AcsPartner.new(name: "Ann")
      second = AcsPartner.new(name: "Ben")
      second.acs_partner = first
      first.save!
      second.save!
      AcsPartner.find!(second.id).acs_partner_id.should be_nil
    end

    it "is missing for a child that must have a parent, with autosave: false" do
      ticket = AcsTicket.new
      ticket.acs_publisher = AcsPublisher.new(name: "Zenith")
      ticket.save.should be_false
      ticket.errors["base"].should eq(["acs_publisher must exist"])
      {AcsTicket.count, AcsPublisher.count}.should eq({0, 0})
    end

    it "gives its key once: a key that is cleared after the save stays cleared" do
      publisher = AcsPublisher.new(name: "Zenith")
      cover = AcsCover.new(title: "Blue")
      cover.acs_publisher = publisher
      publisher.save!
      cover.save!
      cover.acs_publisher_id = nil
      cover.save!
      AcsCover.first!.acs_publisher_id.should be_nil
    end

    it "leaves a key alone that the child was given in the meantime" do
      first = AcsPublisher.create!(name: "First")
      second = AcsPublisher.new(name: "Second")
      book = AcsBook.new(title: "Small")
      book.acs_publisher = second
      second.save!
      book.acs_publisher_id = first.id
      book.save!
      AcsBook.first!.acs_publisher_id.should eq(first.id)
    end

    it "is forgotten when another parent, or none, is assigned" do
      first = AcsPublisher.new(name: "First")
      cover = AcsCover.new(title: "Blue")
      cover.acs_publisher = first
      cover.acs_publisher = nil
      first.save!
      cover.save!
      AcsCover.first!.acs_publisher_id.should be_nil

      second = AcsPublisher.new(name: "Second")
      third = AcsPublisher.create!(name: "Third")
      other_cover = AcsCover.new(title: "Red")
      other_cover.acs_publisher = second
      other_cover.acs_publisher = third
      second.save!
      other_cover.save!
      AcsCover.find!(other_cover.id).acs_publisher_id.should eq(third.id)
    end

    it "gives its key to a clone, and none to a dup" do
      publisher = AcsPublisher.new(name: "Zenith")
      cover = AcsCover.new(title: "Blue")
      cover.acs_publisher = publisher
      clone = cover.clone
      copy = cover.dup
      publisher.save!
      cover.save!
      clone.save!
      copy.save!
      AcsCover.find!(clone.id).acs_publisher_id.should eq(publisher.id)
      AcsCover.find!(copy.id).acs_publisher_id.should be_nil
    end
  end

  describe "validates_associated on both sides" do
    it "asks each record once and names an invalid one once" do
      first = AcsPartner.new(name: "One")
      second = AcsPartner.new
      first.acs_partner = second
      second.acs_partner = first
      first.valid?.should be_false
      first.errors.map(&.to_s).should eq(["Acs partner is invalid"])
      second.errors.map(&.to_s).should eq(["Name can't be blank"])

      second.name = "Two"
      first.valid?.should be_true
      first.errors.should be_empty
    end

    it "asks the owner of a has_many once" do
      first = AcsPartner.new(name: "One")
      second = AcsPartner.new
      first.acs_partners << second
      second.acs_partner = first
      answers_in_turn(first, second).should eq(one_invalid_partner("Acs partners is invalid"))
    end

    it "asks the owner of an array once" do
      first = AcsPartner.new(name: "One")
      second = AcsPartner.new
      first.acs_friends = [second]
      second.acs_partner = first
      answers_in_turn(first, second).should eq(one_invalid_partner("Acs friends is invalid"))
    end

    it "asks the owner of a loaded collection once" do
      first = AcsPartner.new(name: "One")
      second = AcsPartner.new
      first.acs_visitors = Grant::LoadedAssociationCollection(AcsPartner, AcsPartner).new([second])
      second.acs_partner = first
      answers_in_turn(first, second).should eq(one_invalid_partner("Acs visitors is invalid"))
    end
  end

  describe "a child whose callback changes the owner that is being saved" do
    it "is stored once by a has_one, with the change of the owner" do
      depot = AcsDepot.new(name: "Depot")
      shelf = AcsShelf.new
      depot.acs_shelf = shelf
      shelf.acs_depot = depot
      depot.save.should be_true
      AcsDepot.all.to_a.map(&.name).should eq(["Depot with a shelf"])
      AcsShelf.all.to_a.map(&.acs_depot_id).should eq([depot.id])
    end

    it "is stored once by a has_many, with the change of the owner" do
      depot = AcsDepot.new(name: "Depot")
      crate = AcsCrate.new
      depot.acs_crates << crate
      crate.acs_depot = depot
      depot.save.should be_true
      AcsDepot.all.to_a.map(&.name).should eq(["Depot with a crate"])
      AcsCrate.all.to_a.map(&.acs_depot_id).should eq([depot.id])
    end
  end

  describe "records that change themselves in after_save" do
    it "save each other once through a has_one on both sides" do
      first, second = AcsSinger.new, AcsSinger.new
      first.acs_reply = second
      second.acs_reply = first
      first.save.should be_true
      {first.verses, second.verses}.should eq({2, 1})
      AcsSinger.count.should eq(2)
    end

    it "save each other once through a has_many on both sides" do
      first, second = AcsSinger.new, AcsSinger.new
      first.acs_echoes << second
      second.acs_echoes << first
      first.save.should be_true
      {first.verses, second.verses}.should eq({2, 1})
      AcsSinger.count.should eq(2)
    end
  end

  describe "a copy made in a callback" do
    it "is validated like any other record" do
      partner = AcsPartner.new
      partner.valid?.should be_false
      copy = partner.copies.first
      AcsPartner.new(name: "Two").tap { |other| other.acs_partner = copy }.valid?.should be_false
    end
  end

  describe "a stored child that gets a new owner" do
    it "is validated with the new records it holds, although it has no change itself" do
      cover = AcsCover.create!(title: "Blue")
      cover.set_loaded_association("acs_stickers", [AcsSticker.new] of Grant::Base)
      book = AcsBook.new(title: "Small")
      book.acs_publisher = AcsPublisher.create!(name: "Zenith")
      book.acs_cover = cover

      book.save.should be_false
      book.errors.map(&.to_s).should eq(["Acs cover acs stickers is invalid"])
      AcsBook.count.should eq(0)
      AcsSticker.count.should eq(0)
    end
  end
end
