require "./strict_annotations"

module Grant
  # Loads associations for records that are already in memory, one query per
  # association level: this is what `includes`, `preload`, and `eager_load` run
  # after the main query, and what `Grant::Preloader` exposes directly.
  class AssociationLoader
    # Fetches the target records whose key column is in the given values. The
    # association macros build one per association, closing over the concrete
    # target class, the association scope, and the target's default scope.
    alias BatchLoader = Proc(Array(Grant::Columns::Type), Array(Grant::Base))

    # Runs one model's generated `_eager_batch_load` for records of that model.
    alias BatchDispatcher = Proc(Array(Grant::Base), String, Array(Grant::Query::WhereField)?, Bool)

    # A model's dispatcher and the test for records it can load (the model and
    # its STI subclasses).
    alias Dispatch = NamedTuple(handles: Proc(Grant::Base, Bool), call: BatchDispatcher)

    # Per-model dispatchers, published copy-on-write like the association
    # registry. A model is added by `enable`, which only code that can load
    # associations calls (`includes`/`preload`/`eager_load`, `Grant::Preloader`,
    # and the loaders the association macros generate for their targets). The
    # loader never calls `_eager_batch_load` through `Grant::Base`, so a query
    # without association loading does not make every model's loader reachable
    # to the compiler.
    @@dispatchers = {} of String => Dispatch
    @@dispatchers_mutex = Mutex.new

    # Makes *model* (and its STI subclasses) loadable by the association loader.
    # Idempotent and cheap after the first call.
    def self.enable(model : M.class) : Nil forall M
      return if @@dispatchers.has_key?(M.name)
      dispatch = {
        handles: ->(record : Grant::Base) : Bool { record.is_a?(M) },
        call:    ->(records : Array(Grant::Base), name : String, restriction : Array(Grant::Query::WhereField)?) : Bool {
          records.first.as(M)._eager_batch_load(records, name, restriction)
        },
      }
      @@dispatchers_mutex.synchronize do
        updated = @@dispatchers.dup
        updated[M.name] = dispatch
        @@dispatchers = updated
      end
    end

    # True when *model* was enabled (see `enable`).
    def self.enabled?(model : M.class) : Bool forall M
      @@dispatchers.has_key?(M.name)
    end

    # Loads *name* on *records* (all of one class) with the dispatcher enabled
    # for that class or an ancestor of it. Returns false when the association
    # is unknown to the model.
    def self.batch_load(records : Array(Grant::Base), name : String,
                        restriction : Array(Grant::Query::WhereField)? = nil) : Bool
      batch_load_base(base_records(records), name, restriction)
    end

    # The dispatcher Proc takes exactly Array(Grant::Base). Widen a concrete
    # model array once and reuse batches that already have the required type.
    private def self.base_records(records : Array(Grant::Base)) : Array(Grant::Base)
      return records if records.is_a?(Array(Grant::Base))
      Array(Grant::Base).new(records.size) { |index| records[index] }
    end

    @[TypeOnce]
    private def self.batch_load_base(batch : Array(Grant::Base), name : String,
                                     restriction : Array(Grant::Query::WhereField)? = nil) : Bool
      first = batch.first
      dispatch = @@dispatchers[first.class.name]? || @@dispatchers.each_value.find(&.[:handles].call(first))
      unless dispatch
        raise Grant::PreloadNotEnabledError.new(first.class.name)
      end
      dispatch[:call].call(batch, name, restriction)
    end

    # Loads every association in *associations* (recursively) on *records*.
    # Records that already have an association loaded are skipped for it, and
    # records of different classes (polymorphic or STI results) are loaded per
    # class. Raises `Grant::AssociationNotFoundError` for an unknown name.
    #
    # *restrictions* holds, per top-level association, WHERE conditions to add
    # to the query that loads it (see `Grant::Query::Builder#eager_load`).
    def self.load_associations(records : Array(Grant::Base), associations : Array(Grant::Includes),
                               restrictions : Hash(Symbol, Array(Grant::Query::WhereField))? = nil) : Nil
      return if records.empty? || associations.empty?
      load_associations_base(base_records(records), associations, restrictions)
    end

    @[TypeOnce]
    private def self.load_associations_base(records : Array(Grant::Base), associations : Array(Grant::Includes),
                                            restrictions : Hash(Symbol, Array(Grant::Query::WhereField))? = nil) : Nil
      return if records.empty? || associations.empty?

      associations.each do |association|
        if association.is_a?(Symbol)
          top_level_restriction = restrictions ? restrictions[association]? : nil
          load_single_association(records, association, top_level_restriction)
        elsif association.is_a?(Hash)
          association.each do |name, nested|
            top_level_restriction = restrictions ? restrictions[name]? : nil
            load_single_association(records, name, top_level_restriction)
            nested_records = records.flat_map { |record| extract_association_records(record, name) }
            load_associations_base(nested_records, nested)
          end
        end
      end
    end

    # Normalizes the argument forms `includes` accepts (`:a`, `[:a, :b]`,
    # `a: :b`, `a: {b: :c}`, hashes) into the recursive `Includes` list.
    def self.normalize(spec : Symbol) : Array(Grant::Includes)
      [spec.as(Grant::Includes)]
    end

    def self.normalize(spec : Array) : Array(Grant::Includes)
      list = [] of Grant::Includes
      spec.each { |item| list.concat(normalize(item)) }
      list
    end

    def self.normalize(spec : Hash | NamedTuple) : Array(Grant::Includes)
      list = [] of Grant::Includes
      spec.each do |name, nested|
        list << {name => normalize(nested)}.as(Grant::Includes)
      end
      list
    end

    # ---- batch distribution, called from the generated `_eager_batch_load` ----

    @[TypeOnce]
    # collar: none, the generated belongs_to loader calls it. decimal_key_lookup_spec.cr checks lookup by parent amount.
    def self.preload_belongs_to(records : Array(Grant::Base), name : String, foreign_key : String,
                                primary_key : String, loader : BatchLoader) : Nil
      key_values = key_values(records, foreign_key)
      lookup = {} of Grant::Columns::Type => Grant::Base
      unless key_values.empty?
        loader.call(key_values).each { |target| lookup[target.__read_key(primary_key)] = target }
      end
      inverse = singular_inverse(records, name)
      records.each do |record|
        target = lookup[record.__read_key(foreign_key)]?
        record.set_loaded_association(name, target)
        record._adopt_strict_loading(target, false)
        if target && inverse
          target.set_loaded_association(inverse, record)
        end
      end
    end

    @[TypeOnce]
    # collar: none, the generated collection loader calls it. decimal_key_lookup_spec.cr checks children grouped by owner amount.
    def self.preload_has(records : Array(Grant::Base), name : String, primary_key : String,
                         foreign_key : String, loader : BatchLoader, collection : Bool) : Nil
      owner_values = key_values(records, primary_key)
      grouped = {} of Grant::Columns::Type => Array(Grant::Base)
      unless owner_values.empty?
        loader.call(owner_values).each do |target|
          (grouped[target.__read_key(foreign_key)] ||= [] of Grant::Base) << target
        end
      end
      inverse = records.first?.try(&._association_inverse(name))
      records.each do |record|
        found = grouped[record.__read_key(primary_key)]?
        if collection
          targets = found || [] of Grant::Base
          record.set_loaded_association(name, targets)
          targets.each do |target|
            record._adopt_strict_loading(target, true)
            target.set_loaded_association(inverse, record) if inverse
          end
        else
          target = found.try(&.first?)
          record.set_loaded_association(name, target)
          record._adopt_strict_loading(target, false)
          target.set_loaded_association(inverse, record) if target && inverse
        end
      end
    end

    # Two hops: join rows whose *join_owner_key* matches the owners'
    # *owner_key*, then targets whose *target_key* matches the join rows'
    # *join_target_key*.
    @[TypeOnce]
    # collar: none, the generated through loader calls it. decimal_key_lookup_spec.cr checks matching both hops.
    def self.preload_through(records : Array(Grant::Base), name : String,
                             owner_key : String, join_owner_key : String,
                             join_target_key : String, target_key : String,
                             join_loader : BatchLoader, target_loader : BatchLoader,
                             collection : Bool) : Nil
      owner_values = key_values(records, owner_key)
      join_rows = owner_values.empty? ? [] of Grant::Base : join_loader.call(owner_values)
      join_by_owner = {} of Grant::Columns::Type => Array(Grant::Base)
      join_rows.each do |join_row|
        (join_by_owner[join_row.__read_key(join_owner_key)] ||= [] of Grant::Base) << join_row
      end
      target_values = key_values(join_rows, join_target_key)
      targets = target_values.empty? ? [] of Grant::Base : target_loader.call(target_values)
      targets_by_key = {} of Grant::Columns::Type => Array(Grant::Base)
      targets.each do |target|
        (targets_by_key[target.__read_key(target_key)] ||= [] of Grant::Base) << target
      end
      records.each do |record|
        associated = [] of Grant::Base
        join_by_owner[record.__read_key(owner_key)]?.try &.each do |join_row|
          key = join_row.__read_key(join_target_key)
          next if key.nil?
          targets_by_key[key]?.try { |found| associated.concat(found) }
        end
        if collection
          record.set_loaded_association(name, associated)
          associated.each { |target| record._adopt_strict_loading(target, true) }
        else
          target = associated.first?
          record.set_loaded_association(name, target)
          record._adopt_strict_loading(target, false)
        end
      end
    end

    @[TypeOnce]
    # collar: none, the generated polymorphic loader calls it. polymorphic_preload_spec.cr checks each parent type.
    def self.preload_polymorphic_belongs_to(records : Array(Grant::Base), name : String, foreign_key : String,
                                            type_column : String, primary_key : String?) : Nil
      ids_by_type = {} of String => Array(Grant::Columns::Type)
      records.each do |record|
        type_name = record.read_attribute(type_column)
        target_id = record.__read_key(foreign_key)
        if type_name.is_a?(String) && !target_id.nil?
          (ids_by_type[type_name] ||= [] of Grant::Columns::Type) << target_id
        end
      end
      # A String foreign key can name a UUID, integer or decimal. Use the
      # target's declaration for both sides of each lookup.
      models = {} of String => Grant::Base.class
      lookup = {} of Tuple(String, Grant::Columns::Type) => Grant::Base
      ids_by_type.each do |type_name, ids|
        Grant::Polymorphic.load_polymorphic_batch(type_name, primary_key, ids.uniq).each do |target|
          models[type_name] = target.class
          column = primary_key || target.class.primary_name || next
          key = target.__read_key(column)
          lookup[{type_name, polymorphic_key(target.class, primary_key, key)}] = target
        end
      end
      records.each do |record|
        type_name = record.read_attribute(type_column)
        target_id = record.__read_key(foreign_key)
        target = if type_name.is_a?(String) && !target_id.nil? && (model = models[type_name]?)
                   lookup[{type_name, polymorphic_key(model, primary_key, target_id)}]?
                 end
        record.set_loaded_association(name, target)
        record._adopt_strict_loading(target, false)
      end
    end

    # Restricts *relation* to rows whose *column* is in *values*. The query
    # builder takes homogeneous lists, so the (uniform) key values are narrowed
    # to their concrete type first; lists longer than
    # `Grant.settings.in_clause_limit` are chunked by the builder.
    def self.where_in(relation : Grant::Query::Builder(M), column : String,
                      values : Array(Grant::Columns::Type)) : Grant::Query::Builder(M) forall M
      if M.__decimal_lookup?(column)
        relation.and_in(column, values)
      elsif narrowed = narrow_in_values(values)
        relation.where(column, :in, narrowed)
      else
        relation.where("1 = 0")
      end
    end

    # collar: none, preload_polymorphic_belongs_to calls it. decimal_primary_key_spec.cr checks a string ID against a decimal.
    private def self.polymorphic_key(model : Grant::Base.class, column : String?, key : Grant::Columns::Type) : Grant::Columns::Type
      column ? model.__stored_key(column, key) : model.__key_identity(key)
    end

    @[TypeOnce]
    private def self.narrow_in_values(values : Array(Grant::Columns::Type)) : Grant::Columns::Type
      # The checked casts enforce homogeneous keys and preserve Crystal's
      # TypeCastError (including the offending type and source location).
      first = values.first?
      return if first.nil?
      if first.is_a?(Int64)
        homogeneous_keys(values, Int64)
      elsif first.is_a?(Int32)
        homogeneous_keys(values, Int32)
      elsif first.is_a?(Int16)
        homogeneous_keys(values, Int16)
      elsif first.is_a?(String)
        homogeneous_keys(values, String)
      elsif first.is_a?(UUID)
        homogeneous_keys(values, UUID)
      else
        raise ArgumentError.new("Cannot load associations by #{first.class} keys")
      end
    end

    private def self.homogeneous_keys(values : Array(Grant::Columns::Type), key_type : T.class) : Array(T) forall T
      values.map do |key_value|
        key_value.as?(T) || raise TypeCastError.new("Cast from #{key_value.class} to #{key_type} failed, at #{__FILE__}:#{__LINE__}")
      end
    end

    # Distinct non-nil values of *key* across *records*, in first-seen order.
    @[TypeOnce]
    # collar: none, the association preloaders call it. decimal_key_lookup_spec.cr checks typed foreign keys.
    def self.key_values(records : Array(Grant::Base), key : String) : Array(Grant::Columns::Type)
      seen = Set(Grant::Columns::Type).new
      values = [] of Grant::Columns::Type
      records.each do |record|
        value = record.__read_key(key)
        values << value if !value.nil? && seen.add?(value)
      end
      values
    end

    @[TypeOnce]
    private def self.load_single_association(records : Array(Grant::Base), association_name : Symbol,
                                             restriction : Array(Grant::Query::WhereField)? = nil) : Nil
      records.group_by(&.class).each_value do |group|
        pending = group.reject(&.association_loaded?(association_name))
        next if pending.empty?
        # Delegate to the per-model instance method generated in
        # `Grant::EagerLoading`, which knows the concrete target classes.
        unless batch_load_base(pending, association_name.to_s, restriction)
          raise Grant::AssociationNotFoundError.new(pending.first.class.name, association_name.to_s)
        end
      end
    end

    # The inverse of a `belongs_to`, when it is a `has_one` on the target
    # (a `has_many` has no single record to point back at).
    @[TypeOnce]
    private def self.singular_inverse(records : Array(Grant::Base), name : String) : String?
      owner = records.first? || return
      reflection = Grant::AssociationRegistry.reflection(owner.class.name, name) || return
      inverse = reflection.inverse_of || return
      inverse.has_one? ? inverse.name : nil
    end

    @[TypeOnce]
    private def self.extract_association_records(record : Grant::Base, association_name : Symbol) : Array(Grant::Base)
      data = record.get_loaded_association(association_name)
      if data.is_a?(Array(Grant::Base))
        data
      elsif data.is_a?(Grant::Base)
        [data]
      else
        [] of Grant::Base
      end
    end
  end

  # Loads associations on records that are already in memory (ActiveRecord's
  # `ActiveRecord::Associations::Preloader`). Associations that are already
  # loaded on a record are not queried again.
  #
  # ```
  # users = User.all.to_a
  # Grant::Preloader.new(users, [:posts, {comments: [:author]}]).call
  # users.first.posts # no query
  # ```
  class Preloader
    getter records : Array(Grant::Base)
    getter associations : Array(Grant::Includes)

    def initialize(records : Array(T), *associations, **nested_associations) forall T
      {% for model in T.union_types %}
        Grant::AssociationLoader.enable(::{{ model }})
      {% end %}
      @records = [] of Grant::Base
      records.each { |record| @records << record }
      @associations = [] of Grant::Includes
      associations.each { |spec| @associations.concat(Grant::AssociationLoader.normalize(spec)) }
      @associations.concat(Grant::AssociationLoader.normalize(nested_associations)) unless nested_associations.empty?
    end

    # Runs the loading and returns the records.
    @[TypeOnce]
    def call : Array(Grant::Base)
      Grant::AssociationLoader.load_associations(@records, @associations)
      @records
    end
  end
end
