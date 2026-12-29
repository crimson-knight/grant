require "../../spec_helper"

# Issue #700: what a save stored of the submitted attributes is not stored again.
#
# Every case runs on an in-memory SQLite database: an owner gets attributes for
# two notes and for one cover, two saves in which each record may be refused,
# new attributes between them or not, a rollback at each place where one can
# happen, and a last save that refuses nothing. `Expected` says what must be
# there after every step; it knows the rules and nothing of Grant.
module NestedSubmissionWalk
  DATABASE = "nested_submission_walk"

  RULE_ONCE     = "attributes that a save stored are not stored again"
  RULE_REPORTED = "attributes that ended in an error are tried and reported again, with their position in the submission"
  RULE_LEFT     = "a save leaves only the attributes that are not stored"
  RULE_ROLLBACK = "a rollback takes back what the saves inside it stored, and nothing else"

  # The names whose writes are refused.
  class_property refused = Set(String).new

  # Besides refusing writes, a record must have an origin, which only a new one
  # is given, and a new one must not be there yet. So a save that validates a
  # stored record as a new one is noticed.
  module Refusing
    macro included
      before_save :refuse
      before_destroy :refuse
      validates_presence_of :origin
      validate "is stored already" do |record|
        !record.new_record? || record.class.where(name: record.name, text: record.text).count == 0
      end
    end

    private def refuse : Nil
      abort!("refused") if NestedSubmissionWalk.refused.includes?(name)
    end
  end

  class Note < Grant::Base
    connection "nested_submission_walk"
    table walk_notes
    column id : Int64, primary: true
    column owner_id : Int64?
    column name : String?
    column text : String?
    column origin : String?
    include Refusing
  end

  class Cover < Grant::Base
    connection "nested_submission_walk"
    table walk_covers
    column id : Int64, primary: true
    column owner_id : Int64?
    column name : String?
    column text : String?
    column origin : String?
    include Refusing
  end

  class Owner < Grant::Base
    connection "nested_submission_walk"
    table walk_owners
    column id : Int64, primary: true
    column title : String?

    has_many :notes, class_name: Note, foreign_key: :owner_id, index_errors: true
    has_one :cover, class_name: Cover, foreign_key: :owner_id
    accepts_nested_attributes_for notes : Note, allow_destroy: true
    accepts_nested_attributes_for cover : Cover, allow_destroy: true
    enable_nested_saves
  end

  # What submitted attributes ask for.
  enum Kind : UInt8
    Create
    Update
    Destroy
  end

  # Where the transactions of the two saves begin and end.
  enum Ending : UInt8
    BothStay
    FirstRolledBack
    SecondRolledBack
    # One transaction holds both saves and is rolled back.
    BothRolledBack
    # The same, but only the savepoint of the second save is rolled back.
    SecondSavepointRolledBack
  end

  # One case. Bit 0 of a refusal stands for the first note, bit 1 for the
  # second, bit 2 for the cover.
  record Case, owner_is_new : Bool, first : Kind, second : Kind, cover : Kind, refused_first : UInt8,
    refused_second : UInt8, submitted_between : Bool, ending : Ending do
    def to_s(io : IO) : Nil
      io << (owner_is_new ? "new" : "stored") << " owner, notes " << first << " and " << second << ", cover " << cover
      io << ", refused " << refused_first.to_s(2) << " then " << refused_second.to_s(2)
      io << ", new notes between" if submitted_between
      io << ", " << ending
    end
  end

  record Entry, position : UInt8, name : String, kind : Kind, text : String

  # What must be there, worked out from the rules alone.
  class Expected
    # Name and text of each stored row, in the order it was stored.
    getter notes = [] of {String, String}
    getter covers = [] of {String, String}
    getter errors = [] of {String, String}
    getter notes_left = [] of Entry
    getter covers_left = [] of Entry
    # The notes as they were submitted last.
    @notes_submitted = [] of Entry
    @kept = [] of {notes: Array({String, String}), covers: Array({String, String}), notes_left: Array(Entry), covers_left: Array(Entry), submitted: Array(Entry)}

    def add_row(entry : Entry, cover : Bool) : Nil
      (cover ? covers : notes) << {entry.name, "old"}
    end

    def submit_notes(entries : Array(Entry)) : Nil
      @notes_submitted = entries
      @notes_left = entries
    end

    def submit_cover(entry : Entry) : Nil
      @covers_left = [entry]
    end

    def save(refused : Set(String)) : Nil
      @errors = [] of {String, String}
      @notes_left = store(notes_left, notes, refused) { |entry| "notes[#{entry.position}].base" }
      @covers_left = store(covers_left, covers, refused) { "cover.base" }
    end

    def begin_transaction : Nil
      @kept << {notes: notes.dup, covers: covers.dup, notes_left: notes_left, covers_left: covers_left, submitted: @notes_submitted}
    end

    # The rows go back. Notes that were submitted inside the transaction stay
    # submitted, all of them, since nothing of them is stored any more.
    def roll_back : Nil
      kept = @kept.pop
      @notes, @covers, @covers_left = kept[:notes], kept[:covers], kept[:covers_left]
      @notes_left = @notes_submitted.same?(kept[:submitted]) ? kept[:notes_left] : @notes_submitted
    end

    private def store(entries : Array(Entry), rows : Array({String, String}), refused : Set(String), & : Entry -> String) : Array(Entry)
      entries.select do |entry|
        if refused.includes?(entry.name)
          @errors << {yield(entry), "refused"}
          true
        else
          at = rows.index { |name, _| name == entry.name }
          case entry.kind
          in .create?  then rows << {entry.name, entry.text}
          in .update?  then rows[at.not_nil!] = {entry.name, entry.text}
          in .destroy? then rows.delete_at(at.not_nil!)
          end
          false
        end
      end
    end
  end

  class Walk
    getter failures = [] of String
    getter cases = 0_u32
    getter saves = 0_u32

    def self.run : Walk
      Grant::ConnectionRegistry.establish_connection(database: DATABASE, adapter: Grant::Adapter::Sqlite,
        url: "sqlite3::memory:", pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
      Owner.adapter.with_connection do |connection|
        {"walk_owners(id INTEGER PRIMARY KEY, title TEXT)",
         "walk_notes(id INTEGER PRIMARY KEY, owner_id INTEGER, name TEXT, text TEXT, origin TEXT)",
         "walk_covers(id INTEGER PRIMARY KEY, owner_id INTEGER, name TEXT, text TEXT, origin TEXT)"}.each do |table|
          connection.exec("CREATE TABLE #{table}")
        end
        walk = new(connection)
        walk.each_case { |walked| walk.check(walked) }
        walk
      end
    ensure
      NestedSubmissionWalk.refused = Set(String).new
    end

    def initialize(@connection : DB::Connection)
      @owner = Owner.new
      @expected = Expected.new
    end

    # Every combination. A new owner has no rows yet, so there it only creates.
    def each_case(& : Case ->) : Nil
      refusals = 0_u8..7_u8
      {true, false}.each do |owner_is_new|
        kinds = owner_is_new ? [Kind::Create] : Kind.values
        Indexable.each_cartesian([kinds, kinds, kinds]) do |(first, second, cover)|
          Ending.each do |ending|
            {true, false}.each do |submitted_between|
              refusals.each do |refused_first|
                refusals.each do |refused_second|
                  yield Case.new(owner_is_new, first, second, cover, refused_first, refused_second, submitted_between, ending)
                end
              end
            end
          end
        end
      end
    end

    def check(walked : Case) : Nil
      @cases += 1
      start(walked)
      first = -> { save(walked, 1, walked.refused_first) }
      second = -> {
        submit_notes([Entry.new(0_u8, "note1", Kind::Create, "between"), Entry.new(1_u8, "note2", Kind::Create, "between")]) if walked.submitted_between
        save(walked, 2, walked.refused_second)
      }
      case walked.ending
      in .both_stay?
        first.call
        second.call
      in .first_rolled_back?
        rolled_back(walked) { first.call }
        second.call
      in .second_rolled_back?
        first.call
        rolled_back(walked) { second.call }
      in .both_rolled_back?
        rolled_back(walked) do
          first.call
          second.call
        end
      in .second_savepoint_rolled_back?
        Owner.transaction do
          first.call
          rolled_back(walked) { second.call }
        end
      end
      save(walked, 3, 0_u8)
      save(walked, 4, 0_u8)
    end

    private def start(walked : Case) : Nil
      {"walk_owners", "walk_notes", "walk_covers"}.each { |table| @connection.exec("DELETE FROM #{table}") }
      @expected = Expected.new
      notes = [Entry.new(0_u8, "note1", walked.first, "new"), Entry.new(1_u8, "note2", walked.second, "new")]
      cover = Entry.new(0_u8, "cover", walked.cover, "new")
      @owner = Owner.new(title: "One")
      unless walked.owner_is_new
        NestedSubmissionWalk.refused.clear
        @owner.save
        notes.each { |entry| add_row("walk_notes", entry, false) unless entry.kind.create? }
        add_row("walk_covers", cover, true) unless cover.kind.create?
      end
      submit_notes(notes)
      @expected.submit_cover(cover)
      @owner.cover_attributes = attributes("walk_covers", cover)
    end

    private def add_row(table : String, entry : Entry, cover : Bool) : Nil
      @connection.exec("INSERT INTO #{table}(owner_id, name, text, origin) VALUES (?, ?, 'old', 'here')", @owner.id, entry.name)
      @expected.add_row(entry, cover)
    end

    private def submit_notes(entries : Array(Entry)) : Nil
      @expected.submit_notes(entries)
      @owner.notes_attributes = entries.map { |entry| attributes("walk_notes", entry) }
    end

    private def attributes(table : String, entry : Entry) : Hash(String, Grant::Columns::Type)
      attributes = {"name" => entry.name, "text" => entry.text} of String => Grant::Columns::Type
      if entry.kind.create?
        attributes["origin"] = "form"
      else
        attributes["id"] = @connection.scalar("SELECT id FROM #{table} WHERE name = ?", entry.name).as(Int64)
      end
      attributes["_destroy"] = true if entry.kind.destroy?
      attributes
    end

    private def rolled_back(walked : Case, & : ->) : Nil
      @expected.begin_transaction
      Owner.transaction(requires_new: true) do
        yield
        raise Grant::Transaction::Rollback.new
      end
      @expected.roll_back
      compare(walked, "after the rollback", RULE_ROLLBACK, RULE_ROLLBACK)
    end

    private def save(walked : Case, number : Int32, refused : UInt8) : Nil
      @saves += 1
      names = NestedSubmissionWalk.refused
      names.clear
      {"note1", "note2", "cover"}.each_with_index { |name, bit| names << name if refused.bit(bit) == 1 }
      @expected.save(names)
      @owner.save
      compare(walked, "after save #{number}", RULE_ONCE, RULE_LEFT)
      errors = @owner.errors.map { |error| {error.field.to_s, error.message.to_s} }
      differ(walked, RULE_REPORTED, "errors after save #{number}", errors, @expected.errors) if errors != @expected.errors
    end

    private def compare(walked : Case, moment : String, rule_for_rows : String, rule_for_left : String) : Nil
      {"walk_notes" => @expected.notes, "walk_covers" => @expected.covers}.each do |table, expected|
        rows = @connection.query_all("SELECT name, text FROM #{table} ORDER BY id", as: {String, String})
        differ(walked, rule_for_rows, "#{table} #{moment}", rows, expected) if rows != expected
      end
      left = {!@owner.notes_nested_attributes.nil?, !@owner.cover_nested_attributes.nil?}
      expected_left = {!@expected.notes_left.empty?, !@expected.covers_left.empty?}
      differ(walked, rule_for_left, "attributes left #{moment}", left, expected_left) if left != expected_left
    end

    private def differ(walked : Case, rule : String, what : String, actual, expected) : Nil
      failures << "#{rule}: #{what}: #{actual}, not #{expected} (#{walked})" if failures.size < 20
    end
  end
end

describe Grant::NestedAttributes do
  describe "the attributes of two associations over several saves" do
    it "are stored once, whatever is refused or rolled back" do
      walk = NestedSubmissionWalk::Walk.run

      walk.failures.should be_empty
      {walk.cases, walk.saves}.should eq({17_920_u32, 71_680_u32})
    end
  end
end
