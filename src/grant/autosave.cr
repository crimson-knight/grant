require "./strict_annotations"

# Autosave for associations: what saving an owner does to the records staged on
# it, and how their validation errors reach the owner.
#
# | Option                 | Default            | Effect on `owner.save`                                                     |
# | ---------------------- | ------------------ | -------------------------------------------------------------------------- |
# | `autosave:` (unset)    |                    | New records are validated and saved with the owner.                        |
# | `autosave: true`       |                    | Also saves changed records, and destroys the ones marked for destruction.  |
# | `autosave: false`      |                    | Never saves the associated records.                                        |
# | `validate:`            | `true` (has_many)  | Validates the new (or, with `autosave: true`, changed) records first.      |
# | `index_errors: true`   | `false`            | Keys errors by position: `posts[0].title` rather than `posts.title`.       |
#
# With `autosave: true` the errors of an invalid record are copied onto the
# owner (`posts.title`), so `owner.save` returns `false` before anything is
# written. Without it the owner gets one `posts` "is invalid" error.
#
# ```
# class Author < Grant::Base
#   has_many :posts, autosave: true, index_errors: true
# end
#
# author.posts.first.mark_for_destruction
# author.posts.build(title: "")
# author.save                      # => false
# author.errors[:"posts[0].title"] # => ["can't be blank"]
# ```
module Grant::Autosave
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  @_marked_for_destruction : Bool = false

  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  @_autosave_checking : Bool = false

  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  @_autosave_staged : Hash(String, Array(Grant::Base))?

  # What the save of a child does with its foreign key.
  # :nodoc:
  enum Key : UInt8
    # Leaves the foreign key alone.
    Keep
    # Copies the parent's key before the child is written.
    Take
    # Copies it at the end of the call, once the parent has one.
    Wait
  end

  # What a record had to store when the call first met it. The later members
  # outrank the earlier ones.
  # :nodoc:
  enum Arrival : UInt8
    Unchanged
    Changed
    New

    # Names the state of a record that is met now.
    # collar: none, internal decision over plain values. See .of in autosave_circle_spec.cr for its every answer.
    def self.of(new_record : Bool, changed : Bool) : Arrival
      return New if new_record
      changed ? Changed : Unchanged
    end
  end

  # The options choose which neighbors a call reaches. Identity and timing
  # then decide what remains to be done for that particular record.
  # :nodoc:
  record Policy, autosaving : Bool, validating : Bool do
    # Selects a validation candidate before destruction filtering.
    # collar: none, internal decision over plain values. See #checks? in autosave_circle_spec.cr for its every answer.
    def checks?(many : Bool, owner_new : Bool, target_new : Bool, changed : Bool) : Bool
      validating && (many ? owner_new || (autosaving ? changed : target_new) : changed)
    end

    # Selects a new record, a moved child or an autosaved change.
    # collar: none, internal decision over plain values. See #saves? in autosave_circle_spec.cr for its every answer.
    def saves?(target_new : Bool, moved : Bool, changed : Bool) : Bool
      target_new || moved || (autosaving && changed)
    end

    # Requests validation at write time when the earlier check did not cover it.
    # collar: none, internal decision over plain values. See #validate_write? in autosave_circle_spec.cr for its every answer.
    def validate_write?(parent : Bool, target_new : Bool, dirty : Bool) : Bool
      !(validating && (parent || target_new || dirty))
    end
  end

  # :nodoc:
  module Rules
    # Only an active record already written can owe another write.
    # collar: none, internal decision over plain values. See .defer? in autosave_circle_spec.cr for its every answer.
    def self.defer?(active : Bool, stored : Bool, changed : Bool) : Bool
      active && stored && changed
    end

    # A parent that arrived new, or with a change that autosave stores, gives
    # its key also over one that was given by hand.
    # collar: none, internal decision over plain values. See .replaces? in autosave_circle_spec.cr for its every answer.
    def self.replaces?(autosaving : Bool, arrival : Arrival) : Bool
      arrival.new? || (autosaving && arrival.changed?)
    end

    # A parent that this call saves fills an open link, whichever of the two
    # records is saved first. A parent that stays out of the call gives nothing.
    # collar: none, internal decision over plain values. See .gives? in autosave_circle_spec.cr for its every answer.
    def self.gives?(takes_part : Bool, open : Bool, replaces : Bool) : Bool
      takes_part && (open || replaces)
    end

    # Chooses when the parent gives its key. Only a parent that is still being
    # saved can get its key later.
    # collar: none, internal decision over plain values. See .key in autosave_circle_spec.cr for its every answer.
    def self.key(gives : Bool, active : Bool, known : Bool) : Key
      return Key::Keep unless gives
      active && !known ? Key::Wait : Key::Take
    end

    # Drains the waiting links once, at the last successful return.
    # collar: none, internal decision over plain values. See .drain? in autosave_circle_spec.cr for its every answer.
    def self.drain?(finishing : Bool, idle : Bool, waiting : Bool) : Bool
      !finishing && idle && waiting
    end

    # An owner hears of its record's refusal when that record leads back to it.
    # The refusal of a record outside of a circle stays an exception.
    # collar: none, internal decision over plain values. See .hear? in autosave_circle_spec.cr for its every answer.
    def self.hear?(own_failure : Bool, leads_back : Bool) : Bool
      own_failure && leads_back
    end

    # The check of a child passes without a key when its parent is saved in the
    # same call. The child is refused when that parent then has no key to give.
    # collar: none, internal decision over plain values. See .refuse? in autosave_circle_spec.cr for its every answer.
    def self.refuse?(promised : Bool, open : Bool) : Bool
      promised && open
    end
  end

  # Keeps identities for one validation or save, including its callbacks.
  # :nodoc:
  class Operation
    getter checked = Set(UInt64).new
    getter saving = Set(UInt64).new
    getter stored = Set(UInt64).new
    getter later = [] of Proc(Nil)
    getter arrivals = {} of UInt64 => Arrival
    # The required parents that a check let pass without a key, by child and association.
    getter promised = Set({UInt64, String}).new
    # Tells the owner that had a record saved about its refusal. The answer is
    # that owner, or nil when the record does not lead back to it.
    getter holders = {} of UInt64 => Proc(Grant::Base?)
    getter? finishing = false
    # True while a child asks what its parent brought into this call.
    getter? recalling = false
    property refusal : Grant::RecordInvalid?
    # The record that autosave is about to save within this operation.
    property receiver : UInt64?
    # The record that `_autosave_valid?` is about to check within this operation.
    property candidate : UInt64?

    # True once for the save that autosave asked for. A save that the app calls
    # in a callback gets false: it is a call of its own, and checks the record.
    # collar: none, #save alone asks it. "checks a save that a callback of the record calls" in autosave_circle_spec.cr covers it.
    def take_over?(id : UInt64) : Bool
      return false unless receiver == id
      @receiver = nil
      true
    end

    # The same for the check of a record: a `valid?` that the app calls in a
    # callback gets false.
    # collar: none, #valid? alone asks it. "runs an explicit valid? in a callback as a separate call" in autosave_circle_spec.cr covers it.
    def take_over_check?(id : UInt64) : Bool
      return false unless candidate == id
      @candidate = nil
      true
    end

    # Answers from what each active record had to store when the call met it,
    # so that the order of the saves does not change the answer.
    # collar: none, internal operation called from association callbacks. The circle walk compares both starting records.
    def recall(& : -> Bool) : Bool
      previous = recalling?
      begin
        @recalling = true
        yield
      ensure
        @recalling = previous
      end
    end

    # The first path to a record owns its errors.
    def check?(id : UInt64) : Bool
      !checked.includes?(id)
    end

    # A second write needs a change since the first one.
    # collar: none, internal operation called from association callbacks. See #write? in autosave_circle_spec.cr where a nested save returns to its active owner.
    def write?(id : UInt64, changed : Bool) : Bool
      !saving.includes?(id) && (changed || !stored.includes?(id))
    end

    # Tells the check of a required parent that a parent stored here gives its
    # key to the open link.
    # collar: none, internal operation called from association callbacks. See #take_key? in autosave_circle_spec.cr where a cover meets a publisher already saved by the book.
    def take_key?(id : UInt64, open : Bool, available : Bool) : Bool
      available && Rules.gives?(stored.includes?(id), open, false)
    end

    # Completes back links inside the outer transaction, once all keys exist.
    # collar: none, internal operation called from association callbacks. See #finish in autosave_circle_spec.cr where a generated key completes a self reference.
    def finish(id : UInt64) : Nil
      saving.delete(id)
      return unless Rules.drain?(finishing?, saving.empty?, !later.empty?)
      @finishing = true
      later.each(&.call)
    end
  end

  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  @_autosave_operation : Operation?

  # Checks this record once within *operation*. It goes through `valid?`, so
  # that a `valid?` of the app's own decides here as it does everywhere.
  # collar: none, #save and the association callbacks alone call this helper. "asks a valid? of the app's own" in autosave_circle_spec.cr covers it.
  protected def _autosave_valid?(operation : Operation, context : (Symbol | Array(Symbol))? = nil) : Bool
    return true unless operation.check?(object_id)
    previous = @_autosave_operation
    begin
      @_autosave_operation = operation
      operation.checked << object_id
      operation.candidate = object_id
      context ? valid?(context: context) : valid?
    ensure
      operation.candidate = nil
      @_autosave_operation = previous
    end
  end

  # collar: none, association callbacks alone call this helper. The circle walk checks every save count and refusal.
  protected def _autosave_save!(operation : Operation, owner : Grant::Base, name : String, autosaving : Bool, validate : Bool) : Nil
    previous = @_autosave_operation
    unless operation.write?(object_id, changed?)
      if Rules.defer?(operation.saving.includes?(object_id), operation.stored.includes?(object_id), changed?)
        operation.later << Proc(Nil).new { _autosave_save!(operation, owner, name, autosaving, false) if changed? }
      end
      return
    end
    @_autosave_operation = operation
    operation.holders[object_id] ||= Proc(Grant::Base?).new { _autosave_tell(owner, name, autosaving, true) } unless owner.same?(self)
    operation.receiver = object_id
    # The errors that an earlier, refused call left behind are settled.
    errors.clear unless operation.checked.includes?(object_id)
    # A record that a callback changed after its save is checked again.
    operation.checked.delete(object_id) if operation.stored.includes?(object_id)
    save!(validate: validate)
  rescue error : Grant::RecordInvalid
    # A skipped validation can first fail in the child's save!. The refusal
    # belongs to the owner's own save when the child leads back to the owner.
    operation.refusal = error if _autosave_tell(owner, name, autosaving, error.record.same?(self))
    raise error
  ensure
    operation.receiver = nil
    @_autosave_operation = previous
  end

  # Puts the refusal of this record on *owner*, when it is the owner's to hear.
  # collar: none, #_autosave_save! and #_autosave_refuse! alone call this helper. The circle walk checks every error it adds.
  private def _autosave_tell(owner : Grant::Base, name : String, autosaving : Bool, own_failure : Bool) : Grant::Base?
    return unless Rules.hear?(own_failure, _autosave_leads_to?(owner))
    autosaving ? owner._autosave_import_errors(name, self, nil) : owner.errors.add(name, "is invalid", :invalid)
    owner
  end

  # Refuses this record because its required parent *name* has no key to give.
  # At the end of the call the saves of its owners have returned, so each of
  # them hears of it here.
  # collar: none, the before_save of a belongs_to alone calls this helper. "a required parent" in autosave_circle_spec.cr covers it.
  private def _autosave_refuse!(operation : Operation, name : String) : NoReturn
    errors.add(:base, "#{name} must exist")
    refused : Grant::Base = self
    heard = true
    while operation.finishing? && heard && (tell = operation.holders.delete(refused.object_id))
      owner = tell.call
      owner ? (refused = owner) : (heard = false)
    end
    failure = Grant::RecordInvalid.new(refused)
    operation.refusal = failure if heard
    raise failure
  end

  # True when the associations in memory lead from this record to *target*,
  # over any number of records.
  # collar: none, #_autosave_save! alone asks it after a refusal. "a refusal that comes late" in autosave_circle_spec.cr covers it.
  protected def _autosave_leads_to?(target : Grant::Base) : Bool
    seen = Set{object_id}
    waiting = [self] of Grant::Base
    while record = waiting.pop?
      record._autosave_each_held do |neighbor|
        return true if neighbor.same?(target)
        waiting << neighbor if seen.add?(neighbor.object_id)
      end
    end
    false
  end

  # Yields each record that an association of this one holds in memory, the
  # built and appended ones too.
  # collar: none, #_autosave_leads_to? alone asks it. "ends when a built record leads back" in autosave_circle_spec.cr covers it.
  protected def _autosave_each_held(& : Grant::Base ->) : Nil
    loaded_associations.each_value do |held|
      if held.is_a?(Array)
        held.each { |record| yield record }
      elsif held
        yield held
      end
    end
    @_autosave_staged.try(&.each_value { |built| built.each { |record| yield record } })
  end

  # Remembers what this record had to store when *operation* first met it.
  # collar: none, #save and the association callbacks alone call this helper. The circle walk checks every key it decides.
  protected def _autosave_arrive(operation : Operation) : Nil
    operation.arrivals[object_id] ||= Arrival.of(new_record?, changed?)
  end

  # What *parent* has to store in the call. This record is left out: its own
  # change, such as a key given by hand, is no change of the parent.
  # collar: none, association callbacks alone call this helper. The circle walk checks every key it decides.
  private def _autosave_arrival(operation : Operation, parent : Grant::Base) : Arrival
    met = operation.arrivals[parent.object_id]? || Arrival.of(parent.new_record?, parent.changed?)
    return met unless met.unchanged?
    asked = @_autosave_checking
    begin
      @_autosave_checking = true
      operation.recall { parent.changed_for_autosave? } ? Arrival::Changed : met
    ensure
      @_autosave_checking = asked
    end
  end

  # A refused save takes the key back, so that the next save writes the link again.
  # collar: none, association callbacks alone call this helper. "links a child after a refused save is corrected" in autosave_circle_spec.cr covers it.
  protected def _autosave_link!(operation : Operation, foreign_key : String, key : Grant::Columns::Type) : Nil
    _autosave_arrive(operation)
    enlist_transaction_record
    set_attributes({foreign_key => key})
    _autosave_linked
  end

  # Runs after an owner gave this record its key. Each
  # `accepts_nested_attributes_for` a `belongs_to` association adds its own.
  private def _autosave_linked : Nil
  end

  # Flags this record to be destroyed when the owner that autosaves it
  # (`autosave: true`) is saved. The record stays in the association until then.
  def mark_for_destruction : Nil
    @_marked_for_destruction = true
  end

  # True after `mark_for_destruction`.
  def marked_for_destruction? : Bool
    @_marked_for_destruction
  end

  # Clears `mark_for_destruction`.
  def reset_destruction : Nil
    @_marked_for_destruction = false
  end

  # Forgets the state that `reload` discards, as in ActiveRecord: the
  # destruction mark, `destroyed_by_association`, and the records built or
  # appended but not saved.
  #
  # :nodoc:
  def _autosave_reset_for_reload : Nil
    @_marked_for_destruction = false
    @_autosave_staged = nil
    self.destroyed_by_association = nil
    _forget_nested_parents
  end

  # Forgets what nested attributes gave to a `belongs_to` association. Each
  # `accepts_nested_attributes_for` such an association adds its own.
  #
  # :nodoc:
  def _forget_nested_parents : Nil
  end

  # True when saving this record through an association would write something:
  # it is new, has unsaved changes or is marked for destruction.
  def changed_for_autosave? : Bool
    # Loaded records can point back at each other. A record that is already
    # being asked has given its own answer.
    return false if @_autosave_checking
    operation = @_autosave_operation
    if operation && operation.recalling? && (arrival = operation.arrivals[object_id]?)
      return true unless arrival.unchanged?
    elsif new_record? || changed? || marked_for_destruction?
      return true
    end
    @_autosave_checking = true
    begin
      _autosave_nested_changed?
    ensure
      @_autosave_checking = false
    end
  end

  # True when a record this one autosaves (`autosave: true`) has changes to
  # save. Each such association adds its own check.
  #
  # :nodoc:
  def _autosave_nested_changed? : Bool
    false
  end

  # Remembers a record that was built or appended on the association *name* of
  # an owner that has not saved it, so the owner's save can persist it.
  #
  # :nodoc:
  def _autosave_stage(name : String, record : Grant::Base) : Nil
    staged = (@_autosave_staged ||= {} of String => Array(Grant::Base))
    list = (staged[name] ||= [] of Grant::Base)
    list << record unless list.any?(&.same?(record))
  end

  # :nodoc:
  @[TypeOnce]
  def _autosave_staged(name : String) : Array(Grant::Base)
    staged = @_autosave_staged
    return [] of Grant::Base unless staged

    staged[name]? || [] of Grant::Base
  end

  # Drops the staged records of *name* that are persisted now.
  #
  # :nodoc:
  @[TypeOnce]
  def _autosave_unstage_saved(name : String) : Nil
    staged = @_autosave_staged
    return unless staged

    list = staged[name]?
    list.reject!(&.persisted?) if list
  end

  # Copies the errors of the invalid associated *record* onto this record, keyed
  # `association.attribute` (`association[index].attribute` with *index*).
  #
  # :nodoc:
  @[TypeOnce]
  def _autosave_import_errors(association : String, record : Grant::Base, index : Int32?) : Nil
    prefix = index ? "#{association}[#{index}]" : association
    record.errors.each do |error|
      options = error.options? ? error.options.dup : nil
      errors << Grant::Error.new("#{prefix}.#{error.field}", error.message, error.type, options: options, base: self)
    end
  end
