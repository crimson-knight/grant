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

  # Each save leaves a change behind, five times at most.
  class AcsSinger < Grant::Base
    connection {{ adapter_literal }}
    table acs_singers
    column id : Int64, primary: true
    column acs_singer_id : Int64?
    getter verses = 0_u8
    after_save :add_a_verse
    has_one :acs_reply, class_name: AcsSinger, foreign_key: :acs_singer_id, autosave: true
    has_many :acs_echoes, class_name: AcsSinger, foreign_key: :acs_singer_id, autosave: true

    private def add_a_verse : Nil
      @verses += 1 if verses < 5_u8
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

describe "records that hold each other" do
  before_all do
    {% for model in [AcsPublisher, AcsBook, AcsCover, AcsLicense, AcsPerson, AcsDepot, AcsShelf, AcsCrate, AcsSinger, AcsTicket, AcsDraft, AcsPress, AcsProof] %}
      {{ model }}.migrator.drop_and_create
    {% end %}
  end

  before_each do
    {% for model in [AcsPublisher, AcsBook, AcsCover, AcsLicense, AcsPerson, AcsDepot, AcsShelf, AcsCrate, AcsSinger, AcsTicket, AcsDraft, AcsPress, AcsProof] %}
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
                when 0 then publisher.save
                when 1 then book.save
                else        cover.save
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

  describe "a required parent" do
    it "is missing for a child that must have a parent, with autosave: false" do
      ticket = AcsTicket.new
      ticket.acs_publisher = AcsPublisher.new(name: "Zenith")
      ticket.save.should be_false
      ticket.errors["base"].should eq(["acs_publisher must exist"])
      {AcsTicket.count, AcsPublisher.count}.should eq({0, 0})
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
    failure.record.same?(proof).should be_true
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

describe Grant::Autosave::Operation do
  describe "#write?" do
    it "writes a record for the first time" do
      Grant::Autosave::Operation.new.write?(0_u64, false).should be_true
    end

    context "at the boundary after a write" do
      it "accepts a later change" do
        operation = Grant::Autosave::Operation.new
        operation.stored << UInt64::MAX
        operation.write?(UInt64::MAX, true).should be_true
      end
    end

    context "just past the boundary on a second encounter" do
      it "refuses an active or unchanged record" do
        operation = Grant::Autosave::Operation.new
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
      operation = Grant::Autosave::Operation.new
      operation.stored << 0_u64
      operation.take_key?(0_u64, true, true).should be_true
    end

    context "at the boundary when the alternate key becomes available" do
      it "waits for the referenced column" do
        operation = Grant::Autosave::Operation.new
        operation.stored << UInt64::MAX
        operation.take_key?(UInt64::MAX, true, false).should be_false
        operation.take_key?(UInt64::MAX, true, true).should be_true
      end
    end

    context "just past the boundary with a different identity or an explicit key" do
      it "refuses both replacements" do
        operation = Grant::Autosave::Operation.new
        operation.stored << 1_u64
        operation.take_key?(2_u64, true, true).should be_false
        operation.take_key?(1_u64, false, true).should be_false
      end
    end
  end

  describe "#finish" do
    it "releases the last active save" do
      operation = Grant::Autosave::Operation.new
      operation.saving << 1_u64
      operation.finish(1_u64)
      operation.saving.should be_empty
    end

    context "at the boundary of the outermost save" do
      it "runs the waiting write exactly once" do
        operation = Grant::Autosave::Operation.new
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
        operation = Grant::Autosave::Operation.new
        operation.finish(0_u64)
        operation.finishing?.should be_false
      end
    end
  end
end

describe Grant::Autosave::Policy do
  describe "#checks?" do
    it "checks a changed singular target with validation enabled" do
      Grant::Autosave::Policy.new(false, true).checks?(false, false, false, true).should be_true
    end

    context "at the boundary of a new collection owner" do
      it "includes a stored child" do
        Grant::Autosave::Policy.new(false, true).checks?(true, true, false, false).should be_true
      end
    end

    context "just past the boundary of a stored collection owner" do
      it "leaves a stored child alone when autosave is unset" do
        Grant::Autosave::Policy.new(false, true).checks?(true, false, false, true).should be_false
      end
    end
  end

  describe "#saves?" do
    it "saves a new partner when autosave is unset" do
      Grant::Autosave::Policy.new(false, false).saves?(true, false, true).should be_true
    end

    context "at the boundary of a link change" do
      it "writes the moved child" do
        Grant::Autosave::Policy.new(false, false).saves?(false, true, true).should be_true
      end
    end

    context "just past the boundary with the same link" do
      it "requires autosave for an ordinary change" do
        Grant::Autosave::Policy.new(false, false).saves?(false, false, true).should be_false
        Grant::Autosave::Policy.new(true, false).saves?(false, false, true).should be_true
      end
    end
  end

  describe "#validate_write?" do
    it "checks a parent on save when validation was deferred" do
      Grant::Autosave::Policy.new(false, false).validate_write?(true, true, true).should be_true
    end

    context "at the boundary of a stored child with only nested changes" do
      it "requests a check on save" do
        Grant::Autosave::Policy.new(true, true).validate_write?(false, false, false).should be_true
      end
    end

    context "just past the boundary with a change on the child itself" do
      it "keeps the earlier check" do
        Grant::Autosave::Policy.new(true, true).validate_write?(false, false, true).should be_false
      end
    end
  end
end
