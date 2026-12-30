# Keeps the two physical columns of an amount in one statement.
# :nodoc:
module Grant::MoneyWrite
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

  # Completes an assignment, rejecting conflicting input before either column changes.
  # collar: none, the generated model methods call this. decimal_roads_spec.cr checks insert, replacement and clearing.
  def self.pair!(values : Grant::ModelArgs, field : String, fixed : String?) : Nil
    currency = code(field, values[field])
    if fixed
      raise ArgumentError.new("#{field} requires Grant::Money in #{fixed}") if currency && fixed != currency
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
  # Names a separate currency column on a narrow Money declaration.
  # :nodoc:
  # collar: none, the write paths use the model's declarations. decimal_roads_spec.cr includes ordinary decimals.
  def __money_companion(field : String) : String?
    {% for column in @type.instance_vars %}
      {% if (ann = column.annotation(Grant::Column)) && ann[:money] && !ann[:money_currency] %}
        if field == {{ column.name.stringify }} && __decimal_declaration(field).integer_on_sqlite?
          return "#{field}_currency"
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
        if values.has_key?({{ field }}) && __decimal_declaration({{ field }}).integer_on_sqlite?
          Grant::MoneyWrite.pair!(values, {{ field }}, {{ ann[:money_currency] }})
        end
      {% end %}
    {% end %}
  end

  # Includes the companion in the update side of an upsert, even with update_only.
  # :nodoc:
  # collar: none, the bulk conflict builder calls this. decimal_roads_spec.cr covers replacements.
  def __pair_money_update!(columns : Array(String)) : Nil
    columns.each do |field|
      if companion = __money_companion(field)
        columns << companion unless columns.includes?(companion)
      end
    end
  end
end
