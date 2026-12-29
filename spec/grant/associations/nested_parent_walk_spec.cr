require "../../spec_helper"

# Issue #649: a `belongs_to` parent given as nested attributes is stored once.
#
# Every combination of the options runs on an in-memory SQLite database. From
# each way to start, the walk tries every submission and a save, and goes on
# from each state it has not seen, until there is no new one. `Expected` says
# what must be there; it knows the rules and nothing of Grant.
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
  # attributes are declared.
  record Options, required : Bool, autosave_off : Bool, update_only : Bool, allow_destroy : Bool do
    def to_s(io : IO) : Nil
      io << (required ? "required" : "optional")
      io << ", autosave: false" if autosave_off
      io << ", update_only" if update_only
      io << ", allow_destroy" if allow_destroy
    end
  end

  # Two models for each combination: Book3 and, with `enable_nested_saves`,
  # Book3WithNestedSaves.
  {% for bits in 0...16 %}
    {% required = (bits & 1) > 0 %}
    {% autosave_off = (bits & 2) > 0 %}
    {% update_only = (bits & 4) > 0 %}
    {% allow_destroy = (bits & 8) > 0 %}
    {% for suffix in ["", "WithNestedSaves"] %}
      class Book{{bits}}{{suffix.id}} < Grant::Base
        connection "nested_parent_walk"
        table walk_books
        column id : Int64, primary: true

        belongs_to :publisher, class_name: Publisher, foreign_key: publisher_id : Int64?{% unless required %}, optional: true{% end %}{% if autosave_off %}, autosave: false{% end %}
        accepts_nested_attributes_for publisher : Publisher, update_only: {{update_only}}, allow_destroy: {{allow_destroy}}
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

  enum SubmittedId : UInt8
    None
    Blank
    OfThisParent
    OfAnotherParent
  end

  record Start, record : StartRecord, parent : StartParent do
    def to_s(io : IO) : Nil
      io << record.to_s.downcase << " record, parent " << parent.to_s.downcase
    end
  end

  # One allowed move: attributes are assigned.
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

  # The other allowed move: the record is saved.
  record Save do
    def to_s(io : IO) : Nil
      io << "save"
    end
  end

  alias Move = Submission | Save

  MOVES = begin
    list = [Save.new] of Move
    SubmittedId.each do |id|
      {false, true}.each { |destroy| {true, false}.each { |valid| list << Submission.new(id, destroy, valid) } }
    end
    list
  end

  ANOTHER_ID = 1_i64
  STORED_ID  = 2_i64

  RULE_ONE_ROW   = "one submitted new parent is one row, however often the record is saved"
  RULE_LAST      = "the record points at the parent that was submitted last"
  RULE_REFUSED   = "a refused save leaves both tables as they were, and its error stands on the record once"
  RULE_DESTROYED = "a destroyed parent is gone and leaves no error"
  RULE_MISSING   = "attributes for a parent that is not there store no parent, and with nested saves the record names them"
  RULE_FOREIGN   = "an id that is not the parent's raises Grant::RecordNotFound and changes nothing"
  RULE_WAITS     = "submitted attributes store nothing before the save"
  RULE_LEFT      = "with autosave: false, a parent that took no submitted attributes is left alone"
  RULE_SAME      = "save answers the same with and without enable_nested_saves"

  # What decides about every later move, see `Expected#state`.
  alias State = {Bool, Bool, Bool, String?, String?, Bool, Bool, Bool, {String, String}?, Bool}

  # What must be there, told from the rules alone.
  class Expected
    # A row of the parents' table.
    class Row
      property name : String

      def initialize(@name : String)
      end
    end

    # The parent that the record holds in memory. Without a row it is new.
    class Parent
      property name : String
      property row : Row?
      property? leaves : Bool = false
      # It took submitted attributes, or was built from them.
      property? submitted : Bool

      def initialize(@name : String, @row : Row? = nil, @submitted : Bool = false)
      end
    end

    BLANK_NAME = {"publisher.name", "can't be blank"}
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
    # The record still holds the parent that a save destroyed, and its id.
    @holds_a_destroyed_parent : Bool = false
    @parent : Parent? = nil
    @to_report : {String, String}? = nil

    def initialize(@options : Options, @nested_saves : Bool, start : Start)
      @stored = start.record.stored?
      case start.parent
      in .none?
        nil
      in .stored?
        row = Row.new("Stored")
        @rows << row
        @parent = Parent.new("Stored", row)
        @linked = row if stored?
      in .built?
        @parent = Parent.new("Built")
      end
    end

    # Says whether the attributes are taken; false means that they raise.
    def submit(submission : Submission) : Bool
      @to_report = nil
      if @options.update_only && submission.id.none? && !@nested_saves
        @skipped = true
        return true
      end
      destroys = submission.destroy && @options.allow_destroy
      parent = @parent
      if parent && (@options.update_only || (submission.id.of_this_parent? && parent.row))
        change(parent, submission.name, destroys)
        return true
      end
      return false if submission.id.of_this_parent? || submission.id.of_another_parent?

      if destroys
        @to_report = NOT_ITS if @options.update_only || submission.id.blank?
      elsif @options.update_only && stored?
        @to_report = NOT_THERE
      else
        @parent = Parent.new(submission.name, submitted: true)
        @holds_a_destroyed_parent = false
      end
      true
    end

    private def change(parent : Parent, name : String, destroys : Bool) : Nil
      parent.submitted = true
      if destroys && parent.row.nil?
        @parent = nil
      elsif destroys
        parent.leaves = true
      else
        parent.leaves = false
        parent.name = name
      end
    end

    # Says what the save answers.
    def save : Bool
      @errors.clear
      @rule = RULE_REFUSED
      parent = @parent
      @errors << BLANK_NAME if parent && !parent.leaves? && parent.name.empty?
      left_alone = parent && @options.autosave_off && !parent.submitted?
      @errors << NO_PARENT if @options.required && (parent.nil? || (left_alone && parent.row.nil?))
      return false unless @errors.empty?

      @rule = left_alone ? RULE_LEFT : RULE_ONE_ROW
      store(parent) if parent && !left_alone
      @linked = @parent.try(&.row)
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
        @parent = nil
        @holds_a_destroyed_parent = true
      elsif row
        row.name = parent.name
      else
        row = Row.new(parent.name)
        @rows << row
        parent.row = row
      end
    end

    # The parents' names in the order of their rows, each with whether the
    # record points at it.
    def table : Array({String, Bool})
      rows.map { |row| {row.name, row.same?(linked)} }
    end

    # What decides about every later move.
    def state : State
      parent = @parent
      row = parent.try(&.row)
      {stored?, parent.nil?, @holds_a_destroyed_parent, parent.try(&.name), row.try(&.name), parent.try(&.leaves?) || false,
       @options.autosave_off && parent.try(&.submitted?) == true,
       !row.nil? && row.same?(linked), @to_report, skipped?}
    end
  end

  # Finds every state and checks every move from it, for both models of one
  # combination at a time.
  class Walk
    MOST_LINES_PER_RULE = 5

    getter states : UInt16 = 0_u16
    getter cases : UInt32 = 0_u32
    getter skipped : UInt32 = 0_u32
    getter failures : Array(String) = [] of String

    def initialize(@connection : DB::Connection)
      @failed = Hash(String, UInt32).new(0_u32)
      @connection.exec "CREATE TABLE walk_publishers(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)"
      @connection.exec "CREATE TABLE walk_books(id INTEGER PRIMARY KEY AUTOINCREMENT, publisher_id INTEGER)"
    end

    def self.run : Walk
      Grant::ConnectionRegistry.establish_connection(database: DATABASE, adapter: Grant::Adapter::Sqlite,
        url: "sqlite3::memory:", pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
      Publisher.adapter.with_connection do |connection|
        walk = new(connection)
        {% for bits in 0...16 %}
          walk.check(Options.new(required: {{(bits & 1) > 0}}, autosave_off: {{(bits & 2) > 0}}, update_only: {{(bits & 4) > 0}}, allow_destroy: {{(bits & 8) > 0}}),
            Book{{bits}}, Book{{bits}}WithNestedSaves)
        {% end %}
        walk
      end
    ensure
      Grant::ConnectionRegistry.remove_connection(DATABASE, :primary)
    end

    def check(options : Options, plain : P.class, with_nested_saves : N.class) : Nil forall P, N
      paths = Deque({Start, Array(Move)}).new
      seen = Set({State, State}).new
      StartRecord.each do |record|
        StartParent.each do |parent|
          start = Start.new(record, parent)
          seen << {Expected.new(options, false, start).state, Expected.new(options, true, start).state}
          paths << {start, [] of Move}
        end
      end

      while found = paths.shift?
        start, path = found
        MOVES.each do |move|
          plain_trial = Trial(P).new(@connection, options, false, start)
          plain_answer = plain_trial.go(path, move)
          nested_trial = Trial(N).new(@connection, options, true, start)
          nested_answer = nested_trial.go(path, move)
          if plain_trial.no_such_id? || nested_trial.no_such_id?
            @skipped += 1
            next
          end

          @cases += 2
          story = "#{options}, #{start}: #{(path + [move]).join(", ")}"
          note(plain_trial.wrong, "without nested saves, #{story}")
          note(nested_trial.wrong, "with nested saves, #{story}")
          unless plain_answer == nested_answer || plain_trial.expected.skipped?
            note([{RULE_SAME, "#{plain_answer} without, #{nested_answer} with"}], story)
          end
          paths << {start, path + [move]} if seen.add?({plain_trial.expected.state, nested_trial.expected.state})
        end
      end
      @states += seen.size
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
    # The last move names the id of a parent that the record does not have.
    getter? no_such_id : Bool = false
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

    # Makes the moves of *path*, which were checked when they were last, and
    # checks *move*. Gives the answer of a save.
    def go(path : Array(Move), move : Move) : Bool?
      path.each { |earlier| make(earlier) }
      wrong.clear
      make(move)
    end

    private def make(move : Move) : Bool?
      if move.is_a?(Submission)
        submit(move)
        nil
      else
        save
      end
    end

    private def submit(submission : Submission) : Nil
      this_parent = @book.publisher.try(&.id)
      if submission.id.of_this_parent? && this_parent.nil?
        @no_such_id = true
        return
      end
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
      differ(taken ? RULE_WAITS : RULE_FOREIGN, "the parents", table, expected.table) if table != expected.table
    end

    private def save : Bool
      expected_answer = expected.save
      rule = expected.rule
      begin
        answer = @book.save
      rescue error
        differ(rule, "save", "raises #{error.message}", expected_answer)
        return false
      end
      differ(rule, "save", answer, expected_answer) if answer != expected_answer
      if table.map(&.first) != expected.table.map(&.first)
        differ(rule, "the parents", table, expected.table)
      elsif table != expected.table
        differ(rule == RULE_ONE_ROW ? RULE_LAST : rule, "the parents", table, expected.table)
      end
      errors = @book.errors.map { |error| {error.field.to_s, error.message.to_s} }
      differ(rule, "the errors", errors, expected.errors) if errors != expected.errors
      stored = @connection.scalar("SELECT count(*) FROM walk_books").as(Int64) == 1
      differ(rule, "the record is stored", stored, expected.stored?) if stored != expected.stored?
      if answer && !@book.publisher_id.nil? != !expected.linked.nil?
        differ(RULE_LAST, "publisher_id in memory", @book.publisher_id, expected.linked.try(&.name))
      end
      answer
    end

    # The parents' names in the order of their rows, each with whether the
    # stored record points at it.
    private def table : Array({String, Bool})
      linked = @connection.query_all("SELECT publisher_id FROM walk_books", as: Int64?).first?
      @connection.query_all("SELECT id, name FROM walk_publishers ORDER BY id", as: {Int64, String}).map do |id, name|
        {name, id == linked}
      end
    end

    private def differ(rule : String, what : String, actual, expected) : Nil
      wrong << {rule, "#{what}: #{actual}, not #{expected}"}
    end
  end
end

describe Grant::NestedAttributes do
  describe "a belongs_to parent, in every state" do
    it "keeps every rule after every move" do
      walk = NestedParentWalk::Walk.run

      walk.failures.should be_empty
      {walk.states, walk.cases, walk.skipped}.should eq({2719, 83_846, 4300})
    end
  end
end
