require "../../spec_helper"

# Issue #649: a `belongs_to` parent given as nested attributes is stored once.
#
# Every combination of the options runs on an in-memory SQLite database. From
# each way to start, the walk tries a submission, an empty list, a parent given,
# taken away, marked, or read again, a new foreign key, `reload`, a copy and a save. It
# goes on from each state it has not seen, until there is no new one. `Expected`
# says what must be there; it knows the rules and nothing of Grant.
module NestedParentWalk
  # Each combination has a number: 1 is required, 2 autosave: false, 4 beside
  # it validate: true, 8 update_only and 16 allow_destroy, added up.
  COMBINATIONS = {0, 1, 2, 3, 6, 7, 8, 9, 10, 11, 14, 15, 16, 17, 18, 19, 22, 23, 24, 25, 26, 27, 30, 31}
end

{% if (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}
  module NestedParentWalk
    DATABASE = "nested_parent_walk"

    # What every record of the walk may belong to.
    class Publisher < Grant::Base
      connection "nested_parent_walk"
      table walk_publishers
      column id : Int64, primary: true
      column name : String?
      validates_presence_of :name
    end

    # Facts that do not change in a walk: how the association and its nested
    # attributes are declared. `validates` stands for `validate: true` beside
    # `autosave: false`.
    record Options, required : Bool, autosave_off : Bool, validates : Bool, update_only : Bool, allow_destroy : Bool do
      def to_s(io : IO) : Nil
        io << (required ? "required" : "optional")
        io << ", autosave: false" if autosave_off
        io << ", validate: true" if validates
        io << ", update_only" if update_only
        io << ", allow_destroy" if allow_destroy
      end
    end

    # Two models for each combination: Book3 and, with `enable_nested_saves`,
    # Book3WithNestedSaves.
    {% for bits in NestedParentWalk::COMBINATIONS %}
      {% for suffix in ["", "WithNestedSaves"] %}
        class Book{{ bits }}{{ suffix.id }} < Grant::Base
          connection "nested_parent_walk"
          table walk_books
          column id : Int64, primary: true

          belongs_to :publisher, class_name: Publisher, foreign_key: publisher_id : Int64?{% if (bits & 1) == 0 %}, optional: true{% end %}{% if (bits & 2) > 0 %}, autosave: false{% end %}{% if (bits & 4) > 0 %}, validate: true{% end %}
          accepts_nested_attributes_for publisher : Publisher, update_only: {{ (bits & 8) > 0 }}, allow_destroy: {{ (bits & 16) > 0 }}
          {% if suffix != "" %}
            enable_nested_saves
          {% end %}
        end
      {% end %}
    {% end %}

    enum StartRecord : UInt8
      New
      Stored
    end

    enum StartParent : UInt8
      None
      Stored
      Built
    end

    record Start, record : StartRecord, parent : StartParent do
      def to_s(io : IO) : Nil
        io << record.to_s.downcase << " record, parent " << parent.to_s.downcase
      end
    end

    enum SubmittedId : UInt8
      None
      Blank
      OfThisParent
      OfAnotherParent
    end

    # A move: attributes are assigned.
    record Submission, id : SubmittedId, destroy : Bool, valid : Bool do
      def name : String
        valid ? "New" : ""
      end

      def attributes(this_parent : Int64?) : Hash(String, Grant::Columns::Type)
        list = {"name" => name.as(Grant::Columns::Type)}
        list["_destroy"] = true if destroy
        case id
        in .none?              then nil
        in .blank?             then list["id"] = ""
        in .of_this_parent?    then list["id"] = this_parent
        in .of_another_parent? then list["id"] = ANOTHER_ID
        end
        list
      end

      def to_s(io : IO) : Nil
        io << "submit(id " << id.to_s.underscore << ", " << (valid ? "valid" : "invalid") << (destroy ? ", _destroy)" : ")")
      end
    end

    # A move: `publisher=` with a record. All but the new ones are rows of their
    # own, as stored or changed in memory only.
    enum GivenParent : UInt8
      Unchanged
      Changed
      Invalid
      Marked
      New
      NewInvalid

      def row? : Bool
        !new? && !new_invalid?
      end

      # The name in memory.
      def parent_name : String
        case self
        in .unchanged?, .marked?    then "Given"
        in .changed?                then "Changed"
        in .new?                    then "Built"
        in .invalid?, .new_invalid? then ""
        end
      end
    end

    # The moves without a choice.
    enum Step : UInt8
      EmptyList
      Save
      # `publisher = nil`
      TakeAway
      # `publisher_id` gets the id of another row
      ReplaceKey
      Reload
      # `reload`, then `publisher=` with the parent held before
      ReloadAndGiveBack
      # `reload_publisher`: the record holds the parent of its key, or none
      ReloadParent
      # `reset_publisher`: the record holds nothing until its parent is read
      ResetParent
      # `mark_for_destruction` on the stored parent in memory
      MarkParent
      # `dup` and `clone`: the record itself stays as it was
      Dup
      Clone
    end

    alias Move = Submission | GivenParent | Step

    MOVES = begin
      list = [] of Move
      Step.each { |step| list << step }
      GivenParent.each { |given| list << given }
      SubmittedId.each do |id|
        {false, true}.each { |destroy| {true, false}.each { |valid| list << Submission.new(id, destroy, valid) } }
      end
      list
    end

    ANOTHER_ID = 1_i64
    STORED_ID  = 2_i64

    RULE_EMPTY = "only an unsaved submission still held by the record refuses an empty list"
    RULE_ONE_ROW   = "one submitted new parent is one row, however often the record is saved"
    RULE_LAST      = "the record points at the parent that was given last"
    RULE_HOLDS     = "the record in memory holds the parent that was given last, as it was given"
    RULE_REFUSED   = "a refused save leaves both tables as they were, and its error stands on the record once"
    RULE_DESTROYED = "a destroyed parent is gone and leaves no error"
    RULE_MISSING   = "attributes for a parent that is not there store no parent, and with nested saves the record names them"
    RULE_REPORTED  = "a missing parent is reported until the parent is replaced or the record is reloaded"
    RULE_FOREIGN   = "an id that is not the parent's raises Grant::RecordNotFound and changes nothing"
    RULE_WAITS     = "only a save stores anything"
    RULE_LEFT      = "with autosave: false, a parent that took no submitted attributes is treated as if there were no nested attributes"
    RULE_BEFORE    = "a dropped submission leaves the link of before it"
    RULE_COPY      = "a copy has the link of before the submission and no submitted attributes"
    RULE_SAME      = "save answers the same with and without enable_nested_saves"

    # What a parent in memory decides about every later move.
    record ParentState, valid : Bool, stored : Bool, changed : Bool, leaves : Bool, submitted : Bool

    # What decides about every later move, see `Expected#state`.
    record State, stored : Bool, in_memory : Bool, parent : ParentState?, holds_a_destroyed_parent : Bool,
      has_a_key : Bool, linked : Bool, key_is_stored : Bool, key_is_the_parents : Bool, to_report : {String, String}?,
      skipped : Bool, waits : Bool, has_a_link_before : Bool, link_before_is_stored : Bool

    # What must be there, told from the rules alone.
    class Expected
      # A row of the parents' table.
      class Row
        property name : String

        def initialize(@name : String)
        end
      end

      # A parent in memory. Without a row it is new.
      class Parent
        property name : String
        property row : Row?
        # It is marked for destruction.
        property? leaves : Bool
        # It took submitted attributes, or was built from them, after the record
        # was last read from the database.
        property? submitted : Bool

        def initialize(@name : String, @row : Row? = nil, *, @leaves : Bool = false, @submitted : Bool = false)
        end

        def state : ParentState
          ParentState.new(valid: !name.empty?, stored: !row.nil?, changed: row.try { |row| row.name != name } || false,
            leaves: leaves?, submitted: submitted?)
        end
      end

      BLANK_NAME = {"publisher.name", "can't be blank"}
      IS_INVALID = {"publisher", "is invalid"}
      NO_PARENT  = {"base", "publisher must exist"}
      NOT_THERE  = {"publisher", "Associated record not found for update_only nested attributes"}
      NOT_ITS    = {"publisher", "Nested record is not associated with this record"}

      getter rows : Array(Row) = [Row.new("Another")]
      # The parent row that the stored record points at.
      getter linked : Row? = nil
      getter? stored : Bool
      getter errors : Array({String, String}) = [] of {String, String}
      getter rule : String = RULE_ONE_ROW
      # True once attributes were skipped because `update_only` without nested
      # saves takes none without an id: from then on the twins hold other parents.
      getter? skipped : Bool = false
      # The row that the foreign key in memory names.
      @key : Row? = nil
      # The record holds `held` in memory; else it reads the parent of its key.
      getter? in_memory : Bool = false
      # The parent in memory.
      getter held : Parent? = nil
      # The record still holds the parent that a save destroyed, and its id.
      getter? holds_a_destroyed_parent : Bool = false
      @to_report : {String, String}? = nil
      # A submission left the record without a key, and `@before` is the row
      # that the key named until then.
      getter? waits : Bool = false
      @before : Row? = nil

      def initialize(@options : Options, @nested_saves : Bool, start : Start)
        @stored = start.record.stored?
        case start.parent
        in .none?
          nil
        in .stored?
          row = Row.new("Stored")
          @rows << row
          if stored?
            @linked = @key = row
          else
            hold(Parent.new("Stored", row))
          end
        in .built?
          hold(Parent.new("Built"))
        end
      end

      # The parent that the record answers with.
      private def parent : Parent?
        return @held if @in_memory
        row = @key
        Parent.new(row.name, row) if row
      end

      private def hold(parent : Parent?) : Nil
        @in_memory = true
        @held = parent
        @key = parent.try(&.row)
        @holds_a_destroyed_parent = false
        @to_report = nil
        @waits = false
      end

      # Holds what a submission left, a new parent or none, and remembers the
      # link of before the first one.
      private def hold_submitted(parent : Parent?) : Nil
        before = waits? ? @before : @key
        hold(parent)
        @before = before
        @waits = true
      end

      private def give_back_link : Nil
        @key = @before if waits?
        @waits = false
      end

      # The row that the key of a copy names.
      def copied_key : Row?
        waits? ? @before : @key
      end

      private def add_row : Row
        row = Row.new("Given")
        @rows << row
        row
      end

      # False when there is nothing that *move* could name.
      def allows?(move : Move) : Bool
        if move.is_a?(Submission)
          return true unless move.id.of_this_parent?
          @holds_a_destroyed_parent || !parent.try(&.row).nil?
        elsif move.is_a?(Step)
          case move
          in .empty_list?, .save?, .take_away?, .replace_key?, .reload_parent?, .reset_parent?, .dup?, .clone? then true
          in .reload?                                                            then stored?
          in .reload_and_give_back?                                              then stored? && !parent.nil?
          in .mark_parent?                                                       then !held.try(&.row).nil?
          end
        else
          true
        end
      end

      def give(given : GivenParent) : Nil
        hold(Parent.new(given.parent_name, given.row? ? add_row : nil, leaves: given.marked?))
      end

      def take_away : Nil
        hold(nil)
      end

      def replace_key : Nil
        @key = add_row
        @to_report = nil
        @waits = false
      end

      def reload : Nil
        @in_memory = false
        @held = nil
        @holds_a_destroyed_parent = false
        @key = linked
        @to_report = nil
        @waits = false
      end

      def reload_and_give_back : Nil
        held = parent
        reload
        held.submitted = false if held
        hold(held)
      end

      def reload_parent : Nil
        give_back_link
        @held = @key.try { |row| Parent.new(row.name, row) }
        @in_memory = true
        @holds_a_destroyed_parent = false
      end

      def reset_parent : Nil
        give_back_link
        @held = nil
        @in_memory = false
        @holds_a_destroyed_parent = false
      end

      def mark_parent : Nil
        held.try(&.leaves = true)
      end

      # Says whether the attributes are taken; false means that they raise.
      def submit(submission : Submission) : Bool
        @to_report = nil
        if @options.update_only && submission.id.none? && !@nested_saves
          @skipped = true
          return true
        end
        # The record forgets a destroyed parent now, and its id names nothing.
        names_the_parent = submission.id.of_this_parent? && !@holds_a_destroyed_parent
        @in_memory = false if @holds_a_destroyed_parent
        @holds_a_destroyed_parent = false
        destroys = submission.destroy && @options.allow_destroy
        parent = self.parent
        if parent && (@options.update_only || (names_the_parent && parent.row))
          change(parent, submission.name, destroys)
          return true
        end
        return false if submission.id.of_this_parent? || submission.id.of_another_parent?

        if destroys
          @to_report = NOT_ITS if @options.update_only || submission.id.blank?
        elsif @options.update_only && stored?
          @to_report = NOT_THERE
        else
          hold_submitted(Parent.new(submission.name, submitted: true))
        end
        true
      end

      private def change(parent : Parent, name : String, destroys : Bool) : Nil
        return hold_submitted(nil) if destroys && parent.row.nil?

        waited = waits?
        hold(parent)
        @waits = waited
        parent.submitted = true
        parent.leaves = destroys
        parent.name = name unless destroys
      end

      # Only the submitted moves can give this parent unsaved work. Compare
      # their values to the expected row independently of Grant's dirty flags.
      def accepts_empty_list? : Bool
        if current = @held
          if current.submitted?
            row = current.row
            return false if current.leaves? || !row || row.name != current.name
          end
        end
        @to_report = nil
        true
      end

      # Says what the save answers.
      def save : Bool
        @errors.clear
        parent = @held
        left_alone = parent && @options.autosave_off && !parent.submitted?
        @rule = left_alone ? RULE_LEFT : RULE_REFUSED
        @errors << NO_PARENT if @options.required && @key.nil? && (parent.nil? || left_alone)
        if parent && parent.name.empty?
          if left_alone
            @errors << IS_INVALID if @options.validates
          elsif !parent.leaves?
            @errors << BLANK_NAME
          end
        end
        return false unless @errors.empty?

        @rule = RULE_ONE_ROW unless left_alone
        store(parent) if parent && !left_alone
        @waits = false
        @linked = @key
        @stored = true
        if message = @to_report
          @rule = RULE_MISSING
          @errors << message if @nested_saves
        end
        true
      end

      private def store(parent : Parent) : Nil
        row = parent.row
        if row && parent.leaves?
          @rule = RULE_DESTROYED
          @rows.delete(row)
          @held = nil
          @key = nil
          @holds_a_destroyed_parent = true
        elsif row
          return if row.name == parent.name
          row.name = parent.name
          @key = row
        else
          row = Row.new(parent.name)
          @rows << row
          parent.row = row
          @key = row
        end
      end

      # The parents' names in the order of their rows, each with whether the
      # record points at it.
      def table : Array({String, Bool})
        rows.map { |row| {row.name, row.same?(linked)} }
      end

      # What decides about every later move.
      def state : State
        State.new(stored: stored?, in_memory: @in_memory, parent: @held.try(&.state),
          holds_a_destroyed_parent: @holds_a_destroyed_parent, has_a_key: !@key.nil?, linked: !linked.nil?,
          key_is_stored: @key.same?(linked), key_is_the_parents: @key.same?(@held.try(&.row)), to_report: @to_report,
          skipped: skipped?, waits: waits?, has_a_link_before: waits? && !@before.nil?,
          link_before_is_stored: waits? && @before.same?(linked))
      end
    end

    # Finds every state and checks every move from it, for both models of one
    # combination.
    class Walk
      MOST_LINES_PER_RULE = 5_u8

      # The twins go together, so that their answers can be compared. Once one of
      # them skipped attributes, they hold other parents and each goes alone.
      enum Going : UInt8
        Together
        WithoutNestedSaves
        WithNestedSaves
      end

      # `holds` says that every rule holds after the move.
      record Outcome, answer : Bool?, state : State, holds : Bool

      # Below 16,000 for the 24 combinations.
      getter states : UInt16 = 0_u16
      # Two for each of the 33 moves from a state at most, up to 1,056,000.
      getter cases : UInt32 = 0_u32
      # A state rules out seven moves at most (four submissions, the mark and
      # both reloads), for two models: up to 224,000.
      getter skipped : UInt32 = 0_u32
      getter failures : Array(String) = [] of String

      def initialize(@connection : DB::Connection)
        # One case can break a rule in several places, so more than `cases`.
        @failed = Hash(String, UInt32).new(0_u32)
        @connection.exec "CREATE TABLE walk_publishers(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)"
        @connection.exec "CREATE TABLE walk_books(id INTEGER PRIMARY KEY AUTOINCREMENT, publisher_id INTEGER)"
      end

      def self.run : Walk
        Grant::ConnectionRegistry.establish_connection(database: DATABASE, adapter: Grant::Adapter::Sqlite,
          url: "sqlite3::memory:", pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
        Publisher.adapter.with_connection do |connection|
          walk = new(connection)
          {% for bits in NestedParentWalk::COMBINATIONS %}
            walk.check(Options.new(required: {{ (bits & 1) > 0 }}, autosave_off: {{ (bits & 2) > 0 }}, validates: {{ (bits & 4) > 0 }},
              update_only: {{ (bits & 8) > 0 }}, allow_destroy: {{ (bits & 16) > 0 }}), Book{{ bits }}, Book{{ bits }}WithNestedSaves)
          {% end %}
          walk
        end
      ensure
        Grant::ConnectionRegistry.remove_connection(DATABASE, :primary)
      end

      def check(options : Options, without : P.class, with_nested_saves : N.class) : Nil forall P, N
        paths = Deque({Going, Start, Array(Move)}).new
        seen = Set({Going, State?, State?}).new
        StartRecord.each do |record|
          StartParent.each do |parent|
            start = Start.new(record, parent)
            seen << {Going::Together, Expected.new(options, false, start).state, Expected.new(options, true, start).state}
            paths << {Going::Together, start, [] of Move}
          end
        end

        while found = paths.shift?
          going, start, path = found
          MOVES.each do |move|
            plain = go(without, options, false, start, path, move) unless going.with_nested_saves?
            nested = go(with_nested_saves, options, true, start, path, move) unless going.without_nested_saves?
            next unless plain || nested

            nexts = [{going, plain.try(&.state), nested.try(&.state)}]
            if plain && nested
              if plain.state.skipped
                nexts = [{Going::WithoutNestedSaves, plain.state, nil}, {Going::WithNestedSaves, nil, nested.state}]
              elsif plain.answer != nested.answer
                note([{RULE_SAME, "#{plain.answer} without, #{nested.answer} with"}], "#{options}, #{start}: #{(path + [move]).join(", ")}")
              end
            end

            # Nothing is known of a record that broke a rule.
            next unless (plain.nil? || plain.holds) && (nested.nil? || nested.holds)
            nexts.each { |found_now| paths << {found_now[0], start, path + [move]} if seen.add?(found_now) }
          end
        end
        @states += seen.size
      end

      # Makes *move* after *path* on a new record of *model*, or answers nil when
      # the move says nothing there.
      private def go(model : T.class, options : Options, nested_saves : Bool, start : Start, path : Array(Move), move : Move) : Outcome? forall T
        trial = Trial(T).new(@connection, options, nested_saves, start)
        path.each { |earlier| trial.make(earlier) }
        unless trial.expected.allows?(move)
          @skipped += 1
          return
        end

        # The moves of *path* were checked when they were last.
        trial.wrong.clear
        answer = trial.make(move)
        @cases += 1
        note(trial.wrong, "#{nested_saves ? "with" : "without"} nested saves, #{options}, #{start}: #{(path + [move]).join(", ")}") unless trial.wrong.empty?
        Outcome.new(answer, trial.expected.state, trial.wrong.empty?)
      end

      private def note(list : Array({String, String}), story : String) : Nil
        list.each do |rule, difference|
          @failed[rule] += 1
          @failures << "#{rule}: #{story}: #{difference}" if @failed[rule] <= MOST_LINES_PER_RULE
        end
      end
    end

    # One record that goes a path of moves, beside what is expected of it.
    class Trial(T)
      getter expected : Expected
      getter wrong : Array({String, String}) = [] of {String, String}
      @book : T

      def initialize(@connection : DB::Connection, options : Options, nested_saves : Bool, start : Start)
        @expected = Expected.new(options, nested_saves, start)
        @connection.exec "DELETE FROM walk_books"
        @connection.exec "DELETE FROM walk_publishers"
        @connection.exec "INSERT INTO walk_publishers(id, name) VALUES (#{ANOTHER_ID}, 'Another')"
        @connection.exec "INSERT INTO walk_publishers(id, name) VALUES (#{STORED_ID}, 'Stored')" if start.parent.stored?
        if start.record.stored?
          @connection.exec "INSERT INTO walk_books(id, publisher_id) VALUES (1, #{start.parent.stored? ? STORED_ID : "NULL"})"
          @book = T.find!(1_i64)
        else
          @book = T.new
          @book.publisher = Publisher.find!(STORED_ID) if start.parent.stored?
        end
        @book.publisher = Publisher.new(name: "Built") if start.parent.built?
      end

      # Makes one move and notes what is wrong after it. Gives the answer of a
      # save.
      def make(move : Move) : Bool?
        answer = nil
        if move == Step::Save
          answer = save
        else
          change(move)
        end
        compare_held
        answer
      end

      private def change(move : Move) : Nil
        if move.is_a?(Submission)
          submit(move)
        elsif move.is_a?(GivenParent)
          expected.give(move)
          @book.publisher = publisher(move)
        elsif move.is_a?(Step)
          step(move)
        end
        differ(RULE_WAITS, "the parents", table.to_s, expected.table.to_s) if table != expected.table
      end

      # Two paths that lead to one `State` count as one, so the parent in memory
      # has to be what the state says.
      private def compare_held : Nil
        held = @book.association_loaded?("publisher") ? @book.get_loaded_association("publisher").as?(Publisher) : nil
        expected_parent = expected.held
        if expected_parent
          actual = held.try { |publisher| {publisher.name, publisher.new_record?, publisher.marked_for_destruction?, publisher.destroyed?} }
          wanted = {expected_parent.name, expected_parent.row.nil?, expected_parent.leaves?, false}
          differ(RULE_HOLDS, "name, new, marked and destroyed", actual.to_s, wanted.to_s) if actual != wanted
        elsif held && (expected.in_memory? || held.destroyed?) && !(expected.holds_a_destroyed_parent? && held.destroyed?)
          differ(RULE_HOLDS, "the parent in memory", "#{held.name}#{", destroyed" if held.destroyed?}", "none")
        end
      end

      private def publisher(given : GivenParent) : Publisher
        return Publisher.new(name: given.parent_name) unless given.row?

        publisher = Publisher.find!(add_row)
        publisher.name = given.parent_name unless given.parent_name == publisher.name
        publisher.mark_for_destruction if given.marked?
        publisher
      end

      # Stores one more publisher and gives its id.
      private def add_row : Int64
        @connection.exec("INSERT INTO walk_publishers(name) VALUES ('Given')").last_insert_id
      end

      private def step(step : Step) : Nil
        case step
        in .save?
          nil
        in .empty_list?
          accepted = expected.accepts_empty_list?
          begin
            @book.publisher_attributes = [] of Hash(String, String)
            differ(RULE_EMPTY, "[]", "accepted", "refused") unless accepted
          rescue error : ArgumentError
            if accepted || !error.message.to_s.starts_with?("An empty list does not take back a submitted publisher.")
              differ(RULE_EMPTY, "[]", error.message.to_s, accepted ? "accepted" : "name the publisher")
            end
          end
        in .take_away?
          expected.take_away
          @book.publisher = nil
        in .replace_key?
          expected.replace_key
          @book.publisher_id = add_row
        in .reload?
          expected.reload
          @book.reload
        in .reload_and_give_back?
          expected.reload_and_give_back
          publisher = @book.publisher
          @book.reload
          @book.publisher = publisher
        in .reload_parent?
          expected.reload_parent
          @book.reload_publisher
        in .reset_parent?
          expected.reset_parent
          @book.reset_publisher
        in .mark_parent?
          expected.mark_parent
          @book.publisher.try(&.mark_for_destruction)
        in .dup?
          compare_copy(@book.dup)
        in .clone?
          compare_copy(@book.clone)
        end
        return unless step.reset_parent? || step.reload_parent?
        differ(RULE_BEFORE, "the link", key_name(@book).inspect, expected.copied_key.try(&.name).inspect) if key_name(@book) != expected.copied_key.try(&.name)
      end

      private def compare_copy(copy : T) : Nil
        wanted = expected.copied_key.try(&.name)
        differ(RULE_COPY, "the link", key_name(copy).inspect, wanted.inspect) if key_name(copy) != wanted
        differ(RULE_COPY, "the submission", copy.nested_attributes_data.to_s, "none") unless copy.nested_attributes_data.empty?
      end

      # The name of the row that the foreign key in memory names.
      private def key_name(book : T) : String?
        key = book.publisher_id
        @connection.query_one?("SELECT name FROM walk_publishers WHERE id = ?", key, as: String) if key
      end

      private def submit(submission : Submission) : Nil
        this_parent = @book.publisher.try(&.id)
        taken = expected.submit(submission)
        begin
          @book.publisher_attributes = submission.attributes(this_parent)
          differ(RULE_FOREIGN, "the attributes", "are taken", "raise") unless taken
        rescue error : Grant::RecordNotFound
          id = submission.id.of_this_parent? ? this_parent : ANOTHER_ID
          if taken || error.message != "Couldn't find Publisher with id=#{id} for #{T.name} with id=#{@book.id}"
            differ(RULE_FOREIGN, "the attributes", "raise #{error.message}", taken ? "are taken" : "raise and name the id")
          end
        end
      end

      private def save : Bool
        expected_answer = expected.save
        rule = expected.rule
        begin
          answer = @book.save
        rescue error
          differ(rule, "save", "raises #{error.message}", expected_answer.to_s)
          return false
        end
        differ(rule, "save", answer.to_s, expected_answer.to_s) if answer != expected_answer
        parents = table
        if parents.map(&.first) != expected.table.map(&.first)
          differ(rule, "the parents", parents.to_s, expected.table.to_s)
        elsif parents != expected.table
          differ(rule == RULE_ONE_ROW ? RULE_LAST : rule, "the parents", parents.to_s, expected.table.to_s)
        end
        errors = @book.errors.map { |error| {error.field.to_s, error.message.to_s} }
        if errors != expected.errors
          differ(names_a_missing_parent?(errors) == names_a_missing_parent?(expected.errors) ? rule : RULE_REPORTED, "the errors", errors.to_s, expected.errors.to_s)
        end
        stored = @connection.scalar("SELECT count(*) FROM walk_books").as(Int64) == 1
        differ(rule, "the record is stored", stored.to_s, expected.stored?.to_s) if stored != expected.stored?
        if answer && @book.publisher_id.nil? != expected.linked.nil?
          differ(RULE_LAST, "publisher_id in memory", @book.publisher_id.inspect, expected.linked.try(&.name).inspect)
        end
        answer
      end

      private def names_a_missing_parent?(errors : Array({String, String})) : Bool
        errors.includes?(Expected::NOT_THERE) || errors.includes?(Expected::NOT_ITS)
      end

      # The parents' names in the order of their rows, each with whether the
      # stored record points at it.
      private def table : Array({String, Bool})
        linked = @connection.query_all("SELECT publisher_id FROM walk_books", as: Int64?).first?
        @connection.query_all("SELECT id, name FROM walk_publishers ORDER BY id", as: {Int64, String}).map do |id, name|
          {name, id == linked}
        end
      end

      private def differ(rule : String, what : String, actual : String, expected : String) : Nil
        wrong << {rule, "#{what}: #{actual}, not #{expected}"}
      end
    end

    # A save can succeed before its transaction has a final outcome. Read
    # both tables at every boundary, including immediately after a savepoint.
    class History
      MESSAGE = "An empty list does not take back a submitted publisher. Assign book16_with_nested_saves.publisher, or call reload to read the record again."

      def initialize(@connection : DB::Connection)
        @connection.exec "CREATE TABLE walk_publishers(id INTEGER PRIMARY KEY, name TEXT)"
        @connection.exec "CREATE TABLE walk_books(id INTEGER PRIMARY KEY, publisher_id INTEGER)"
      end

      def check(form : Symbol, ending : Symbol, stored : Bool) : Nil
        @connection.exec "DELETE FROM walk_books"
        @connection.exec "DELETE FROM walk_publishers"
        @connection.exec "INSERT INTO walk_publishers VALUES (1, 'Original')"
        book = Book16WithNestedSaves.new
        book.publisher = Publisher.find!(1_i64)
        book.save.should be_true if stored
        original = [{1_i64, "Original"}]
        links = stored ? [1_i64] of Int64? : [] of Int64?
        case form
        when :create
          book.publisher_attributes = {name: "New"}
          saved = original + [{2_i64, "New"}]
          key = 2_i64
        when :edit
          book.publisher_attributes = {id: 1_i64, name: "Edited"}
          saved = [{1_i64, "Edited"}]
          key = 1_i64
        when :destroy
          book.publisher_attributes = {id: 1_i64, _destroy: true}
          saved = [] of {Int64, String}
          key = nil
        else
          raise ArgumentError.new("Unknown parent form")
        end
        held = book.publisher.should_not be_nil
        refuses_empty(book)
        rows(original, links)
        attempt = -> {
          book.save.should be_true
          rows(saved, [key] of Int64?)
          book.publisher_attributes = [] of Hash(String, String)
          rows(saved, [key] of Int64?)
          raise Grant::Transaction::Rollback.new if ending == :inner
        }
        Book16WithNestedSaves.transaction do
          if ending == :release || ending == :inner
            Book16WithNestedSaves.transaction(requires_new: true) { attempt.call }
            if ending == :inner
              rows(original, links)
              refuses_empty(book)
            else
              rows(saved, [key] of Int64?)
              book.publisher_attributes = [] of Hash(String, String)
            end
          else
            attempt.call
          end
          raise Grant::Transaction::Rollback.new if ending == :rollback || ending == :release
        end
        book.publisher.should be(held)
        if ending == :commit
          book.publisher_attributes = [] of Hash(String, String)
        else
          rows(original, links)
          refuses_empty(book)
        end
        book.save.should be_true
        rows(saved, [key] of Int64?)
      end

      private def refuses_empty(book : Book16WithNestedSaves) : Nil
        before = book.nested_attributes_data
        held = book.publisher
        key = book.publisher_id
        error = expect_raises(ArgumentError, "An empty list does not take back a submitted publisher.") do
          book.publisher_attributes = [] of Hash(String, String)
        end
        error.message.should eq(MESSAGE)
        book.nested_attributes_data.should eq(before)
        book.publisher.should be(held)
        book.publisher_id.should eq(key)
      end

      private def rows(publishers : Array({Int64, String}), links : Array(Int64?)) : Nil
        @connection.query_all("SELECT id, name FROM walk_publishers ORDER BY id", as: {Int64, String}).should eq(publishers)
        @connection.query_all("SELECT publisher_id FROM walk_books ORDER BY id", as: Int64?).should eq(links)
      end
    end
  end

  describe Grant::NestedAttributes do
    describe "a belongs_to parent, in every state" do
      {:create, :edit, :destroy}.each do |form|
        {:commit, :rollback, :release, :inner}.each do |ending|
          {false, true}.each do |stored|
            it "checks [] around #{form}, #{ending}, stored owner=#{stored}", tags: "history700" do
              database = NestedParentWalk::DATABASE
              Grant::ConnectionRegistry.establish_connection(database: database, adapter: Grant::Adapter::Sqlite,
                url: "sqlite3::memory:", pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
              NestedParentWalk::Publisher.adapter.with_connection do |connection|
                NestedParentWalk::History.new(connection).check(form, ending, stored)
              end
            ensure
              Grant::ConnectionRegistry.remove_connection(NestedParentWalk::DATABASE, :primary).should be_true
            end
          end
        end
      end

      it "keeps every rule after every move" do
        walk = NestedParentWalk::Walk.run

        walk.failures.should be_empty
        {walk.states, walk.cases, walk.skipped}.should eq({8454_u16, 393_936_u32, 31_368_u32})
      end
    end
  end
{% end %}
