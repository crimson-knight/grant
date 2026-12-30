require "./money_write"

# Canonicalizes attribute values on assignment, in the style of Rails'
# `normalizes`.
#
# `normalizes :email, with: ->(value : String) { value.strip.downcase }`
# rewrites the attribute every time it is assigned through its setter (so
# `new`, `create`, `update`, `attributes=` and `email = ...` all normalize), and
# rewrites the value of equality conditions on that column, so
# `User.find_by(email: " A@B.COM ")` matches the stored `a@b.com`.
# Values read from the database are **not** normalized: hydration assigns the
# instance variables directly, so loading rows pays nothing.
#
# The macro is available on every `Grant::Base`; no `include` is required
# (`include Grant::Normalization` is still accepted for older models).
#
# ```
# class User < Grant::Base
#   column id : Int64, primary: true
#   column email : String?
#   column handle : String?
#   column age : Int32?
#
#   normalizes :email, :handle, with: ->(value : String) { value.strip.downcase }
#   normalizes :age, with: ->(value : Int32) { value.clamp(0, 150) }
#   normalizes :handle, apply_to_nil: true do |value|
#     value || "anonymous"
#   end
# end
#
# u = User.new(email: "  Alice@Example.COM ")
# u.email                                    # => "alice@example.com"
# User.normalize_value_for(:email, " A@X ")  # => "a@x"
# User.find_by(email: " ALICE@EXAMPLE.COM ") # matches the stored row
# ```
#
# Performance: each normalized column contributes one generated class method
# (`__normalize_<column>`); models without `normalizes` generate nothing and
# query building for them only calls an inlined pass-through.
module Grant::Normalization
  # Retained so `include Grant::Normalization` keeps compiling; normalization no
  # longer needs a hook.
  macro included
  end

  # Class-level helpers, extended onto every `Grant::Base`.
  module ClassMethods
    # Applies the normalizer declared for *attribute* to *value*; returns *value*
    # unchanged when the attribute has no normalizer or the value has a different
    # type. Mirrors `Model.normalize_value_for` in Rails.
    #
    # ```
    # User.normalize_value_for(:email, " A@X ") # => "a@x"
    # ```
    def normalize_value_for(attribute : Symbol | String, value)
      name = attribute.to_s
      {% for method in @type.class.methods %}
        {% if method.name.starts_with?("__normalize_") %}
          {% column = method.name.gsub(/^__normalize_/, "") %}
          {% ivar = @type.instance_vars.find { |v| v.name.stringify == column } %}
          {% if ivar %}
            if name == {{ column.stringify }} && value.is_a?({{ ivar.annotation(Grant::Column)[:setter_type] }})
              return {{ method.name.id }}(value)
            end
          {% end %}
        {% end %}
      {% end %}
      value
    end

    # Coerces a value used in an equality condition on *field* (a `where` or
    # `find_by` argument) through the column's enum lookup and normalizer.
    # Columns with neither pass the value straight through.
    #
    # :nodoc:
    # collar: none, find_by and named where call it from other types. decimal_comparison_spec.cr covers both.
    def coerce_where_value(field : String, value)
      {% for method in @type.class.methods %}
        {% if method.name.starts_with?("__normalize_") %}
          {% column = method.name.gsub(/^__normalize_/, "") %}
          {% ivar = @type.instance_vars.find { |v| v.name.stringify == column } %}
          {% if ivar %}
            if field == {{ column.stringify }}
              if value.is_a?({{ ivar.annotation(Grant::Column)[:setter_type] }})
                value = {{ method.name.id }}(value)
              {% element_type = ivar.type.union_types.reject { |type| type == Nil }.first %}
              elsif value.is_a?(Array({{ element_type }}))
                # `where(email: [...])` (IN): normalize each element, keeping the
                # array's element type so it still binds as a column value.
                value = value.map do |element|
                  normalized = {{ method.name.id }}(element)
                  normalized.is_a?({{ element_type }}) ? normalized : element
                end
              end
            end
          {% end %}
        {% end %}
      {% end %}
      # The list and range paths convert each of their own operands. Convert a scalar
      # here so find_by and a named where use exactly the same operand.
      shape = Grant::Query::DecimalReading.declaration(self, field)
      if shape.kind.fixed? && __decimal_lookup?(field)
        return value if value.is_a?(Array)
        return shape.stored_key(value, decimal_sqlite?) if value.is_a?(Grant::Columns::Type)
      end
      if shape.integer_on_sqlite?
        return value if value.is_a?(Array)
        return shape.comparison(value, decimal_sqlite?) if value.is_a?(Grant::Columns::Type)
        return value
      end
      # Enum lookups run after the normalizers, so a column declaring both
      # `enum_attribute` and `normalizes` still binds the stored representation.
      {% for method in @type.class.methods %}
        {% if method.name.starts_with?("__coerce_where_") %}
          {% column = method.name.gsub(/^__coerce_where_/, "") %}
          return {{ method.name.id }}(value) if field == {{ column.stringify }}
        {% end %}
      {% end %}
      value
    end

    # Returns a structured operand in the column's storage units. While
    # composing a scatter query only the quoting adapter is available.
    # :nodoc:
    # collar: none, the query and write paths call it. decimal_comparison_spec.cr covers the stored values.
    def __decimal_operand(field : String, value : Grant::Columns::Type) : Grant::Columns::Type
      shape = Grant::Query::DecimalReading.declaration(self, field)
      return value unless shape.kind.fixed?

      shape.comparison(value, decimal_sqlite?)
    end

    # Returns *value* as the key column *field* stores it. Every statement that
    # names a row by its own key binds the result. Other keys pass unchanged.
    # :nodoc:
    # collar: none, create, update, delete and find call it. decimal_primary_key_spec.cr checks each statement.
    def __stored_key(field : String, value : Grant::Columns::Type) : Grant::Columns::Type
      shape = field.includes?('.') ? Grant::Query::DecimalReading.declaration(self, field) : __decimal_declaration(field)
      shape.kind.fixed? ? shape.stored_key(value, decimal_sqlite?) : value
    end

    # Validates the original amount before mass assignment can absorb a miss.
    # :nodoc:
    # collar: none, build and find_or_create_by call it. decimal_condition_spec.cr checks rejected creation.
    def __check_creation_keys(attributes : NamedTuple | Hash) : Nil
      {% if @type.instance_vars.any? { |column| (ann = column.annotation(Grant::Column)) && ann[:exact_decimal] } %}
        attributes.each do |name, value|
          next unless value.is_a?(Grant::Columns::Type) && !value.nil?
          column = name.to_s
          if __decimal_lookup?(column)
            __decimal_declaration(column).stored_key(value, decimal_sqlite?, assigning: true)
          end
        end
      {% end %}
    end

    # Matches submitted IDs to loaded rows, including form values.
    # :nodoc:
    # collar: none, list and collection finders call it. decimal_key_lookup_spec.cr checks spelling and order.
    def __key_identity(value : Grant::Columns::Type, column : String? = primary_name) : String
      return value.to_s unless column && __decimal_declaration(column, decimal_only: true).kind.fixed?
      stored = __stored_key(column, value)
      # An unsaved record has no key, and no row holds this amount: two different things.
      return "no row: #{value}" if stored.nil? && !value.nil?
      stored.to_s
    end

    # Keeps the strict comparison contract of ordinary narrow amount columns.
    # :nodoc:
    def __decimal_lookup?(field : String, *, nullable_list : Bool = false) : Bool
      if field.includes?('.')
        qualifier, _, column = field.rpartition('.')
        model = qualifier == table_name ? self : Grant::Query::JoinedColumns.model_for(name, qualifier)
        return false unless model
      else
        column = field
        model = self
      end
      shape = model.__decimal_declaration(column, decimal_only: true)
      return false unless shape.kind.fixed?
      # A nullable list on a non-key amount retains its original text spellings.
      return true if (shape.text_on_sqlite? && !nullable_list) || column == model.primary_name
      return true if Grant::CompositeAssociation.key_columns_named(model.name).try(&.includes?(column))
      owner = model.responds_to?(:sti_root) ? model.sti_root : model
      Grant::AssociationRegistry.key_column?(owner.name, column)
    end

    # Checks equality in a loaded association without equating a miss with NULL.
    # :nodoc:
    # collar: none, loaded collection filters call it. decimal_key_lookup_spec.cr checks NULL and equivalent amounts.
    def __matches_key?(field : String, actual : Grant::Columns::Type, requested : Grant::Columns::Type) : Bool
      return actual.nil? && requested.nil? if actual.nil? || requested.nil?
      return actual == requested unless __decimal_declaration(field).kind.fixed?
      bound = __stored_key(field, requested)
      !bound.nil? && bound == __stored_key(field, actual)
    end

    # Identifies SQLite even while a scatter query only has a quoting adapter.
    # :nodoc:
    def decimal_sqlite? : Bool
      {% if @type.class.has_method?(:quoting_adapter) %}
        quoting_adapter.sqlite?
      {% else %}
        adapter.sqlite?
      {% end %}
    end

    # Returns the comparison value for a named field. Exact decimals, money,
    # numeric text and numbers use the scale of an INTEGER decimal. Use it
    # to bind a decimal in a raw SQL fragment on SQLite:
    #
    # ```
    # Invoice.where("subtotal > ?", Invoice.coerce_exact_decimal_value("subtotal", value))
    # ```
    def coerce_exact_decimal_value(field : String, value)
      shape = Grant::Query::DecimalReading.declaration(self, field)
      if value.is_a?(Array) && shape.kind.fixed? && __decimal_lookup?(field, nullable_list: value.any?(Nil))
        on_sqlite = decimal_sqlite?
        if shape.integer_on_sqlite? && on_sqlite
          return value.compact_map { |key| shape.stored_key(key, true).as?(Int64) if key.is_a?(Grant::Columns::Type) }
        end
        return value.compact_map { |key| shape.stored_key(key, on_sqlite).as?(String) if key.is_a?(Grant::Columns::Type) }
      end
      if shape.integer_on_sqlite?
        on_sqlite = decimal_sqlite?
        if value.is_a?(Array)
          # Keep a homogeneous list for IN chunking and PostgreSQL ANY.
          if on_sqlite
            return value.compact_map do |element|
              next if element.nil?
              return value unless element.is_a?(Grant::Columns::Type)
              bound = shape.comparison(element, true)
              return value unless bound.is_a?(Int64)
              bound
            end
          end
          bindings = value.compact_map do |element|
            next if element.nil?
            return value unless element.is_a?(Grant::Columns::Type)
            bound = shape.comparison(element, false)
            return value unless bound.is_a?(String)
            bound
          end
          # A qualified Decimal128 list already uses one bind per amount on
          # PostgreSQL. Preserve that statement shape after validation.
          return value if field.includes?('.') && value.is_a?(Array(Grant::Decimal128))
          return bindings
        end
        return shape.comparison(value, on_sqlite) if value.is_a?(Grant::Columns::Type)
        return value
      end
      {% for method in @type.class.methods %}
        {% if method.name.starts_with?("__decimal_bind_") %}
          return {{ method.name.id }}(value) if field == {{ method.name.gsub(/^__decimal_bind_/, "").stringify }}
        {% end %}
      {% end %}
      value
    end
  end

  # Registers a normalizer for one or more attributes.
  #
  # * `with:` a proc taking the column's type and returning the same type;
  #   alternatively pass a block, whose parameter is the value.
  # * `apply_to_nil: true` also runs the normalizer for `nil` (the proc or block
  #   then receives a nilable value). The default skips `nil`.
  # * `if:` (Grant-specific) names a predicate method; such a normalizer runs in
  #   `before_validation` instead of the setter, because the predicate needs the
  #   record, and is not applied to query conditions. Only these conditional
  #   normalizers honor `valid?(skip_normalization: true)`.
  #
  # The columns must be declared in the same class. The typed methods are
  # generated once the class body is complete, so declaration order does not
  # matter.
  macro normalizes(*attributes, **options, &block)
    {% normalizer = options[:with] %}
    {% if !normalizer && !block %}
      {% raise "normalizes requires a `with:` proc or a block" %}
    {% end %}
    {% if attributes.empty? %}
      {% raise "normalizes requires at least one attribute" %}
    {% end %}
    {% apply_to_nil = options[:apply_to_nil] %}

    {% for attribute in attributes %}
      # :nodoc:
      def self.{{ options[:if] ? "__conditional_normalize_".id : "__normalize_".id }}{{ attribute.id }}(value)
        {% unless apply_to_nil %}
          return value if value.nil?
        {% end %}
        {% if normalizer %}
          {{ normalizer }}.call(value)
        {% else %}
          {% arg = block.args.size > 0 ? block.args[0] : "value".id %}
          {% if arg.stringify != "value" %}
            {{ arg }} = value
          {% end %}
          {{ block.body }}
        {% end %}
      end

      {% if options[:if] %}
        before_validation :_normalize_{{ attribute.id }}

        private def _normalize_{{ attribute.id }}
          return if @_skip_normalization
          return unless {{ options[:if].id }}
          if current = self.{{ attribute.id }}
            self.{{ attribute.id }} = self.class.__conditional_normalize_{{ attribute.id }}(current)
          end
        end
      {% else %}
        private def __assign_hook_{{ attribute.id }}(value)
          self.class.__normalize_{{ attribute.id }}(value)
        end
      {% end %}
    {% end %}
  end
end

abstract class Grant::Base
  include Grant::Normalization
  extend Grant::Normalization::ClassMethods
end
