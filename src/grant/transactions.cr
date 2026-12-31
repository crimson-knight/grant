require "./exceptions"

module Grant
  # Raised when a destroyed record is asked to write to the database again
  # (`save`, `update`, `touch`, `update_columns`, `increment!`, `destroy`).
  # A destroyed record is frozen: it stays readable but can no longer persist.
  #
  # Mirrors the `FrozenError` ActiveRecord raises for a destroyed record.
  class RecordDestroyedError < ErrorBase
    def initialize(model_name : String, action : String) : Nil
      super("Cannot #{action} a destroyed #{model_name}")
    end
  end
end

module Grant::Bulk
  # An import adapter reads attributes by string key, which gives the model
  # value. Supply the same storage units as a structured assignment instead.
  # :nodoc:
  record DecimalImportRow(Model), model : Model do
    delegate set_timestamps, to_h, to: @model

    # Reads one declared value in database units.
    # collar: none, the import adapters call it. decimal_roads_spec.cr checks all import modes.
    def read_attribute(field : String) : Grant::Columns::Type
      Model.__decimal_operand(field, @model.read_attribute(field))
    end
  end
end

module Grant::Transactions
  # Opt-out macro: `partial_updates false` makes `save` write every column of
  # an existing record again, as older Grant versions did.
  macro partial_updates(value)
    def self.partial_updates? : Bool
      {{ value }}
    end
  end

  # Raises `Grant::RecordDestroyedError` for a destroyed record.
  private def guard_not_destroyed!(action : String) : Nil
    raise Grant::RecordDestroyedError.new(self.class.name, action) if destroyed?
  end

  # Instance-level write guard: raises Grant::Transaction::ReadOnlyError
  # when the model class has prevent_writes active for the current fiber.
  private def guard_writes!
    self.class.guard_writes!
  end

  module ClassMethods
    # True unless the model declared `partial_updates false`. When true an
    # `UPDATE` writes only the columns that changed.
    def partial_updates? : Bool
      true
    end

    # False when the model has an `Array` column that in-place mutation
    # detection does not watch: `post.tags << "x"` never reaches dirty
    # tracking, so a partial update could silently drop it. Such models keep
    # writing every column until they declare `detect_mutation`.
    #
    # :nodoc:
    def __partial_update_safe? : Bool
      {% begin %}
        {% array_columns = @type.instance_vars.select { |ivar| ivar.annotation(Grant::Column) && ivar.type.union_types.any?(&.name.starts_with?("Array(")) }.map(&.name.stringify) %}
        {% if array_columns.empty? %}
          true
        {% else %}
          watched = mutation_detected_attributes
          {{ array_columns }}.all? { |column_name| watched.includes?(column_name) }
        {% end %}
      {% end %}
    end

    # Deletes **every** row from the model's table with a single `DELETE FROM`.
    #
    # This bypasses callbacks and validations entirely — it issues one SQL
    # statement and does not load or instantiate any records. Use it for fast
    # test teardown or truncation, not for normal record removal (use
    # `#destroy` for callback-aware deletion).
    #
    # Returns `nil`.
    #
    # ```
    # class User < Grant::Base
    #   column id : Int64, primary: true
    #   column email : String
    # end
    #
    # User.clear # => deletes all users, runs no callbacks
    # User.count # => 0
    # ```
    def clear
      guard_writes!
      query = current_scope
      if !_unscoped? && (_has_default_scope? || (__sti_model? && !sti_root_class?))
        query.delete_all
      else
        adapter.clear table_name
      end
    end

    # Builds a new record from the given keyword attributes and attempts to save
    # it to the database. Returns the new record instance (an instance of the
    # model class).
    #
    # **NOTE**: The returned object is yielded back even when the save failed
    # (e.g. validation errors). The save status is **not** signalled by the
    # return value — inspect `record.errors` / `record.persisted?`, or use
    # `#create!` to raise on failure.
    #
    # ```
    # class User < Grant::Base
    #   column id : Int64, primary: true
    #   column email : String
    #   column age : Int32?
    # end
    #
    # user = User.create(email: "ada@example.com", age: 36)
    # user.persisted? # => true (when the save succeeded)
    # user.id         # => 1
    # ```
    def create(**args) : self
      create(args.to_h)
    end

    # Builds a new record from the *args* hash and attempts to save it to the
    # database. Returns the new record instance.
    #
    # Pass `skip_timestamps: true` to leave `created_at`/`updated_at` untouched
    # (useful when importing historical data). As with the keyword overload, the
    # record is returned regardless of save success — check `record.errors`.
    #
    # ```
    # User.create({"email" => "ada@example.com"})
    # User.create({"email" => "seed@example.com"}, skip_timestamps: true)
    # ```
    def create(args, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : self
      guard_writes!
      instance = new
      instance.set_attributes(args.to_h.transform_keys(&.to_s))
      instance.save(skip_timestamps: skip_timestamps, context: context)
      instance
    end

    # Builds a new record from the given keyword attributes and saves it,
    # **raising** `Grant::RecordNotSaved` if the save fails (e.g. a validation
    # error). On success, returns the persisted record instance.
    #
    # Use this (over `#create`) when a failed save should halt control flow
    # rather than return an invalid record.
    #
    # ```
    # class User < Grant::Base
    #   column id : Int64, primary: true
    #   column email : String
    #   validate :email, "is required", &.email.presence
    # end
    #
    # user = User.create!(email: "ada@example.com") # => persisted User
    # User.create!(email: "")                       # raises Grant::RecordNotSaved
    # ```
    def create!(**args) : self
      create!(args.to_h)
    end

    # Builds a new record from the *args* hash and saves it, raising
    # `Grant::RecordNotSaved` if the save fails. Returns the persisted record.
    #
    # Pass `skip_timestamps: true` to leave `created_at`/`updated_at` untouched.
    #
    # ```
    # User.create!({"email" => "ada@example.com"})
    # ```
    def create!(args, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : self
      guard_writes!
      instance = new
      instance.set_attributes(args.to_h.transform_keys(&.to_s))

      unless instance.save(skip_timestamps: skip_timestamps, context: context)
        if instance.errors.empty?
          instance.errors << Grant::Error.new(:base, "Save was halted before the record was persisted.")
        end
        raise instance.save_failure_error
      end

      instance
    end

    # Only SQLite needs to turn these model amounts into coefficients.
    # collar: none, the three import overloads pass this slice into the adapter. decimal_comparison_spec.cr checks the public calls.
    private def __import_rows(records : Array(self)) : Array(self) | Array(Grant::Bulk::DecimalImportRow(self))
      {% if @type.instance_vars.any? { |var| (ann = var.annotation(Grant::Column)) && ann[:exact_decimal] } %}
        if adapter.sqlite?
          return records.map { |record| Grant::Bulk::DecimalImportRow(self).new(record) }
        end
      {% end %}
      records
    end

    # Check the last record before inserting the first batch.
    private def __check_import_currencies(records : Array(self) | Grant::Collection(self)) : Nil
      {% if @type.instance_vars.any? { |column| column.has_default_value? && (ann = column.annotation(Grant::Column)) && ann[:money_currency] } %}
        records.each(&.__check_default_currency)
      {% end %}
    end

    # Bulk-inserts every record in *model_array* using batched `INSERT`
    # statements — far faster than calling `#save` per record.
    #
    # All elements must be instances of this model class. `before_save` /
    # `before_create` and `after_create` / `after_save` callbacks run per record,
    # but **validations are not run** and invalid records are not skipped at the
    # ORM level (database constraint violations still raise). Each
    # `batch_size`-sized slice is sent as one multi-row `INSERT`; the default
    # batch size is the whole array (one statement).
    #
    # Raises `DB::Error` on a failed insert (and re-raises
    # `Grant::Transaction::ReadOnlyError` if writes are blocked). The return
    # value is the iterated *model_array* and should not be relied upon.
    #
    # ```
    # class User < Grant::Base
    #   column id : Int64, primary: true
    #   column email : String
    # end
    #
    # users = (1..1000).map { |i| User.new(email: "user#{i}@example.com") }
    # User.import(users)                  # one INSERT for all 1000 rows
    # User.import(users, batch_size: 100) # ten INSERTs of 100 rows each
    # ```
    def import(model_array : Array(self) | Grant::Collection(self), batch_size : Int32 = model_array.size) : Nil
      guard_writes!
      __check_import_currencies(model_array)
      {% begin %}
        {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
        {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
        {% ann = primary_key.annotation(Grant::Column) %}
        fields_duplicate = fields.dup
        model_array.each_slice(batch_size, true) do |slice|
          slice.each do |i|
            i.before_save
            i.before_create
            i.__prepare_currency_defaults
          end
          adapter.import(table_name, {{ primary_key.name.stringify }}, {{ ann[:auto] }}, fields_duplicate, __import_rows(slice))
          slice.each do |i|
            i.after_create
            i.after_save
          end
        end
      {% end %}
    rescue ex : Grant::Transaction::ReadOnlyError | Grant::StatementInvalid
      raise ex
    rescue err
      raise DB::Error.new(err.message, cause: err)
    end

    # Bulk-inserts *model_array* as an upsert: when a row collides with an
    # existing primary/unique key, the columns named in *columns* are updated
    # instead of the insert failing (an `ON DUPLICATE KEY UPDATE` / `ON CONFLICT
    # DO UPDATE`-style operation, depending on adapter).
    #
    # Pass `update_on_duplicate: true` and the list of *columns* to overwrite on
    # conflict. Callbacks run as in the basic `#import`; validations do not.
    #
    # ```
    # class User < Grant::Base
    #   column id : Int64, primary: true
    #   column email : String
    #   column age : Int32?
    # end
    #
    # users = [User.new(id: 1_i64, email: "ada@example.com", age: 37)]
    # # If a user with id 1 already exists, overwrite only its age column:
    # User.import(users, update_on_duplicate: true, columns: ["age"])
    # ```
    def import(model_array : Array(self) | Grant::Collection(self), update_on_duplicate : Bool, columns : Array(String), batch_size : Int32 = model_array.size) : Nil
      guard_writes!
      __check_import_currencies(model_array)
      columns = columns.dup
      __pair_money_update!(columns)
      {% begin %}
        {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
        {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
        {% ann = primary_key.annotation(Grant::Column) %}
        fields_duplicate = fields.dup
        model_array.each_slice(batch_size, true) do |slice|
          slice.each do |i|
            i.before_save
            i.before_create
            i.__prepare_currency_defaults
          end
          adapter.import(table_name, {{ primary_key.name.stringify }}, {{ ann[:auto] }}, fields_duplicate, __import_rows(slice), update_on_duplicate: update_on_duplicate, columns: columns)
          slice.each do |i|
            i.after_create
            i.after_save
          end
        end
      {% end %}
    rescue ex : Grant::Transaction::ReadOnlyError | Grant::StatementInvalid
      raise ex
    rescue err
      raise DB::Error.new(err.message, cause: err)
    end

    # Bulk-inserts *model_array*, silently skipping rows that would violate a
    # primary/unique key (an `INSERT IGNORE` / `ON CONFLICT DO NOTHING`-style
    # operation, depending on adapter).
    #
    # Pass `ignore_on_duplicate: true` to drop colliding rows instead of raising.
    # Callbacks run as in the basic `#import`; validations do not.
    #
    # ```
    # class User < Grant::Base
    #   column id : Int64, primary: true
    #   column email : String
    # end
    #
    # users = [User.new(id: 1_i64, email: "ada@example.com")]
    # # If id 1 already exists, this row is skipped rather than raising:
    # User.import(users, ignore_on_duplicate: true)
    # ```
    def import(model_array : Array(self) | Grant::Collection(self), ignore_on_duplicate : Bool, batch_size : Int32 = model_array.size) : Nil
      guard_writes!
      __check_import_currencies(model_array)
      {% begin %}
        {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
        {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
        {% ann = primary_key.annotation(Grant::Column) %}
        fields_duplicate = fields.dup
        model_array.each_slice(batch_size, true) do |slice|
          slice.each do |i|
            i.before_save
            i.before_create
            i.__prepare_currency_defaults
          end
          adapter.import(table_name, {{ primary_key.name.stringify }}, {{ ann[:auto] }}, fields_duplicate, __import_rows(slice), ignore_on_duplicate: ignore_on_duplicate)
          slice.each do |i|
            i.after_create
            i.after_save
          end
        end
      {% end %}
    rescue ex : Grant::Transaction::ReadOnlyError | Grant::StatementInvalid
      raise ex
    rescue err
      raise DB::Error.new(err.message, cause: err)
    end
  end

  # A typed default bypasses the setter that checks the fixed currency.
  # :nodoc:
  # collar: none, called before save or import. decimal_comparison_spec.cr checks a later invalid batch.
  def __check_default_currency : Nil
    {% for column in @type.instance_vars %}
      {% if column.has_default_value? && (ann = column.annotation(Grant::Column)) && ann[:money_currency] %}
        Grant::Bulk::MoneyWrite.check_fixed!({{ column.name.stringify }}, @{{ column.id }}.try(&.currency.code), {{ ann[:money_currency] }})
      {% end %}
    {% end %}
  end

  # Supplies companion codes for defaults before save or import.
  # :nodoc:
  # collar: none, save and import call this on a new record. decimal_roads_spec.cr exercises both.
  def __prepare_currency_defaults : Nil
    # A typed default initializes the instance variable without the setter
    # that normally supplies the companion currency.
    {% for column in @type.instance_vars %}
      {% if column.has_default_value? && (definition = column.annotation(Grant::Column)) && definition[:money] && !definition[:money_currency] %}
        # Currency belongs to the Money value at every precision.
        @{{ column.id }}_currency = @{{ column.id }}.try(&.currency.code)
      {% end %}
    {% end %}
  end

  # collar: none, save and create! call it. decimal_primary_key_spec.cr checks the key on insert.
  private def __create(skip_timestamps : Bool = false)
    {% begin %}
      {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
      {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
      # Composite keys handled by CompositePrimaryKey module
      {% if @type.instance_vars.select { |ivar| ann = ivar.annotation(Grant::Column); ann && ann[:primary] }.size > 1 %}
        # Skip standard implementation for composite keys
        return if self.class.responds_to?(:composite_primary_key?) && self.class.composite_primary_key?
      {% end %}
      {% ann = primary_key.annotation(Grant::Column) %}

      Grant::Logs::Model.debug { "Creating record - #{self.class.name}" }

      set_timestamps unless skip_timestamps || !self.class.record_timestamps?
      fields = self.class.content_fields.dup
      params = content_values

      if value = @{{primary_key.name.id}}
        fields << {{primary_key.name.stringify}}
        params << self.class.__stored_key({{primary_key.name.stringify}}, value)
      end

      {% if primary_key.type == Int32? && ann[:auto] == true %}
        if @{{primary_key.name.id}}
          self.class.adapter.insert(self.class.table_name, fields, params, lastval: nil)
        else
          @{{primary_key.name.id}} = self.class.adapter.insert(self.class.table_name, fields, params, lastval: {{primary_key.name.stringify}}).to_i32
        end
      {% elsif primary_key.type == Int64? && ann[:auto] == true %}
        if @{{primary_key.name.id}}
          self.class.adapter.insert(self.class.table_name, fields, params, lastval: nil)
        else
          @{{primary_key.name.id}} = self.class.adapter.insert(self.class.table_name, fields, params, lastval: {{primary_key.name.stringify}})
        end
      {% elsif primary_key.type == UUID? && ann[:auto] == true %}
          # if the primary key has not been set, then do so

          unless fields.includes?({{primary_key.name.stringify}})
            _uuid = {% if ann[:uuid_version] == :v7 %}UUID.v7{% else %}UUID.random{% end %}
            @{{primary_key.name.id}} = _uuid
            params << _uuid
            fields << {{primary_key.name.stringify}}
          end
          self.class.adapter.insert(self.class.table_name, fields, params, lastval: nil)
      {% elsif ann[:auto] == true %}
        {% raise "Failed to define #{@type.name}#save: Primary key must be Int(32|64) or UUID, or set `auto: false` for natural keys.\n\n  column #{primary_key.name} : #{primary_key.type}, primary: true, auto: false\n" %}
      {% else %}
        if @{{primary_key.name.id}}
          self.class.adapter.insert(self.class.table_name, fields, params, lastval: nil)
        else
          message = "Primary key('{{primary_key.name}}') cannot be null"
          errors << Grant::Error.new({{primary_key.name.stringify}}, message)
          raise DB::Error.new
        end
      {% end %}
    {% end %}
  rescue err : Grant::Transaction::ReadOnlyError
    raise err
  rescue err : DB::Error | Grant::StatementInvalid
    Grant::Logs::Model.error { "Failed to create record - #{self.class.name} - #{err.message}" }
    raise err
  rescue err
    Grant::Logs::Model.error { "Failed to create record - #{self.class.name} - #{err.message}" }
    raise DB::Error.new(err.message, cause: err)
  else
    self.new_record = false

    {% begin %}
      {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
      Grant::Logs::Model.debug { "Record created - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }
    {% end %}
  end

  private def __update(skip_timestamps : Bool = false)
    return if __update_with_optimistic_lock(skip_timestamps)

    {% begin %}
    {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
    {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
    {% ann = primary_key.annotation(Grant::Column) %}

    # Record-level read-only guard: a record flagged via `#readonly!` (or loaded
    # through a read-only relation) cannot be persisted. Mirrors AR.
    raise Grant::ReadOnlyRecordError.new("#{self.class.name} is marked as read only") if readonly?

    Grant::Logs::Model.debug { "Updating record - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }

    fields = self.class.content_fields.dup
    params = content_values + [@{{primary_key.name.id}}]

    if self.class.partial_updates? && self.class.__partial_update_safe?
      changed_columns = __changed_column_names
      if changed_columns.empty?
        Grant::Logs::Model.debug { "Skipping update, nothing changed - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }
        return
      end
      if !skip_timestamps && self.class.record_timestamps?
        set_timestamps(mode: :update)
        params = content_values + [@{{primary_key.name.id}}]
        self.class.update_timestamp_columns.each { |column_name| changed_columns << column_name unless changed_columns.includes?(column_name) }
      end
      # Keep only the columns that changed (plus the update timestamp).
      kept_fields = [] of String
      kept_params = [] of Grant::Columns::Type
      fields.each_with_index do |field_name, index|
        if changed_columns.includes?(field_name)
          kept_fields << field_name
          kept_params << params[index]
        end
      end
      kept_params << @{{primary_key.name.id}}
      fields = kept_fields
      params = kept_params
    elsif !skip_timestamps && self.class.record_timestamps?
      set_timestamps(mode: :update)
      params = content_values + [@{{primary_key.name.id}}]
    end

    # Do not update creation timestamps on update
    Grant::Timestamps::CREATED_COLUMNS.each do |created_column|
      if created_index = fields.index(created_column)
        fields.delete_at created_index
        params.delete_at created_index
      end
    end

    # Exclude any columns declared with `attr_readonly` — they are writable on
    # create, but ignored on update (mirrors ActiveRecord).
    self.class.readonly_attributes.each do |readonly_field|
      if readonly_index = fields.index(readonly_field)
        fields.delete_at readonly_index
        params.delete_at readonly_index
      end
    end

    # Nothing left to write (only readonly or creation columns changed).
    return if fields.empty?

    begin
      __perform_row_update(fields, params, @{{primary_key.name.id}}.as(Grant::Columns::Type))

      Grant::Logs::Model.debug { "Record updated - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }
    rescue ex : Grant::TenantMismatchError | Grant::NoTenantError | Grant::StatementInvalid | Grant::Transaction::ReadOnlyError
      raise ex
    rescue err
      Grant::Logs::Model.error { "Failed to update record - #{self.class.name} [id: #{@{{primary_key.name.id}}}] - #{err.message}" }
      raise DB::Error.new(err.message, cause: err)
    end
  {% end %}
  end

  # Performs the row-level SQL UPDATE for `#__update` and `#update_columns`.
  # Overridden by `Grant::Scale::MultiTenancy#multitenant` so non-tenant models
  # avoid instantiating `Builder#update_all` and `Executor::Value` (`#exists?`).
  #
  # :nodoc:
  protected def __perform_row_update(fields : Array(String), params : Array(Grant::Columns::Type), primary_key_val : Grant::Columns::Type) : Nil
    # Full and partial saves put the WHERE key after the SET values. Only the
    # direct adapter needs storage units here. The tenant override passes the
    # original key to where, which converts it once in the tenant scope.
    params[-1] = self.class.__stored_key(self.class.primary_name, primary_key_val)
    self.class.adapter.update(self.class.table_name, self.class.primary_name, fields, params)
  end

  # Performs the row-level SQL DELETE for `#__destroy`. Overridden by
  # `Grant::Scale::MultiTenancy#multitenant`.
  #
  # :nodoc:
  protected def __perform_row_destroy(primary_key_val : Grant::Columns::Type) : Nil
    self.class.adapter.delete(self.class.table_name, self.class.primary_name, self.class.__stored_key(self.class.primary_name, primary_key_val))
  end

  # Performs the row-level SQL DELETE for `#delete` (no callbacks). Overridden
  # by `Grant::Scale::MultiTenancy#multitenant`.
  #
  # :nodoc:
  protected def __perform_row_delete_without_callbacks(primary_key_val : Grant::Columns::Type) : Nil
    self.class.adapter.delete_with_rows_affected(self.class.table_name, self.class.primary_name, self.class.__stored_key(self.class.primary_name, primary_key_val))
  end

  # Gives locking modules one place to replace the normal primary-key update
  # with an atomic conditional write. Returns true when the module performed
  # the update itself.
  protected def __update_with_optimistic_lock(skip_timestamps : Bool = false) : Bool
    false
  end

  # The write scope narrowed to this record's own row. Models keyed by a
  # composite primary key or `query_constraints` override it to carry every key
  # column (see `Grant::CompositePrimaryKey::Transactions`).
  protected def __row_key_scope
    scope = self.class.__multitenant? ? self.class.__tenant_write_scope : self.class.unscoped
    scope.where(self.class.primary_name, :eq, primary_key_value.as(Grant::Columns::Type))
  end

  # Names of the columns a partial update must write: everything dirty tracking
  # reports as changed, plus serialized columns whose raw value no longer
  # matches what was loaded (an object mutated in place is only re-serialized
  # by a `before_save` hook, so setters never saw it).
  private def __changed_column_names : Array(String)
    names = changed
    baselines = @original_attributes
    self.class.content_fields.each do |column_name|
      next unless column_name.starts_with?("_serialized_")
      next if names.includes?(column_name)
      names << column_name unless baselines.try(&.[column_name]?) == read_attribute(column_name).as(Grant::Base::DirtyValue)
    end
    names
  end

  private def __destroy
    {% begin %}
    {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
    {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
    {% ann = primary_key.annotation(Grant::Column) %}

    Grant::Logs::Model.debug { "Destroying record - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }

    __perform_row_destroy(@{{primary_key.name.id}}.as(Grant::Columns::Type))
    @destroyed = true

    Grant::Logs::Model.debug { "Record destroyed - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }
  {% end %}
  end

  # Persists the record to the database, returning `true` on success and `false`
  # on failure. On failure, `#errors` is populated with the reasons.
  #
  # Works for both new and existing records: a new record (`new_record?`) is
  # `INSERT`ed, an existing one is `UPDATE`d. Lifecycle callbacks
  # (`before_save`/`after_create`/`after_update`/`after_save`, plus commit
  # callbacks inside a transaction) run around the write. The operation is
  # transactional, so an abort from any save callback rolls the write back.
  #
  # - `validate: false` skips validations (the record is written even if
  #   invalid). Callbacks still run.
  # - `skip_timestamps: true` leaves `created_at`/`updated_at` untouched.
  # - `context:` (a Symbol or an Array of Symbols) selects the validation
  #   context; it defaults to `:create` for a new record and `:update`
  #   otherwise. Validators declared `on: :publish` run for
  #   `save(context: :publish)`, alongside those with no `on:`.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column email : String
  # end
  #
  # user = User.new(email: "ada@example.com")
  # user.save # => true; INSERTs a new row
  # user.email = "ada2@example.com"
  # user.save                  # => true; UPDATEs the existing row
  # user.save(validate: false) # write regardless of validation state
  # ```
  def save(*, validate : Bool = true, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : Bool
    previous = @_autosave_operation
    operation = previous && previous.take_over?(object_id) ? previous : Grant::Bulk::AutosaveCall::Operation.new
    @_autosave_operation = operation
    operation.saving << object_id
    _autosave_arrive(operation)
    guard_writes!
    guard_not_destroyed!("save")
    return true if self.class.suppressed?
    {% begin %}
    {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
    {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
    {% ann = primary_key.annotation(Grant::Column) %}

    @last_save_failed_validation = false
    @last_save_statement_error = nil
    save_succeeded = true
    save_failed = false
    failure_message : String? = nil
    # A save always gets its own savepoint when nested so a failed save undoes
    # only its own partial writes.
    save_transaction = Grant::Transaction::Options.new(requires_new: true, lazy_begin: true)

    enclosing_transaction = Grant::Transaction.current_state_for?(self.class.transaction_adapter)

    # Which operation a failed save's after_rollback belongs to, for `on:`.
    save_rollback_action = (@{{primary_key.name.id}} && !new_record?) ? Grant::CommitCallbacks::ACTION_UPDATE : Grant::CommitCallbacks::ACTION_CREATE

    Grant::Transaction.run_proc(self.class.transaction_adapter, save_transaction, -> : Nil {
      enlist_transaction_record

      begin
        if validate
          save_context = context || ((@{{primary_key.name.id}} && !new_record?) ? :update : :create)
          unless _autosave_valid?(operation, save_context)
            @last_save_failed_validation = true
            save_succeeded = false
            return
          end
        end

        __run_around_save do
          __before_save
          if @{{primary_key.name.id}} && !new_record?
            __run_around_update do
              __before_update
              __update(skip_timestamps: skip_timestamps)
              __after_update
              queue_commit_callback(:after_update_commit) if responds_to?(:queue_commit_callback)
            end
          else
            __run_around_create do
              __before_create
              __check_default_currency
              __prepare_currency_defaults
              __create(skip_timestamps: skip_timestamps)
              __after_create
              queue_commit_callback(:after_create_commit) if responds_to?(:queue_commit_callback)
            end
          end
          unless around_halted?
            operation.stored << object_id
            __after_save
            operation.finish(object_id)
          end
          queue_commit_callback(:after_commit) if responds_to?(:queue_commit_callback) && !around_halted?
          run_commit_callbacks if responds_to?(:run_commit_callbacks) && !around_halted?
        end
        save_succeeded = !around_halted?
      rescue ex : DB::Error | Grant::StatementInvalid | Grant::Callbacks::Abort
        # A deferred BEGIN that could not be sent is a failure of the
        # transaction itself, not of the save: it propagates exactly as an
        # eager BEGIN failure always did.
        if (state = Grant::Transaction.current_state?) && state.begin_failed?
          # `__create` and `__update` wrap a translated Grant error in a
          # `DB::Error`; hand back the original so callers see what an eager
          # BEGIN failure raised.
          original = ex.cause
          raise(original.is_a?(Grant::ErrorBase) ? original : ex)
        end

        save_failed = true
        @last_save_statement_error = ex.is_a?(Grant::StatementInvalid) ? ex : ex.cause.as?(Grant::StatementInvalid)
        if message = ex.message
          errors << Grant::Error.new(:base, message)
        end

        clear_commit_callbacks if responds_to?(:clear_commit_callbacks)
        Grant::Transaction.enqueue_pending_callback(
          Proc(Nil).new { },
          Proc(Nil).new { dispatch_rollback_callbacks(save_rollback_action) }
        )
        raise Grant::Transaction.error_that_ended?(enclosing_transaction, ex) || Grant::Transaction::Rollback.new
      end
    })

    if save_failed
      if message = failure_message
        Log.error { "Save Exception: #{message}" }

        {% begin %}
        {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
        Grant::Logs::Model.error { "Failed to save record - #{self.class.name} [id: #{@{{primary_key.name.id}}}] [new_record: #{new_record?}] - #{message}" }
        {% end %}
      end
      return false
    end

    save_succeeded
  {% end %}
  rescue error : Grant::RecordInvalid
    raise error unless operation && operation.refusal == error
    @last_save_failed_validation = true
    false
  ensure
    operation.try(&.saving.delete(object_id))
    @_autosave_operation = previous
  end

  # Persists the record like `#save`, but **raises** `Grant::RecordNotSaved`
  # instead of returning `false` when the save fails. Returns `true` on success.
  #
  # Use this when a failed save should abort the current flow (e.g. inside a
  # `transaction` so the failure triggers a rollback).
  #
  # ```
  # user = User.new(email: "ada@example.com")
  # user.save! # => true, or raises Grant::RecordNotSaved
  # ```
  def save!(*, validate : Bool = true, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : Bool
    save(validate: validate, skip_timestamps: skip_timestamps, context: context) || raise save_failure_error
  end

  # True while the most recent `#save` on this record stopped at validation, so
  # the bang methods can raise `Grant::RecordInvalid` rather than the more
  # general `Grant::RecordNotSaved`.
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  @last_save_failed_validation : Bool = false

  # The database error that stopped the most recent `#save`, already
  # translated (`Grant::RecordNotUnique`, `Grant::InvalidForeignKey`, ...).
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  @last_save_statement_error : Grant::StatementInvalid?

  # The exception the bang methods raise for the most recent failed save:
  # `Grant::RecordInvalid` for a validation failure, `Grant::RecordNotSaved`
  # for anything else (a callback abort, a database error recorded on the
  # record). Its message is always safe to build, even when no error was
  # recorded on the record.
  #
  # :nodoc:
  def save_failure_error : Grant::RecordNotSaved
    if @last_save_failed_validation
      Grant::RecordInvalid.new(self)
    else
      Grant::RecordNotSaved.new(self.class.name, self, @last_save_statement_error)
    end
  end

  # Assigns the given keyword attributes to the record and saves it, returning
  # `true` if the save succeeded and `false` otherwise. Runs validations and
  # callbacks (it is `#save` under the hood). On failure, see `#errors`.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column email : String
  #   column age : Int32?
  # end
  #
  # user = User.find!(1)
  # user.update(email: "new@example.com", age: 40) # => true
  # ```
  def update(**args) : Bool
    update(args.to_h)
  end

  # Assigns the attributes in the *args* hash to the record and saves it.
  # Returns `true` on success, `false` on failure.
  #
  # Pass `skip_timestamps: true` to leave `updated_at` untouched.
  #
  # ```
  # user.update({"email" => "new@example.com"})
  # user.update({"email" => "seed@example.com"}, skip_timestamps: true)
  # ```
  def update(args, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : Bool
    enlist_transaction_record
    set_attributes(args.to_h.transform_keys(&.to_s))

    save(skip_timestamps: skip_timestamps, context: context)
  end

  # Assigns the given keyword attributes and saves the record, **raising**
  # `Grant::RecordNotSaved` if the save fails. Returns `true` on success. Runs
  # validations and callbacks.
  #
  # ```
  # user = User.find!(1)
  # user.update!(email: "new@example.com") # => true, or raises Grant::RecordNotSaved
  # ```
  def update!(**args) : Bool
    update!(args.to_h)
  end

  # Assigns the attributes in the *args* hash and saves the record, raising
  # `Grant::RecordNotSaved` if the save fails. Returns `true` on success.
  #
  # Pass `skip_timestamps: true` to leave `updated_at` untouched.
  #
  # ```
  # user.update!({"email" => "new@example.com"})
  # ```
  def update!(args, skip_timestamps : Bool = false, context : (Symbol | Array(Symbol))? = nil) : Bool
    enlist_transaction_record
    set_attributes(args.to_h.transform_keys(&.to_s))

    save!(skip_timestamps: skip_timestamps, context: context)
  end

  # Updates a single attribute and persists the record, **skipping validations**
  # but still running callbacks (mirrors ActiveRecord's `update_attribute`).
  #
  # Returns `true` if the save succeeded, `false` otherwise. Because validations
  # are skipped, this writes even values a validator would reject — use it
  # deliberately.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column email : String
  # end
  #
  # user = User.find!(1)
  # user.update_attribute(:email, "new@example.com") # => true (even if validations would fail)
  # ```
  def update_attribute(name : Symbol | String, value) : Bool
    enlist_transaction_record
    write_attribute(name.to_s, value.as(Grant::Columns::Type))
    save(validate: false)
  end

  # Updates a single attribute and persists the record (skipping validations,
  # running callbacks), **raising** `Grant::RecordNotSaved` if the save fails.
  # Returns `true` on success.
  #
  # ```
  # user.update_attribute!(:email, "new@example.com") # => true, or raises
  # ```
  def update_attribute!(name : Symbol | String, value) : Bool
    update_attribute(name, value) || raise save_failure_error
  end

  # Updates the given columns directly in the database, **skipping validations,
  # callbacks, and timestamp updates**. The in-memory record is updated to match.
  #
  # Uses a parameterized `UPDATE` (no string interpolation of values). Returns
  # `true` on success. Raises if the record is a new (unsaved) record, has been
  # marked read-only, or no columns are given. Mirrors ActiveRecord's
  # `update_columns`.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column email : String
  # end
  #
  # user = User.find!(1)
  # user.update_columns(email: "direct@example.com") # => true, no callbacks fire
  # ```
  def update_columns(**args) : Bool
    update_columns(args.to_h)
  end

  # Updates a single column directly in the database, skipping validations,
  # callbacks and timestamps. Singular form of `#update_columns`; returns `true`
  # on success.
  #
  # ```
  # user.update_column(:email, "direct@example.com")
  # ```
  def update_column(name : Symbol | String, value : Grant::Columns::Type) : Bool
    columns = Grant::ModelArgs.new
    columns[name] = value
    update_columns(columns)
  end

  # Updates the given columns directly in the database (hash form). See the
  # keyword-argument overload above; *args* is a `Grant::ModelArgs`
  # (`Hash(String | Symbol, Grant::Columns::Type)`).
  #
  # ```
  # user.update_columns({"email" => "direct@example.com"})
  # ```
  def update_columns(args : Grant::ModelArgs) : Bool
    guard_writes!
    guard_not_destroyed!("update columns of")
    __ensure_current_tenant!
    raise Grant::ReadOnlyRecordError.new("#{self.class.name} is marked as read only") if readonly?
    raise "Cannot update columns on a new record object" unless persisted?
    raise ArgumentError.new("No columns given to update_columns") if args.empty?

    enlist_transaction_record

    {% begin %}
      {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
      {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}

      string_args = self.class.__direct_assignments(args)
      readonly_field = string_args.keys.find { |column_name| self.class.readonly_attributes.includes?(column_name) }
      if readonly_field
        raise Grant::ReadOnlyRecordError.new("#{self.class.name}##{readonly_field} is read only")
      end

      persisted_primary_key = @{{primary_key.name.id}}
      fields = [] of String
      params = [] of Grant::Columns::Type
      string_args.each do |column_name, value|
        # The generated writer validates the attribute type and tracks it.
        write_attribute(column_name, value.as(Grant::Columns::Type))
        fields << column_name
        params << read_attribute(column_name)
      end

      __ensure_current_tenant!
      self.class.mark_write_operation

      # Tenant writes propagate the scoped query's original exception and cause.
      # Only the direct adapter path wraps unexpected failures in DB::Error.
      if self.class.__multitenant?
        __perform_row_update(fields, params, persisted_primary_key)
        clear_dirty_tracking_for(fields)
        return true
      end

      # Tenant writes already bind through update_all. Direct writes still
      # have the model amounts returned by read_attribute.
      fields.each_with_index do |column_name, index|
        params[index] = self.class.__decimal_operand(column_name, params[index])
      end
      params << self.class.__stored_key(self.class.primary_name, persisted_primary_key)

      begin
        self.class.adapter.update(self.class.table_name, self.class.primary_name, fields, params)
        Grant::Logs::Model.debug { "Columns updated - #{self.class.name} [id: #{@{{primary_key.name.id}}}]" }
      rescue err : Grant::StatementInvalid
        Grant::Logs::Model.error { "Failed to update_columns - #{self.class.name} [id: #{persisted_primary_key}] - #{err.message}" }
        raise err
      rescue err
        Grant::Logs::Model.error { "Failed to update_columns - #{self.class.name} [id: #{persisted_primary_key}] - #{err.message}" }
        raise DB::Error.new(err.message, cause: err)
      end
      clear_dirty_tracking_for(fields)
    {% end %}

    true
  end

  # Increments the in-memory value of a numeric *field* by *by* (default `1`)
  # **without persisting**. Returns `self` so calls can be chained. A `nil`
  # current value is treated as the zero of the column's own type, so the sum
  # has that type. Raises if the field is non-numeric. A
  # `BigDecimal` column takes an integer, a float or a `BigDecimal` and holds
  # the exact sum, rounded to its `scale:` as on assignment.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column login_count : Int32
  # end
  #
  # user.increment(:login_count)        # +1 in memory only
  # user.increment(:login_count, by: 5) # +5 in memory only
  # user.save                           # persist the change
  # ```
  def increment(field : Symbol | String, by = 1) : self
    __add_to_attribute(field.to_s, by)
    self
  end

  # Returns the amount for the row, with the rule that rounds it. A pending
  # edit of a decimal is read before the assignment, which can clear it, and
  # becomes part of that amount.
  private def __add_to_attribute(attribute_name : String, by)
    self.class.__check_counter_name(attribute_name)
    current = read_attribute(attribute_name)
    raise ArgumentError.new("Cannot increment non-numeric attribute #{attribute_name}") unless current.is_a?(Number) || current.nil?
    {% if Grant::BIG_DECIMAL_SUPPORT %}
      if self.class.__decimal_declaration(attribute_name).kind.big?
        # The scale that the setter of this record rounds to now.
        scale = nil
        {% for ivar in @type.instance_vars %}
          {% if ivar.annotation(Grant::Column) && @type.has_method?("__decimal_scale_of_#{ivar.name}") %}
            scale = __decimal_scale_of_{{ ivar.name.id }} if attribute_name == {{ ivar.name.stringify }}
          {% end %}
        {% end %}
        decimal = Grant::Counters::DecimalColumn.for(scale, self.class.adapter)
        amount = Grant::Counters::DecimalColumn.amount(attribute_name, by)
        decimal.checked(amount) if decimal
        value = current.as?(BigDecimal)
        change = attribute_change_to_be_saved(attribute_name)
        stored = change ? Grant::Converters::Decimal.from_db(change[0]) : value
        edit = Grant::Counters::DecimalStep::Edit.new(value) if change
        step = Grant::Counters::DecimalStep.decide(scale, stored, edit, amount)
        write_attribute(attribute_name, step.remembered)
        return {step.difference || by, Grant::Bulk::RecordStep.new(decimal)}
      end
      raise ArgumentError.new("Cannot add the BigDecimal #{by} to #{attribute_name}, which is not a BigDecimal column") if by.is_a?(BigDecimal)
    {% end %}
    write_attribute(attribute_name, (current.nil? ? __zero_of(attribute_name) : current) + by)
    {by, Grant::Bulk::RecordStep.new(nil)}
  end

  # The number that an empty *column* counts from: the zero of its own type, so
  # that the sum has this type too. Every other column counts from an `Int32`.
  private def __zero_of(column : String) : Int8 | Int16 | Int32 | Int64 | Float32 | Float64
    {% for number in [Int8, Int16, Int64, Float32, Float64] %}
      {% columns = @type.instance_vars.select { |ivar| ivar.annotation(Grant::Column) && ivar.type.union_types.includes?(number.resolve) } %}
      {% unless columns.empty? %}
        return {{number}}.zero if { {{columns.map(&.name.stringify).splat}} }.includes?(column)
      {% end %}
    {% end %}
    0
  end

  # Runs one counter step. When it fails, a record whose counter is a decimal
  # column gets back what it held before: the next step writes a pending change
  # too, so a repeated call would add the amount of the failed one as well.
  private def __keep_decimal_when_step_fails(attribute_name : String, & : -> Nil) : Nil
    undo = nil
    {% if Grant::BIG_DECIMAL_SUPPORT %}
      undo = __transaction_rollback_action if self.class.__decimal_declaration(attribute_name).kind.big?
    {% end %}
    begin
      yield
    rescue error
      undo.try &.call
      raise error
    end
  end

  # Increments a numeric *field* by *by* (default `1`) and persists only that
  # counter with an atomic database update. Other pending changes remain dirty.
  # Validations and save callbacks are skipped. Returns `self`.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column login_count : Int32
  # end
  #
  # user = User.find!(1)
  # user.increment!(:login_count)        # +1 and UPDATE
  # user.increment!(:login_count, by: 3) # +3 and UPDATE
  # ```
  #
  # Pass `touch: true` to refresh `updated_at` in the same `UPDATE` statement,
  # or a column name (or names) to refresh those as well:
  #
  # ```
  # user.increment!(:login_count, touch: true)
  # user.increment!(:login_count, touch: :last_seen_at)
  # ```
  def increment!(field : Symbol | String, by = 1, touch : Bool | Symbol | Array(Symbol) = false) : self
    guard_writes!
    guard_not_destroyed!("increment")
    raise Grant::ReadOnlyRecordError.new("#{self.class.name} is marked as read only") if readonly?
    __ensure_current_tenant!
    enlist_transaction_record

    if new_record?
      increment(field, by)
      save(validate: false)
      return self
    end

    attribute_name = field.to_s
    if self.class.readonly_attributes.includes?(attribute_name)
      raise Grant::ReadOnlyRecordError.new("#{self.class.name}##{attribute_name} is read only")
    end

    primary_key_value = self.primary_key_value.as(Grant::Columns::Type)

    query = if self.class.__multitenant?
              self.class.__tenant_write_scope
            else
              self.class.unscoped
            end
    touch_time = Grant::Timestamps.current_time
    touched_columns = self.class.__counter_touch_columns(touch)
    __keep_decimal_when_step_fails(attribute_name) do
      delta, step = __add_to_attribute(attribute_name, by)
      affected = self.class.__apply_counter_update(
        query.where(self.class.primary_name, :eq, primary_key_value),
        {attribute_name => delta},
        touch,
        touch_time,
        from_record: step
      )
      if affected == 0 && self.class.__multitenant? && !self.class._unscoped?
        row_is_in_scope = self.class.__tenant_write_scope
          .where(self.class.primary_name, :eq, primary_key_value)
          .exists?
        unless row_is_in_scope
          raise Grant::TenantMismatchError.new("#{self.class.name} row #{primary_key_value} is outside the current tenant.")
        end
      end
    end

    touched_columns.each { |column_name| write_attribute(column_name, touch_time) }
    clear_dirty_tracking_for([attribute_name] + touched_columns)
    self
  end

  # Decrements the in-memory value of a numeric *field* by *by* (default `1`)
  # **without persisting**. Returns `self` for chaining. Equivalent to
  # `increment(field, -by)`.
  #
  # ```
  # user.decrement(:login_count)        # -1 in memory only
  # user.decrement(:login_count, by: 2) # -2 in memory only
  # ```
  def decrement(field : Symbol | String, by = 1) : self
    increment(field, -by)
  end

  # Decrements a numeric *field* by *by* (default `1`) and atomically persists
  # only that counter. Other pending changes stay dirty; validations and save
  # callbacks are skipped. Returns `self`. Mirrors ActiveRecord's `decrement!`.
  #
  # ```
  # user = User.find!(1)
  # user.decrement!(:login_count) # -1 and UPDATE
  # ```
  def decrement!(field : Symbol | String, by = 1, touch : Bool | Symbol | Array(Symbol) = false) : self
    increment!(field, -by, touch)
  end

  # Flips the in-memory boolean value of *field* **without persisting**. Returns
  # `self` for chaining. A `nil` value is treated as `false` (flips to `true`).
  # Raises if the field is non-boolean.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column active : Bool
  # end
  #
  # user.toggle(:active) # active becomes !active, in memory only
  # user.save            # persist the change
  # ```
  def toggle(field : Symbol | String) : self
    current = read_attribute(field.to_s)
    raise "Cannot toggle non-boolean attribute #{field}" unless current.is_a?(Bool) || current.nil?
    write_attribute(field.to_s, (!current).as(Grant::Columns::Type))
    self
  end

  # Flips the boolean value of *field* **and persists** the record (via
  # `save(validate: false)` — validations skipped, callbacks run). Returns
  # `self`. Mirrors ActiveRecord's `toggle!`.
  #
  # ```
  # user = User.find!(1)
  # user.toggle!(:active) # active flipped and UPDATEd
  # ```
  def toggle!(field : Symbol | String) : self
    enlist_transaction_record
    toggle(field)
    save(validate: false)
    self
  end

  # Deletes this record without running destroy callbacks. Returns `self` and
  # marks the instance destroyed after the delete succeeds. For a multitenant
  # model, a zero-row delete raises when the record is outside the current tenant.
  def delete : self
    guard_writes!
    __ensure_current_tenant!
    raise Grant::ReadOnlyRecordError.new("#{self.class.name} is marked as read only") if readonly?
    enlist_transaction_record

    if persisted?
      persisted_primary_key = primary_key_value.as(Grant::Columns::Type)
      self.class.mark_write_operation

      __perform_row_delete_without_callbacks(persisted_primary_key)
    end

    mark_destroyed
    self
  end

  # Deletes the record's row from the database, returning `true` on success and
  # `false` otherwise. Runs `before_destroy`/`after_destroy` (and
  # `after_destroy_commit`/`after_commit`) callbacks, and marks the in-memory
  # record `destroyed?`.
  #
  # When PostgreSQL refuses a statement, a transaction around this call can no
  # longer commit: it rolls back and raises `Grant::Transaction::AbortedError`.
  # With a `dependent: :destroy` association this call opens such a transaction
  # itself, and raises when a callback rescued the error of a failed statement.
  # On MySQL a deadlock ends the transaction around this call, which then raises
  # `Grant::Deadlocked`.
  #
  # Raises `Grant::ReadOnlyRecordError` if the record is marked read-only. Unlike
  # `.clear`, this is callback-aware and operates on a single loaded record.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column email : String
  # end
  #
  # user = User.find!(1)
  # user.destroy    # => true
  # user.destroyed? # => true
  # ```
  def destroy : Bool
    guard_writes!
    guard_not_destroyed!("destroy")
    enlist_transaction_record
    # Record-level read-only guard. Mirrors ActiveRecord's ReadOnlyRecord.
    raise Grant::ReadOnlyRecordError.new("#{self.class.name} is marked as read only") if readonly?
    begin
      __run_around_destroy do
        __before_destroy
        __destroy
        __after_destroy
        queue_commit_callback(:after_destroy_commit) if responds_to?(:queue_commit_callback)
        queue_commit_callback(:after_commit) if responds_to?(:queue_commit_callback)
        run_commit_callbacks if responds_to?(:run_commit_callbacks)
      end
      return false if around_halted?
    rescue ex : DB::Error | Grant::StatementInvalid | Grant::Callbacks::Abort
      if message = ex.message
        Log.error { "Destroy Exception: #{message}" }
        errors << Grant::Error.new(:base, message)

        {% begin %}
        {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
        Grant::Logs::Model.error { "Failed to destroy record - #{self.class.name} [id: #{@{{primary_key.name.id}}}] - #{message}" }
        {% end %}
      end
      run_rollback_callbacks if responds_to?(:run_rollback_callbacks)
      enclosing_transaction = Grant::Transaction.current_state_for?(self.class.transaction_adapter)
      if error = Grant::Transaction.error_that_ended?(enclosing_transaction, ex)
        raise error
      end
      return false
    end
    true
  end

  # Deletes the record like `#destroy`, but **raises**
  # `Grant::RecordNotDestroyed` instead of returning `false` when the delete
  # fails (e.g. a `before_destroy` callback aborts). Returns `true` on success.
  #
  # ```
  # user = User.find!(1)
  # user.destroy! # => true, or raises Grant::RecordNotDestroyed
  # ```
  def destroy! : Bool
    destroy || raise Grant::RecordNotDestroyed.new(self.class.name, self)
  end

  # Sets `updated_at` (and any extra `Time` *fields* named) to the current time
  # and writes only those fields. Other pending changes remain dirty. Runs
  # `after_touch` and the transaction-aware `after_commit` callback.
  #
  # Each name in *fields* must be a `Time` column on the model; a non-`Time` or
  # unknown field raises. Raises if the record is not yet persisted.
  #
  # ```
  # class User < Grant::Base
  #   column id : Int64, primary: true
  #   column last_seen_at : Time?
  #   timestamps
  # end
  #
  # user = User.find!(1)
  # user.touch                # bumps updated_at only
  # user.touch(:last_seen_at) # bumps updated_at and last_seen_at
  # ```
  def touch(*fields, time : Time = Grant::Timestamps.current_time) : Bool
    guard_writes!
    guard_not_destroyed!("touch")
    raise "Cannot touch on a new record object" unless persisted?
    raise Grant::ReadOnlyRecordError.new("#{self.class.name} is marked as read only") if readonly?
    __ensure_current_tenant!
    enlist_transaction_record

    return true if self.class.no_touching?

    touch_time = time
    touch_fields = [] of String

    {% for ivar in @type.instance_vars %}
      {% if ivar.annotation(Grant::Column) && ["updated_at", "updated_on"].includes?(ivar.name.stringify) && ivar.type == Time? %}
        if self.class.readonly_attributes.includes?({{ ivar.name.stringify }})
          raise Grant::ReadOnlyRecordError.new("#{self.class.name}#" + {{ ivar.name.stringify }} + " is read only")
        end
        @{{ ivar.name.id }} = Grant::Timestamps.stamp({{ ivar.name.stringify }}, touch_time, self.class.timestamp_precision)
        touch_fields << {{ ivar.name.stringify }}
      {% end %}
    {% end %}

    {% begin %}
      fields.each do |field|
        case field.to_s
          {% for time_field in @type.instance_vars.select { |ivar| ivar.type == Time? || ivar.type == Time } %}
            when {{time_field.stringify}}
              if self.class.readonly_attributes.includes?({{time_field.stringify}})
                raise Grant::ReadOnlyRecordError.new("#{self.class.name}#" + {{time_field.stringify}} + " is read only")
              end
              self.{{time_field.id}} = Grant::Timestamps.stamp({{time_field.stringify}}, touch_time, self.class.timestamp_precision)
              touch_fields << {{time_field.stringify}} unless touch_fields.includes?({{time_field.stringify}})
          {% end %}
        else
          if {{@type.instance_vars.map(&.name.stringify)}}.includes? field.to_s
            raise "{{@type.name}}.#{field} cannot be touched.  It is not of type `Time`."
          else
            raise "Field '#{field}' does not exist on type '{{@type.name}}'."
          end
        end
      end
    {% end %}

    raise ArgumentError.new("No timestamp columns are available to touch") if touch_fields.empty?
    touch_assignments = Grant::ModelArgs.new
    touch_fields.each do |field_name|
      touch_assignments[field_name] = read_attribute(field_name)
    end

    result = update_columns(touch_assignments)
    if result
      after_touch if responds_to?(:after_touch)
      queue_commit_callback(:after_commit) if responds_to?(:queue_commit_callback)
      run_commit_callbacks if responds_to?(:run_commit_callbacks)
    end
    result
  end
end
