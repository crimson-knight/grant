# Single Table Inheritance (STI) for Grant.
#
# STI lets an entire class hierarchy share a single database table. A
# discriminator column (by default `type`) records which concrete class each
# row belongs to, so that loading a row instantiates the correct subclass.
#
# Enable STI on the *root* of the hierarchy by including `Grant::STI` and
# declaring the inheritance column:
#
# ```
# class Persona < Grant::Base
#   include Grant::STI
#
#   column id : Int64, primary: true
#   column type : String # the STI discriminator
#   column name : String
# end
#
# class AdminPersona < Persona
#   column access_level : Int32?
# end
#
# class MemberPersona < Persona
#   column membership_tier : String?
# end
# ```
#
# Subclasses inherit STI behaviour automatically — they do not include the
# module again. See `docs/single_table_inheritance.md` for the full guide.
#
# ## Design notes
#
# * **Root vs. subclass detection is real and compile-time.** `sti_root`
#   walks `{{@type.superclass}}` to the class that directly enabled STI;
#   `sti_subclass?` is simply `self != sti_root`. There is no runtime stub.
# * **`table_name` is inherited** by overriding it in every descendant to
#   delegate to its superclass, recursing to the root's table.
# * **Subclass queries filter by type including descendants** using a
#   compile-time descendant set drawn from the STI registry.
# * **Immutable type** is enforced with an explicit `@_sti_type_mutable`
#   flag — never `caller`/backtrace inspection.
module Grant::STI
  # Compile-time registry of every class that participates in STI, keyed by
  # its `sti_name` (the class name). Mirrors `Grant::Polymorphic`'s registry.
  REGISTERED_TYPES = {} of String => ASTNode

  # Registers an STI class for type resolution at compile time.
  macro register_sti_type(name, klass)
    # Stores a rooted path: the dispatch tables below expand inside `Grant`,
    # where an unrooted `Connection` would name `Grant::Connection`. The path is
    # resolved in an escaped block so it resolves at the call site (the model),
    # the scope the caller wrote it in.
    \{% Grant::STI::REGISTERED_TYPES[{{ name }}] = ({{ klass }}).resolve? ? parse_type("::#{({{ klass }}).resolve}") : {{ klass }} %}
  end

  # Raised when a `type` value in the database does not map to a registered
  # STI subclass.
  class SubclassNotFound < Grant::ErrorBase; end

  # Raised when code attempts to write the inheritance column directly on a
  # persisted record. Use `becomes!` to change a record's type.
  class ImmutableTypeError < Grant::ErrorBase; end

  # Raised when an STI type cast / conversion fails.
  class TypeCastingError < Grant::ErrorBase; end

  # Hook invoked when a root model does `include Grant::STI`.
  #
  # The root gets the STI class methods and instance methods, and — crucially —
  # an `inherited` macro that fires for *every* descendant so that subclasses
  # pick up the type-column delegation, table-name delegation, and registry
  # registration without re-including the module.
  macro included
    # Register the root itself in the STI registry.
    Grant::STI.register_sti_type({{ @type.name.stringify }}, ::{{ @type }})

    extend Grant::STI::ClassMethods
    include Grant::STI::InstanceMethods

    # Guard direct writes to the inheritance column on persisted records.
    # Defined ONCE on the root and inherited; `super` reaches the per-class
    # `Grant::Columns#write_attribute` (which correctly writes subclass-only
    # columns too — verified). New records may set the type (the auto-set
    # callback does), loads and `becomes` flip the mutability flag.
    def write_attribute(attribute_name : String | Symbol, value : Grant::Columns::Type)
      if attribute_name.to_s == self.class.inheritance_column
        unless new_record? || _sti_type_mutable?
          current = read_attribute(self.class.inheritance_column)
          raise Grant::STI::ImmutableTypeError.new(
            "Cannot change the inheritance column '#{attribute_name}' from " \
            "'#{current}' to '#{value}' on a persisted #{self.class.name}. " \
            "Use #becomes! to change a record's STI type."
          )
        end
      end
      super(attribute_name, value)
    end

    # Register the auto-set callback once on the root. Grant's callback runner
    # inherits this callback through the hierarchy, and the method reads the
    # concrete class's STI name when it runs.
    Grant::STI.register_type_callback

    # Mark this concrete class as the STI root for the hierarchy.
    def self.sti_root_class? : Bool
      true
    end

    # :nodoc:
    def self.__sti_model? : Bool
      true
    end

    # Polymorphic loader for base-class queries. A caller can restrict the
    # plan to visible columns and then read trailing sort keys itself.
    #
    # The row carries only the root's columns (the columns shared by every
    # member of the hierarchy). We read them with the standard sequential
    # reader into a fresh root instance, inspect the inheritance column, and —
    # when it names a subclass — re-home the already-read attributes onto a
    # correctly-typed subclass instance via `becomes`. Subclass-only columns
    # are not part of a base-class SELECT and therefore remain nil on the
    # returned instance (see the documented limitation in the STI guide).
    #
    # Defined on the root only; subclasses get the standard reader (see the
    # `inherited` hook), so subclass queries hydrate every column.
    def self.from_rs(result : ::DB::ResultSet, plan : Grant::ColumnPlan = __column_plan(result, adapter)) : self
      base = allocate_root_instance
      base.new_record = false
      base.from_rs result, plan
      base.after_find if base.responds_to?(:after_find)

      type_col = inheritance_column
      type_value = base.read_attribute(type_col)
      record = if type_value.nil? || type_value.to_s == sti_name
                 base
               else
                 Grant::STI.rehome_to_subclass(base, find_sti_class(type_value.to_s)).as(self)
               end
      Grant::STI.publish_instantiation(record)
      record
    end

    # :nodoc: allocate a plain root instance (the root itself is concrete).
    protected def self.allocate_root_instance : self
      Grant::Scoping.hydrating { new }
    end

    macro inherited
      # STI descendants share the root model's connection configuration and
      # table; the connection settings resolve through the superclass chain in
      # the base `inherited` macro.

      # Register every descendant for runtime type resolution. NOTE the escaped
      # interpolation below: this is a `macro inherited` nested inside `macro
      # included`, so an unescaped @type would resolve to the ROOT at
      # included-expansion time (registering the root repeatedly). Escaping
      # defers resolution to each subclass's own expansion.
      Grant::STI.register_sti_type(\{{@type.name.stringify}}, ::\{{@type}})

      # Annotations do not inherit in Crystal, so a subclass would otherwise
      # compute its own table name from its class name. Delegate to the
      # superclass instead, which recurses up to the STI root's table.
      def self.table_name : String
        ::\{{@type.superclass}}.table_name
      end

      # Subclasses are NOT the root.
      def self.sti_root_class? : Bool
        false
      end

      # Subclass reader. Reads the row with this subclass's own sequential
      # reader (its fields include all inherited columns, so this is complete
      # for rows of exactly this type). When the row's type column names a
      # *descendant* of this subclass (e.g. `AdminPersona.all` returning a
      # `SuperAdminPersona` row), the already-read shared attributes are
      # re-homed onto the descendant so the instance is correctly typed.
      # Descendant-only columns are not in this subclass's SELECT, so they stay
      # nil (the documented base-query limitation, applied at each level).
      def self.from_rs(result : ::DB::ResultSet, plan : Grant::ColumnPlan = __column_plan(result, adapter)) : self
        model = Grant::Scoping.hydrating { new }
        model.new_record = false
        model.from_rs result, plan
        model.after_find if model.responds_to?(:after_find)

        type_value = model.read_attribute(inheritance_column)
        record = model
        unless type_value.nil? || type_value.to_s == sti_name
          klass = find_sti_class(type_value.to_s)
          # Only re-home to a *descendant* of this class. A row of an unrelated
          # type can only appear here via `unscoped` (which drops the type
          # filter); such a row is returned typed as the queried class with its
          # shared columns, since the result collection is `Array(self)`.
          record = Grant::STI.rehome_to_subclass(model, klass).as(self) if klass <= self
        end
        Grant::STI.publish_instantiation(record)
        record
      end

    end
  end

  # Registers the root's before-save callback that auto-sets the inheritance
  # column on new records. The callback is inherited by STI descendants.
  #
  # NOTE: the `@_sti_type_mutable` ivar and accessors, plus the `write_attribute`
  # immutability guard, are defined ONCE on the root (and inherited) — see the
  # `included` hook. Re-declaring an annotated ivar in a subclass is a compile
  # error, and the guard works correctly through inheritance via `super`.
  macro register_type_callback
    before_save :__sti_ensure_type_column
  end

  module ClassMethods
    # Returns the name of the discriminator (type) column as a `String`,
    # defaulting to `"type"`.
    #
    # Override this method (or set it via the `sti` macro) to use a custom
    # column such as `"persona_type"`. Whatever it returns is the column Grant
    # reads to decide which subclass to instantiate, and writes when persisting a
    # new record.
    #
    # ```
    # Persona.inheritance_column      # => "type"
    # AdminPersona.inheritance_column # => "type" (inherited)
    # ```
    def inheritance_column : String
      "type"
    end

    # Returns the value stored in the inheritance column for this class as a
    # `String`, defaulting to the class name.
    #
    # This is the literal string written to the `inheritance_column` for records
    # of this class, and the value a query filters on for this subclass.
    #
    # ```
    # AdminPersona.sti_name # => "AdminPersona"
    # ```
    def sti_name : String
      name
    end

    # Returns the STI root class for this class — the ancestor that did
    # `include Grant::STI`.
    #
    # The root's direct superclass is `Grant::Base` (that is where STI was
    # enabled), so the root returns `self`; every deeper subclass delegates to
    # its superclass, recursing up to the root. This is real, compile-time
    # superclass walking — not a stub. (Return type is the root model class, not
    # annotated because each call site resolves to a different concrete class.)
    #
    # ```
    # AdminPersona.sti_root # => Persona
    # Persona.sti_root      # => Persona
    # ```
    def sti_root
      {% if @type.superclass.id == "Grant::Base" %}
        self
      {% else %}
        ::{{ @type.superclass }}.sti_root
      {% end %}
    end

    # Returns `true` when this class is an STI subclass (i.e. not the root),
    # `false` for the root itself.
    #
    # ```
    # Persona.sti_subclass?      # => false (the root)
    # AdminPersona.sti_subclass? # => true
    # ```
    def sti_subclass? : Bool
      self != sti_root
    end

    # Returns the base (root) class of the STI hierarchy — an alias for
    # `#sti_root`, provided for ActiveRecord familiarity.
    #
    # ```
    # MemberPersona.base_class # => Persona
    # ```
    def base_class
      sti_root
    end

    # The name stored in the type column of a polymorphic association pointing
    # at this class: the STI root's name, so every member of the hierarchy is
    # found through one association (ActiveRecord's `polymorphic_name`).
    def polymorphic_name : String
      sti_root.name
    end

    # Resolves a `type` column value (*type_name*) to its registered subclass and
    # returns that class. Raises `Grant::STI::SubclassNotFound` when no class is
    # registered for the value (e.g. the class is not yet required).
    #
    # Used internally by the polymorphic loaders, but also handy when you have a
    # raw type string and want the matching class. (Return type is a
    # `Grant::Base.class`; not annotated because the concrete subclass varies.)
    #
    # ```
    # Persona.find_sti_class("AdminPersona") # => AdminPersona
    # Persona.find_sti_class("Nope")         # raises Grant::STI::SubclassNotFound
    # ```
    def find_sti_class(type_name : String)
      klass = Grant::STI.find_sti_class_by_name(type_name)
      if klass.nil?
        raise Grant::STI::SubclassNotFound.new(
          "Single Table Inheritance failed to locate subclass '#{type_name}'. " \
          "Ensure the class is defined and required."
        )
      end
      klass
    end

    # Returns the `Array(String)` of `sti_name`s a query for this class should
    # match: this class itself plus all of its registered descendants (matching
    # ActiveRecord semantics). Computed at compile time from the full STI
    # registry via the resolver generated in `macro finished`.
    #
    # This is why `Persona.all` returns admins and members too, while
    # `AdminPersona.all` is restricted to admins (and any admin subclasses).
    #
    # ```
    # Persona.sti_names_for_query      # => ["Persona", "AdminPersona", "MemberPersona"]
    # AdminPersona.sti_names_for_query # => ["AdminPersona"]
    # ```
    def sti_names_for_query : Array(String)
      Grant::STI.descendant_names(name)
    end
  end

  module InstanceMethods
    # Explicit, opt-in mutability flag for the inheritance column. Default
    # false; flipped true only during DB load and `becomes`. No backtrace
    # inspection — see design notes. Declared once here and inherited.
    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    @_sti_type_mutable : Bool = false

    # :nodoc:
    def _sti_type_mutable=(value : Bool)
      @_sti_type_mutable = value
    end

    # :nodoc:
    def _sti_type_mutable? : Bool
      @_sti_type_mutable
    end

    # Auto-set the inheritance column on new records.
    private def __sti_ensure_type_column
      return unless new_record?
      col = self.class.inheritance_column
      if read_attribute(col).nil?
        write_attribute(col, self.class.sti_name)
      end
    end

    # After a polymorphic base-class load, snapshot the current attribute
    # values as the dirty-tracking baseline (the standard `from_rs` does this
    # for sequential loads; the polymorphic path must do it explicitly). The
    # copy went through the setters, which kept the new instance's `nil` and
    # default values as originals, so those are cleared first. A serialized
    # column keeps its loaded text, as after a sequential load.
    # :nodoc:
    def __sti_capture_loaded_state
      originals, pending, _ = dirty_tracking_hashes
      originals.clear
      pending.clear
      __capture_loaded_serialized_baselines
      capture_original_attributes
    end

    # Converts this record to another class in the same STI hierarchy,
    # in memory only. All attributes (including nil/false), dirty-tracking
    # state, `new_record`/`destroyed` flags, and the primary key are copied
    # faithfully. The returned instance carries the target class's type value.
    def becomes(klass : T.class) : T forall T
      became = klass.new
      __sti_copy_state_to(became)
      # Stamp the new type, bypassing the immutability guard.
      became._sti_type_mutable = true
      became.write_attribute(klass.inheritance_column, klass.sti_name)
      became._sti_type_mutable = false
      became
    end

    # Like `becomes`, but also persists the new type to the database via a
    # parameterized UPDATE (no string interpolation of values). The receiver's
    # own type column is updated in memory too.
    def becomes!(klass : T.class) : T forall T
      became = becomes(klass)

      unless new_record?
        col = klass.inheritance_column
        pk_name = self.class.primary_name
        sql = "UPDATE #{self.class.quoted_table_name} SET #{self.class.quote(col)} = ? WHERE #{self.class.quote(pk_name)} = ?"
        sql = Grant::QueryLogs.append(self.class.adapter.ensure_clause_template(sql))
        params = [klass.sti_name.as(Grant::Columns::Type), primary_key_value.as(Grant::Columns::Type)]

        self.class.mark_write_operation
        adapter = self.class.adapter
        adapter.open(sql, params, self.class.name) do |db|
          db.exec(sql, args: adapter.normalize_bind_values(params))
        end

        # Reflect the persisted change on the receiver as well.
        @_sti_type_mutable = true
        write_attribute(col, klass.sti_name)
        @_sti_type_mutable = false
      end

      became
    end

    # Copies all column attributes (preserving nil and false), dirty-tracking
    # state, and lifecycle flags from `self` to `target`.
    protected def __sti_copy_state_to(target)
      # Allow the type column to be written during the copy.
      target._sti_type_mutable = true

      self.class.fields.each do |field_name|
        next unless target.class.fields.includes?(field_name)
        value = read_attribute(field_name)
        # Faithful copy: write every value, including nil and false.
        target.write_attribute(field_name, value)
      end

      target._sti_type_mutable = false

      # Lifecycle flags.
      target.new_record = new_record?
      target.__sti_set_destroyed(destroyed?)

      # Dirty-tracking state. `__sti_copy_dirty_from` initializes the target's
      # tracking hashes itself.
      ensure_dirty_tracking_initialized
      target.__sti_copy_dirty_from(@original_attributes, @changed_attributes, @previous_changes)
    end

    # :nodoc: setter for the destroyed flag (no public setter exists).
    # :nodoc:
    def __sti_set_destroyed(value : Bool)
      @destroyed = value
    end

    # :nodoc: replaces this instance's dirty-tracking state with copies of the
    # provided hashes. Crystal has no `instance_variable_set`, so STI uses this
    # explicit helper to transplant state during `becomes`.
    def __sti_copy_dirty_from(
      original : Hash(String, Grant::Base::DirtyValue)?,
      changed : Hash(String, Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue))?,
      previous : Hash(String, Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue))?,
    )
      ensure_dirty_tracking_initialized
      @original_attributes = original.dup if original
      @changed_attributes = changed.dup if changed
      @previous_changes = previous.dup if previous
    end
  end

  # Generated after all types are known: the runtime type-name → class resolver
  # used by base-class polymorphic loading and `find_sti_class`.
  macro finished
    # Resolves a registered STI `type` value to its class, or nil if unknown.
    def self.find_sti_class_by_name(type_name : String) : Grant::Base.class | Nil
      case type_name
      {% for name, klass in REGISTERED_TYPES %}
      when {{ name }}
        {% if name.starts_with?("Validators::") || name.starts_with?("Spec::") %}
          nil
        {% else %}
          {{ klass }}
        {% end %}
      {% end %}
      else
        nil
      end
    end

    # True when `type_name` maps to a registered, non-spec STI class.
    def self.registered_sti_type?(type_name : String) : Bool
      !find_sti_class_by_name(type_name).nil?
    end

    # Returns the `sti_name`s a query for the class named *class_name* should
    # match: the class itself plus every registered descendant. The descendant
    # relationships are resolved at compile time from the complete registry.
    def self.descendant_names(class_name : String) : Array(String)
      case class_name
      {% for outer_name, outer_klass in REGISTERED_TYPES %}
      when {{ outer_name }}
        {% descendants = [] of StringLiteral %}
        {% for inner_name, inner_klass in REGISTERED_TYPES %}
          {% if inner_klass.resolve <= outer_klass.resolve %}
            {% descendants << inner_name %}
          {% end %}
        {% end %}
        {{ descendants }} of String
      {% end %}
      else
        [class_name]
      end
    end

    # :nodoc:
    # Publishes `Events::Instantiation` for a record an STI reader built, named
    # after its final (possibly re-homed) class.
    def self.publish_instantiation(record : Grant::Base) : Nil
      Grant::Notifications.instrument(Grant::Events::Instantiation) do
        Grant::Events::Instantiation.new(record.class.name)
      end
    end

    # Re-homes an already-loaded base (root) instance onto a correctly-typed
    # subclass instance, preserving the loaded (persisted, non-dirty) state.
    #
    # Used by base-class queries: the root reads the row's shared columns into
    # a root instance, then this transplants those attributes onto the right
    # subclass so callers get `record.is_a?(AdminPersona)`. Subclass-only
    # columns are not present in a base-class SELECT, so they stay nil.
    def self.rehome_to_subclass(base : Grant::Base, klass : Grant::Base.class) : Grant::Base
      case klass.name
      {% for name, kl in REGISTERED_TYPES %}
      {% unless name.starts_with?("Validators::") || name.starts_with?("Spec::") %}
      when {{ name }}
        instance = {{ kl }}.new
        instance.new_record = false
        instance._sti_type_mutable = true
        # Copy every field the subclass shares with the loaded base instance,
        # preserving nil and false. These are loaded values, so an
        # `attr_readonly` column must not trip the assignment guard.
        instance.__assigning_loaded_attributes do
          {{ kl }}.fields.each do |f|
            if base.class.fields.includes?(f)
              instance.write_attribute(f, base.read_attribute(f))
            end
          end
        end
        instance._sti_type_mutable = false
        instance.__sti_capture_loaded_state
        instance.after_find if instance.responds_to?(:after_find)
        instance
      {% end %}
      {% end %}
      else
        raise Grant::STI::SubclassNotFound.new("Cannot build unregistered STI class #{klass.name}")
      end
    end
  end
end