end

module Grant::AssociationOptions
  # Implements the `autosave:`, `validate:` and `index_errors:` association
  # options for every association type.
  module AutosaveCallbacks
    # Emitted by `belongs_to`, `has_one` and `has_many`. Registers:
    #
    # * a validation of the staged records (see `Grant::Autosave`);
    # * for `belongs_to`, a `before_save` that saves a new parent (or a changed
    #   one with `autosave: true`) and copies its key, or destroys a parent
    #   marked for destruction;
    # * for `has_one` and `has_many`, an `after_save` that points the staged
    #   records at the owner, saves the new or changed ones and destroys the
    #   marked ones.
    #
    # Only staged, loaded and changed records are touched; nothing is queried.
    macro setup_autosave(association_name, association_type, target_class, foreign_key, primary_key, autosave, validate, index_errors)
      {%
        autosave_on = autosave == true
        autosave_off = autosave == false
        validating = validate.is_a?(NilLiteral) ? (autosave_on || association_type == :has_many) : (validate ? true : false)
        indexed = index_errors == true
        name = association_name.id.stringify
        owner_key_read = primary_key ? "self.read_attribute(#{primary_key.id.stringify})".id : "self.read_attribute(self.class.primary_name)".id
        record_key_read = primary_key ? "record.read_attribute(#{primary_key.id.stringify})".id : "record.read_attribute(record.class.primary_name)".id
        # A `belongs_to` with a list of key columns compares them all. A key
        # that lacks a part reads as nil.
        composite = foreign_key.is_a?(ArrayLiteral)
        key_read = composite ? "Grant::CompositeAssociation.key_values(self, #{foreign_key})".id : "read_attribute(#{foreign_key})".id
        record_key_read = "Grant::CompositeAssociation.key_values(record, #{primary_key})".id if composite
      %}

      # The association's options, as methods so `accepts_nested_attributes_for`
      # can switch autosave on for the associations it feeds.
      private def _autosave_on_{{ association_name.id }}? : Bool
        {{ autosave_on }}
      end

      private def _autosave_off_{{ association_name.id }}? : Bool
        {{ autosave_off }}
      end

      private def _autosave_validating_{{ association_name.id }}? : Bool
        {{ validating }}
      end

      private def _autosave_indexed_{{ association_name.id }}? : Bool
        {{ indexed }}
      end

      {% if autosave_on %}
        # A change in a loaded record this association autosaves makes the owner
        # count as changed for its own owner's autosave.
        def _autosave_nested_changed? : Bool
          {% if @type.methods.any? { |candidate| candidate.name == "_autosave_nested_changed?" } %}
            return true if previous_def
          {% else %}
            return true if super
          {% end %}
          {% if association_type == :has_many %}
            _autosave_records_{{ association_name.id }}.any?(&.changed_for_autosave?)
          {% else %}
            (record = _autosave_record_{{ association_name.id }}) ? record.changed_for_autosave? : false
          {% end %}
        end
      {% end %}

      {% if association_type == :has_many %}
        # Every record the association holds in memory: the loaded target plus
        # the ones built or appended on it.
        private def _autosave_records_{{ association_name.id }} : Array({{ target_class.id }})
          records = [] of {{ target_class.id }}
          # Identity set, so a large loaded target is deduplicated in linear time.
          seen = Set(UInt64).new
          if association_loaded?({{ name }}) && (loaded = get_loaded_association({{ name }}).as?(Array(Grant::Base)))
            loaded.each do |candidate|
              record = candidate.as?({{ target_class.id }})
              records << record if record && seen.add?(record.object_id)
            end
          end
          _autosave_staged({{ name }}).each do |candidate|
            record = candidate.as?({{ target_class.id }})
            records << record if record && seen.add?(record.object_id)
          end
          records
        end
      {% else %}
        private def _autosave_record_{{ association_name.id }} : {{ target_class.id }}?
          if association_loaded?({{ name }})
            get_loaded_association({{ name }}).as?({{ target_class.id }})
          end
        end
      {% end %}

      private def _validate_associated_{{ association_name.id }} : Nil
        return unless operation = @_autosave_operation
        return unless _autosave_validating_{{ association_name.id }}?
        autosaving = _autosave_on_{{ association_name.id }}?
        policy = Grant::Autosave::Policy.new(autosaving, true)
        {% if association_type == :has_many %}
          candidates = _autosave_records_{{ association_name.id }}.select do |record|
            policy.checks?(true, new_record?, record.new_record?, autosaving && record.changed_for_autosave?)
          end
          candidates.each_with_index do |record, position|
            next if record.destroyed? || (autosaving && record.marked_for_destruction?)
            record._grant_skip_nested_owner_foreign_key_validation({{ foreign_key }}) if new_record?
            next if record._autosave_valid?(operation)
            if autosaving
              _autosave_import_errors({{ name }}, record, _autosave_indexed_{{ association_name.id }}? ? position : nil)
            else
              errors.add({{ name }}, "is invalid", :invalid)
            end
          end
        {% else %}
          if record = _autosave_record_{{ association_name.id }}
            if policy.checks?(false, new_record?, record.new_record?, record.changed_for_autosave?) && !record.destroyed? && !(autosaving && record.marked_for_destruction?)
              {% if association_type == :has_one %}
                record._grant_skip_nested_owner_foreign_key_validation({{ foreign_key }}) if new_record?
              {% end %}
              unless record._autosave_valid?(operation)
                if autosaving
                  _autosave_import_errors({{ name }}, record, nil)
                else
                  errors.add({{ name }}, "is invalid", :invalid)
                end
              end
            end
          end
        {% end %}
      end

      validate_method :_validate_associated_{{ association_name.id }}

      {% if association_type == :belongs_to %}
        # True while a new parent waits on this record: saving the record saves
        # the parent first, so a missing key is no reason to fail validation.
        def _{{ association_name.id }}_assigned_for_autosave? : Bool
          return false if _autosave_off_{{ association_name.id }}?
          return false unless record = _autosave_record_{{ association_name.id }}
          return false unless record.new_record? || _autosave_takes_key_{{ association_name.id }}?(record)
          @_autosave_operation.try(&.promised.add({object_id, {{ name }}}))
          true
        end

        private def _autosave_takes_key_{{ association_name.id }}?(record : {{ target_class.id }}) : Bool
          return false unless operation = @_autosave_operation
          operation.take_key?(record.object_id, {{ key_read }}.nil?, !{{ record_key_read }}.nil?)
        end

        private def _autosave_lacks_{{ association_name.id }}?(operation : Grant::Autosave::Operation) : Bool
          Grant::Autosave::Rules.refuse?(operation.promised.includes?({object_id, {{ name }}}), {{ key_read }}.nil?)
        end

        private def _autosave_give_key_{{ association_name.id }}(record : {{ target_class.id }}) : Nil
          {% if composite %}
            Grant::CompositeAssociation.give_key(self, {{ foreign_key }}, {{ record_key_read }})
          {% else %}
            self.set_attributes({ {{ foreign_key }} => {{ record_key_read }} })
          {% end %}
        end

        private def _autosave_before_save_{{ association_name.id }} : Nil
          return unless (operation = @_autosave_operation) && !operation.finishing?
          return if _autosave_off_{{ association_name.id }}?
          if record = _autosave_record_{{ association_name.id }}
            autosaving = _autosave_on_{{ association_name.id }}?
            if autosaving && record.marked_for_destruction?
              # A key that was given after an earlier save destroyed the parent stays.
              unless record.destroyed? && {{ key_read }}.to_s != {{ record_key_read }}.to_s
                {% for column in (composite ? foreign_key : [foreign_key]) %}
                  clear_nullable_attribute({{ column }})
                {% end %}
              end
              record.destroy if record.persisted?
            else
              policy = Grant::Autosave::Policy.new(autosaving, _autosave_validating_{{ association_name.id }}?)
              saves_parent = policy.saves?(record.new_record?, false, autosaving && record.changed_for_autosave?)
              arrival = _autosave_arrival(operation, record)
              record._autosave_save!(operation, self, {{ name }}, autosaving, policy.validate_write?(true, record.new_record?, record.changed?)) if saves_parent
              active = operation.saving.includes?(record.object_id)
              takes_part = saves_parent || active || operation.stored.includes?(record.object_id)
              gives = Grant::Autosave::Rules.gives?(takes_part, {{ key_read }}.nil?, Grant::Autosave::Rules.replaces?(autosaving, arrival))
              choice = Grant::Autosave::Rules.key(gives, active, !record.new_record? && !{{ record_key_read }}.nil?)
              _autosave_give_key_{{ association_name.id }}(record) if choice.take?
              # The save of the parent can still change the key it is known by.
              if active && !choice.keep?
                operation.later << Proc(Nil).new do
                  if operation.stored.includes?(record.object_id) && {{ key_read }} != {{ record_key_read }}
                    _autosave_give_key_{{ association_name.id }}(record)
                    _autosave_save!(operation, self, {{ name }}, autosaving, false)
                  end
                  _autosave_refuse!(operation, {{ name }}) if _autosave_lacks_{{ association_name.id }}?(operation)
                end
              elsif _autosave_lacks_{{ association_name.id }}?(operation) && record._autosave_leads_to?(self)
                _autosave_refuse!(operation, {{ name }})
              end
            end
          end
        end

        before_save :_autosave_before_save_{{ association_name.id }}
      {% elsif association_type == :has_one %}
        private def _autosave_after_save_{{ association_name.id }} : Nil
          return unless (operation = @_autosave_operation) && !operation.finishing?
          return if _autosave_off_{{ association_name.id }}?
          if record = _autosave_record_{{ association_name.id }}
            unless record.destroyed?
              autosaving = _autosave_on_{{ association_name.id }}?
              if autosaving && record.marked_for_destruction?
                record.destroy if record.persisted?
              else
                owner_key = {{ owner_key_read }}
                key_changed = record.read_attribute({{ foreign_key }}) != owner_key
                record._autosave_link!(operation, {{ foreign_key }}, owner_key) if key_changed
                policy = Grant::Autosave::Policy.new(autosaving, _autosave_validating_{{ association_name.id }}?)
                if policy.saves?(record.new_record?, key_changed, autosaving && record.changed_for_autosave?)
                  record._autosave_save!(operation, self, {{ name }}, autosaving, policy.validate_write?(false, record.new_record?, record.changed?))
                end
              end
            end
          end
        end

        after_save :_autosave_after_save_{{ association_name.id }}
      {% else %}
        private def _autosave_after_save_{{ association_name.id }} : Nil
          return unless (operation = @_autosave_operation) && !operation.finishing?
          return if _autosave_off_{{ association_name.id }}?
          autosaving = _autosave_on_{{ association_name.id }}?
          validated = _autosave_validating_{{ association_name.id }}?
          owner_key = {{ owner_key_read }}
          saved_any = false
          destroyed_ids = Set(UInt64).new
          _autosave_records_{{ association_name.id }}.each do |record|
            next if record.destroyed?
            if autosaving && record.marked_for_destruction?
              record.destroy if record.persisted?
              destroyed_ids << record.object_id
            else
              key_changed = record.read_attribute({{ foreign_key }}) != owner_key
              record._autosave_link!(operation, {{ foreign_key }}, owner_key) if key_changed
              policy = Grant::Autosave::Policy.new(autosaving, validated)
              if policy.saves?(record.new_record?, key_changed, autosaving && record.changed_for_autosave?)
                record._autosave_save!(operation, self, {{ name }}, autosaving, policy.validate_write?(false, record.new_record?, record.changed?))
                saved_any = true
              end
            end
          end
          unless destroyed_ids.empty?
            if association_loaded?({{ name }}) && (loaded = get_loaded_association({{ name }}).as?(Array(Grant::Base)))
              loaded.reject! { |candidate| destroyed_ids.includes?(candidate.object_id) }
            end
          end
          _autosave_unstage_saved({{ name }}) if saved_any
        end

        after_save :_autosave_after_save_{{ association_name.id }}
      {% end %}
    end
  end
end
