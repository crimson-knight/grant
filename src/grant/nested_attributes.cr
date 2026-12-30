require "./nested_attributes/entry"
require "./nested_attributes/ownership"

# Improved nested attributes implementation with explicit types
module Grant::NestedAttributes
  # Why a stored owner stored nothing for `update_only`.
  # :nodoc:
  NOTHING_TO_UPDATE = "Associated record not found for update_only nested attributes"

  # Why a stored owner stored no new record: a column that the foreign key
  # references is empty.
  # :nodoc:
  INCOMPLETE_KEY = "Nested record cannot be stored while the key of this record is incomplete"

  # Refuses an empty list only while the owner holds the live parent
  # that took the submission and that parent still has work to save.
  # :nodoc:
  # collar: none, generated setters call this helper. associations/nested_attributes_spec.cr checks all 32 cases.
  def self.unsaved_parent?(submitted : Grant::Base?, held : Grant::Base?) : Bool
    return false unless submitted && submitted.same?(held)
    return false if submitted.destroyed?
    submitted.new_record? || submitted.changed? || submitted.marked_for_destruction?
  end

  # The names of the primary key columns of *model*, in the order of `key_text`.
  # :nodoc:
  # collar: none, generated setters and the two lookups below call this helper. composite_nested_attributes_spec.cr covers it.
  def self.key_names(model : T.class) : Array(String) forall T
    {% begin %}
      {% names = T.instance_vars.select { |ivar| (column = ivar.annotation(Grant::Column)) && column[:primary] }.map(&.name.stringify) %}
      {{ names.empty? ? "[] of String".id : names }}
    {% end %}
  end

  # The text a submission names *record* by: its key, as in `to_param`, with the
  # columns of a key of several joined by `-`. Empty while a part is unset.
  # :nodoc:
  # collar: none, generated setters and the two lookups below call this helper. composite_nested_attributes_spec.cr covers it.
  def self.key_text(record : Grant::Base) : String
    record.to_key.try(&.join('-')) || ""
  end

  # The *records* that the submitted *keys* name. A text that fits two records
  # with a key of several columns names neither.
  # :nodoc:
  # collar: none, the collections call this helper. composite_nested_attributes_spec.cr covers it.
  def self.named(records : Array(T), keys : Array(Grant::Columns::Type)) : Array(T) forall T
    wanted = keys.map(&.to_s).to_set
    found = records.select { |record| wanted.includes?(key_text(record)) }
    return found unless key_names(T).size > 1
    records_by_text = found.group_by { |record| key_text(record) }
    found.select { |record| records_by_text[key_text(record)].map(&.to_key).uniq!.size == 1 }
  end

  # The rows of *relation*, the owner's records, that the submitted *keys*
  # name. Rows with a key of several columns are read and compared here.
  # :nodoc:
  # collar: none, the collections and the has_one lookup call this helper. composite_nested_attributes_spec.cr covers it.
  def self.find_named(relation : Grant::Query::Builder(T), keys : Array(Grant::Columns::Type)) : Array(T) forall T
    return named(relation.select, keys) if key_names(T).size > 1
    Grant::AssociationLoader.where_in(relation, T.primary_name, keys).select
  end

  macro included
    # Storage for nested attributes data.
    # Declared nilable (with lazy initialization in `_nested_attributes_data`
    # below) rather than carrying a default value so that `YAML::Serializable` /
    # `JSON::Serializable`'s auto-generated deserialization initializer — included
    # on the abstract `Grant::Base` — does not report it as uninitialized for
    # `Grant::Base+`. See issues #39/#41.
    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    @_nested_attributes_data : Hash(String, Array(Grant::NestedAttributes::Entry))?

    # Holds the current submission for each association.
    protected def _nested_attributes_data : Hash(String, Array(Grant::NestedAttributes::Entry))
      @_nested_attributes_data ||= {} of String => Array(Grant::NestedAttributes::Entry)
    end

    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    @_grant_submitted_state : Grant::NestedAttributes::SubmittedState?

    def _grant_skip_nested_owner_foreign_key_validation(foreign_key : String) : Nil
      state = @_grant_submitted_state ||= Grant::NestedAttributes::SubmittedState.new
      keys = state.owner_foreign_keys_to_skip
      keys << foreign_key unless keys.includes?(foreign_key)
    end

    def _grant_nested_owner_foreign_key_skipped?(foreign_key : String) : Bool
      @_grant_submitted_state.try(&.owner_foreign_keys_to_skip.includes?(foreign_key)) || false
    end

    # Sets submitted *fields*, and keeps them for a rollback of the open
    # transaction: it takes the columns back to a moment before them.
    #
    # :nodoc:
    # collar: none, the generated parent setter alone calls this helper. "a rollback" in submission_owner_spec.cr covers it.
    def _grant_submit(fields : Hash(String, Grant::Columns::Type)) : Nil
      set_attributes(fields)
      if Grant::Transaction.in_explicit_transaction?
        state = @_grant_submitted_state ||= Grant::NestedAttributes::SubmittedState.new
        state.edits << fields
      else
        @_grant_submitted_state.try(&.edits.clear)
      end
    end

    # The number of edits submitted in the open transaction so far.
    private def _grant_submitted_edits : Int32
      @_grant_submitted_state.try(&.edits.size) || 0
    end

    # Sets the edits again that were submitted after the first *known* ones.
    private def _grant_submit_again(known : Int32) : Nil
      return unless edits = @_grant_submitted_state.try(&.edits)
      known.upto(edits.size - 1) { |position| set_attributes(edits[position]) }
    end

    # Runs before a transaction takes its snapshot of this record. Each
    # `accepts_nested_attributes_for` adds what it has to settle.
    private def _nested_before_snapshot : Nil
    end

    # True when a reset dropped what was submitted for the association *name*.
    # Each `belongs_to` that accepts nested attributes answers for itself.
    private def _nested_dropped?(name : String) : Bool
      false
    end

    # Gives *copy* the links that this record had before its submissions. Each
    # `belongs_to` that accepts nested attributes adds its own.
    #
    # :nodoc:
    def _give_back_nested_links(copy : Grant::Base) : Nil
    end

    # Makes a copy a record of its own: what was submitted stays with the
    # original (#760).
    #
    # :nodoc:
    def _leave_submissions_to_original : Nil
      @_nested_attributes_data = nil
      @_grant_submitted_state = nil
    end

    def _grant_nested_saves_enabled? : Bool
      false
    end

    # Track if we have nested attributes to avoid unnecessary overhead.
    # Nilable for the same reason as above; `nil` is treated as `false`.
    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    @_has_nested_attributes : Bool = false
  end

  # Macro to enable automatic nested saves via callbacks
  # Call this after all accepts_nested_attributes_for declarations
  macro enable_nested_saves
    def _grant_nested_saves_enabled? : Bool
      true
    end

    after_save :save_all_nested_attributes

    private def save_all_nested_attributes
      return true unless @_has_nested_attributes && @_nested_attributes_data

      success = true

      # Process each association's nested attributes
      {% for method in @type.methods.select(&.name.starts_with?("save_nested_")) %}
        {% assoc_name = method.name.gsub(/^save_nested_/, "") %}
        if attrs = _nested_attributes_data[{{ assoc_name.stringify }}]?
          success = {{ method.name.id }} && success
        end
      {% end %}

      finish_nested_submission if success
      success
    end
  end

  # Lets `<association>_attributes=` create, update and destroy the associated
  # records together with this one, in the shape web forms submit.
  #
  # Declare the association first, then:
  #
  # ```
  # class Author < Grant::Base
  #   has_many :posts
  #   has_one :profile
  #   belongs_to :publisher
  #
  #   accepts_nested_attributes_for posts : Post, allow_destroy: true, reject_if: :all_blank, limit: 5
  #   accepts_nested_attributes_for profile : Profile, update_only: true
  #   accepts_nested_attributes_for publisher : Publisher,
  #     reject_if: ->(attrs : Hash(String, Grant::Columns::Type)) { attrs["name"]?.nil? }
  #   enable_nested_saves
  # end
  #
  # author.posts_attributes = [{id: 1, title: "Edited"}, {id: 2, _destroy: true}, {title: "New"}]
  # author.save
  # ```
  #
  # Options:
  #
  # * `allow_destroy:` honors `_destroy` keys.
  # * `update_only:` updates the existing record of a one-to-one association
  #   instead of replacing it.
  # * `limit:` raises `ArgumentError` for more records than that.
  # * `reject_if:` skips attribute hashes that are `:all_blank`, that a proc
  #   `->(attrs : Hash(String, Grant::Columns::Type)) { ... }` answers `true` for,
  #   or that the named instance method answers `true` for.
  #
  # Submitted ids are checked against the association when the setter runs, with
  # one `WHERE id IN (...)` query, and `Grant::RecordNotFound` is raised for an id
  # that is not part of it. Errors of an invalid nested record land on the owner
  # as `posts.title`, or `posts[0].title` when the association has `index_errors:
  # true`. A `belongs_to` parent is built or updated in memory and saved before
  # this record, through the association's autosave.
  # A `belongs_to` accepts one parent after filtering. A second hash raises
  # `ArgumentError` before either hash replaces the current submission.
  macro accepts_nested_attributes_for(association, **options)
    {%
      # Extract association name and class from the declaration
      if association.is_a?(TypeDeclaration)
        assoc_name = association.var
        target_class = association.type
      else
        # Require explicit type declaration for compile-time safety
        raise "accepts_nested_attributes_for requires explicit type declaration. Use: accepts_nested_attributes_for #{association} : ClassName"
      end

      # The association macro records its kind on the reader it generates.
      assoc_type = nil
      relationship = nil
      @type.methods.each do |candidate|
        if candidate.name.stringify == assoc_name.stringify
          found = candidate.annotation(Grant::Relationship)
          relationship = found if found
          assoc_type = found[:type] if found
        end
      end
      reject = options[:reject_if]

      # The columns of the foreign key, and those it references when it has
      # several.
      composite = relationship && relationship[:composite]
      foreign_keys = [] of StringLiteral
      if composite
        foreign_keys = relationship[:foreign_key].split(",")
        referenced = assoc_type == :belongs_to ? target_class : "::#{@type}".id
        primary_keys = relationship[:primary_key].empty? ? "Grant::CompositeAssociation.key_columns_of(#{referenced})".id : relationship[:primary_key].split(",")
      elsif assoc_type == :belongs_to
        foreign_keys = [relationship[:foreign_key].id.stringify]
      end
    %}

    # Flag that this model has nested attributes
    @_has_nested_attributes = true

    private def _{{assoc_name.id}}_nested_rejector : Proc(Hash(String, Grant::Columns::Type), Bool)?
      {% if reject.is_a?(SymbolLiteral) && reject != :all_blank %}
        ->(attrs : Hash(String, Grant::Columns::Type)) { {{reject.id}}(attrs) }
      {% elsif reject.is_a?(ProcLiteral) || reject.is_a?(Call) || reject.is_a?(Var) %}
        {{reject}}
      {% else %}
        nil
      {% end %}
    end

    # Sets the submitted records. A second accepted belongs_to hash raises
    # ArgumentError and preserves the previous submission. An explicit empty
    # list raises ArgumentError while the submitted parent has unsaved work.
    def {{assoc_name.id}}_attributes=(attributes)
      {% if assoc_type == :belongs_to %}
        if attributes.is_a?(Array) && attributes.empty?
          if Grant::NestedAttributes.unsaved_parent?(@_{{ assoc_name.id }}_nested_parent, _autosave_record_{{ assoc_name.id }})
            raise ArgumentError.new("An empty list does not take back a submitted {{ assoc_name.id }}. Assign {{ @type.name.underscore.stringify.split("::").last.id }}.{{ assoc_name.id }}, or call reload to read the record again.")
          end
        end
      {% end %}
      @_has_nested_attributes = true

      # Configuration for this specific association
      config = {
        allow_destroy: {{ options[:allow_destroy] || false }},
        update_only: {{ options[:update_only] || false }},
        limit: {{ options[:limit] }},
        reject_if: {% if reject == :all_blank %} :all_blank {% else %} nil {% end %}
      }
      rejector = _{{assoc_name.id}}_nested_rejector

      processed_attrs = case attributes
      when Array
        # Check limit
        if limit = config[:limit]
          if attributes.size > limit
            raise ArgumentError.new("Maximum #{limit} records are allowed. Got #{attributes.size} records instead.")
          end
        end

        attributes.compact_map do |a|
          next unless a.is_a?(Hash) || a.is_a?(NamedTuple)
          process_single_nested_attributes(a, config, rejector)
        end
      when Hash, NamedTuple
        result = process_single_nested_attributes(attributes, config, rejector)
        result ? [result] : [] of Hash(String, Grant::Columns::Type)
      else
        raise ArgumentError.new("Nested attributes must be an Array, Hash, or NamedTuple")
      end

      {% if assoc_type == :belongs_to %}
        if processed_attrs.size > 1
          raise ArgumentError.new("Maximum 1 record is allowed. Got #{processed_attrs.size} records instead.")
        end
      {% end %}
      entries = Grant::NestedAttributes::Entry.submission(processed_attrs)
      {% if assoc_type == :belongs_to %}
        assign_nested_{{assoc_name.id}}_parent(processed_attrs.first?)
      {% elsif assoc_type == :has_many || assoc_type == :has_one %}
        load_nested_{{ assoc_name.id }}_records(entries, assigning: true)
      {% end %}
      _nested_attributes_data[{{ assoc_name.stringify }}] = entries
    end

    {% if assoc_type == :belongs_to %}
      {% if composite && !@type.methods.any? { |candidate| candidate.name == "_autosave_off_#{assoc_name.id}?" } %}
        # An association with several key columns has no autosave of its own.
        # This one saves a parent that took submitted attributes, and no other.
        setup_autosave({{assoc_name.id}}, :belongs_to, {{target_class}}, {{foreign_keys}}, {{primary_keys}}, false, nil, nil)
      {% end %}
      {% key_type = "Tuple(#{foreign_keys.map { "Grant::Columns::Type".id }.splat})".id %}
      {% setter = @type.methods.find { |candidate| candidate.name.stringify == "#{assoc_name.id}=" } %}

      # Why the submitted attributes of a missing parent changed nothing. Each
      # save puts it on this record's errors, until the parent is replaced.
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc_name.id}}_nested_parent_error : String?

      # The foreign key at the submission that found no parent.
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc_name.id}}_nested_parent_key : {{key_type}}?

      # The foreign key that this record's own save left since: the key of a
      # parent it stored, or none after it destroyed one.
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc_name.id}}_nested_parent_saved_key : {{key_type}}?

      # The link that a submission changed, until the caller gives another one.
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc_name.id}}_nested_link : Grant::NestedAttributes::SubmittedLink?

      # The parent that took submitted attributes last. It is saved also when
      # the association was declared with `autosave: false`.
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc_name.id}}_nested_parent : {{target_class.id}}?

      # The values of the foreign key columns.
      private def _nested_{{assoc_name.id}}_key : {{key_type}}
        { {{ foreign_keys.map { |column| "read_attribute(#{column})".id }.splat }} }
      end

      # A parent is built or updated in memory; the association's autosave
      # validates and saves it before this record. A parent that took no
      # submitted attributes gets what the association declares.
      private def _autosave_on_{{assoc_name.id}}? : Bool
        return previous_def if _autosave_off_{{assoc_name.id}}?
        true
      end

      private def _autosave_off_{{assoc_name.id}}? : Bool
        return false unless previous_def
        nested_parent = @_{{assoc_name.id}}_nested_parent
        nested_parent.nil? || !nested_parent.same?(_autosave_record_{{assoc_name.id}})
      end

      private def _autosave_validating_{{assoc_name.id}}? : Bool
        return previous_def if _autosave_off_{{assoc_name.id}}?
        true
      end

      # Assigns the parent and its key. A parent given this way, `nil` too,
      # takes the place of one that submitted attributes did not find.
      def {{assoc_name.id}}=(parent : {{setter.args.first.restriction}}) : Nil
        @_{{assoc_name.id}}_nested_parent_error = nil
        {% if composite %}
          @_{{assoc_name.id}}_nested_link = nil
        {% end %}
        previous_def
      end

      {% for foreign_key in foreign_keys %}
        {% for key_setter in @type.methods.select { |candidate| candidate.name.stringify == "#{foreign_key.id}=" && candidate.args.size == 1 } %}
          # A key given this way, `nil` too, is the caller's own link. The parent
          # setter gives its key this way as well. One of several key columns can
          # belong to another association too, so there only a new value counts.
          def {{foreign_key.id}}=(value : {{key_setter.args.first.restriction}})
            {% if composite %}
              @_{{assoc_name.id}}_nested_link = nil if read_attribute({{ foreign_key }}) != value
            {% else %}
              @_{{assoc_name.id}}_nested_link = nil
            {% end %}
            previous_def
          end
        {% end %}
      {% end %}

      # Forgets the loaded parent. A submitted one is dropped, and this record
      # has the link of before the submission again.
      def reset_association(name : String | Symbol) : Nil
        {% if @type.methods.any? { |candidate| candidate.name == "reset_association" } %}
          previous_def
        {% else %}
          super
        {% end %}
        _drop_nested_{{assoc_name.id}} if name.to_s == {{ assoc_name.stringify }}
      end

      # Forgets every loaded record, and drops a submitted parent as
      # `reset_association` does.
      def clear_loaded_associations
        {% if @type.methods.any? { |candidate| candidate.name == "clear_loaded_associations" } %}
          previous_def
        {% else %}
          super
        {% end %}
        _drop_nested_{{assoc_name.id}}
      end

      private def _drop_nested_{{assoc_name.id}} : Nil
        return unless @_{{assoc_name.id}}_nested_link || @_{{assoc_name.id}}_nested_parent
        # The error of a missing parent stays until the caller gives one.
        @_nested_attributes_data.try(&.delete({{ assoc_name.stringify }})) unless @_{{assoc_name.id}}_nested_parent_error
        _give_back_nested_{{assoc_name.id}}_link(self)
        @_{{assoc_name.id}}_nested_parent = nil
        @_{{assoc_name.id}}_nested_link = Grant::NestedAttributes::SubmittedLink.new(:dropped)
      end

      private def _give_back_nested_{{assoc_name.id}}_link(record : Grant::Base) : Nil
        return unless link = @_{{assoc_name.id}}_nested_link
        return unless link.gives_back?(_nested_{{assoc_name.id}}_key.to_a)
        {% for foreign_key, index in foreign_keys %}
          record.write_attribute({{ foreign_key }}, link.key_before[{{ index }}]) if record.has_attribute?({{ foreign_key }})
        {% end %}
      end

      # :nodoc:
      def _give_back_nested_links(copy : Grant::Base) : Nil
        {% if @type.methods.any? { |candidate| candidate.name == "_give_back_nested_links" } %}
          previous_def
        {% else %}
          super
        {% end %}
        _give_back_nested_{{assoc_name.id}}_link(copy)
      end

      # :nodoc:
      def _leave_submissions_to_original : Nil
        {% if @type.methods.any? { |candidate| candidate.name == "_leave_submissions_to_original" } %}
          previous_def
        {% else %}
          super
        {% end %}
        submitted = @_{{assoc_name.id}}_nested_parent
        # The copy reads its parent again instead of sharing the submitted edit.
        loaded_associations.delete({{ assoc_name.stringify }}) if Grant::NestedAttributes.unsaved_parent?(submitted, _autosave_record_{{assoc_name.id}})
        @_{{assoc_name.id}}_nested_parent = nil
        @_{{assoc_name.id}}_nested_parent_error = nil
        @_{{assoc_name.id}}_nested_link = nil
      end

      private def _nested_dropped?(name : String) : Bool
        return true if name == {{ assoc_name.stringify }} && @_{{assoc_name.id}}_nested_link.try(&.link.dropped?)
        {% if @type.methods.any? { |candidate| candidate.name == "_nested_dropped?" } %}
          previous_def
        {% else %}
          super
        {% end %}
      end

      private def _nested_before_snapshot : Nil
        {% if @type.methods.any? { |candidate| candidate.name == "_nested_before_snapshot" } %}
          previous_def
        {% else %}
          super
        {% end %}
        {% if options[:update_only] %}
          _find_nested_{{assoc_name.id}}_again if new_record? && @_{{assoc_name.id}}_nested_parent_error == Grant::NestedAttributes::NOTHING_TO_UPDATE
        {% end %}
        link = @_{{assoc_name.id}}_nested_link
        return unless link && link.link.waiting?
        _enlist_nested_{{assoc_name.id}}(link, @_{{assoc_name.id}}_nested_parent)
      end

      # Enlisted before the snapshot, so it runs once the columns are back. A
      # method of its own: a save without a submission allocates no closure.
      private def _enlist_nested_{{assoc_name.id}}(link : Grant::NestedAttributes::SubmittedLink, parent : {{target_class.id}}?) : Nil
        Grant::Transaction.enlist_record_rollback_action(Proc(Nil).new { _settle_nested_{{assoc_name.id}}(link, parent) })
      end

      {% if options[:update_only] %}
        # A stored owner had no parent to update. A rollback made the owner new
        # again, and a new owner gets the parent (#759).
        private def _find_nested_{{assoc_name.id}}_again : Nil
          _forget_nested_{{assoc_name.id}}_error_if_replaced
          return unless @_{{assoc_name.id}}_nested_parent_error
          entry = @_nested_attributes_data.try(&.[{{ assoc_name.stringify }}]?).try(&.first?)
          assign_nested_{{assoc_name.id}}_parent(entry.attributes) if entry
        end
      {% end %}

      # Settles the link after a rollback: *before* and *parent* are what this
      # record had when the save began.
      private def _settle_nested_{{assoc_name.id}}(before : Grant::NestedAttributes::SubmittedLink, parent : {{target_class.id}}?) : Nil
        now = @_{{assoc_name.id}}_nested_link.try(&.link) || Grant::NestedAttributes::Ownership::Link::Caller
        loaded = association_loaded?({{ assoc_name.stringify }})
        held = _autosave_record_{{assoc_name.id}}
        holds_submitted = !parent.nil? && parent.same?(held)
        case Grant::NestedAttributes::Ownership.after_rollback(now, holds_submitted, loaded)
        in .submission?
          @_{{assoc_name.id}}_nested_link = before
        in .before?
          loaded_associations.delete({{ assoc_name.stringify }})
          {% for foreign_key, index in foreign_keys %}
            write_attribute({{ foreign_key }}, before.key_before[{{ index }}])
          {% end %}
          @_{{assoc_name.id}}_nested_link = before.with(:dropped)
        in .given?
          self.{{assoc_name.id}} = held
        end
      end

      # Forgets the submitted attributes, the parent that took them and the
      # error of a parent they did not find.
      #
      # :nodoc:
      def _forget_nested_parents : Nil
        {% if @type.methods.any? { |candidate| candidate.name == "_forget_nested_parents" } %}
          previous_def
        {% else %}
          super
        {% end %}
        @_nested_attributes_data.try(&.delete({{ assoc_name.stringify }}))
        if @_{{assoc_name.id}}_nested_link || @_{{assoc_name.id}}_nested_parent
          @_{{assoc_name.id}}_nested_link = Grant::NestedAttributes::SubmittedLink.new(:dropped)
        end
        @_{{assoc_name.id}}_nested_parent = nil
        @_{{assoc_name.id}}_nested_parent_error = nil
      end

      # Only `previous_def` writes the foreign key for this record's own save.
      # What is new before it came from the caller.
      private def _autosave_before_save_{{assoc_name.id}} : Nil
        _forget_nested_{{assoc_name.id}}_error_if_replaced
        link = @_{{assoc_name.id}}_nested_link
        previous_def
        @_{{assoc_name.id}}_nested_link = link.with(Grant::NestedAttributes::Ownership.after_save(link.link)) if link
        @_{{assoc_name.id}}_nested_parent_saved_key = _nested_{{assoc_name.id}}_key
      end

      # The key of a new owner ends the error of a missing parent. It can come
      # while this record waits in its own save, after the check above.
      private def _autosave_linked : Nil
        {% if @type.methods.any? { |candidate| candidate.name == "_autosave_linked" } %}
          previous_def
        {% else %}
          super
        {% end %}
        return unless error = @_{{assoc_name.id}}_nested_parent_error
        _forget_nested_{{assoc_name.id}}_error_if_replaced
        return if @_{{assoc_name.id}}_nested_parent_error
        # A save that is rolled back takes the key back, and the error returns.
        Grant::Transaction.enlist_record_rollback_action(Proc(Nil).new { @_{{assoc_name.id}}_nested_parent_error = error })
      end

      # Ends the error of a missing parent once the caller gave the foreign key
      # another value.
      private def _forget_nested_{{assoc_name.id}}_error_if_replaced : Nil
        return unless @_{{assoc_name.id}}_nested_parent_error
        foreign_key = _nested_{{assoc_name.id}}_key
        return if foreign_key == @_{{assoc_name.id}}_nested_parent_key || foreign_key == @_{{assoc_name.id}}_nested_parent_saved_key
        @_{{assoc_name.id}}_nested_parent_error = nil
      end

      private def assign_nested_{{assoc_name.id}}_parent(attrs : Hash(String, Grant::Columns::Type)?) : Nil
        @_{{assoc_name.id}}_nested_parent_error = nil
        return unless attrs
        update_only = {{ options[:update_only] || false }}
        destroy_requested = {{ options[:allow_destroy] || false }} && should_destroy?(attrs)
        id = attrs["id"]?
        id = nil if id.nil? || (id.is_a?(String) && id.blank?)
        assignable = {} of String => Grant::Columns::Type
        attrs.each { |key, value| assignable[key] = value unless key == "id" || key == "_destroy" }
        link = @_{{assoc_name.id}}_nested_link
        key_before = _nested_{{assoc_name.id}}_key.to_a
        key_before = link.key_before if link && link.gives_back?(key_before)
        displaced = false

        current = self.{{assoc_name.id}}
        if current && current.destroyed?
          # A parent that an earlier save destroyed is gone. The foreign key
          # may name another one by now.
          loaded_associations.delete({{ assoc_name.stringify }})
          current = _nested_{{assoc_name.id}}_key.any?(Nil) ? nil : self.{{assoc_name.id}}
        end
        if current && (update_only || (id && Grant::NestedAttributes.key_text(current) == id.to_s))
          self.{{assoc_name.id}} = current
          @_{{assoc_name.id}}_nested_parent = current
          if destroy_requested && current.new_record?
            self.{{assoc_name.id}} = nil
            displaced = true
          elsif destroy_requested
            current.mark_for_destruction
          else
            current.reset_destruction
            current._grant_submit(assignable)
          end
        elsif id
          raise Grant::RecordNotFound.new("Couldn't find {{ target_class.id }} with #{Grant::NestedAttributes.key_names({{ target_class.id }}).join('-')}=#{id} for #{self.class.name} with #{Grant::NestedAttributes.key_names(self.class).join('-')}=#{Grant::NestedAttributes.key_text(self)}")
        elsif !destroy_requested && !(update_only && persisted?)
          parent = {{target_class.id}}.new
          parent.set_attributes(assignable)
          self.{{assoc_name.id}} = parent
          @_{{assoc_name.id}}_nested_parent = parent
          displaced = true
        elsif update_only || attrs.has_key?("id")
          @_{{assoc_name.id}}_nested_parent_error = destroy_requested ? "Nested record is not associated with this record" : Grant::NestedAttributes::NOTHING_TO_UPDATE
          foreign_key = _nested_{{assoc_name.id}}_key
          @_{{assoc_name.id}}_nested_parent_key = foreign_key
          @_{{assoc_name.id}}_nested_parent_saved_key = foreign_key
        end
        now = Grant::NestedAttributes::Ownership.after_submission(link.try(&.link) || Grant::NestedAttributes::Ownership::Link::Caller, displaced)
        @_{{assoc_name.id}}_nested_link = now.caller? ? nil : Grant::NestedAttributes::SubmittedLink.new(now, key_before, _nested_{{assoc_name.id}}_key.to_a)
      end
    {% elsif assoc_type == :has_many || assoc_type == :has_one %}
      {% if options[:update_only] %}
        private def _nested_before_snapshot : Nil
          {% if @type.methods.any? { |candidate| candidate.name == "_nested_before_snapshot" } %}
            previous_def
          {% else %}
            super
          {% end %}
          @_nested_attributes_data.try(&.[{{ assoc_name.stringify }}]?).try(&.each(&.give_to_new_owner)) if new_record?
        end
      {% end %}

      # Resolves the submitted ids with one IN query (or the loaded records) and
      # raises `Grant::RecordNotFound` for an id outside this association.
      protected def load_nested_{{ assoc_name.id }}_records(list : Array(Grant::NestedAttributes::Entry), assigning : Bool = false) : Hash(String, {{ target_class.id }})
        keys = [] of Grant::Columns::Type
        list.each do |entry|
          next if entry.stored?
          id = entry.attributes["id"]?
          keys << id unless id.nil? || (id.is_a?(String) && id.blank?)
        end
        return {} of String => {{ target_class.id }} if keys.empty?

        {% if assoc_type == :has_many %}
          found = self.{{assoc_name.id}}.records_for_ids(keys)
        {% else %}
          {% unless composite %}
            foreign_key = self.class._{{assoc_name.id}}_association_meta[:foreign_key]
          {% end %}
          found = if association_loaded?({{ assoc_name.stringify }})
                    [self.{{ assoc_name.id }}].compact
                  {% if composite %}
                  else
                    Grant::CompositeAssociation.children_named(self, {{ target_class }}, {{ foreign_keys }}, {{ primary_keys }},
                      Grant::Associations.__composite_scope_proc({{ relationship[:scope] }}, {{ target_class }}), keys)
                  {% else %}
                  elsif key = read_attribute(self.class.primary_name)
                    Grant::AssociationLoader.where_in({{target_class.id}}.where(foreign_key, :eq, key), {{target_class.id}}.primary_name, keys).select
                  else
                    [] of {{target_class.id}}
                  {% end %}
                  end
        {% end %}
        by_id = {} of String => {{target_class.id}}
        # A query already returns private records. A loaded member belongs to
        # the app and to autosave, including after a refused nested write.
        isolated = !assigning && association_loaded?({{ assoc_name.stringify }})
        found.each do |record|
          member = isolated ? record._working_copy : record
          {% if assoc_type == :has_one %}
            # Singular ID updates historically used the persisted fields.
            member.restore_attributes if isolated && member.changed?
          {% end %}
          by_id[Grant::NestedAttributes.key_text(record)] = member
        end
        return by_id unless assigning
        missing = keys.reject { |key| by_id.has_key?(key.to_s) }
        unless missing.empty? || {{ options[:update_only] || false }}
          raise Grant::RecordNotFound.new("Couldn't find {{ target_class.id }} with #{Grant::NestedAttributes.key_names({{ target_class.id }}).join('-')}=#{missing.join(", ")} for #{self.class.name} with #{Grant::NestedAttributes.key_names(self.class).join('-')}=#{Grant::NestedAttributes.key_text(self)}")
        end
        by_id
      end
    {% end %}

    # Validate the child records before the owner is saved and carry their
    # errors onto the owner, matching the nested-save validation contract.
    {% if assoc_type == :has_many || assoc_type == :has_one %}
    validate "nested {{assoc_name.id}} attributes are valid" do |owner|
      nested_valid = true
      if nested_records = owner._nested_attributes_data[{{ assoc_name.stringify }}]?
        indexed = Grant::AssociationRegistry.reflection(owner.class.name, {{ assoc_name.stringify }}).try(&.options["index_errors"]?) == "true"
        resolved = owner.load_nested_{{ assoc_name.id }}_records(nested_records)
        nested_records.each do |entry|
          next if entry.stored?
          attrs, position = entry.attributes, entry.position
          destroy_value = attrs["_destroy"]?
          destroy_requested = case destroy_value
                              when Bool         then destroy_value
                              when String       then destroy_value == "true" || destroy_value == "1"
                              when Int32, Int64 then destroy_value == 1
                              else                   false
                              end
          next if {{options[:allow_destroy] || false}} && destroy_requested

          submitted_id = attrs["id"]?
          nested_record = if submitted_id
                            # The write reports an absent member once, alongside sibling errors.
                            resolved[submitted_id.to_s]? || next
                          else
                            {{target_class}}.new
                          end
          nested_record.set_attributes(entry.assignable)

          {% if composite %}
            Grant::CompositeAssociation.give_key(nested_record, {{ foreign_keys }}, Grant::CompositeAssociation.key_values(owner, {{ primary_keys }})) unless submitted_id || owner.new_record?
          {% else %}
            if !submitted_id && !owner.new_record? && owner.id
              nested_record.set_attributes({owner.class._{{ assoc_name.id }}_association_meta[:foreign_key] => owner.id.to_s})
            end
          {% end %}
          if owner.new_record? && owner._grant_nested_saves_enabled?
            if association = Grant::AssociationRegistry.get(owner.class.name, {{assoc_name.stringify}})
              if association[:type] == :has_many || association[:type] == :has_one
                association[:foreign_key].split(',') { |column| nested_record._grant_skip_nested_owner_foreign_key_validation(column) }
              end
            end
          end

          unless nested_record.valid?
            prefix = indexed ? "{{assoc_name.id}}[#{position}]" : "{{assoc_name.id}}"
            nested_record.errors.each do |error|
              owner.errors << Grant::Error.new("#{prefix}.#{error.field}", error.message, error.type)
            end
            nested_valid = false
          end
        end
      end
      nested_valid
    end
    {% end %}

    # Returns copies of the pending attributes in submission order.
    def {{ assoc_name.id }}_nested_attributes : Array(Hash(String, Grant::Columns::Type))?
      if entries = _nested_attributes_data[{{ assoc_name.stringify }}]?
        pending_nested_attributes(entries)
      end
    end

    {% if assoc_type == :belongs_to %}
    # The association's autosave has stored, updated or destroyed the parent
    # before this record was written. Only an error is left to report.
    private def save_nested_{{assoc_name.id}} : Bool
      # A callback of this save may have replaced the parent, too.
      _forget_nested_{{assoc_name.id}}_error_if_replaced
      unless message = @_{{ assoc_name.id }}_nested_parent_error
        if entries = _nested_attributes_data[{{ assoc_name.stringify }}]?
          state = Grant::Transaction.current_state_for?({{ target_class }}.transaction_adapter)
          entries.each { |entry| entry.mark_stored(state.try(&.list_of_record_rollback_actions)) }
        end
        finish_nested_submission unless _grant_nested_saves_enabled?
        return true
      end
      self.errors << Grant::Error.new("{{ assoc_name.id }}", message)
      false
    end
    {% else %}

    # `update_only` without an ID applies to the current singular association
    # (or the first record for a collection association).
    private def first_nested_{{assoc_name.id}} : {{target_class.id}}?
      association = self.{{assoc_name.id}}
      if association.responds_to?(:all)
        association.all.to_a.first?.try(&._working_copy)
      elsif record = association
        record._working_copy unless record.new_record?
      end
    end

    # Generate save method for this specific association
    private def save_nested_{{assoc_name.id}} : Bool
      entries = _nested_attributes_data[{{ assoc_name.stringify }}]?
      return true unless entries
      resolved = load_nested_{{ assoc_name.id }}_records(entries)

      config = {
        allow_destroy: {{ options[:allow_destroy] || false }},
        update_only: {{ options[:update_only] || false }}
      }

      {% unless composite %}
        # Get foreign key from association metadata
        foreign_key_name = self.class._{{assoc_name.id}}_association_meta[:foreign_key]
        assoc_type = self.class._{{assoc_name.id}}_association_meta[:type]
      {% end %}
      indexed = Grant::AssociationRegistry.reflection(self.class.name, {{ assoc_name.stringify }}).try(&.options["index_errors"]?) == "true"

      left = 0_u32
      changed_association = false

      entries.each do |entry|
        next if entry.stored?
        attr_hash, position = entry.attributes, entry.position
        success = true
        prefix = indexed ? "{{ assoc_name.id }}[#{position}]" : "{{ assoc_name.id }}"
        begin
          if config[:allow_destroy] && should_destroy?(attr_hash)
            # Handle destroy
            record = if id = attr_hash["id"]?
                       resolved[id.to_s]?
                     elsif config[:update_only]
                       first_nested_{{assoc_name.id}}
                     end

            if record
                record.mark_for_destruction
                record.errors.clear
                if record.destroy
                  changed_association = true
                else
                  record.errors.each do |error|
                    self.errors << Grant::Error.new("#{prefix}.#{error.field}", error.message)
                  end
                  success = false
                end
            elsif attr_hash.has_key?("id") || config[:update_only]
              self.errors << Grant::Error.new("{{ assoc_name.id }}", "Nested record is not associated with this record")
              success = false
            end
          else
            id = attr_hash["id"]?
            updating = Grant::NestedAttributes::Ownership.updates_only?(config[:update_only], entry.for_new_owner?)
            record = if id
                       resolved[id.to_s]?
                     elsif updating
                       first_nested_{{ assoc_name.id }}
                     else
                       {{ target_class }}.new
                     end
            if record
              record.set_attributes(entry.assignable)
              has_key = true
              {% if composite %}
                has_key = Grant::CompositeAssociation.give_key(record, {{ foreign_keys }}, Grant::CompositeAssociation.key_values(self, {{ primary_keys }})) if record.new_record?
              {% else %}
                if record.new_record? && (assoc_type == :has_many || assoc_type == :has_one) && self.id
                  record.set_attributes({foreign_key_name => self.id.to_s})
                end
              {% end %}
              if !has_key
                self.errors << Grant::Error.new("{{ assoc_name.id }}", Grant::NestedAttributes::INCOMPLETE_KEY)
                success = false
              elsif record.new_record? || record.changed?
                if record.save
                  changed_association = true
                else
                  record.errors.each do |error|
                    self.errors << Grant::Error.new("#{prefix}.#{error.field}", error.message)
                  end
                  success = false
                end
              end
            else
              message = id ? "Record with id #{id} is not associated with this record" : Grant::NestedAttributes::NOTHING_TO_UPDATE
              self.errors << Grant::Error.new("{{ assoc_name.id }}", message)
              success = false
            end
          end
        rescue ex : Grant::RecordNotFound
          raise ex
        rescue ex
          state = Grant::Transaction.current_state_for?({{target_class}}.transaction_adapter)
          raise ex if Grant::Transaction.error_that_ended?(state, ex)
          Log.error { "Error processing nested attributes for {{ assoc_name.id }}: #{ex.message}" }
          self.errors << Grant::Error.new("{{ assoc_name.id }}", ex.message.to_s)
          success = false
        end
        if success
          state = Grant::Transaction.current_state_for?({{ target_class }}.transaction_adapter)
          entry.mark_stored(state.try(&.list_of_record_rollback_actions))
        else
          left += 1
        end
      end

      # The cached target no longer matches what was created or destroyed.
      reset_association({{ assoc_name.stringify }}) if changed_association

      return false unless left.zero?
      finish_nested_submission unless _grant_nested_saves_enabled?
      true
    end
    {% end %}
  end

  # Process single set of attributes with config
  private def process_single_nested_attributes(attrs, config : NamedTuple, rejector : Proc(Hash(String, Grant::Columns::Type), Bool)? = nil) : Hash(String, Grant::Columns::Type)?
    hash_attrs = case attrs
                 when Hash
                   result = {} of String => Grant::Columns::Type
                   attrs.each { |k, v| result[k.to_s] = v }
                   result
                 when NamedTuple
                   result = {} of String => Grant::Columns::Type
                   attrs.each { |k, v| result[k.to_s] = v }
                   result
                 else
                   return
                 end

    # Check reject_if
    if config[:reject_if] == :all_blank
      return if hash_attrs.all? { |k, v| k == "_destroy" || blank_value?(v) }
    end

    if rejector && rejector.call(hash_attrs)
      return
    end

    if config[:update_only] && !hash_attrs.has_key?("id") && !_grant_nested_saves_enabled?
      return
    end

    hash_attrs
  end

  private def blank_value?(value)
    value.nil? || (value.responds_to?(:empty?) && value.empty?)
  end

  private def should_destroy?(attrs : Hash(String, Grant::Columns::Type))
    return false unless val = attrs["_destroy"]?
    case val
    when Bool         then val
    when String       then val == "true" || val == "1"
    when Int32, Int64 then val == 1
    else                   false
    end
  end

  # Releases a form once all of it is stored. A rollback brings it back, unless
  # a newer submission has taken its place by then (#758).
  # collar: none, generated save callbacks finish the form. nested_attributes_spec.cr checks the last write and an empty replacement.
  private def finish_nested_submission : Nil
    submission = _nested_attributes_data
    return if submission.empty? || !Entry.finished?(submission)
    enlist_nested_submission(submission.dup) if Grant::Transaction.in_explicit_transaction?
    submission.clear
  end

  # A method of its own: a save without a submission allocates no closure.
  private def enlist_nested_submission(stored : Hash(String, Array(Entry))) : Nil
    Grant::Transaction.enlist_record_rollback_action(Proc(Nil).new { restore_nested_submission(stored) })
  end

  # Brings a released form back, except for what was submitted or dropped since.
  # collar: none, a rollback alone calls it. "a rollback" in submission_owner_spec.cr covers it.
  private def restore_nested_submission(stored : Hash(String, Array(Entry))) : Nil
    submission = _nested_attributes_data
    stored.each do |name, entries|
      submission[name] = entries if Ownership.waits_again?(submission.has_key?(name), _nested_dropped?(name))
    end
  end

  private def pending_nested_attributes(entries : Array(Entry)) : Array(Hash(String, Grant::Columns::Type))?
    pending = entries.compact_map(&.pending_copy)
    pending if entries.empty? || !pending.empty?
  end

  # Returns a detached view of the attributes left to store.
  def nested_attributes_data : Hash(String, Array(Hash(String, Grant::Columns::Type)))
    pending_by_name = {} of String => Array(Hash(String, Grant::Columns::Type))
    _nested_attributes_data.each do |name, entries|
      if pending = pending_nested_attributes(entries)
        pending_by_name[name] = pending
      end
    end
    pending_by_name
  end
end
