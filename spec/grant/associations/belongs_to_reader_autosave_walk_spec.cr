require "../../spec_helper"
require "../../support/statement_recorder"

# Issue #785: with `autosave: true` the save of the owner stores what was
# changed on the parent that the `belongs_to` reader returned.
#
# The walk runs every combination of the facts below and compares it with
# `Expected`, which knows the rules and nothing of Grant.
module BelongsToReaderAutosave
  enum ParentIs : UInt8
    New
    Stored
    Changed
    Marked
  end

  # What happens after the first read. Each of them but `Once` reads again.
  enum Then : UInt8
    Once
    Twice
    Reload
    OtherKey
  end

  enum Autosave : UInt8
    NotGiven
    On
    Off
  end

  record Facts, autosave : Autosave, stored : Bool, parent : ParentIs, step : Then, retitled : Bool, bang : Bool do
    # A new owner cannot be reloaded, so it goes on as if it was read twice.
    def reloads? : Bool
      step.reload? && stored
    end

    def to_s(io : IO) : Nil
      io << "autosave " << autosave << ", " << (stored ? "stored" : "new") << " owner, parent " << parent << ", " << step
      io << ", new title" if retitled
      io << (bang ? ", save!" : ", save")
    end
  end

  RULE_SAME    = "the reader returns the same parent until the foreign key changes or the owner is reloaded, with autosave: true or for an assigned one"
  RULE_SAVED   = "autosave: true stores the change of the parent that the reader returned last"
  RULE_DROPPED = "a change on a parent that the owner no longer points at is not stored"
  RULE_KEY     = "the owner points at its parent, at none after its parent was destroyed"
  RULE_UPDATES = "a changed parent gets one UPDATE and any other parent none"
  RULE_AFTER   = "with autosave: true the reader returns the saved parent after the save, and none after it was destroyed"
  RULE_ANSWER  = "only a required parent that nobody saves refuses the owner"

  # The answers, written from the rules alone. The names are those of the rows.
  record Expected, saved : Bool, same : Bool, first : String?, other : String?, built : Bool, points_at : String?, updates : Int32 do
    def self.of(facts : Facts) : Expected
      on = facts.autosave.on?
      moved = facts.step.other_key?
      if facts.parent.new? && !facts.reloads?
        # The new parent is saved and gives its key. With `autosave: false` the
        # owner has only a key that was given afterward.
        return new(true, true, "first", "other", true, "built", 0) unless facts.autosave.off?
        points_at = moved ? "other" : (facts.stored ? "first" : nil)
        return new(moved, true, "first", "other", false, points_at, 0)
      end
      held = moved ? "other" : "first"
      after = held
      after = "changed" if on && facts.parent.changed?
      after = nil if on && facts.parent.marked?
      same = facts.step.once? || (on && !moved && !facts.reloads?)
      new(true, same, moved ? "first" : after, moved ? after : "other", false, after, after == "changed" ? 1 : 0)
    end
  end

  {% begin %}
    {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}

    class Author < Grant::Base
      connection {{ adapter }}
      table btra_authors
      column id : Int64, primary: true
      column name : String?
      column code : String?
      validates_presence_of :name
    end

    {% for option, name in {NotGiven: "", On: ", autosave: true", Off: ", autosave: false"} %}
      class Book{{ option }} < Grant::Base
        connection {{ adapter }}
        table btra_books
        column id : Int64, primary: true
        column title : String?
        belongs_to :author, class_name: Author, foreign_key: author_id : Int64?{{ name.id }}
      end
    {% end %}

    class BookByCode < Grant::Base
      connection {{ adapter }}
      table btra_books_by_code
      column id : Int64, primary: true
      belongs_to :author, class_name: Author, foreign_key: author_code : String?, primary_key: :code, autosave: true
    end
  {% end %}

  # Runs one combination and returns the rules it breaks.
  def self.broken_rules(book_class : B.class, facts : Facts) : Array(String) forall B
    Author.clear
    book_class.clear
    first = Author.create!(name: "first")
    other = Author.create!(name: "other")
    book = book_class.new(title: "old", author_id: first.id)
    if facts.stored
      book.save!
      book = book_class.find!(book.id)
    end
    book.author = Author.new(name: "built") if facts.parent.new?

    read = parent = book.author!
    change(read, facts.parent, "lost") unless facts.step.once?
    case facts.step
    in .once?, .twice? then nil
    in .reload?
      facts.stored ? book.reload : expect_raises(Grant::Querying::NotFound) { book.reload }
    in .other_key? then book.author_id = other.id
    end
    parent = book.author! unless facts.step.once?
    same = parent.same?(read)
    change(parent, facts.parent, "changed")
    book.title = "new" if facts.retitled

    saved = false
    updates = StatementRecorder.statements { saved = store(book, facts.bang) }
      .count { |sql| sql.upcase.starts_with?("UPDATE") && sql.includes?("btra_authors") }
    row = book_class.where(title: ["old", "new"]).first
    expected = Expected.of(facts)

    broken = [] of String
    broken << RULE_ANSWER unless saved == expected.saved && (row.try(&.title) == "new") == (facts.retitled && expected.saved)
    broken << RULE_SAME unless same == expected.same
    broken << RULE_AFTER if facts.autosave.on? && !(expected.points_at ? book.author.same?(parent) : book.author.nil?)
    held, left = facts.step.other_key? ? {other, first} : {first, other}
    held_name, left_name = facts.step.other_key? ? {expected.other, expected.first} : {expected.first, expected.other}
    broken << RULE_SAVED unless name_of(held.id) == held_name && Author.where(name: "built").exists? == expected.built
    broken << RULE_DROPPED unless name_of(left.id) == left_name
    broken << RULE_KEY unless name_of(row.try(&.author_id)) == expected.points_at
    broken << RULE_UPDATES unless updates == expected.updates
    broken
  end

  private def self.change(author : Author, parent : ParentIs, name : String) : Nil
    author.name = name if parent.changed?
    author.mark_for_destruction if parent.marked?
  end

  private def self.store(book : Grant::Base, bang : Bool) : Bool
    bang ? book.save! : book.save
  rescue error : Grant::RecordInvalid
    raise error unless error.message == "Validation failed: author must exist"
    false
  end

  private def self.name_of(id : Int64?) : String?
    id ? Author.find_by(id: id).try(&.name) : nil
  end
