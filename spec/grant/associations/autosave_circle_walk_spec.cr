require "../../spec_helper"

# Issue #698: records that hold each other in a circle are validated and saved,
# each once, and the save ends.
#
# The walk builds every circle of one, two and three records on an in-memory
# SQLite database: every kind of association with every option, from records that
# are new, stored, changed or invalid. It validates and saves the first of them.
# `Expected` says what must be there; it knows the rules and nothing of Grant.
module AutosaveCircleWalk
  DATABASE = "autosave_circle_walk"

  # How one record holds the next one. `HasMany`, `HasOne` and `Owner` share the
  # key `owner_id`, so that a circle of two can be an owner and its child;
  # `Friend` has the key `friend_id`.
  enum Kind : UInt8
    HasMany
    HasOne
    Owner
    Friend

    # The key is in the record that holds the other one.
    def belongs_to? : Bool
      owner? || friend?
    end
  end

  enum Autosave : UInt8
    Unset
    On
    Off
  end

  # One declaration of an association: `Node` declares each of them, and the walk
  # goes through the same list.
  record Edge, kind : Kind, autosave : Autosave, validate : Bool do
    # The name of the association, as `Node` declares it.
    def name : String
      "#{kind.to_s.underscore}_#{autosave.to_s.underscore}_#{validate ? "checked" : "unchecked"}"
    end
  end

  # A record of the walk. It counts how often it is validated and saved, and stops
  # a circle that does not end.
  class Node < Grant::Base
    connection "autosave_circle_walk"
    table autosave_circle_nodes
    column id : Int64, primary: true
    column name : String?
    column owner_id : Int64?
    column friend_id : Int64?
    validates_presence_of :name

    {% for autosave in ["unset", "on", "off"] %}
      {% for validate in ["checked", "unchecked"] %}
        {% suffix = "#{autosave.id}_#{validate.id}" %}
        {% options = "validate: #{validate == "checked"}" + (autosave == "unset" ? "" : ", autosave: #{autosave == "on"}") %}
        has_many has_many_{{suffix.id}} : Node, foreign_key: :owner_id, {{options.id}}
        has_one has_one_{{suffix.id}} : Node, foreign_key: :owner_id, {{options.id}}
        belongs_to owner_{{suffix.id}} : Node, foreign_key: owner_id : Int64?, optional: true, {{options.id}}
        belongs_to friend_{{suffix.id}} : Node, foreign_key: friend_id : Int64?, optional: true, {{options.id}}
      {% end %}
    {% end %}

    # Holds *other* through the association *name*. A `belongs_to` is assigned as
    # an app does it while one of the two is new. Two stored records count as
    # loaded, so that neither has a change; a missing key then means that *other*
    # was new when it was assigned.
    def hold(name : String, kind : Kind, other : Node) : Nil
      return set_loaded_association(name, [other] of Grant::Base) if kind.has_many?
      return set_loaded_association(name, other) unless kind.belongs_to?
      unless new_record? || other.new_record?
        _autosave_await_key(name, (kind.friend? ? friend_id : owner_id).nil?)
        return set_loaded_association(name, other)
      end
      {% begin %}
        case name
        {% for kind in %w(owner friend) %}
          {% for autosave in %w(unset on off) %}
            {% for validate in %w(checked unchecked) %}
              when "{{kind.id}}_{{autosave.id}}_{{validate.id}}" then self.{{kind.id}}_{{autosave.id}}_{{validate.id}} = other
            {% end %}
          {% end %}
        {% end %}
        else raise ArgumentError.new("no association #{name}")
        end
      {% end %}
    end

    # A circle that ends stays far below this.
    MOST_CALLS = 12_u8

    getter validations : UInt8 = 0_u8
    getter saves : UInt8 = 0_u8

    before_validation :count_validation
    before_save :count_save

    def forget_counts : Nil
      @validations = @saves = 0_u8
    end

    private def count_validation : Nil
      raise Endless.new("validated without end") if (@validations += 1) > MOST_CALLS
    end

    private def count_save : Nil
      raise Endless.new("saved without end") if (@saves += 1) > MOST_CALLS
    end
  end

  class Endless < Exception
  end

  enum State : UInt8
    New
    NewInvalid
    Stored
    # Stored, and its keys do not point at the records of the circle yet.
    Apart
    Changed
    ChangedInvalid

    def in_database? : Bool
      !new? && !new_invalid?
    end

    def unsaved? : Bool
      !stored? && !apart?
    end

    def valid? : Bool
      !new_invalid? && !changed_invalid?
    end
  end

  enum Move : UInt8
    Validate
    Save
  end

  RULE_ENDS     = "a validation or a save of records in a circle ends"
  RULE_ONCE     = "valid? asks each record once"
  RULE_REFUSES  = "the answer is no when a record that is validated or saved with the first one is invalid, and else yes"
  RULE_ERRORS   = "the first record names each invalid record once"
  RULE_NO_WRITE = "a validation and a refused save write nothing"
  RULE_STORED   = "a save stores each record that it reaches once, and leaves the others alone"
  RULE_LINKED   = "each stored record points at the records it was given"

  # A row as {name, name of the owner, name of the friend}.
  alias Row = {String, String?, String?}

  # What must be there, told from the declarations of the circle and from the
  # state of each record before the move. Record 0 is the one that is asked;
  # record i holds the next one through `edges[i]`, and the last one record 0.
  struct Expected
    def initialize(@edges : Array(Edge), @states : Array(State))
    end

    # The records that `valid?` asks.
    def validated : Set(Int32)
      reached = Set{0}
      index = 0
      while validates_next?(index) && reached.add?(following(index))
        index = following(index)
      end
      reached
    end

    # The records that `save` writes when nothing refuses it.
    def saved : Set(Int32)
      reached = Set{0}
      index = 0
      while saves_next?(index) && reached.add?(following(index))
        index = following(index)
      end
      reached
    end

    def accepts?(move : Move) : Bool
      asked = move.save? ? validated | saved : validated
      asked.all? { |index| @states[index].valid? }
    end

    # The errors on the first record: its own, and those of the next one, which
    # `autosave: true` copies one by one and else are one "is invalid".
    def errors : UInt8
      total = 0_u8
      validated.to_a.reverse_each do |index|
        total = 1_u8 if total > 0 && !@edges[index].autosave.on?
        total += 1 unless @states[index].valid?
      end
      total
    end

    def following(index : Int32) : Int32
      (index + 1) % @edges.size
    end

    # Whether record *index* points at record *other*, or the other way round,
    # after a save that wrote the records *saved*.
    def linked?(index : Int32, saved : Set(Int32)) : Bool
      edge = @edges[index]
      other = following(index)
      holder = edge.kind.belongs_to? ? index : other
      return true if @states[index].in_database? && @states[other].in_database? && !@states[holder].apart?
      return false unless saved.includes?(index)
      # Assigning a stored record gives its key at once, with any option.
      return true if edge.kind.belongs_to? && @states[other].in_database? && !@states[index].in_database?
      !edge.autosave.off?
    end

    # An owner validates the children it is about to give its key, and a new one
    # every child of a `has_many`; else a record is validated when it has
    # something to save.
    private def validates_next?(index : Int32) : Bool
      edge = @edges[index]
      return false unless edge.validate
      case edge.kind
      in .has_many?
        return true if gives_key?(index) || !@states[index].in_database?
        edge.autosave.on? ? unsaved?(following(index)) : !@states[following(index)].in_database?
      in .has_one?
        gives_key?(index) || unsaved?(following(index))
      in .owner?, .friend?
        unsaved?(following(index))
      end
    end

    # New records are saved with the one that holds them, and so is a child that
    # gets a new key. Changed ones are saved with `autosave: true` only. A record
    # is written after the ones it belongs to and before its children, so a
    # record that is reached through a child finds the first one stored already.
    private def saves_next?(index : Int32) : Bool
      edge = @edges[index]
      return false if edge.autosave.off?
      return true unless @states[following(index)].in_database?
      return true if gives_key?(index)
      written = (0..index).reject { |before| @edges[before].kind.belongs_to? }
      edge.autosave.on? && unsaved?(following(index), written)
    end

    private def gives_key?(index : Int32) : Bool
      edge = @edges[index]
      return false if edge.kind.belongs_to? || edge.autosave.off?
      !@states[index].in_database? || @states[following(index)].apart?
    end

    # A record has something to save when it is new or changed, or when a record
    # that it autosaves has. The records *written* have nothing left to save.
    private def unsaved?(index : Int32, written : Array(Int32) = [] of Int32) : Bool
      @edges.size.times do
        return true if @states[index].unsaved? && !written.includes?(index)
        return false unless @edges[index].autosave.on?
        index = following(index)
      end
      false
    end
  end

  # Runs one circle after the other and collects what differs, by rule.
  class Walk
    getter cases : UInt32 = 0_u32
    getter failures : Hash(String, Array(String)) = {} of String => Array(String)

    def self.run : Walk
      Grant::Connections << Grant::Adapter::Sqlite.new(name: DATABASE, url: "sqlite3::memory:?max_pool_size=1")
      Node.migrator.drop_and_create
      walk = new
      walk.run
      walk
    end

    def run : Nil
      every = edges(Kind.values, Autosave.values, [true, false])
      states = State.values
      every.each { |edge| each_state(states, 1) { |chosen| check([edge], chosen) } }
      every.each do |first|
        every.each { |second| each_state(states, 2) { |chosen| check([first, second], chosen) } }
      end
      # A circle of three has no pair of an owner and its child, so `Owner` adds
      # nothing to `Friend` there. The options that hold a circle together are on.
      few = edges([Kind::HasMany, Kind::HasOne, Kind::Friend], [Autosave::Unset, Autosave::On], [true])
      states = [State::New, State::Stored, State::Apart, State::Changed, State::NewInvalid]
      few.each do |first|
        few.each do |second|
          few.each { |third| each_state(states, 3) { |chosen| check([first, second, third], chosen) } }
        end
      end
    end

    private def edges(kinds : Array(Kind), autosaves : Array(Autosave), validates : Array(Bool)) : Array(Edge)
      kinds.flat_map do |kind|
        autosaves.flat_map { |autosave| validates.map { |validate| Edge.new(kind, autosave, validate) } }
      end
    end

    private def each_state(states : Array(State), size : Int32, & : Array(State) ->) : Nil
      states.each_repeated_permutation(size) { |chosen| yield chosen }
    end

    private def check(edges : Array(Edge), states : Array(State)) : Nil
      Move.each do |move|
        @cases += 1
        nodes = build(edges, states)
        before = rows
        expected = Expected.new(edges, states)
        begin
          accepted = move.save? ? nodes[0].save : nodes[0].valid?
        rescue Grant::RecordInvalid
          accepted = false
        rescue error : Endless
          differ(RULE_ENDS, edges, states, move, error.message.to_s)
          next
        end
        differ(RULE_REFUSES, edges, states, move, "it said #{accepted}") if accepted != expected.accepts?(move)
        next if accepted != expected.accepts?(move)

        check_validation(nodes, expected, edges, states) if move.validate?
        if accepted && move.save?
          check_rows(nodes, expected, edges, states)
        elsif rows != before
          differ(RULE_NO_WRITE, edges, states, move, "#{before} became #{rows}")
        end
      end
    end

    private def check_validation(nodes : Array(Node), expected : Expected, edges : Array(Edge), states : Array(State)) : Nil
      asked = nodes.each_index.select { |index| nodes[index].validations > 0 }.to_set
      if asked != expected.validated || nodes.any? { |node| node.validations > 1 }
        differ(RULE_ONCE, edges, states, Move::Validate, "asked #{nodes.map(&.validations)}, not #{expected.validated}")
      end
      if nodes[0].errors.size != expected.errors
        differ(RULE_ERRORS, edges, states, Move::Validate, nodes[0].errors.map(&.to_s).to_s)
      end
    end

    private def check_rows(nodes : Array(Node), expected : Expected, edges : Array(Edge), states : Array(State)) : Nil
      saved = expected.saved
      stored = nodes.each_index.select { |index| saved.includes?(index) || states[index].in_database? }.to_a
      wanted = stored.map { |index| saved.includes?(index) ? name(index, states[index]) : "record #{index}" }.sort!
      found = rows
      if found.map(&.first).sort! != wanted
        differ(RULE_STORED, edges, states, Move::Save, "#{found.map(&.first)}, not #{wanted}")
        return
      end
      edges.each_with_index do |edge, index|
        other = expected.following(index)
        next unless stored.includes?(index) && stored.includes?(other)
        holder, held = edge.kind.belongs_to? ? {index, other} : {other, index}
        next unless expected.linked?(index, saved)
        row = found.find! { |name, _, _| name.starts_with?("record #{holder}") }
        link = edge.kind.friend? ? row[2] : row[1]
        unless link.try(&.starts_with?("record #{held}"))
          differ(RULE_LINKED, edges, states, Move::Save, "record #{holder} points at #{link.inspect}, not at record #{held}")
        end
      end
    end

    private def name(index : Int32, state : State) : String
      state.changed? ? "record #{index} changed" : "record #{index}"
    end

    # The records of a circle in their states, each holding the next one. Two
    # stored records are linked before the move.
    private def build(edges : Array(Edge), states : Array(State)) : Array(Node)
      Node.clear
      nodes = states.map_with_index do |state, index|
        state.in_database? ? Node.create!(name: "record #{index}") : Node.new(name: "record #{index}")
      end
      edges.each_with_index do |edge, index|
        other = (index + 1) % edges.size
        next unless states[index].in_database? && states[other].in_database?
        holder, held = edge.kind.belongs_to? ? {nodes[index], nodes[other]} : {nodes[other], nodes[index]}
        next if states[edge.kind.belongs_to? ? index : other].apart?
        edge.kind.friend? ? holder.update_columns(friend_id: held.id) : holder.update_columns(owner_id: held.id)
      end
      nodes.each_with_index do |node, index|
        node.name = "record #{index} changed" if states[index].changed?
        node.name = nil unless states[index].valid?
        other = nodes[(index + 1) % nodes.size]
        node.hold(edges[index].name, edges[index].kind, other)
        node.forget_counts
      end
      nodes
    end

    private def rows : Array(Row)
      all = Node.order(id: :asc).to_a
      names = all.to_h { |node| {node.id, node.name} }
      all.map { |node| {node.name.to_s, names[node.owner_id]?, names[node.friend_id]?} }
    end

    private def differ(rule : String, edges : Array(Edge), states : Array(State), move : Move, what : String) : Nil
      list = (failures[rule] ||= [] of String)
      circle = edges.map_with_index { |edge, index| "#{states[index]} #{edge.name}" }.join(" -> ")
      # Three examples of each rule are enough to find a fault.
      list << "#{move} #{circle}: #{what}" if list.size < 3
    end
  end
end

describe Grant::Autosave do
  describe "records in a circle, with every option" do
    it "keeps every rule" do
      walk = AutosaveCircleWalk::Walk.run

      walk.failures.should be_empty
      walk.cases.should eq(95_760_u32)
    end
  end
end
