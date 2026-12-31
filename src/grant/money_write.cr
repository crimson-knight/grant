# Keeps the two physical columns of an amount in one statement.
# :nodoc:
module Grant::Bulk::MoneyWrite
  # A replacement may change currency. An addition needs the same currency
  # as every nonempty balance. Hold those rows through the paired UPDATE.
  record Balance, field : String, companion : String, code : String do
    # Checks the exact row set and binds of the pending UPDATE.
    # collar: none, update_counters runs this inside its transaction. decimal_roads_spec.cr checks mixed currencies.
    def verify(adapter : Grant::Adapter::Base, table : String, predicate : String, binds : Array(Grant::Columns::Type)) : Nil
      lock = adapter.sqlite? ? "" : " FOR UPDATE"
      # The conditions stay one group, so that an OR among them leaves the check for NULL on every row.
      conditions = predicate.lchop("WHERE ")
      sql = "SELECT #{adapter.quote(companion)} FROM #{table} WHERE (#{conditions}) AND #{adapter.quote(field)} IS NOT NULL#{lock}"
      adapter.open(sql, binds) do |database|
        database.query(sql, args: adapter.normalize_bind_values(binds)) do |result|
          result.each do
            current = result.read(String?)
            raise ArgumentError.new("cannot add #{code} to #{field} in #{current || "an unknown currency"}") unless current == code
          end
        end
      end
    end
  end

  # Returns the code attached to an amount, or nil for a cleared column.
  # collar: none, bulk and direct writes call this through a model. decimal_roads_spec.cr reads both physical columns.
  def self.code(field : String, value : Grant::Columns::Type) : String?
    return if value.nil?
    return value.currency.code if value.is_a?(Grant::Money)
    if value.is_a?(Grant::StoredDecimal) && (currency = value.currency_code)
      return currency
    end
    raise ArgumentError.new("give Grant::Money for #{field} to write its amount and currency together, or nil to clear both")
  end

  # Validates a fixed currency before an assignment, addition or default.
  # collar: none, the model supplies the fixed code. decimal_comparison_spec.cr checks the first incompatible input.
  def self.check_fixed!(field : String, currency : String?, fixed : String) : Nil
    raise ArgumentError.new("#{field} requires Grant::Money in #{fixed}") if currency && fixed != currency
  end

  # Completes an assignment, rejecting conflicting input before either column changes.
  # collar: none, the generated model methods call this. decimal_roads_spec.cr checks insert, replacement and clearing.
  def self.pair!(values : Grant::ModelArgs, field : String, fixed : String?) : Nil
    currency = code(field, values[field])
    if fixed
      check_fixed!(field, currency, fixed)
      return
    end
    companion = "#{field}_currency"
    if values.has_key?(companion) && values[companion] != currency
      raise ArgumentError.new("#{companion} must match the Grant::Money for #{field}")
    end
    values[companion] = currency
  end
end

module Grant::Normalization::ClassMethods
  # Names a separate currency column on a Money declaration.
  # :nodoc:
  # collar: none, the write paths use the model's declarations. decimal_roads_spec.cr includes ordinary decimals.
  def __money_companion(field : String) : String?
    {% for column in @type.instance_vars %}
      {% if (ann = column.annotation(Grant::Column)) && ann[:money] && !ann[:money_currency] %}
        if field == {{ column.name.stringify }}
          return "#{field}_currency"
        end
      {% end %}
    {% end %}
    nil
  end

  # Validates the delta before SQL, including the fixed-currency case.
  # :nodoc:
  # collar: none, update_counters calls this for each delta. decimal_roads_spec.cr covers all input kinds.
  def __money_delta(field : String, value : Grant::Columns::Type) : {String, String?}?
    {% for column in @type.instance_vars %}
      {% if (ann = column.annotation(Grant::Column)) && ann[:money] %}
        if field == {{ column.name.stringify }}
          code = Grant::Bulk::MoneyWrite.code(field, value)
          {% if ann[:money_currency] %}
            Grant::Bulk::MoneyWrite.check_fixed!(field, code, {{ ann[:money_currency] }})
          {% else %}
            return {"#{field}_currency", code}
          {% end %}
        end
      {% end %}
    {% end %}
    nil
  end

  # Adds the matching currency to a private set of assignments with string keys.
  # :nodoc:
  # collar: none, update_columns, update_all and the bulk methods share this step. See decimal_roads_spec.cr.
  def __pair_money!(values : Grant::ModelArgs) : Nil
    {% for column in @type.instance_vars %}
      {% if (ann = column.annotation(Grant::Column)) && ann[:money] %}
        {% field = column.name.stringify %}
        if values.has_key?({{ field }})
          Grant::Bulk::MoneyWrite.pair!(values, {{ field }}, {{ ann[:money_currency] }})
        end
      {% end %}
    {% end %}
  end

  # Copies the assignments of a direct write, by column name, with the currency
  # of every Money value. It refuses conflicting input before the record changes.
  # :nodoc:
  # collar: none, both forms of update_columns call this. update_columns_money_spec.cr checks a refused write.
  def __direct_assignments(args : Grant::ModelArgs) : Hash(String, Grant::Columns::Type)
    paired = Grant::ModelArgs.new
    args.each { |key, value| paired[key.to_s] = value }
    __pair_money!(paired)
    paired.transform_keys(&.to_s)
  end

  # Includes the companion in the update side of an upsert, even with update_only.
  # :nodoc:
  # collar: none, the bulk conflict builder calls this. decimal_roads_spec.cr covers replacements.
  def __pair_money_update!(columns : Array(String)) : Nil
    companions = columns.compact_map { |field| __money_companion(field) }
    companions.each { |companion| columns << companion unless columns.includes?(companion) }
  end
end