end

describe "belongs_to autosave: true through the reader" do
  before_all do
    BelongsToReaderAutosave::Author.migrator.drop_and_create
    BelongsToReaderAutosave::BookOn.migrator.drop_and_create
    BelongsToReaderAutosave::BookByCode.migrator.drop_and_create
  end

  it "stores what the rules say for every combination" do
    cases = 0
    broken = [] of String
    {% for option in %w[NotGiven On Off] %}
      Indexable.each_cartesian([[true, false], [true, false], [true, false]]) do |(stored, retitled, bang)|
        BelongsToReaderAutosave::ParentIs.each do |parent|
          BelongsToReaderAutosave::Then.each do |step|
            facts = BelongsToReaderAutosave::Facts.new(BelongsToReaderAutosave::Autosave::{{ option.id }}, stored, parent, step, retitled, bang)
            cases += 1
            BelongsToReaderAutosave.broken_rules(BelongsToReaderAutosave::Book{{ option.id }}, facts).each { |rule| broken << "#{facts}: #{rule}" }
          end
        end
      end
    {% end %}
    broken.should eq([] of String)
    cases.should eq(384)
  end

  describe "a kept parent" do
    it "is stored by a second save after a refused one" do
      first = BelongsToReaderAutosave::Author.create!(name: "first")
      book = BelongsToReaderAutosave::BookOn.create!(title: "old", author_id: first.id)
      author = book.author!
      author.name = ""
      book.save.should be_false
      book.errors.map { |error| {error.field.to_s, error.message} }.should eq([{"author.name", "can't be blank"}])

      author.name = "second"
      book.save.should be_true
      first.reload.name.should eq("second")
    end

    it "gives way to a new parent that is assigned after it" do
      first = BelongsToReaderAutosave::Author.create!(name: "first")
      book = BelongsToReaderAutosave::BookOn.create!(title: "old", author_id: first.id)
      book.author!.name = "left"
      built = BelongsToReaderAutosave::Author.new(name: "built")
      book.author = built
      book.author.should be(built)
      book.save!
      book.reload.author!.name.should eq("built")
      first.reload.name.should eq("first")
    end

    it "is read again after reset_author" do
      first = BelongsToReaderAutosave::Author.create!(name: "first")
      book = BelongsToReaderAutosave::BookOn.create!(title: "old", author_id: first.id)
      author = book.author!
      book.reset_author
      book.author!.should_not be(author)
    end

    it "stays the parent when its own key changes" do
      first = BelongsToReaderAutosave::Author.create!(name: "first", code: "a")
      book = BelongsToReaderAutosave::BookByCode.create!(author_code: "a")
      author = book.author!
      author.code = "b"
      book.save!
      book.author_code.should eq("b")
      author.code = "c"
      book.save!
      first.reload.code.should eq("c")
      book.reload.author_code.should eq("c")
    end

    it "is kept by a clone of the owner on its own" do
      first = BelongsToReaderAutosave::Author.create!(name: "first")
      other = BelongsToReaderAutosave::Author.create!(name: "other")
      book = BelongsToReaderAutosave::BookOn.create!(title: "old", author_id: first.id)
      book.author!
      book.clone.author = other
      book.author_id = other.id
      book.author!.name.should eq("other")
    end
  end
end
