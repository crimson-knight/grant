require "../../spec_helper"

{% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
  # Issue #700: what a save stored of the submitted attributes is not stored again.
  #
  # Drive the entry rules from the fixture and check the result independently
  # against SQLite, including the fields of every outstanding operation.
  module NestedSubmissionWalk
    DATABASE = "nested_submission_walk"

    RULE_ONCE     = "attributes that a save stored are not stored again"
    RULE_REPORTED = "attributes that ended in an error are tried and reported again, with their position in the submission"
    RULE_LEFT     = "a save leaves only the attributes that are not stored"
    RULE_ROLLBACK = "a rollback clears new marks, and brings a finished form back unless a newer one took its place"

    RULE_TARGET = "a replacement writes only its submitted ID"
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
      ReplaceId
      TransferAndReplace
      DeleteAndReplace
      ReplaceRemoval

      # A move that needs an existing note runs while that note exists.
      def applies?(first : Kind, second : Kind, refused : UInt8, ending : Ending) : Bool
        return true if none? || submit?
        return false if first.create?
        return false if first.destroy? && refused.bit(0) == 0 && !ending.first_rolled_back?
        return true unless changes_id?
        second.update? && (replace_removal? ? first.destroy? : first.update?)
      end

      def changes_id? : Bool
        replace_id? || transfer_and_replace? || delete_and_replace? || replace_removal?
      end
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

    alias Fields = Hash(String, Grant::Columns::Type)
    alias Progress = Grant::NestedAttributes::Entry
    alias Row = {Int64, Int64, String, String, String}
    alias Payload = {UInt32, Fields}

    record Entry, position : UInt32, name : String, kind : Kind, text : String, target : Int64 = 0_i64 do
      def fixture_id : Int64
        target.zero? ? 101_i64 + position.to_i64 : target
      end

      def attributes : Fields
        fields = {"name" => name, "text" => text} of String => Grant::Columns::Type
        if kind.create?
          fields["origin"] = "form"
        else
          fields["id"] = fixture_id
        end
        fields["_destroy"] = true if kind.destroy?
        fields
      end
    end

    class Expected
      getter notes = [] of Row
      getter covers = [] of Row
      getter errors = [] of {String, String}
      getter move = Move::None
      @inputs = {} of String => Array(Entry)
      @submission = {} of String => Array(Progress)
      @undo = [] of Proc(Nil)
      @kept = [] of {Move, Array(Row), Array(Row), Array(Proc(Nil))}

      def add_row(entry : Entry, cover : Bool) : Nil
        (cover ? covers : notes) << {entry.fixture_id, 1_i64, entry.name, "old", "here"}
      end

      def submit(association : String, entries : Array(Entry)) : Nil
        @inputs[association] = entries
        @submission[association] = Progress.submission(entries.map(&.attributes))
      end

      def pending(association : String) : Array(Entry)
        marks = @submission[association]?
        return [] of Entry unless marks
        @inputs[association].reject { |entry| marks[entry.position].stored? }
      end

      def row_index(rows : Array(Row), entry : Entry, walked : Case) : UInt32
        index = rows.index { |row| row[0] == entry.fixture_id }
        raise ArgumentError.new("#{RULE_MEMBER}: missing #{entry.name} for #{entry.kind} (#{walked})") unless index
        index.to_u32
      end

      def change_row(walked : Case) : Nil
        @move = walked.move
        if move.delete? || move.delete_and_replace?
          notes.delete_at(0)
        elsif move.transfer? || move.transfer_and_replace?
          notes[0] = {101_i64, 2_i64, "note1", notes[0][3], "here"}
        elsif move.edit?
          notes[0] = {101_i64, 1_i64, "note1", "outside", "here"}
        end
      end

      def save(refused : Set(String), walked : Case) : Nil
        errors.clear
        @submission.each do |association, marks|
          rows = association == "notes" ? notes : covers
          pending(association).each do |entry|
            member = rows.any? { |row| row[0] == entry.fixture_id && row[1] == 1 }
            if !entry.kind.create? && !member
              message = entry.kind.destroy? ? "Nested record is not associated with this record" : "Record with id #{entry.fixture_id} is not associated with this record"
              errors << {association, message}
            elsif refused.includes?(entry.name)
              errors << {association == "notes" ? "notes[#{entry.position}].base" : "cover.base", "refused"}
            else
              case entry.kind
              in .create?
                id = (rows.last?.try(&.[0]) || 0_i64) + 1_i64
                rows << {id, 1_i64, entry.name, entry.text, "form"}
              in .update?
                rows[row_index(rows, entry, walked)] = {entry.fixture_id, 1_i64, entry.name, entry.text, "here"}
              in .destroy?
                rows.delete_at(row_index(rows, entry, walked))
              end
              marks[entry.position].mark_stored(@undo)
            end
          end
        end
        return unless Progress.finished?(@submission)
        finished = @submission.dup
        @undo << Proc(Nil).new { finished.each { |association, marks| @submission[association] ||= marks } }
        @submission.clear
      end

      def begin_transaction : Nil
        @kept << {move, notes.dup, covers.dup, @undo}
        @undo = [] of Proc(Nil)
      end

      def roll_back : Nil
        @undo.reverse_each(&.call)
        @move, @notes, @covers, @undo = @kept.pop
      end
    end

    # Direct evidence from SQLite. A position belongs to this particular list:
    # replacing a list inside a transaction starts with an empty set on rollback.
    class Witness
      getter inputs = {} of String => Array(Entry)
      @written = Set({String, UInt32}).new
      @released = {} of String => Array(Entry)
      @snapshot : {Hash(String, Array(Entry)), Set({String, UInt32}), Bool}?
      @deleted = false

      def submit(association : String, entries : Array(Entry)) : Nil
        inputs[association] = entries
        @written.reject! { |position| position[0] == association }
      end

      def delete_note : Nil
        @deleted = true
      end

      def begin_transaction : Nil
        @released = {} of String => Array(Entry)
        @snapshot = {inputs.dup, @written.dup, @deleted}
      end

      def roll_back : Nil
        snapshot = @snapshot
        raise "missing witness snapshot" unless snapshot
        previous, written, @deleted = snapshot
        @released.each do |association, entries|
          next if inputs.has_key?(association)
          # What an earlier save stored for good needs no place in the form.
          kept = previous[association]?.same?(entries)
          returned = entries.reject { |entry| kept && written.includes?({association, entry.position}) }
          inputs[association] = returned unless returned.empty?
        end
        @written = written.select! { |position| inputs[position[0]]?.try(&.same?(previous[position[0]]?)) || false }
        @snapshot = nil
      end

      # Transfers and outside edits can hide a successful write. Only a save
      # adds evidence. An outside deletion cannot prove a requested destroy.
      def observe(association : String, rows : Array(Row), refused : Set(String)) : Nil
        return unless entries = inputs[association]?
        entries.each do |entry|
          next if refused.includes?(entry.name)
          next if association == "notes" && @deleted && entry.fixture_id == 101 && entry.kind.destroy?
          @written << {association, entry.position} if written?(entry, rows)
        end
      end

      private def written?(entry : Entry, rows : Array(Row)) : Bool
        if entry.kind.create?
          return rows.any? { |row| row[1] == 1 && row[2] == entry.name && row[3] == entry.text && row[4] == "form" }
        end
        row = rows.find { |candidate| candidate[0] == entry.fixture_id }
        return row.nil? if entry.kind.destroy?
        row == {entry.fixture_id, 1_i64, entry.name, entry.text, "here"}
      end

      def pending(association : String) : Array(Payload)
        return [] of Payload unless entries = inputs[association]?
        entries.compact_map do |entry|
          {entry.position, entry.attributes} unless @written.includes?({association, entry.position})
        end
      end

      # A finished form is released, and only a rollback of its rows brings them
      # back. A partial submission retains every original position.
      def release : Nil
        @released.merge!(inputs)
        inputs.clear
        @written.clear
      end
    end

    class Walk
      @witness = Witness.new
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
                    next unless move.applies?(first, second, refused_first, ending)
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
            when .transfer?, .transfer_and_replace?
              @connection.exec("INSERT INTO walk_owners(id, title) VALUES (2, 'Two')")
              @connection.exec("UPDATE walk_notes SET owner_id = 2 WHERE name = 'note1'")
            when .delete?, .delete_and_replace?
              @witness.delete_note
              @connection.exec("DELETE FROM walk_notes WHERE name = 'note1'")
            when .edit?
              @connection.exec("UPDATE walk_notes SET text = 'outside' WHERE name = 'note1'")
            end
          end
          if walked.move.changes_id?
            # Position, name and text stay identical while the ID changes.
            submit_notes([Entry.new(0_u32, "note1", Kind::Update, "new", 102_i64)])
          end
          compare(walked, "between saves", RULE_MEMBER, walked.move.changes_id? ? RULE_TARGET : RULE_LEFT)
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
        @witness = Witness.new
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
        compare(walked, "after submitting notes", RULE_MEMBER, RULE_LEFT)
        @witness.submit("cover", [cover])
        @expected.submit("cover", [cover])
        @owner.cover_attributes = cover.attributes
        compare(walked, "at submission", RULE_MEMBER, RULE_LEFT)
      end

      private def add_row(table : String, entry : Entry, cover : Bool) : Nil
        @connection.exec("INSERT INTO #{table}(id, owner_id, name, text, origin) VALUES (?, ?, ?, 'old', 'here')", entry.fixture_id, @owner.id, entry.name)
        @expected.add_row(entry, cover)
      end

      private def submit_notes(entries : Array(Entry)) : Nil
        @witness.submit("notes", entries)
        @expected.submit("notes", entries)
        @owner.notes_attributes = entries.map(&.attributes)
      end

      private def rolled_back(walked : Case, & : ->) : Nil
        @witness.begin_transaction
        @expected.begin_transaction
        Owner.transaction(requires_new: true) do
          yield
          raise Grant::Transaction::Rollback.new
        end
        @witness.roll_back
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
        row_rule = RULE_TARGET if number >= 2 && walked.move.changes_id?
        compare(walked, "after save #{number}", row_rule, RULE_LEFT, names)
        errors = @owner.errors.map { |error| {error.field.to_s, error.message.to_s} }
        differ(walked, RULE_REPORTED, "errors after save #{number}", errors, @expected.errors) if errors != @expected.errors
      end

      private def compare(walked : Case, moment : String, rule_for_rows : String, rule_for_left : String, refused : Set(String)? = nil) : Nil
        pending = {} of String => Array(Fields)
        {"walk_notes" => @expected.notes, "walk_covers" => @expected.covers}.each do |table, expected|
          rows = @connection.query_all("SELECT id, owner_id, name, text, origin FROM #{table} ORDER BY id", as: {Int64, Int64, String, String, String})
          differ(walked, rule_for_rows, "#{table} #{moment}", rows, expected) if rows != expected
          association = table == "walk_notes" ? "notes" : "cover"
          @witness.observe(association, rows, refused) if refused
          wanted = @witness.pending(association)
          pending[association] = wanted.map(&.last) unless wanted.empty?
          check_pending(walked, moment, rule_for_left, association, wanted)
        end
        public_form = @owner.nested_attributes_data
        differ(walked, rule_for_left, "public form #{moment}", public_form, pending) if public_form != pending
        @witness.release if refused && pending.empty?
        check_retained(walked, moment, rule_for_left)
      end

      private def check_pending(walked : Case, moment : String, rule : String, association : String, wanted : Array(Payload)) : Nil
        predicted = @expected.pending(association).map { |entry| {entry.position, entry.attributes} }
        differ(walked, rule, "predicted #{association} #{moment}", predicted, wanted) if predicted != wanted
        entries = @owner.@_nested_attributes_data.try(&.[association]?)
        actual = [] of Payload
        entries.try &.each do |entry|
          actual << {entry.position, entry.attributes} unless entry.stored?
        end
        differ(walked, rule, "#{association} left #{moment}", actual, wanted) if actual != wanted
        reader = association == "notes" ? @owner.notes_nested_attributes : @owner.cover_nested_attributes
        fields = wanted.map(&.last) unless wanted.empty?
        differ(walked, rule, "#{association} reader #{moment}", reader, fields) if reader != fields
      end

      private def check_retained(walked : Case, moment : String, rule : String) : Nil
        retained = @owner.@_nested_attributes_data || {} of String => Array(Progress)
        inputs = @witness.inputs
        differ(walked, rule, "held associations #{moment}", retained.keys, inputs.keys) if retained.keys.sort! != inputs.keys.sort!
        inputs.each do |name, entries|
          actual = (retained[name]? || [] of Progress).map { |entry| {entry.position, entry.attributes} }
          wanted = entries.map { |entry| {entry.position, entry.attributes} }
          differ(walked, rule, "held #{name} #{moment}", actual, wanted) if actual != wanted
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
          error = expect_raises(ArgumentError, "save number must be 1 through 4") { NestedSubmissionWalk::Walk.save_number(number) }
          error.message.should eq("save number must be 1 through 4")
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
          error = expect_raises(OverflowError, "Arithmetic overflow") { Grant::NestedAttributes::Entry.new(fields, outside.to_u32) }
          error.message.should eq("Arithmetic overflow")
        end
      end

      it "names the operation, rule and case for a missing expected row" do
        walked = NestedSubmissionWalk::Case.new(false, NestedSubmissionWalk::Kind::Update, NestedSubmissionWalk::Kind::Create,
          NestedSubmissionWalk::Kind::Create, 0_u8, 0_u8, NestedSubmissionWalk::Move::None, NestedSubmissionWalk::Ending::BothStay)
        expected = NestedSubmissionWalk::Expected.new
        {NestedSubmissionWalk::Kind::Update, NestedSubmissionWalk::Kind::Destroy}.each do |kind|
          entry = NestedSubmissionWalk::Entry.new(0_u32, "note1", kind, "new")
          error = expect_raises(ArgumentError, "#{NestedSubmissionWalk::RULE_MEMBER}: missing note1 for #{kind} (#{walked})") do
            expected.row_index(expected.notes, entry, walked)
          end
          error.message.should eq("#{NestedSubmissionWalk::RULE_MEMBER}: missing note1 for #{kind} (#{walked})")
        end
      end

      it "are stored once, whatever is refused or rolled back", tags: "walk700" do
        walk = NestedSubmissionWalk::Walk.run

        walk.failures.should be_empty
        {walk.cases, walk.saves}.should eq({35_200_u32, 140_800_u32})
      end
    end
  end
{% end %}
