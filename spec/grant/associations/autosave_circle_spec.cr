require "../../spec_helper"

# Issue #698: two records that hold each other are validated and saved, each
# once. `autosave_circle_walk_spec.cr` goes through the option combinations;
# these are the everyday ones, on the database under test.
{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class AcsInterrupted < Exception
  end

  module AcsCounts
    macro included
      getter checks = 0_u8
      getter saves = 0_u8
      before_validation :count_check
      before_save :count_save

      private def count_check : Nil
        @checks += 1
      end

      private def count_save : Nil
        @saves += 1
      end
    end
  end

  class AcsPublisher < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_publishers
    property interrupt = false
    property ask_again = false
    getter copies = [] of AcsPublisher
    before_save :interrupt_once
    after_validation :ask_again_once

    def resting? : Bool
      @_autosave_operation.nil? && validation_contexts.empty?
    end

    private def interrupt_once : Nil
      if interrupt
        self.interrupt = false
        raise AcsInterrupted.new("publisher stopped")
      end
    end

    private def ask_again_once : Nil
      return unless ask_again
      self.ask_again = false
      @copies << dup
      @copies << clone
      valid?
    end

    column id : Int64, primary: true
    column name : String?
    validates_presence_of :name
    has_many :acs_books, class_name: AcsBook, foreign_key: :acs_publisher_id
    has_one :acs_license, class_name: AcsLicense, foreign_key: :acs_publisher_id
    has_one :acs_permit, class_name: AcsPermit, foreign_key: :acs_publisher_id
  end

  class AcsBook < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_books
    column id : Int64, primary: true
    column title : String?
    validates_presence_of :title
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, autosave: true
    has_one :acs_cover, class_name: AcsCover, foreign_key: :acs_book_id, autosave: true
    property? recalled = false

    # A rule of the app's own, beside the validators.
    def valid?(skip_normalization : Bool = false, context : (Symbol | Array(Symbol))? = nil) : Bool
      super && !recalled?
    end
  end

  class AcsCover < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_covers
    column id : Int64, primary: true
    column title : String?
    validates_presence_of :title
    belongs_to :acs_book, class_name: AcsBook, foreign_key: acs_book_id : Int64?, optional: true
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, optional: true, autosave: true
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

  # Reports submitted attributes whose publisher does not exist.
  class AcsPermit < Grant::Base
    connection {{ adapter_literal }}
    table acs_permits
    column id : Int64, primary: true
    column code : String?
    validates_presence_of :code
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, optional: true
    accepts_nested_attributes_for acs_publisher : AcsPublisher, update_only: true
    enable_nested_saves
  end

  class AcsTicket < Grant::Base
    connection {{ adapter_literal }}
    table acs_tickets
    column id : Int64, primary: true
    belongs_to :acs_publisher, class_name: AcsPublisher, foreign_key: acs_publisher_id : Int64?, autosave: false
  end

  class AcsPerson < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_people
    column id : Int64, primary: true
    column name : String?
    validates_presence_of :name
    belongs_to :acs_mentor, class_name: AcsPerson, foreign_key: acs_mentor_id : Int64?, optional: true, autosave: true
    has_many :acs_students, class_name: AcsPerson, foreign_key: :acs_mentor_id, autosave: true
  end

  class AcsDepot < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_depots
    column id : Int64, primary: true
    column name : String?
    has_one :acs_shelf, class_name: AcsShelf, foreign_key: :acs_depot_id, autosave: true
    has_many :acs_crates, class_name: AcsCrate, foreign_key: :acs_depot_id, autosave: true
  end

  class AcsShelf < Grant::Base
    include AcsCounts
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
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_crates
    column id : Int64, primary: true
    before_save :rename_the_depot
    belongs_to :acs_depot, class_name: AcsDepot, foreign_key: acs_depot_id : Int64?, autosave: true

    private def rename_the_depot : Nil
      acs_depot!.name = "Depot with a crate"
    end
  end

  # Known to others by its code. The save can assign the code, after it has
  # saved the flagship.
  class AcsHarbor < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_harbors
    column id : Int64, primary: true
    column name : String?
    column code : String?
    property assigned_code : String?
    belongs_to :acs_flagship, class_name: AcsBoat, foreign_key: acs_flagship_id : Int64?, optional: true, autosave: true
    belongs_to :acs_pilot, class_name: AcsPilot, foreign_key: acs_pilot_id : Int64?, optional: true, autosave: true
    has_one :acs_berth, class_name: AcsBerth, foreign_key: :harbor_code, primary_key: :code
    before_save :assign_the_code

    private def assign_the_code : Nil
      self.code = assigned_code if assigned_code
    end
  end

  class AcsBoat < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_boats
    column id : Int64, primary: true
    column name : String?
    belongs_to :acs_harbor, class_name: AcsHarbor, foreign_key: harbor_code : String?, primary_key: :code, optional: true, autosave: true
  end

  # Must have a harbor, which it knows by the harbor's code.
  class AcsBerth < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_berths
    column id : Int64, primary: true
    column name : String?
    belongs_to :acs_harbor, class_name: AcsHarbor, foreign_key: harbor_code : String?, primary_key: :code
  end

  # Must have a harbor as well, and the harbor saves its pilot before itself.
  class AcsPilot < Grant::Base
    connection {{ adapter_literal }}
    table acs_pilots

    column id : Int64, primary: true
    column name : String?

    belongs_to :acs_harbor, class_name: AcsHarbor, foreign_key: harbor_code : String?, primary_key: :code
  end

  # Holds the next station with the default options, from either kind of association.
  class AcsStation < Grant::Base
    include AcsCounts
    connection {{ adapter_literal }}
    table acs_stations
    column id : Int64, primary: true
    column name : String?
    column acs_trunk_id : Int64?
    validates_presence_of :name
    belongs_to :acs_next, class_name: AcsStation, foreign_key: acs_next_id : Int64?, optional: true, inverse_of: false
    has_one :acs_branch, class_name: AcsStation, foreign_key: :acs_trunk_id, inverse_of: false
    has_many :acs_stops, class_name: AcsStation, foreign_key: :acs_trunk_id, inverse_of: false

    def resting? : Bool
      @_autosave_operation.nil?
    end
  end

  # Goes on when its courier is interrupted, and remembers whom the call still waits for.
  class AcsOffice < Grant::Base
    connection {{ adapter_literal }}
    table acs_offices
    column id : Int64, primary: true
    column name : String?
    getter awaited : UInt64? = 0_u64
    around_save :carry_on
    has_one :acs_courier, class_name: AcsCourier, foreign_key: :acs_office_id, autosave: true

    private def carry_on(save : Proc(Nil)) : Nil
      save.call
    rescue AcsInterrupted
      @awaited = @_autosave_operation.try(&.receiver)
    end
  end

  class AcsCourier < Grant::Base
    connection {{ adapter_literal }}
    table acs_couriers
    column id : Int64, primary: true
    column acs_office_id : Int64?

    def save!(*, validate : Bool = true, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : Bool
      raise AcsInterrupted.new("courier stopped")
    end
  end

  # Each save leaves a change behind, five times at most.
  class AcsSinger < Grant::Base
    connection {{ adapter_literal }}
    table acs_singers
    column id : Int64, primary: true
    column acs_singer_id : Int64?
    column note : String?
    getter verses = 0_u8
    after_save :add_a_verse
    has_one :acs_reply, class_name: AcsSinger, foreign_key: :acs_singer_id, autosave: true
    has_many :acs_echoes, class_name: AcsSinger, foreign_key: :acs_singer_id, autosave: true

    private def add_a_verse : Nil
      return if verses >= 5_u8
      @verses += 1
      self.note = "verse #{verses}"
    end
  end

  # Its first save calls a second one that has no name to store.
  class AcsDraft < Grant::Base
    connection {{ adapter_literal }}
    table acs_drafts
    column id : Int64, primary: true
    column name : String?
    validates_presence_of :name
    getter second_save : Bool?
    after_create :save_without_a_name

    private def save_without_a_name : Nil
      self.name = nil
      @second_save = save
    end
  end

  # Two associations hold the same proof, which loses its text in after_create.
  class AcsPress < Grant::Base
    connection {{ adapter_literal }}
    table acs_presses
    column id : Int64, primary: true
    column name : String?
    has_one :acs_first_proof, class_name: AcsProof, foreign_key: :acs_press_id, autosave: true, validate: false
    has_many :acs_proofs, class_name: AcsProof, foreign_key: :acs_press_id, autosave: true, validate: false
  end

  class AcsProof < Grant::Base
    connection {{ adapter_literal }}
    table acs_proofs
    column id : Int64, primary: true
    column acs_press_id : Int64?
    column text : String?
    validates_presence_of :text
    after_save :lose_the_text

    private def lose_the_text : Nil
      self.text = nil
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

private def one_publisher_with_its_book : Nil
  AcsPublisher.count.should eq(1)
  AcsBook.all.to_a.map(&.acs_publisher_id).should eq([AcsPublisher.first!.id])
end

# Two saved people who hold each other, with nothing left to save.
private def two_saved_people : {AcsPerson, AcsPerson, AcsPerson}
  given = AcsPerson.create!(name: "Given")
  ada, bea = AcsPerson.create!(name: "Ada"), AcsPerson.create!(name: "Bea")
  ada.acs_mentor = bea
  bea.acs_mentor = ada
  ada.save!
  bea.save!
  {ada.changed?, bea.changed?}.should eq({false, false})
  {given, ada, bea}
end

private def people : Array({String?, Int64?})
  AcsPerson.order(id: :asc).to_a.map { |row| {row.name, row.acs_mentor_id} }
end

# The stations in a row, the last one without a name. *closed* leads back to the first.
private def stations(size : UInt8, kind : Symbol, closed : Bool = true) : Array(AcsStation)
  row = Array.new(size) { |index| AcsStation.new(name: index == size - 1_u8 ? nil : "Station #{index}") }
  row.each_with_index do |station, index|
    following = row[index + 1]? || (closed ? row.first : break)
    kind == :belongs_to ? (station.acs_next = following) : (station.acs_branch = following)
  end
  row
end

describe "records that hold each other" do
  before_all do
    {% for model in [AcsPublisher, AcsBook, AcsCover, AcsLicense, AcsPerson, AcsDepot, AcsShelf, AcsCrate, AcsSinger, AcsTicket, AcsDraft, AcsPress, AcsProof, AcsPermit, AcsHarbor, AcsBoat, AcsBerth, AcsPilot, AcsStation, AcsOffice, AcsCourier] %}
      {{ model }}.migrator.drop_and_create
    {% end %}
  end

  before_each do
    {% for model in [AcsPublisher, AcsBook, AcsCover, AcsLicense, AcsPerson, AcsDepot, AcsShelf, AcsCrate, AcsSinger, AcsTicket, AcsDraft, AcsPress, AcsProof, AcsPermit, AcsHarbor, AcsBoat, AcsBerth, AcsPilot, AcsStation, AcsOffice, AcsCourier] %}
      {{ model }}.clear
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
      message = "Validation failed: Acs publisher name can't be blank"
      failure = expect_raises(Grant::RecordInvalid, message) { book.save! }
      failure.message.should eq(message)
      failure.record.same?(book).should be_true
      failure.record.errors.full_messages.should eq(["Acs publisher name can't be blank"])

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
      {person.checks, person.saves}.should eq({2_u8, 2_u8})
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
    it "reports the shared publisher once from each starting record" do
      ["Name can't be blank", "Acs publisher name can't be blank", "Acs publisher name can't be blank"].each_with_index do |message, index|
        publisher, book = publisher_and_book(name: nil)
        cover = AcsCover.new(title: "Blue")
        book.acs_cover = cover
        cover.acs_publisher = publisher
        {% for record, position in %w[publisher book cover] %}
          if index == {{ position }}
            root = {{ record.id }}
            root.valid?.should be_false
            root.errors.full_messages.should eq([message])
            {publisher.checks, book.checks, cover.checks}.should eq({1_u8, 1_u8, 1_u8})
            root.save.should be_false
            root.errors.full_messages.should eq([message])
          end
        {% end %}
        {publisher.checks, book.checks, cover.checks}.should eq({2_u8, 2_u8, 2_u8})
        {publisher.saves, book.saves, cover.saves}.should eq({0_u8, 0_u8, 0_u8})
        {AcsPublisher.count, AcsBook.count, AcsCover.count}.should eq({0, 0, 0})
      end
    end

    it "is stored whole from each of them" do
      3_u8.times do |saved_from|
        publisher, book = publisher_and_book
        cover = AcsCover.new(title: "Blue")
        book.acs_cover = cover
        cover.acs_publisher = publisher

        saved = case saved_from
                when 0_u8 then publisher.save
                when 1_u8 then book.save
                else           cover.save
                end
        saved.should be_true
        {publisher.checks, book.checks, cover.checks}.should eq({1_u8, 1_u8, 1_u8})
        one_publisher_with_its_book
        AcsCover.all.to_a.map { |found| {found.acs_book_id, found.acs_publisher_id} }.should eq([{book.id, publisher.id}])

        AcsCover.clear
        AcsBook.clear
        AcsPublisher.clear
      end
    end
  end

  describe "a foreign key that was given by hand" do
    it "gives way to the new parent in memory, also in a circle" do
      given = AcsPerson.create!(name: "Given")
      ada, bea = AcsPerson.new(name: "Ada"), AcsPerson.new(name: "Bea")
      ada.acs_mentor = bea
      bea.acs_mentor = ada
      ada.acs_mentor_id = given.id
      bea.acs_mentor_id = given.id
      ada.save.should be_true
      {AcsPerson.find!(ada.id).acs_mentor_id, AcsPerson.find!(bea.id).acs_mentor_id}.should eq({bea.id, ada.id})
    end

    it "gives way to a changed parent in memory" do
      given, zenith = AcsPublisher.create!(name: "Given"), AcsPublisher.create!(name: "Zenith")
      book = AcsBook.new(title: "Small")
      book.acs_publisher = zenith
      zenith.name = "Zenith Press"
      book.acs_publisher_id = given.id
      book.save.should be_true
      AcsBook.find!(book.id).acs_publisher_id.should eq(zenith.id)
      AcsPublisher.find!(zenith.id).name.should eq("Zenith Press")
    end

    it "stays when the parent in memory has nothing to save" do
      given, zenith = AcsPublisher.create!(name: "Given"), AcsPublisher.create!(name: "Zenith")
      book = AcsBook.new(title: "Small")
      book.acs_publisher = zenith
      book.acs_publisher_id = given.id
      book.save.should be_true
      AcsBook.find!(book.id).acs_publisher_id.should eq(given.id)
    end
  end

  describe "two saved records" do
    [true, false].each do |by_hand|
      2_u8.times do |start|
        it "are linked when the parent changed, over #{by_hand ? "a key given by hand" : "an empty key"}, from the #{start.zero? ? "parent" : "child"}" do
          given, ada, bea = two_saved_people
          ada.name = "Ada Lovelace"
          bea.acs_mentor_id = by_hand ? given.id : nil
          (start.zero? ? ada : bea).save.should be_true
          people.should eq([{"Given", nil}, {"Ada Lovelace", bea.id}, {"Bea", ada.id}])
          {ada.acs_mentor_id, bea.acs_mentor_id}.should eq({bea.id, ada.id})
        end
      end
    end

    2_u8.times do |start|
      it "keep a key given by hand when the parent has nothing to save, from the #{start.zero? ? "parent" : "child"}" do
        given, ada, bea = two_saved_people
        bea.acs_mentor_id = given.id
        (start.zero? ? ada : bea).save.should be_true
        people.should eq([{"Given", nil}, {"Ada", bea.id}, {"Bea", given.id}])
        bea.acs_mentor_id.should eq(given.id)
      end

      it "are linked by a code that the parent gets during the save, from the #{start.zero? ? "parent" : "child"}" do
        harbor, boat = AcsHarbor.create!(name: "North"), AcsBoat.create!(name: "Gull")
        harbor.acs_flagship = boat
        boat.acs_harbor = harbor
        harbor.save!
        boat.harbor_code = "by hand"
        harbor.assigned_code = "N-1"
        harbor.name = "North Harbor"
        (start.zero? ? harbor.save : boat.save).should be_true
        AcsHarbor.all.to_a.map { |row| {row.name, row.code, row.acs_flagship_id} }.should eq([{"North Harbor", "N-1", boat.id}])
        AcsBoat.all.to_a.map { |row| {row.name, row.harbor_code} }.should eq([{"Gull", "N-1"}])
        boat.harbor_code.should eq("N-1")
      end
    end

    it "are linked by the code that the parent has after its save" do
      harbor, boat = AcsHarbor.create!(name: "North", code: "N-1"), AcsBoat.create!(name: "Gull")
      harbor.acs_flagship = boat
      boat.acs_harbor = harbor
      harbor.assigned_code = "N-2"
      harbor.save.should be_true
      AcsHarbor.all.to_a.map(&.code).should eq(["N-2"])
      AcsBoat.all.to_a.map(&.harbor_code).should eq(["N-2"])
    end
  end

  describe "#changed_for_autosave?" do
    it "counts a change of a partner that autosave stores" do
      _, ada, bea = two_saved_people
      bea.name = "Bea Miller"
      ada.changed?.should be_false
      ada.changed_for_autosave?.should be_true
    end

    context "at the boundary of a circle with nothing to save" do
      it "asks each record once" do
        _, ada, bea = two_saved_people
        {ada.changed_for_autosave?, bea.changed_for_autosave?}.should eq({false, false})
      end
    end

    context "just past the boundary, with an association that does not autosave" do
      it "leaves the change of the partner out" do
        first, second = AcsStation.create!(name: "First"), AcsStation.create!(name: "Second")
        first.acs_next = second
        first.save!
        second.name = "Second Street"
        first.changed_for_autosave?.should be_false
      end
    end
  end

  describe "a refusal that comes late, with the default options" do
    [:belongs_to, :has_one].each do |kind|
      [1_u8, 2_u8, 3_u8].each do |size|
        it "ends the save of a circle of #{size} through #{kind}" do
          message = size == 1_u8 ? "Name can't be blank" : (kind == :belongs_to ? "Acs next is invalid" : "Acs branch is invalid")
          row = stations(size, kind)
          row.first.save.should be_false
          row.first.errors.full_messages.should eq([message])
          row.last.errors.full_messages.should eq(["Name can't be blank"])
          AcsStation.count.should eq(0)

          row = stations(size, kind)
          failure = expect_raises(Grant::RecordInvalid, "Validation failed: #{message}") { row.first.save! }
          failure.message.should eq("Validation failed: #{message}")
          failure.record.same?(row.first).should be_true
          failure.record.errors.full_messages.should eq([message])
          AcsStation.count.should eq(0)
          row.all?(&.resting?).should be_true

          row.last.name = "Terminus"
          row.first.save.should be_true
          row.first.errors.should be_empty
          AcsStation.count.should eq(size)
        end
      end

      it "ends when a built record leads back, after #{kind}" do
        first, second = stations(3_u8, kind, closed: false).first(2)
        kind == :belongs_to ? (second.acs_next = nil) : (second.acs_branch = nil)
        built = second.acs_stops.build(name: nil)
        kind == :belongs_to ? (built.acs_next = first) : (built.acs_branch = first)
        first.save.should be_false
        first.errors.full_messages.should eq([kind == :belongs_to ? "Acs next is invalid" : "Acs branch is invalid"])
        second.errors.full_messages.should eq(["Acs stops is invalid"])
        built.errors.full_messages.should eq(["Name can't be blank"])
        AcsStation.count.should eq(0)

        built.name = "Harbor"
        first.save.should be_true
        AcsStation.count.should eq(3)
      end

      it "stays an exception of the record at fault for three in a row through #{kind}" do
        row = stations(3_u8, kind, closed: false)
        failure = expect_raises(Grant::RecordInvalid, "Validation failed: Name can't be blank") { row.first.save }
        failure.message.should eq("Validation failed: Name can't be blank")
        failure.record.same?(row.last).should be_true
        failure.record.errors.full_messages.should eq(["Name can't be blank"])
        row.first.errors.should be_empty
        AcsStation.count.should eq(0)
        row.all?(&.resting?).should be_true
      end
    end
  end

  describe "a required parent" do
    it "is missing for a child that must have a parent, with autosave: false" do
      ticket = AcsTicket.new
      ticket.acs_publisher = AcsPublisher.new(name: "Zenith")
      ticket.save.should be_false
      ticket.errors["base"].should eq(["acs_publisher must exist"])
      {AcsTicket.count, AcsPublisher.count}.should eq({0, 0})
    end

    it "is missing while the parent saved in the same call has no value in the referenced column" do
      harbor, berth = AcsHarbor.new(name: "North"), AcsBerth.new(name: "First")
      harbor.acs_berth = berth
      berth.acs_harbor = harbor
      harbor.save.should be_false
      berth.errors.full_messages.should eq(["acs_harbor must exist"])
      harbor.errors.full_messages.should eq(["Acs berth is invalid"])
      {harbor.saves, berth.saves}.should eq({1_u8, 0_u8})
      {AcsHarbor.count, AcsBerth.count}.should eq({0, 0})

      harbor.code = "N-1"
      harbor.save.should be_true
      {harbor.errors.size, berth.errors.size}.should eq({0, 0})
      AcsHarbor.all.to_a.map { |row| {row.name, row.code} }.should eq([{"North", "N-1"}])
      AcsBerth.all.to_a.map { |row| {row.name, row.harbor_code} }.should eq([{"First", "N-1"}])
    end

    it "is missing in the same way when the child is saved" do
      harbor, berth = AcsHarbor.new(name: "North"), AcsBerth.new(name: "First")
      harbor.acs_berth = berth
      berth.acs_harbor = harbor
      berth.save.should be_false
      berth.errors.full_messages.should eq(["acs_harbor must exist"])
      harbor.errors.should be_empty
      failure = expect_raises(Grant::RecordInvalid, "Validation failed: acs_harbor must exist") { berth.save! }
      failure.message.should eq("Validation failed: acs_harbor must exist")
      failure.record.same?(berth).should be_true
      failure.record.errors.full_messages.should eq(["acs_harbor must exist"])
      {AcsHarbor.count, AcsBerth.count}.should eq({0, 0})

      harbor.code = "N-1"
      berth.save.should be_true
      berth.errors.should be_empty
      AcsHarbor.all.to_a.map { |row| {row.name, row.code} }.should eq([{"North", "N-1"}])
      AcsBerth.all.to_a.map { |row| {row.name, row.harbor_code} }.should eq([{"First", "N-1"}])
    end

    ["harbor", "pilot"].each do |saved|
      it "is missing at the end of the call when the parent waited for its child, from the #{saved}" do
        harbor, pilot = AcsHarbor.new(name: "North"), AcsPilot.new(name: "Ada")
        harbor.acs_pilot = pilot
        pilot.acs_harbor = harbor
        (saved == "harbor" ? harbor.save : pilot.save).should be_false
        pilot.errors.full_messages.should eq(["acs_harbor must exist"])
        harbor.errors.full_messages.should eq(saved == "harbor" ? ["Acs pilot base acs_harbor must exist"] : [] of String)
        {AcsHarbor.count, AcsPilot.count}.should eq({0, 0})

        harbor.code = "N-1"
        (saved == "harbor" ? harbor.save : pilot.save).should be_true
        {harbor.errors.size, pilot.errors.size}.should eq({0, 0})
        AcsHarbor.all.to_a.map { |row| {row.code, row.acs_pilot_id} }.should eq([{"N-1", pilot.id}])
        AcsPilot.all.to_a.map { |row| {row.name, row.harbor_code} }.should eq([{"Ada", "N-1"}])
      end
    end

    it "is heard by every owner of the circle at the end of the call" do
      boat, harbor, pilot = AcsBoat.new(name: "Gull"), AcsHarbor.new(name: "North"), AcsPilot.new(name: "Ada")
      boat.acs_harbor = harbor
      harbor.acs_flagship = boat
      harbor.acs_pilot = pilot
      pilot.acs_harbor = harbor
      boat.save.should be_false
      pilot.errors.full_messages.should eq(["acs_harbor must exist"])
      harbor.errors.full_messages.should eq(["Acs pilot base acs_harbor must exist"])
      boat.errors.full_messages.should eq(["Acs harbor acs pilot base acs_harbor must exist"])
      {AcsBoat.count, AcsHarbor.count, AcsPilot.count}.should eq({0, 0, 0})
    end

    it "stays an exception for an owner outside of the circle" do
      boat, harbor, pilot = AcsBoat.new(name: "Gull"), AcsHarbor.new(name: "North"), AcsPilot.new(name: "Ada")
      boat.acs_harbor = harbor
      harbor.acs_pilot = pilot
      pilot.acs_harbor = harbor
      failure = expect_raises(Grant::RecordInvalid, "Validation failed: Acs pilot base acs_harbor must exist") { boat.save }
      failure.message.should eq("Validation failed: Acs pilot base acs_harbor must exist")
      failure.record.same?(harbor).should be_true
      failure.record.errors.full_messages.should eq(["Acs pilot base acs_harbor must exist"])
      boat.errors.should be_empty
      {AcsBoat.count, AcsHarbor.count, AcsPilot.count}.should eq({0, 0, 0})
    end

    it "is no matter for a save without validation" do
      harbor, berth = AcsHarbor.new(name: "North"), AcsBerth.new(name: "First")
      harbor.acs_berth = berth
      berth.acs_harbor = harbor
      berth.save(validate: false).should be_true
      AcsBerth.all.to_a.map { |row| {row.name, row.harbor_code} }.should eq([{"First", nil}])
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
      {depot.saves, shelf.saves}.should eq({2_u8, 1_u8})
      AcsShelf.all.to_a.map(&.acs_depot_id).should eq([depot.id])
    end

    it "is stored once by a has_many, with the change of the owner" do
      depot = AcsDepot.new(name: "Depot")
      crate = AcsCrate.new
      depot.acs_crates << crate
      crate.acs_depot = depot
      depot.save.should be_true
      AcsDepot.all.to_a.map(&.name).should eq(["Depot with a crate"])
      {depot.saves, crate.saves}.should eq({2_u8, 1_u8})
      AcsCrate.all.to_a.map(&.acs_depot_id).should eq([depot.id])
    end
  end

  describe "records that change themselves in after_save" do
    it "save each other once through a has_one on both sides" do
      first, second = AcsSinger.new, AcsSinger.new
      first.acs_reply = second
      second.acs_reply = first
      first.save.should be_true
      {first.verses, second.verses}.should eq({2_u8, 1_u8})
      {first.changed?, second.changed?}.should eq({true, true})
      {AcsSinger.find!(first.id), AcsSinger.find!(second.id)}.map { |row| {row.note, row.acs_singer_id} }.should eq({ {"verse 1", second.id}, {nil, first.id} })
      AcsSinger.count.should eq(2)
    end

    it "save each other once through a has_many on both sides" do
      first, second = AcsSinger.new, AcsSinger.new
      first.acs_echoes << second
      second.acs_echoes << first
      first.save.should be_true
      {first.verses, second.verses}.should eq({2_u8, 1_u8})
      {first.changed?, second.changed?}.should eq({true, true})
      {AcsSinger.find!(first.id), AcsSinger.find!(second.id)}.map { |row| {row.note, row.acs_singer_id} }.should eq({ {"verse 1", second.id}, {nil, first.id} })
      AcsSinger.count.should eq(2)
    end
  end

  it "starts again on the same objects after save! raises" do
    publisher, book = publisher_and_book(name: nil)
    message = "Validation failed: Acs publisher name can't be blank"
    failure = expect_raises(Grant::RecordInvalid, message) { book.save! }
    failure.message.should eq(message)
    failure.record.same?(book).should be_true
    failure.record.errors.full_messages.should eq(["Acs publisher name can't be blank"])
    {publisher.checks, book.checks}.should eq({1_u8, 1_u8})
    {publisher.saves, book.saves}.should eq({0_u8, 0_u8})
    publisher.resting?.should be_true
    publisher.name = "Zenith"
    book.save!.should be_true
    {publisher.checks, book.checks}.should eq({2_u8, 2_u8})
    {publisher.saves, book.saves}.should eq({1_u8, 1_u8})
    book.errors.should be_empty
    publisher.errors.should be_empty
    one_publisher_with_its_book
  end

  it "links a child after a refused save is corrected" do
    license = AcsLicense.create!(code: "Z-1")
    publisher = AcsPublisher.new(name: "Zenith")
    publisher.acs_license = license
    license.acs_publisher = publisher
    license.code = nil
    publisher.save.should be_false
    publisher.resting?.should be_true
    publisher.errors.full_messages.should eq(["Acs license is invalid"])
    license.acs_publisher_id.should be_nil
    AcsPublisher.count.should eq(0)
    license.code = "Z-2"
    publisher.save.should be_true
    AcsLicense.all.to_a.map { |row| {row.code, row.acs_publisher_id} }.should eq([{"Z-2", publisher.id}])
  end

  it "reports a missing publisher again after the save that gave one is rolled back" do
    permit = AcsPermit.create!(code: "P-1")
    permit.acs_publisher_attributes = {name: "Nobody"}
    missing = "Acs publisher Associated record not found for update_only nested attributes"
    permit.save.should be_true
    permit.errors.full_messages.should eq([missing])

    publisher = AcsPublisher.new(name: "Zenith")
    publisher.acs_permit = permit
    permit.code = nil
    failure = expect_raises(Grant::RecordInvalid, "Validation failed: Code can't be blank") { publisher.save }
    failure.message.should eq("Validation failed: Code can't be blank")
    failure.record.same?(permit).should be_true
    failure.record.errors.full_messages.should eq(["Code can't be blank"])
    permit.acs_publisher_id.should be_nil

    permit.code = "P-2"
    permit.save.should be_true
    permit.errors.full_messages.should eq([missing])

    publisher.save.should be_true
    permit.save.should be_true
    permit.errors.should be_empty
    AcsPermit.all.to_a.map { |row| {row.code, row.acs_publisher_id} }.should eq([{"P-2", publisher.id}])
  end

  it "waits for no one after a save! of the app's own stops early" do
    office = AcsOffice.new(name: "Main")
    office.acs_courier = AcsCourier.new
    office.save.should be_true
    office.awaited.should be_nil
    {AcsOffice.count, AcsCourier.count}.should eq({1, 0})
  end

  it "links a waiting record when the save of another one is suppressed" do
    harbor, boat, berth = AcsHarbor.new(name: "North"), AcsBoat.new(name: "Gull"), AcsBerth.new(name: "First")
    harbor.acs_flagship = boat
    boat.acs_harbor = harbor
    harbor.acs_berth = berth
    harbor.assigned_code = "N-1"
    AcsBerth.suppress { harbor.save }.should be_true
    AcsHarbor.all.to_a.map { |row| {row.code, row.acs_flagship_id} }.should eq([{"N-1", boat.id}])
    AcsBoat.all.to_a.map { |row| {row.name, row.harbor_code} }.should eq([{"Gull", "N-1"}])
    AcsBerth.count.should eq(0)
  end

  it "starts again after a callback interrupts the inner save" do
    publisher, book = publisher_and_book
    publisher.interrupt = true
    failure = expect_raises(AcsInterrupted, "publisher stopped") { book.save! }
    failure.message.should eq("publisher stopped")
    publisher.resting?.should be_true
    {publisher.checks, book.checks}.should eq({1_u8, 1_u8})
    {AcsPublisher.count, AcsBook.count}.should eq({0, 0})
    book.save!.should be_true
    {publisher.checks, book.checks}.should eq({2_u8, 2_u8})
    {publisher.saves, book.saves}.should eq({2_u8, 2_u8})
    one_publisher_with_its_book
  end

  it "asks a valid? of the app's own, from either side" do
    publisher, book = publisher_and_book
    book.recalled = true
    {book.valid?, book.save, publisher.valid?, publisher.save}.should eq({false, false, false, false})
    publisher.errors.full_messages.should eq(["Acs books is invalid"])
    {AcsPublisher.count, AcsBook.count}.should eq({0, 0})
    book.recalled = false
    publisher.save.should be_true
    one_publisher_with_its_book
  end

  it "checks a save that a callback of the record calls" do
    draft = AcsDraft.new(name: "First")
    draft.save.should be_true
    draft.second_save.should be_false
    draft.errors.full_messages.should eq(["Name can't be blank"])
    AcsDraft.all.to_a.map(&.name).should eq(["First"])
  end

  it "checks a record again when a callback changed it after its save" do
    press, proof = AcsPress.new(name: "Offset"), AcsProof.new(text: "First")
    press.acs_first_proof = proof
    press.acs_proofs << proof
    failure = expect_raises(Grant::RecordInvalid, "Validation failed: Text can't be blank") { press.save }
    failure.message.should eq("Validation failed: Text can't be blank")
    failure.record.same?(proof).should be_true
    failure.record.errors.full_messages.should eq(["Text can't be blank"])
    {AcsPress.count, AcsProof.count}.should eq({0, 0})
  end

  it "runs an explicit valid? in a callback as a separate call" do
    publisher, book = publisher_and_book
    publisher.ask_again = true
    publisher.valid?.should be_true
    publisher.resting?.should be_true
    {publisher.checks, book.checks}.should eq({2_u8, 2_u8})
    publisher.copies.size.should eq(2)
    publisher.copies.each do |copy|
      copy.resting?.should be_true
      copy.name = nil
      copy.valid?.should be_false
      copy.errors.full_messages.should eq(["Name can't be blank"])
    end
  end
end

describe "#valid?" do
  it "checks a new publisher" do
    AcsPublisher.new(name: "Zenith").valid?.should be_true
  end

  context "at the boundary of a return path" do
    it "checks the publisher once" do
      publisher, book = publisher_and_book
      book.valid?.should be_true
      publisher.checks.should eq(1_u8)
    end
  end

  context "just past the boundary with a missing name" do
    it "reports the publisher on the book" do
      _, book = publisher_and_book(name: nil)
      book.valid?.should be_false
      book.errors.full_messages.should eq(["Acs publisher name can't be blank"])
    end
  end
end

describe Grant::Bulk::AutosaveCall::Operation do
  describe "#write?" do
    it "writes a record for the first time" do
      Grant::Bulk::AutosaveCall::Operation.new.write?(0_u64, false).should be_true
    end

    context "at the boundary after a write" do
      it "accepts a later change" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.stored << UInt64::MAX
        operation.write?(UInt64::MAX, true).should be_true
      end
    end

    context "just past the boundary on a second encounter" do
      it "refuses an active or unchanged record" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.saving << 1_u64
        operation.write?(1_u64, true).should be_false
        operation.stored << 1_u64
        operation.finish(1_u64)
        operation.write?(1_u64, false).should be_false
      end
    end
  end

  describe "#take_key?" do
    it "fills an empty link from the stored parent" do
      operation = Grant::Bulk::AutosaveCall::Operation.new
      operation.stored << 0_u64
      operation.take_key?(0_u64, true, true).should be_true
    end

    context "at the boundary when the alternate key becomes available" do
      it "waits for the referenced column" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.stored << UInt64::MAX
        operation.take_key?(UInt64::MAX, true, false).should be_false
        operation.take_key?(UInt64::MAX, true, true).should be_true
      end
    end

    context "just past the boundary with a different identity or an explicit key" do
      it "refuses both replacements" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.stored << 1_u64
        operation.take_key?(2_u64, true, true).should be_false
        operation.take_key?(1_u64, false, true).should be_false
      end
    end
  end

  describe "#recall" do
    it "marks the question and hands back its answer" do
      operation = Grant::Bulk::AutosaveCall::Operation.new
      asked = false
      operation.recall { asked = operation.recalling? }.should be_true
      asked.should be_true
      operation.recalling?.should be_false
    end

    context "at the boundary of a question within a question" do
      it "stays marked until the outer one ends" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.recall do
          operation.recall { false }.should be_false
          operation.recalling?
        end.should be_true
        operation.recalling?.should be_false
      end
    end

    context "just past the boundary, when the question raises" do
      it "clears the mark" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        failure = expect_raises(AcsInterrupted, "stopped") { operation.recall { raise AcsInterrupted.new("stopped") } }
        failure.message.should eq("stopped")
        operation.recalling?.should be_false
      end
    end
  end

  describe "#finish" do
    it "releases the last active save" do
      operation = Grant::Bulk::AutosaveCall::Operation.new
      operation.saving << 1_u64
      operation.finish(1_u64)
      operation.saving.should be_empty
    end

    context "at the boundary of the outermost save" do
      it "runs the waiting write exactly once" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.saving << 1_u64 << 2_u64
        writes = 0_u8
        operation.later << Proc(Nil).new { writes += 1 }
        operation.finish(2_u64)
        writes.should eq(0_u8)
        operation.finish(1_u64)
        writes.should eq(1_u8)
        operation.finish(1_u64)
        writes.should eq(1_u8)
      end
    end

    context "just past the boundary with no waiting key" do
      it "leaves the finishing phase inactive" do
        operation = Grant::Bulk::AutosaveCall::Operation.new
        operation.finish(0_u64)
        operation.finishing?.should be_false
      end
    end
  end
end

describe Grant::Bulk::AutosaveCall::Policy do
  describe "#checks?" do
    it "checks a changed singular target with validation enabled" do
      Grant::Bulk::AutosaveCall::Policy.new(false, true).checks?(false, false, false, true).should be_true
    end

    it "answers every combination as the option table says" do
      # many, owner new, target new, changed: with autosave unset, with autosave: true
      [
        {false, false, false, false, false, false},
        {false, false, false, true, true, true},
        {false, false, true, false, false, false},
        {false, false, true, true, true, true},
        {false, true, false, false, false, false},
        {false, true, false, true, true, true},
        {false, true, true, false, false, false},
        {false, true, true, true, true, true},
        {true, false, false, false, false, false},
        {true, false, false, true, false, true},
        {true, false, true, false, true, false},
        {true, false, true, true, true, true},
        {true, true, false, false, true, true},
        {true, true, false, true, true, true},
        {true, true, true, false, true, true},
        {true, true, true, true, true, true},
      ].each do |many, owner_new, target_new, changed, unset, on|
        Grant::Bulk::AutosaveCall::Policy.new(false, true).checks?(many, owner_new, target_new, changed).should eq(unset)
        Grant::Bulk::AutosaveCall::Policy.new(true, true).checks?(many, owner_new, target_new, changed).should eq(on)
        Grant::Bulk::AutosaveCall::Policy.new(false, false).checks?(many, owner_new, target_new, changed).should be_false
        Grant::Bulk::AutosaveCall::Policy.new(true, false).checks?(many, owner_new, target_new, changed).should be_false
      end
    end

    context "at the boundary of a new collection owner" do
      it "includes a stored child" do
        Grant::Bulk::AutosaveCall::Policy.new(false, true).checks?(true, true, false, false).should be_true
      end
    end

    context "just past the boundary of a stored collection owner" do
      it "leaves a stored child alone when autosave is unset" do
        Grant::Bulk::AutosaveCall::Policy.new(false, true).checks?(true, false, false, true).should be_false
      end
    end
  end

  describe "#saves?" do
    it "saves a new partner when autosave is unset" do
      Grant::Bulk::AutosaveCall::Policy.new(false, false).saves?(true, false, true).should be_true
    end

    it "answers every combination as the option table says" do
      # target new, moved, changed: with autosave unset, with autosave: true
      [
        {false, false, false, false, false},
        {false, false, true, false, true},
        {false, true, false, true, true},
        {false, true, true, true, true},
        {true, false, false, true, true},
        {true, false, true, true, true},
        {true, true, false, true, true},
        {true, true, true, true, true},
      ].each do |target_new, moved, changed, unset, on|
        [true, false].each do |validating|
          Grant::Bulk::AutosaveCall::Policy.new(false, validating).saves?(target_new, moved, changed).should eq(unset)
          Grant::Bulk::AutosaveCall::Policy.new(true, validating).saves?(target_new, moved, changed).should eq(on)
        end
      end
    end

    context "at the boundary of a link change" do
      it "writes the moved child" do
        Grant::Bulk::AutosaveCall::Policy.new(false, false).saves?(false, true, true).should be_true
      end
    end

    context "just past the boundary with the same link" do
      it "requires autosave for an ordinary change" do
        Grant::Bulk::AutosaveCall::Policy.new(false, false).saves?(false, false, true).should be_false
        Grant::Bulk::AutosaveCall::Policy.new(true, false).saves?(false, false, true).should be_true
      end
    end
  end

  describe "#validate_write?" do
    it "checks a parent on save when validation was deferred" do
      Grant::Bulk::AutosaveCall::Policy.new(false, false).validate_write?(true, true, true).should be_true
    end

    it "answers every combination as the option table says" do
      # parent, target new, dirty: the answer with validate: true
      [
        {false, false, false, true},
        {false, false, true, false},
        {false, true, false, false},
        {false, true, true, false},
        {true, false, false, false},
        {true, false, true, false},
        {true, true, false, false},
        {true, true, true, false},
      ].each do |parent, target_new, dirty, wanted|
        [true, false].each do |autosaving|
          Grant::Bulk::AutosaveCall::Policy.new(autosaving, true).validate_write?(parent, target_new, dirty).should eq(wanted)
          Grant::Bulk::AutosaveCall::Policy.new(autosaving, false).validate_write?(parent, target_new, dirty).should be_true
        end
      end
    end

    context "at the boundary of a stored child with only nested changes" do
      it "requests a check on save" do
        Grant::Bulk::AutosaveCall::Policy.new(true, true).validate_write?(false, false, false).should be_true
      end
    end

    context "just past the boundary with a change on the child itself" do
      it "keeps the earlier check" do
        Grant::Bulk::AutosaveCall::Policy.new(true, true).validate_write?(false, false, true).should be_false
      end
    end
  end
end

describe Grant::Bulk::AutosaveCall::Arrival do
  describe ".of" do
    it "names a stored record with nothing to save" do
      Grant::Bulk::AutosaveCall::Arrival.of(new_record: false, changed: false).unchanged?.should be_true
    end

    context "at the boundary of the first change" do
      it "names a changed record" do
        Grant::Bulk::AutosaveCall::Arrival.of(new_record: false, changed: true).changed?.should be_true
      end
    end

    context "just past the boundary with no row yet" do
      it "names a new record, changed or not" do
        Grant::Bulk::AutosaveCall::Arrival.of(new_record: true, changed: false).new?.should be_true
        Grant::Bulk::AutosaveCall::Arrival.of(new_record: true, changed: true).new?.should be_true
        Grant::Bulk::AutosaveCall::Arrival.of(new_record: true, changed: true).changed?.should be_false
      end
    end
  end
end

# Every answer of every rule, as literal values.
describe Grant::Bulk::AutosaveCall::Rules do
  describe ".defer?" do
    it "owes another write to an active record that changed after its row was written" do
      Grant::Bulk::AutosaveCall::Rules.defer?(active: true, stored: true, changed: true).should be_true
    end

    context "at the boundary where one of the three is missing" do
      it "owes nothing" do
        Grant::Bulk::AutosaveCall::Rules.defer?(active: false, stored: true, changed: true).should be_false
        Grant::Bulk::AutosaveCall::Rules.defer?(active: true, stored: false, changed: true).should be_false
        Grant::Bulk::AutosaveCall::Rules.defer?(active: true, stored: true, changed: false).should be_false
      end
    end

    context "just past the boundary where two or three are missing" do
      it "owes nothing" do
        [{true, false, false}, {false, true, false}, {false, false, true}, {false, false, false}].each do |active, stored, changed|
          Grant::Bulk::AutosaveCall::Rules.defer?(active, stored, changed).should be_false
        end
      end
    end
  end

  describe ".replaces?" do
    it "lets a new parent give its key, with autosave set or not" do
      Grant::Bulk::AutosaveCall::Rules.replaces?(false, Grant::Bulk::AutosaveCall::Arrival::New).should be_true
      Grant::Bulk::AutosaveCall::Rules.replaces?(true, Grant::Bulk::AutosaveCall::Arrival::New).should be_true
    end

    context "at the boundary of a changed parent" do
      it "asks whether autosave stores the change" do
        Grant::Bulk::AutosaveCall::Rules.replaces?(true, Grant::Bulk::AutosaveCall::Arrival::Changed).should be_true
        Grant::Bulk::AutosaveCall::Rules.replaces?(false, Grant::Bulk::AutosaveCall::Arrival::Changed).should be_false
      end
    end

    context "just past the boundary with an unchanged parent" do
      it "leaves the given key alone" do
        Grant::Bulk::AutosaveCall::Rules.replaces?(true, Grant::Bulk::AutosaveCall::Arrival::Unchanged).should be_false
        Grant::Bulk::AutosaveCall::Rules.replaces?(false, Grant::Bulk::AutosaveCall::Arrival::Unchanged).should be_false
      end
    end
  end

  describe ".gives?" do
    it "gives the key of a saved parent to an open link, or over a given key" do
      [{true, false}, {false, true}, {true, true}].each do |open, replaces|
        Grant::Bulk::AutosaveCall::Rules.gives?(true, open, replaces).should be_true
      end
    end

    context "at the boundary of a given key that nothing replaces" do
      it "leaves the key alone" do
        Grant::Bulk::AutosaveCall::Rules.gives?(true, false, false).should be_false
      end
    end

    context "just past the boundary, with a parent that stays out of the call" do
      it "gives nothing" do
        [{true, false}, {false, true}, {true, true}, {false, false}].each do |open, replaces|
          Grant::Bulk::AutosaveCall::Rules.gives?(false, open, replaces).should be_false
        end
      end
    end
  end

  describe ".key" do
    it "takes the key of a parent that gives it" do
      [{true, true}, {false, true}, {false, false}].each do |active, known|
        Grant::Bulk::AutosaveCall::Rules.key(true, active, known).take?.should be_true
      end
    end

    context "at the boundary of a parent whose key is still to come" do
      it "waits" do
        Grant::Bulk::AutosaveCall::Rules.key(true, true, false).wait?.should be_true
      end
    end

    context "just past the boundary with a parent that gives nothing" do
      it "keeps the key" do
        [{true, true}, {true, false}, {false, true}, {false, false}].each do |active, known|
          Grant::Bulk::AutosaveCall::Rules.key(false, active, known).keep?.should be_true
          Grant::Bulk::AutosaveCall::Rules.key(false, active, known).take?.should be_false
        end
      end
    end
  end

  describe ".drain?" do
    it "runs the waiting writes when the last save returns" do
      Grant::Bulk::AutosaveCall::Rules.drain?(finishing: false, idle: true, waiting: true).should be_true
    end

    context "at the boundary where a save is still active or nothing waits" do
      it "runs nothing" do
        [{false, true}, {true, false}, {false, false}].each do |idle, waiting|
          Grant::Bulk::AutosaveCall::Rules.drain?(false, idle, waiting).should be_false
        end
      end
    end

    context "just past the boundary, while the waiting writes run" do
      it "starts no second pass" do
        [{true, true}, {false, true}, {true, false}, {false, false}].each do |idle, waiting|
          Grant::Bulk::AutosaveCall::Rules.drain?(true, idle, waiting).should be_false
        end
      end
    end
  end

  describe ".hear?" do
    it "tells the owner about a record that leads back to it" do
      Grant::Bulk::AutosaveCall::Rules.hear?(own_failure: true, leads_back: true).should be_true
    end

    context "at the boundary where the record leads elsewhere" do
      it "leaves the exception to the caller" do
        Grant::Bulk::AutosaveCall::Rules.hear?(own_failure: true, leads_back: false).should be_false
      end
    end

    context "just past the boundary with the failure of another record" do
      it "leaves the exception to the caller" do
        Grant::Bulk::AutosaveCall::Rules.hear?(own_failure: false, leads_back: true).should be_false
        Grant::Bulk::AutosaveCall::Rules.hear?(own_failure: false, leads_back: false).should be_false
      end
    end
  end

  describe ".refuse?" do
    it "refuses a child whose check counted on a key that the parent lacks" do
      Grant::Bulk::AutosaveCall::Rules.refuse?(promised: true, open: true).should be_true
    end

    context "at the boundary where the key came" do
      it "accepts the child" do
        Grant::Bulk::AutosaveCall::Rules.refuse?(promised: true, open: false).should be_false
      end
    end

    context "just past the boundary without a required parent" do
      it "accepts the child" do
        Grant::Bulk::AutosaveCall::Rules.refuse?(promised: false, open: true).should be_false
        Grant::Bulk::AutosaveCall::Rules.refuse?(promised: false, open: false).should be_false
      end
    end
  end
end
