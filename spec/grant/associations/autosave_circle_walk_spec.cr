require "../../spec_helper"

# Every one- and two-record circle uses all four associations, three autosave
# settings, both validation settings and all six states. Three records use
# has_many, has_one and friend, autosave unset or on, validation on, and
# New, Stored, Apart, Changed or NewInvalid. Each starts at node zero.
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

    # `inverse_of: false` leaves each record with the one association that the
    # circle names. Records loaded from both sides stand in
    # autosave_circle_spec.cr, "records that hold each other".
    {% for autosave in ["unset", "on", "off"] %}
      {% for validate in ["checked", "unchecked"] %}
        {% suffix = "#{autosave.id}_#{validate.id}" %}
        {% options = "validate: #{validate == "checked"}" + (autosave == "unset" ? "" : ", autosave: #{autosave == "on"}") %}
        has_many has_many_{{ suffix.id }} : Node, foreign_key: :owner_id, inverse_of: false, {{ options.id }}
        has_one has_one_{{ suffix.id }} : Node, foreign_key: :owner_id, inverse_of: false, {{ options.id }}
        belongs_to owner_{{ suffix.id }} : Node, foreign_key: owner_id : Int64?, optional: true, {{ options.id }}
        belongs_to friend_{{ suffix.id }} : Node, foreign_key: friend_id : Int64?, optional: true, {{ options.id }}
      {% end %}
    {% end %}

    # Calls the public writers under Node.suppress so a stored owner's writer
    # sets its child's key but leaves the save for the move under test.
    def hold(edge : Edge, other : Node) : Nil
      {% begin %}
        case edge.name
        {% for kind in %w[has_many has_one owner friend] %}
          {% for autosave in %w[unset on off] %}
            {% for validate in %w[checked unchecked] %}
              {% label = "#{kind.id}_#{autosave.id}_#{validate.id}" %}
              when {{ label }}
                self.{{ label.id }} = {% if kind == "has_many" %}[other]{% else %}other{% end %}
            {% end %}
          {% end %}
        {% end %}
        else raise ArgumentError.new("unknown association #{edge.name}")
        end
      {% end %}
    end

    getter validations = 0_u8
    getter saves = 0_u8

    before_validation :count_validation
    before_save :count_save

    def forget_counts : Nil
      @validations = @saves = 0_u8
    end

    # A record that takes over its own errors would copy them for ever.
    def _autosave_import_errors(association : String, record : Grant::Base, index : Int32?) : Nil
      raise Endless.new(RULE_ENDS) if record.same?(self)
      super
    end

    private def count_validation : Nil
      raise Endless.new(RULE_ENDS) if (@validations += 1) > 3_u8
    end

    private def count_save : Nil
      raise Endless.new(RULE_ENDS) if (@saves += 1) > 3_u8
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
    Bang
  end

  RULE_ENDS     = "a circle ends"
  RULE_ONCE     = "each reached record is checked once"
  RULE_REFUSES  = "only save! raises on refusal, with the full message"
  RULE_ERRORS   = "each record reports its errors once"
  RULE_NO_WRITE = "validation and refusal leave the rows alone"
  RULE_STORED   = "each reached record is saved once plus named key changes"
  RULE_LINKED   = "each stored partner points to the assigned record when the call saves both"
  RULE_RETRY    = "repaired records behave like fresh records"

  # A raised outcome carries the exception class and complete text.
  alias Answer = Bool | {Grant::RecordInvalid.class, String?}
  alias Row = {String?, Int64?, Int64?}

  # The walk calls Grant through public writers and the three moves. Only
  # reachability depends on association options. Observe the result against
  # the graph, independently of Operation, key timing and callback scheduling.
  struct Edge
    def policy : Grant::Autosave::Policy
      Grant::Autosave::Policy.new(autosave.on?, validate)
    end
  end

  class Promises
    getter list_of_checks : Array(UInt8)
    getter list_of_writes : Array(UInt8)
    getter list_of_errors : Array(Array(String))
    getter list_of_owners : Array(UInt8?)
    getter list_of_friends : Array(UInt8?)
    getter list_of_reasons : Array(String)
    @new : Array(Bool)
    @dirty : Array(Bool)
    @steps = 0_u8

    def initialize(@edges : Array(Edge), @states : Array(State))
      size = @states.size.to_u8
      @list_of_checks = Array.new(size, 0_u8)
      @list_of_writes = Array.new(size, 0_u8)
      @list_of_errors = Array.new(size) { [] of String }
      @list_of_owners = Array(UInt8?).new(size, nil)
      @list_of_friends = Array(UInt8?).new(size, nil)
      @list_of_reasons = Array.new(size, "first save")
      @new = @states.map { |state| !state.in_database? }
      @dirty = @states.map(&.unsaved?)
      size.times do |index|
        edge = @edges[index]
        other = following(index)
        holder, target = edge.kind.belongs_to? ? {index, other} : {other, index}
        next if @new[target] || @states[holder].apart?
        keys(index)[holder] = target
      end
    end

    def following(index : UInt8) : UInt8
      (index + 1_u8) % @edges.size.to_u8
    end

    private def keys(index : UInt8) : Array(UInt8?)
      @edges[index].kind.friend? ? list_of_friends : list_of_owners
    end

    private def pending?(index : UInt8) : Bool
      @states.size.to_u8.times do
        return true if @new[index] || @dirty[index]
        return false unless @edges[index].autosave.on?
        index = following(index)
      end
      false
    end

    # Three records take fewer than 32 steps, so more of them is a circle without an end.
    private def step : Nil
      raise Endless.new(RULE_ENDS) if (@steps += 1) > 32_u8
    end

    private def check(index : UInt8) : Nil
      step
      return unless list_of_checks[index].zero?
      list_of_checks[index] += 1
      list_of_errors[index] << "Name can't be blank" unless @states[index].valid?
      edge = @edges[index]
      other = following(index)
      return unless list_of_checks[other].zero? && edge.policy.checks?(edge.kind.has_many?, @new[index], @new[other], pending?(other))
      check(other)
      import(index, other) unless list_of_errors[other].empty?
    end

    private def import(index : UInt8, other : UInt8) : Nil
      edge = @edges[index]
      prefix = edge.name.tr("_", " ").capitalize
      if edge.autosave.on?
        list_of_errors[other].each { |message| list_of_errors[index] << "#{prefix} #{message.downcase}" }
      else
        list_of_errors[index] << "#{prefix} is invalid"
      end
    end

    def answer(move : Move) : Answer
      check(0_u8)
      ok = list_of_errors[0].empty? && (move.validate? || write(0_u8))
      return ok if ok || !move.bang?
      {Grant::RecordInvalid, "Validation failed: #{list_of_errors[0].join(", ")}"}
    end

    # The single outgoing edge gives a finite prefix of the graph. An owner
    # precedes its children, and a parent precedes the holder of its key.
    # The closing edge can add a link but never another record.
    private def write(index : UInt8) : Bool
      step
      edge = @edges[index]
      other = following(index)
      parent = edge.kind.belongs_to?
      store(index) unless parent
      unless edge.autosave.off?
        moved = !parent && list_of_owners[other] != index
        @dirty[other] = true if moved
        reached = edge.policy.saves?(@new[other], moved, pending?(other))
        if reached && !other.zero?
          check(other) if edge.policy.validate_write?(parent, @new[other], @dirty[other])
          unless list_of_errors[other].empty? && write(other)
            import(index, other)
            return false
          end
        end
        require_link(index, other, reached, moved)
      end
      store(index) if parent
      true
    end

    private def require_link(index : UInt8, other : UInt8, reached : Bool, moved : Bool) : Nil
      # Require the final partner even if the two records were reached
      # in the opposite order. A separate save supplies no key (#721).
      if @edges[index].kind.belongs_to?
        if reached || !list_of_writes[other].zero?
          keys(index)[index] = other
          extra_link(index, "generated parent key") if @new[other]
        end
      elsif moved
        list_of_owners[other] = index
        extra_link(other, "owner key after insert") if other.zero? && !list_of_writes[other].zero?
      end
    end

    private def store(index : UInt8) : Nil
      list_of_writes[index] += 1_u8
      @dirty[index] = @new[index] = false
    end

    private def extra_link(index : UInt8, reason : String) : Nil
      list_of_writes[index] += 1_u8
      list_of_reasons[index] = reason
    end
  end

  # Runs one circle after the other and collects what differs, by rule.
  class Walk
    # Bound even a broken version.
    LARGEST_HEAP = 2_u64 * 1024 * 1024 * 1024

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
      partners
      every = edges(Kind.values, Autosave.values, [true, false])
      states = State.values
      every.each { |edge| each_state(states, 1_u8) { |chosen| check([edge], chosen) } }
      every.each do |first|
        every.each { |second| each_state(states, 2_u8) { |chosen| check([first, second], chosen) } }
      end
      # A circle of three has no pair of an owner and its child, so `Owner` adds
      # nothing to `Friend` there. The options that hold a circle together are on.
      few = edges([Kind::HasMany, Kind::HasOne, Kind::Friend], [Autosave::Unset, Autosave::On], [true])
      states = [State::New, State::Stored, State::Apart, State::Changed, State::NewInvalid]
      few.each do |first|
        few.each do |second|
          few.each { |third| each_state(states, 3_u8) { |chosen| check([first, second, third], chosen) } }
        end
      end
    end

    # Neither the key decision nor the order of the saves supplies the
    # expected ids. Both come from the two partners the caller assigned.
    private def partners : Nil
      edge = Edge.new(Kind::Friend, Autosave::On, true)
      {true, false}.each do |manual|
        2_u8.times do |start|
          @cases += 1_u32
          Node.clear
          given = Node.create!(name: "Given")
          ada = Node.create!(name: "Ada")
          bea = Node.create!(name: "Bea")
          ada.hold(edge, bea)
          bea.hold(edge, ada)
          bea.friend_id = manual ? given.id : nil
          ada.name = "Ada changed"
          bea.name = "Bea changed"
          nodes = [ada, bea]
          nodes.each(&.forget_counts)
          states = [State::Changed, State::Changed]
          answer = perform(nodes[start], Move::Save)
          differ(RULE_REFUSES, [edge, edge], states, Move::Save, "start #{start}: #{answer}") unless answer == true
          nodes.each do |node|
            differ(RULE_ONCE, [edge, edge], states, Move::Save, "checks #{node.validations}") unless node.validations == 1_u8
            differ(RULE_STORED, [edge, edge], states, Move::Save, "saves #{node.saves}") unless node.saves == 1_u8
            differ(RULE_ERRORS, [edge, edge], states, Move::Save, node.errors.full_messages.join(", ")) unless node.errors.empty?
          end
          found = rows
          ada_id = ada.id || raise Endless.new(RULE_STORED)
          bea_id = bea.id || raise Endless.new(RULE_STORED)
          given_id = given.id || raise Endless.new(RULE_STORED)
          wanted = {ada_id => {"Ada changed", nil, bea_id}, bea_id => {"Bea changed", nil, ada_id}, given_id => {"Given", nil, nil}}
          unless found == wanted && ada.friend_id == bea_id && bea.friend_id == ada_id
            differ(RULE_LINKED, [edge, edge], states, Move::Save, "start #{start}, manual #{manual}: #{found} vs #{wanted}")
          end
        end
      end
    end

    private def edges(kinds : Array(Kind), autosaves : Array(Autosave), validates : Array(Bool)) : Array(Edge)
      kinds.flat_map do |kind|
        autosaves.flat_map { |autosave| validates.map { |validate| Edge.new(kind, autosave, validate) } }
      end
    end

    private def each_state(states : Array(State), size : UInt8, & : Array(State) ->) : Nil
      states.each_repeated_permutation(size) { |chosen| yield chosen }
    end

    private def check(edges : Array(Edge), states : Array(State)) : Nil
      Move.each do |move|
        @cases += 1
        raise Endless.new("the walk holds more than 2 GB") if GC.stats.heap_size > LARGEST_HEAP
        nodes = build(edges, states)
        next if verify(nodes, edges, states, move)
        repaired = states.map do |state|
          state.new_invalid? ? State::New : (state.changed_invalid? ? State::Changed : state)
        end
        nodes.size.to_u8.times do |index|
          nodes[index].name = name(index, repaired[index]) unless states[index].valid?
          nodes[index].forget_counts
        end
        verify(nodes, edges, repaired, move, retrying: true)
        verify(build(edges, repaired), edges, repaired, move)
      end
    end

    private def perform(root : Node, move : Move) : Answer
      case move
      in .validate? then root.valid?
      in .save?     then root.save
      in .bang?     then root.save!
      end
    rescue error : Grant::RecordInvalid
      raise error unless move.bang? && error.record.same?(root)
      {error.class, error.message}
    end

    private def verify(nodes : Array(Node), edges : Array(Edge), states : Array(State), move : Move, retrying : Bool = false) : Bool
      before = rows
      expected = Promises.new(edges, states)
      wanted = expected.answer(move)
      actual = perform(nodes.first, move)
      if actual != wanted
        differ(retrying ? RULE_RETRY : RULE_REFUSES, edges, states, move, "#{actual.inspect} instead of #{wanted.inspect}")
      end
      check_counts(nodes, edges, states, move, expected, retrying)
      if move.validate? || wanted != true
        differ(RULE_NO_WRITE, edges, states, move, "#{before} became #{rows}") if before != rows
      else
        nodes.size.to_u8.times do |index|
          next if expected.list_of_writes[index].zero?
          unless id = nodes[index].id
            differ(RULE_STORED, edges, states, move, "record #{index} has no row")
            next
          end
          owner = expected.list_of_owners[index]
          friend = expected.list_of_friends[index]
          before[id] = {name(index, states[index]), owner && nodes[owner].id, friend && nodes[friend].id}
        end
        found = rows
        differ(RULE_LINKED, edges, states, move, "#{found} vs #{before}") unless found == before
      end
      actual == true
    end

    private def check_counts(nodes : Array(Node), edges : Array(Edge), states : Array(State), move : Move, expected : Promises, retrying : Bool) : Nil
      nodes.size.to_u8.times do |index|
        node = nodes[index]
        if node.validations != expected.list_of_checks[index] || node.validations > 1_u8
          differ(retrying ? RULE_RETRY : RULE_ONCE, edges, states, move, "checks #{nodes.map(&.validations)} vs #{expected.list_of_checks}")
        end
        if node.errors.full_messages != expected.list_of_errors[index]
          differ(RULE_ERRORS, edges, states, move, "errors #{index} #{node.errors.full_messages} vs #{expected.list_of_errors[index]}")
        end
        if node.saves != expected.list_of_writes[index]
          differ(RULE_STORED, edges, states, move, "saves #{nodes.map(&.saves)} vs #{expected.list_of_writes} (#{expected.list_of_reasons[index]})")
        end
      end
    end

    private def name(index : UInt8, state : State) : String?
      return unless state.valid?
      state.changed? ? "record #{index} changed" : "record #{index}"
    end

    private def build(edges : Array(Edge), states : Array(State)) : Array(Node)
      Node.clear
      nodes = states.map_with_index do |state, index|
        state.in_database? ? Node.create!(name: "record #{index}") : Node.new(name: "record #{index}")
      end
      size = nodes.size.to_u8
      Node.suppress do
        size.times { |index| nodes[index].hold(edges[index], nodes[(index + 1_u8) % size]) }
      end
      size.times do |index|
        node = nodes[index]
        if states[index].in_database?
          node.update_columns(owner_id: states[index].apart? ? nil : node.owner_id, friend_id: states[index].apart? ? nil : node.friend_id)
        end
        node.name = name(index, states[index])
        node.forget_counts
      end
      nodes
    end

    private def rows : Hash(Int64, Row)
      found = {} of Int64 => Row
      Node.all.to_a.each do |node|
        id = node.id || raise Endless.new(RULE_STORED)
        found[id] = {node.name, node.owner_id, node.friend_id}
      end
      found
    end

    private def differ(rule : String, edges : Array(Edge), states : Array(State), move : Move, what : String) : Nil
      list = (failures[rule] ||= [] of String)
      circle = edges.map_with_index { |edge, index| "#{states[index]} #{edge.name}" }.join(" -> ")
      # Three examples of each rule are enough to find a fault.
      list << "#{move} #{circle}: #{what}" if list.size < 3_u8
    end
  end
end

describe Grant::Autosave do
  describe "records in a circle, with every option" do
    it "keeps every rule" do
      walk = AutosaveCircleWalk::Walk.run

      walk.failures.should be_empty
      walk.cases.should eq(143_644_u32)
    end
  end
end
