require "../../spec_helper"

# Issue #700: what a save stored of the submitted attributes is not stored again.
#
# A fresh model predicts rows, errors and the exact entries still pending.
# Only the inputs are shared with Grant, so a faulty decision stays observable.
module NestedSubmissionWalk
  DATABASE = "nested_submission_walk"

  RULE_ONCE     = "attributes that a save stored are not stored again"
  RULE_REPORTED = "attributes that ended in an error are tried and reported again, with their position in the submission"
  RULE_LEFT     = "a save leaves only the attributes that are not stored"
  RULE_ROLLBACK = "a rollback clears new marks on submissions still pending"

  RULE_MEMBER = "a retry uses the current members and values"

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
    belongs_to :owner, class_name: Owner, foreign_key: owner_id : Int64?
    column name : String?
    column text : String?
    column origin : String?
    include Refusing
  end

  class Cover < Grant::Base
    connection "nested_submission_walk"
    table walk_covers
    column id : Int64, primary: true
    belongs_to :owner, class_name: Owner, foreign_key: owner_id : Int64?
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

  # The outside change between saves.
  enum Move : UInt8
    None
    Submit
    Transfer
    Delete
    Edit
  end

  # One case. Bit 0 of a refusal stands for the first note, bit 1 for the
  # second, bit 2 for the cover.
  record Case, owner_is_new : Bool, first : Kind, second : Kind, cover : Kind, refused_first : UInt8,
    refused_second : UInt8, move : Move, ending : Ending do
    def to_s(io : IO) : Nil
      io << (owner_is_new ? "new" : "stored") << " owner, notes " << first << " and " << second << ", cover " << cover
      io << ", refused " << refused_first.to_s(2) << " then " << refused_second.to_s(2)
      io << ", " << move
      io << ", " << ending
    end
  end

  record Entry, position : UInt32, name : String, kind : Kind, text : String do
    # Gives existing fixtures IDs distinct from the first insert into an empty table.
    def fixture_id : Int64
      101_i64 + position.to_i64
    end
  end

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
    getter move = Move::None
    @kept = [] of {move: Move, notes: Array({String, String}), covers: Array({String, String}), notes_left: Array(Entry), covers_left: Array(Entry), submitted: Array(Entry)}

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

    # Locates a required row or identifies the broken transition.
    def row_index(rows : Array({String, String}), entry : Entry, walked : Case) : UInt32
      index = rows.index { |name, _| name == entry.name }
      raise ArgumentError.new("#{RULE_MEMBER}: missing #{entry.name} for #{entry.kind} (#{walked})") unless index
      index.to_u32
    end

    # Applies an outside write to the first stored note.
    def change_row(walked : Case) : Nil
      @move = walked.move
      notes.delete_at(0) if move.delete?
      notes[0] = {"note1", "outside"} if move.edit?
    end

    # Predicts each association independently.
    def save(refused : Set(String), walked : Case) : Nil
      @errors = [] of {String, String}
      @notes_left = store(notes_left, notes, refused, walked) { |entry| "notes[#{entry.position}].base" }
      @covers_left = store(covers_left, covers, refused, walked) { "cover.base" }
    end

    def begin_transaction : Nil
      @kept << {move: move, notes: notes.dup, covers: covers.dup, notes_left: notes_left, covers_left: covers_left, submitted: @notes_submitted}
    end

    # Rows go back. A finished submission stays gone. Within a pending one,
    # only marks made since the transaction began disappear.
    def roll_back : Nil
      kept = @kept.pop
      @notes, @covers, @move = kept[:notes], kept[:covers], kept[:move]
      @covers_left = kept[:covers_left] unless covers_left.empty?
      unless notes_left.empty?
        @notes_left = @notes_submitted.same?(kept[:submitted]) ? kept[:notes_left] : @notes_submitted
      end
    end

    # Applies the rules to the rows known to the model.
    private def store(entries : Array(Entry), rows : Array({String, String}), refused : Set(String), walked : Case, & : Entry -> String) : Array(Entry)
      entries.select do |entry|
        if entry.name == "note1" && (move.transfer? || move.delete?)
          message = entry.kind.destroy? ? "Nested record is not associated with this record" : "Record with id #{entry.fixture_id} is not associated with this record"
          @errors << {"notes", message}
          true
        elsif refused.includes?(entry.name)
          @errors << {yield(entry), "refused"}
          true
        else
          case entry.kind
          in .create?  then rows << {entry.name, entry.text}
          in .update?  then rows[row_index(rows, entry, walked)] = {entry.name, entry.text}
          in .destroy? then rows.delete_at(row_index(rows, entry, walked))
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
        walk.each_case do |walked|
          walk.check(walked)
          break unless walk.failures.empty?
        end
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
            Move.each do |move|
              refusals.each do |refused_first|
                refusals.each do |refused_second|
                  unless move.none? || move.submit?
                    next if owner_is_new || first.create?
                    next if first.destroy? && refused_first.bit(0) == 0 && !ending.first_rolled_back?
                  end
                  yield Case.new(owner_is_new, first, second, cover, refused_first, refused_second, move, ending)
                end
              end
            end
          end
        end
      end
    end

    # Exercises each transition and two further retries.
    def check(walked : Case) : Nil
      @cases += 1
      start(walked)
      first = -> { save(walked, 1_u8, walked.refused_first) }
      second = -> {
        case walked.move
        when .submit?
          submit_notes([Entry.new(0_u32, "note1", Kind::Create, "between"), Entry.new(1_u32, "note2", Kind::Create, "between")])
        when .none?
        else
          @expected.change_row(walked)
          case walked.move
          when .transfer?
            @connection.exec("INSERT INTO walk_owners(id, title) VALUES (2, 'Two')")
            @connection.exec("UPDATE walk_notes SET owner_id = 2 WHERE name = 'note1'")
          when .delete?
            @connection.exec("DELETE FROM walk_notes WHERE name = 'note1'")
          when .edit?
            @connection.exec("UPDATE walk_notes SET text = 'outside' WHERE name = 'note1'")
          end
        end
        compare(walked, "between saves", RULE_MEMBER, RULE_LEFT)
        save(walked, 2_u8, walked.refused_second)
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
      save(walked, 3_u8, 0_u8)
      save(walked, 4_u8, 0_u8)
    end

    private def start(walked : Case) : Nil
      {"walk_owners", "walk_notes", "walk_covers"}.each { |table| @connection.exec("DELETE FROM #{table}") }
      @expected = Expected.new
      notes = [Entry.new(0_u32, "note1", walked.first, "new"), Entry.new(1_u32, "note2", walked.second, "new")]
      cover = Entry.new(0_u32, "cover", walked.cover, "new")
      @owner = Owner.new(title: "One")
      unless walked.owner_is_new
        NestedSubmissionWalk.refused.clear
        @owner.save
        notes.each { |entry| add_row("walk_notes", entry, false) unless entry.kind.create? }
        add_row("walk_covers", cover, true) unless cover.kind.create?
      end
      submit_notes(notes)
      @expected.submit_cover(cover)
      @owner.cover_attributes = attributes(cover)
      compare(walked, "at submission", RULE_MEMBER, RULE_LEFT)
    end

    private def add_row(table : String, entry : Entry, cover : Bool) : Nil
      @connection.exec("INSERT INTO #{table}(id, owner_id, name, text, origin) VALUES (?, ?, ?, 'old', 'here')", entry.fixture_id, @owner.id, entry.name)
      @expected.add_row(entry, cover)
    end

    private def submit_notes(entries : Array(Entry)) : Nil
      @expected.submit_notes(entries)
      @owner.notes_attributes = entries.map { |entry| attributes(entry) }
    end

    # Builds the actual form from the case inputs.
    private def attributes(entry : Entry) : Hash(String, Grant::Columns::Type)
      attributes = {"name" => entry.name, "text" => entry.text} of String => Grant::Columns::Type
      if entry.kind.create?
        attributes["origin"] = "form"
      else
        attributes["id"] = entry.fixture_id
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

    # Checks the ordinal before advancing the walk.
    def self.save_number(number : UInt8) : UInt8
      raise ArgumentError.new("save number must be 1 through 4") unless 1 <= number <= 4
      number
    end

    # Checks rows, remaining attributes and errors for one real save.
    private def save(walked : Case, number : UInt8, refused : UInt8) : Nil
      Walk.save_number(number)
      @saves += 1
      names = NestedSubmissionWalk.refused
      names.clear
      {"note1", "note2", "cover"}.each_with_index { |name, bit| names << name if refused.bit(bit) == 1 }
      @expected.save(names, walked)
      @owner.save
      row_rule = @expected.move.none? ? RULE_ONCE : RULE_MEMBER
      compare(walked, "after save #{number}", row_rule, RULE_LEFT)
      errors = @owner.errors.map { |error| {error.field.to_s, error.message.to_s} }
      differ(walked, RULE_REPORTED, "errors after save #{number}", errors, @expected.errors) if errors != @expected.errors
    end

    private def compare(walked : Case, moment : String, rule_for_rows : String, rule_for_left : String) : Nil
      {"walk_notes" => @expected.notes, "walk_covers" => @expected.covers}.each do |table, expected|
        rows = @connection.query_all("SELECT name, text FROM #{table} ORDER BY id", as: {String, String})
        differ(walked, rule_for_rows, "#{table} #{moment}", rows, expected) if rows != expected
      end
      if walked.move.transfer?
        transferred = @connection.query_all("SELECT name FROM walk_notes WHERE owner_id = 2", as: String)
        wanted = @expected.move.transfer? ? ["note1"] : [] of String
        differ(walked, RULE_MEMBER, moment, transferred, wanted) unless transferred == wanted
      end
      left = {pending("notes"), pending("cover")}
      expected_left = {@expected.notes_left, @expected.covers_left}
      differ(walked, rule_for_left, "attributes left #{moment}", left, expected_left) if left != expected_left
    end

    # Reads the actual stored position, including gaps hidden by the public copies.
    private def pending(association : String) : Array(Entry)
      entries = @owner.@_nested_attributes_data.try(&.[association]?)
      return [] of Entry unless entries
      entries.compact_map do |entry|
        next if entry.stored?
        attrs = entry.attributes
        kind = attrs["_destroy"]? == true ? Kind::Destroy : (attrs["id"]? ? Kind::Update : Kind::Create)
        Entry.new(entry.position, attrs["name"].to_s, kind, attrs["text"].to_s)
      end
    end

    # Keeps the first twenty counterexamples.
    private def differ(walked : Case, rule : String, what : String, actual : T, expected : T) : Nil forall T
      failures << "#{rule}: #{what}: #{actual}, not #{expected} (#{walked})" if failures.size < 20
    end
  end
end

describe Grant::NestedAttributes do
  describe "the attributes of two associations over several saves" do
    it "checks the first and last save and rejects either neighbor" do
      {1_u8, 4_u8}.each { |number| NestedSubmissionWalk::Walk.save_number(number).should eq(number) }
      {0_u8, 5_u8}.each do |number|
        expect_raises(ArgumentError, "save number must be 1 through 4") { NestedSubmissionWalk::Walk.save_number(number) }
      end
    end

    it "keeps unsigned submission positions at both edges" do
      fields = {"text" => "hello"} of String => Grant::Columns::Type
      {0_u32, UInt32::MAX}.each do |position|
        entry = Grant::NestedAttributes::Entry.new(fields, position)
        entry.position.should eq(position)
        entry.stored?.should be_false
        entry.pending_copy.should eq(fields)
        entry.mark_stored(nil)
        entry.stored?.should be_true
        entry.pending_copy.should be_nil
        entry.position.should eq(position)
      end
      {-1_i64, 4_294_967_296_i64}.each do |outside|
        expect_raises(OverflowError, "Arithmetic overflow") { Grant::NestedAttributes::Entry.new(fields, outside.to_u32) }
      end
    end

    it "names the operation, rule and case for a missing expected row" do
      walked = NestedSubmissionWalk::Case.new(false, NestedSubmissionWalk::Kind::Update, NestedSubmissionWalk::Kind::Create,
        NestedSubmissionWalk::Kind::Create, 0_u8, 0_u8, NestedSubmissionWalk::Move::None, NestedSubmissionWalk::Ending::BothStay)
      expected = NestedSubmissionWalk::Expected.new
      {NestedSubmissionWalk::Kind::Update, NestedSubmissionWalk::Kind::Destroy}.each do |kind|
        entry = NestedSubmissionWalk::Entry.new(0_u32, "note1", kind, "new")
        expect_raises(ArgumentError, "#{NestedSubmissionWalk::RULE_MEMBER}: missing note1 for #{kind} (#{walked})") do
          expected.row_index(expected.notes, entry, walked)
        end
      end
    end

    it "are stored once, whatever is refused or rolled back", tags: "walk700" do
      walk = NestedSubmissionWalk::Walk.run

      walk.failures.should be_empty
      {walk.cases, walk.saves}.should eq({31_744_u32, 126_976_u32})
    end
  end
end
