require "./strict_annotations"
require "./timestamps"

# Atomic counter updates. `col = COALESCE(col, 0) + n` runs in the database, so
# concurrent writers never lose an increment, and each batch of ids is one
# statement. Composite keys stay together within a batch.
# A scaled `BigDecimal` column holds the exact decimal afterward (see `Grant::Counters::DecimalColumn`).
#
# ```
# Post.update_counters(1, {:views_count => 1, :likes_count => -1})
# Post.update_counters([1, 2, 3], {:views_count => 1}, touch: true)
# ```
module Grant::Counters
  MAX_IDS_PER_STATEMENT = 10_000

  # A row-value IN can exhaust the PostgreSQL parser stack before it
  # reaches the bind limit. Keep its tuple count within Grant's default.
  PG_COUNTER_TUPLE_LIMIT = 1_000_u16

  # The complete row predicate and the number of whole keys per UPDATE.
  # :nodoc:
  record KeySelection, columns : Array(String), values : Array(Array(Grant::Columns::Type)), batch_size : UInt16 do
    # Checks every key before the first write. A named key follows declaration
    # order too, even when the caller gave its fields in another order.
    def self.decide(columns : Array(String), keys : Array(Tuple | NamedTuple), bind_limit : UInt16,
                    reserved : UInt64, tuple_limit : UInt32, *, postgres : Bool = false) : self
      raise ArgumentError.new("A counter key needs at least one column") if columns.empty?
      raise ArgumentError.new("A counter update needs a limit of at least one key") if tuple_limit == 0

      values = keys.map do |key|
        parts = [] of Grant::Columns::Type
        if key.size == columns.size && columns.size > 1
          if key.is_a?(NamedTuple)
            columns.each { |column| parts << key[column]? }
          else
            key.each { |value| parts << value }
          end
        end
        if parts.empty? || parts.any?(Nil)
          raise incomplete_key(columns)
        end
        parts
      end

      if reserved >= bind_limit || columns.size > bind_limit.to_u64 - reserved
        raise ArgumentError.new("Counter update cannot fit one key (#{columns.join(", ")}) in #{bind_limit} binds")
      end
      capacity = ((bind_limit.to_u64 - reserved) // columns.size).to_u16
      batch_size = {capacity, tuple_limit}.min.to_u16
      batch_size = {batch_size, PG_COUNTER_TUPLE_LIMIT}.min if postgres
      # A repeated tuple must not receive the delta twice across a split.
      values.uniq! if values.size > batch_size
      new(columns, values, batch_size)
    end

    # Names every required column on every refusal.
    def self.incomplete_key(columns : Array(String)) : ArgumentError
      ArgumentError.new("Expected a complete counter key (#{columns.join(", ")}) with one non-nil value per column")
    end
  end

  module ClassMethods
    # Adjusts counter columns on the row with primary key *id*. See the array
    # overload for *counters* and *touch*. A composite key is a tuple in
    # declaration order or a named tuple. Returns the number of rows changed.
    def update_counters(id : Grant::Querying::IdValue | Tuple | NamedTuple, counters : Hash(K, T), touch : Bool | Symbol | Array(Symbol) = false) : Int64 forall K, T
      guard_writes!
      if id.is_a?(Tuple) || id.is_a?(NamedTuple)
        return __update_counter_keys([id], counters, touch)
      end
      __require_single_counter_key
      __apply_counter_update(current_scope.where(primary_name, :eq, id), counters, touch)
    end

    # Adjusts counter columns on every row whose primary key is in *ids* with one
    # UPDATE per batch. For composite keys, pass an array of ordered tuples.
    # Each batch fits the adapter bind budget and `in_clause_limit`.
    #
    # *counters* maps a column to a signed delta (positive adds, negative
    # subtracts; a NULL column counts as zero). A scaled `BigDecimal` column takes an
    # `Int8`, `Int16`, `Int32`, `Int64`, a float, a `BigDecimal` or
    # decimal text. It rounds the sum once, half away from zero. Invalid
    # text, NaN, infinities and nil raise `ArgumentError`. Unlike earlier versions this
    # does not bump `updated_at` unless asked, matching ActiveRecord: pass
    # `touch: true` to refresh the model's update timestamp columns in the same
    # statement, or a column name (or names) to refresh those as well.
    #
    # ```
    # User.update_counters(user.id!, {:login_count => 1, :failures => -1})
    # User.update_counters([1, 2], {:login_count => 1}, touch: :last_seen_at)
    # ```
    def update_counters(ids : Array(I), counters : Hash(K, T), touch : Bool | Symbol | Array(Symbol) = false) : Int64 forall I, K, T
      guard_writes!
      {% if I <= Tuple %}
        return 0_i64 if ids.empty?
        __update_counter_keys(ids, counters, touch)
      {% else %}
        __require_single_counter_key
        return 0_i64 if ids.empty?
        __write_counter_batches(ids.size > MAX_IDS_PER_STATEMENT, counters) do
          affected = 0_i64
          ids.each_slice(MAX_IDS_PER_STATEMENT) do |slice|
            affected += __apply_counter_update(current_scope.where(primary_name, :in, slice), counters, touch)
          end
          affected
        end
      {% end %}
    end

    # Runs every batch of one call. A later batch can still refuse a different
    # currency, so several batches with Money share a savepoint: the earlier
    # ones roll back even if the caller rescues inside a transaction.
    private def __write_counter_batches(several : Bool, counters : Hash(K, T), & : -> Int64) : Int64 forall K, T
      return yield unless several && counters.each_value.any?(Grant::Money)
      transaction(requires_new: true) { yield } || raise Grant::ErrorBase.new("Money update rolled back")
    end

    private def __counter_key_columns : Array(String)
      model = self
      if model.responds_to?(:composite_primary_key_columns) && model.composite_primary_key?
        return model.composite_primary_key_columns.map(&.to_s)
      end
      [primary_name]
    end

    private def __require_single_counter_key : Nil
      model = self
      return unless model.responds_to?(:composite_primary_key?) && model.composite_primary_key?
      raise KeySelection.incomplete_key(__counter_key_columns)
    end

    private def __update_counter_keys(keys : Array(Tuple | NamedTuple), counters : Hash(K, T),
                                      touch : Bool | Symbol | Array(Symbol)) : Int64 forall K, T
      scope = current_scope
      assembler = scope.assembler
      assembler.where
      # A Money column with its own currency column also binds the code, or NULL.
      codes = counters.each_key.count { |column| __money_companion(column.to_s) }
      reserved = assembler.numbered_parameters.size.to_u64 + counters.size + codes + __counter_touch_columns(touch).size
      selection = KeySelection.decide(__counter_key_columns, keys, adapter.bulk_bind_limit.to_u16,
        reserved, Grant.settings.positive_in_clause_limit.to_u32, postgres: adapter.postgres?)
      __write_counter_batches(selection.values.size > selection.batch_size, counters) do
        affected = 0_i64
        selection.values.each_slice(selection.batch_size) do |batch|
          affected += __apply_counter_update(scope.where_tuples(selection.columns, batch), counters, touch)
        end
        affected
      end
    end

    # :nodoc:
    # Refuses case variants before a case-insensitive database resolves them.
    def __check_counter_name(column : String) : Nil
      return if __column_ordinal(column) >= 0
      if fields.any? { |field| field.compare(column, case_insensitive: true) == 0 }
        raise ArgumentError.new("#{name} has no column named #{column}")
      end
    end

    # Runs the counter `UPDATE` against the rows *query* selects. Shared by
    # `update_counters` and the record-level `increment!` / `decrement!`, which
    # scope *query* to a single primary key.
    #
    # :nodoc:
    def __apply_counter_update(query, counters : Hash(K, T), touch : Bool | Symbol | Array(Symbol) = false, time : Time = Grant::Timestamps.current_time, *, from_record : R = nil) : Int64 forall K, T, R
      return 0_i64 if counters.empty?

      assembler = query.assembler
      where_clause = assembler.where || raise Grant::Querying::MissingWhereClauseError.new("Counter update has no WHERE clause")
      where_parameters = assembler.numbered_parameters

      set_clause = [] of String
      set_values = [] of Grant::Columns::Type
      placeholder_index = where_parameters.size
      currency_checks = nil

      counters.each do |column, delta|
        field = column.to_s
        __check_counter_name(field)
        column_name = quote(field)
        placeholder_index += 1
        placeholder = adapter.parameter_placeholder(placeholder_index)
        {% if Grant::BIG_DECIMAL_SUPPORT %}
          # A record has read its own scale. Only a statement without one asks the model.
          decimal = {% if R == Nil %} __decimal_column(field) {% else %} from_record.decimal {% end %}
          if !delta.is_a?(Grant::Decimal128) && decimal
            amount = Grant::Counters::DecimalColumn.amount(field, delta)
            # A record checked the caller's amount before changing memory.
            # Its pending edit can make the internal difference wider than Int64.
            decimal.checked(amount) unless from_record
            expression, bound = decimal.assignment(column_name, placeholder, amount)
            set_clause << "#{column_name} = #{expression}"
            set_values << bound
            next
          end
        {% end %}
        # The signed minimum fits the bind, but its magnitude does not.
        set_clause << "#{column_name} = COALESCE(#{column_name}, 0) + #{placeholder}"
        binding = __money_delta(field, delta)
        set_values << __decimal_operand(field, delta)
        if binding
          currency, code = binding
          placeholder_index += 1
          set_clause << "#{quote(currency)} = #{adapter.parameter_placeholder(placeholder_index)}"
          set_values << code
          if code
            (currency_checks ||= [] of Grant::Bulk::MoneyWrite::Balance).push(Grant::Bulk::MoneyWrite::Balance.new(field, currency, code))
          end
        end
      end

      __counter_touch_columns(touch).each do |column|
        placeholder_index += 1
        set_clause << "#{quote(column)} = #{adapter.parameter_placeholder(placeholder_index)}"
        set_values << time
      end

      sql = Grant::QueryLogs.append("UPDATE #{quoted_table_name} SET #{set_clause.join(", ")} #{where_clause}")
      values = if adapter.postgres?
                 where_parameters + set_values
               else
                 set_values + where_parameters
               end

      mark_write_operation
      if currency_checks
        return transaction do
          currency_checks.each { |check| check.verify(adapter, quoted_table_name, where_clause, where_parameters) }
          __write_counter_values(sql, values)
        end || raise Grant::ErrorBase.new("Currency check rolled back")
      end
      __write_counter_values(sql, values)
    end

    private def __write_counter_values(sql : String, values : Array(Grant::Columns::Type)) : Int64
      affected = 0_i64
      elapsed_time = Time.measure do
        # Pass the statement so a driver failure is translated with its SQL, and
        # let the adapter count the rows (SQLite reads `changes()`).
        adapter.open(sql, values, name) do |db|
          result = db.exec(sql, args: adapter.normalize_bind_values(values))
          affected = adapter.rows_affected_after_write(db, result)
        end
      end
      adapter.log(sql, elapsed_time, values)
      affected
    end

    # The timestamp columns a counter update refreshes for a `touch:` argument.
    # Named columns must be declared `Time` columns.
    #
    # :nodoc:
    @[TypeOnce]
    def __counter_touch_columns(touch : Bool | Symbol | Array(Symbol)) : Array(String)
      columns = [] of String
      case touch
      when false
        return columns
      when true
        # Only the update timestamps.
      when Symbol
        columns << touch.to_s
      when Array
        touch.each { |name| columns << name.to_s }
      end
      columns.each do |name|
        raise ArgumentError.new("#{self.name} has no column named #{name}") unless fields.includes?(name)
      end
      update_timestamp_columns.each { |name| columns << name unless columns.includes?(name) }
      columns
    end
  end
end
