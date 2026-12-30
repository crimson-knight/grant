require "./strict_annotations"
require "./timestamps"

# Atomic counter updates. `col = COALESCE(col, 0) + n` runs in the database, so
# concurrent writers never lose an increment, and an id list is a single
# `WHERE pk IN (...)` statement. A scaled `BigDecimal` column holds the exact decimal
# afterward (see `Grant::Counters::DecimalColumn`).
#
# ```
# Post.update_counters(1, {:views_count => 1, :likes_count => -1})
# Post.update_counters([1, 2, 3], {:views_count => 1}, touch: true)
# ```
module Grant::Counters
  MAX_IDS_PER_STATEMENT = 10_000

  module ClassMethods
    # Adjusts counter columns on the row with primary key *id*. See the array
    # overload for *counters* and *touch*. Returns the number of rows changed.
    def update_counters(id : Grant::Querying::IdValue, counters : Hash(K, T), touch : Bool | Symbol | Array(Symbol) = false) : Int64 forall K, T
      guard_writes!
      __require_single_counter_key
      __apply_counter_update(current_scope.where(primary_name, :eq, id.as(Grant::Columns::Type)), counters, touch)
    end

    # Adjusts counter columns on every row whose primary key is in *ids* with one
    # `UPDATE ... WHERE pk IN (...)` statement.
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
      __require_single_counter_key
      return 0_i64 if ids.empty?

      # One statement per slice keeps very long lists under the bind-parameter
      # limit of every adapter; ordinary lists are a single statement.
      if ids.size > MAX_IDS_PER_STATEMENT && counters.each_value.any?(Grant::Money)
        # A later slice can still reject a different currency. Roll the
        # earlier slices back even if the caller rescues in a transaction.
        return transaction(requires_new: true) do
          __write_counter_slices(ids, counters, touch)
        end || raise Grant::ErrorBase.new("Money update rolled back")
      end
      __write_counter_slices(ids, counters, touch)
    end

    private def __write_counter_slices(ids : Array(I), counters : Hash(K, T), touch : Bool | Symbol | Array(Symbol)) : Int64 forall I, K, T
      affected = 0_i64
      ids.each_slice(MAX_IDS_PER_STATEMENT) do |slice|
        affected += __apply_counter_update(current_scope.where(primary_name, :in, slice), counters, touch)
      end
      affected
    end

    private def __require_single_counter_key : Nil
      return unless self.responds_to?(:composite_primary_key?) && self.composite_primary_key?
      raise ArgumentError.new("#{name} has a composite key. One value does not name one row. Use increment! or decrement! on the record.")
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
    def __apply_counter_update(query, counters : Hash(K, T), touch : Bool | Symbol | Array(Symbol) = false, time : Time = Grant::Timestamps.current_time, *, from_record : Bool = false) : Int64 forall K, T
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
          if !delta.is_a?(Grant::Decimal128) && (decimal = __decimal_column(field))
            amount = Grant::Counters::DecimalColumn.amount(field, delta)
            # A record checked the caller's amount before changing memory.
            # Its pending edit can make the internal difference wider than Int64.
            decimal.checked(amount) unless from_record
            expression = decimal.assignment(column_name, placeholder)
            set_clause << "#{column_name} = #{expression}"
            set_values << amount.to_s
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
            (currency_checks ||= [] of Grant::MoneyWrite::Balance).push(Grant::MoneyWrite::Balance.new(field, currency, code))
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
