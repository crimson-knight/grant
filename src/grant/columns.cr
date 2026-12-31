require "./strict_annotations"
require "json"
require "uuid"
require "uuid/json"
require "uuid/yaml"

# How the columns of one result set map onto a model: the column names, each
# column's position among the model's columns (-1 for a computed expression),
# and the adapter that ran the query. Built once per result set.
class Grant::ColumnPlan
  getter names : Array(String)
  getter ordinals : Array(Int32)
  getter adapter : Grant::Adapter::Base

  def initialize(@names : Array(String), @ordinals : Array(Int32), @adapter : Grant::Adapter::Base)
  end
end

module Grant::Columns
  # `BigDecimal` and `Array(BigDecimal)` are column values only when
  # `Grant::BIG_DECIMAL_SUPPORT` is true (see `grant/big_decimal`).
  {% if Grant::BIG_DECIMAL_SUPPORT %}
    alias SupportedArrayTypes = Array(String) | Array(Int16) | Array(Int32) | Array(Int64) | Array(Float32) | Array(Float64) | Array(Bool) | Array(UUID) | Array(Time) | Array(BigDecimal) | Array(Grant::Decimal128)
    alias Type = DB::Any | SupportedArrayTypes | UUID | BigDecimal | Int8 | Int16 | Grant::Decimal128 | Grant::Money | Grant::StoredDecimal
  {% else %}
    alias SupportedArrayTypes = Array(String) | Array(Int16) | Array(Int32) | Array(Int64) | Array(Float32) | Array(Float64) | Array(Bool) | Array(UUID) | Array(Time) | Array(Grant::Decimal128)
    alias Type = DB::Any | SupportedArrayTypes | UUID | Int8 | Int16 | Grant::Decimal128 | Grant::Money | Grant::StoredDecimal
  {% end %}

  # Virtual attributes can participate in model mass assignment without
  # becoming database columns. Encrypted attributes register their setters
  # here so `new(email: ...)` and `set_attributes` use the same perimeter.
  module VirtualAttributeRegistry
    @@setters = {} of Tuple(String, String) => Proc(Grant::Base, Type, Nil)

    @[TypeOnce]
    def self.register(model_name : String, attribute_name : String, setter : Proc(Grant::Base, Type, Nil)) : Nil
      @@setters[{model_name, attribute_name}] = setter
    end

    @[TypeOnce]
    def self.registered?(model_name : String, attribute_name : String) : Bool
      @@setters.has_key?({model_name, attribute_name})
    end

    @[TypeOnce]
    def self.assign(record : Grant::Base, attribute_name : String, value : Type) : Bool
      if setter = @@setters[{record.class.name, attribute_name}]?
        setter.call(record, value)
        true
      else
        false
      end
    end

    @[TypeOnce]
    def self.string_value(value : Type) : String?
      case value
      when Nil    then nil
      when String then value
      else             value.to_s
      end
    end
  end

  module ClassMethods
    # All fields
    def fields : Array(String)
      {% begin %}
        {% columns = @type.instance_vars.select(&.annotation(Grant::Column)).map(&.name.stringify) %}
        {{columns.empty? ? "[] of String".id : columns}}
      {% end %}
    end

    # The position of *name* among this model's columns (the order of `fields`),
    # or -1 for a name that is not a column (a computed `select` expression).
    #
    # :nodoc:
    def __column_ordinal(name : String) : Int32
      {% begin %}
        case name
        {% for column, index in @type.instance_vars.select(&.annotation(Grant::Column)) %}
          when {{column.name.stringify}}
            {{index}}
        {% end %}
        else
          -1
        end
      {% end %}
    end

    # Whether PostgreSQL can compare the column *name* with a list sent as one
    # array (`= ANY($1)`), as its declaration tells: the column holds one whole
    # number, text, UUID or exact decimal, plain or through one of Grant's own
    # converters. An array column compares whole arrays, and a converter of the
    # application can store anything, so both answer false.
    #
    # :nodoc:
    # collar: none, Builder#one_array_query alone asks it; comparable_with_one_array_spec.cr reads the answer for a column of every kind
    def __comparable_with_one_array?(name : String) : Bool
      {% begin %}
        case name
        {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
          {% ann = column.annotation(Grant::Column) %}
          {% converter = ann[:converter] %}
          {% family = converter.is_a?(Generic) ? converter.name.stringify : "" %}
          # What the column stores: its own type, or the type its converter names.
          {% stored = converter ? nil : column.type.union_types.reject { |type| type == Nil }.first %}
          {% stored = converter.type_vars.last.resolve if ["Grant::Converters::Enum", "Grant::Converters::Uuid"].includes?(family) %}
          {% number = ["Grant::Converters::SmallInteger", "Grant::Converters::Decimal128Column", "Grant::Converters::MoneyColumn"].includes?(family) %}
          # PostgreSQL spells the type of an array column `text[]` or `text ARRAY`.
          {% array = ["[", "ARRAY"].any? { |mark| ann[:column_type].stringify.upcase.includes?(mark) } %}
          {% if !array && (number || stored && (stored <= Int || stored == String || stored == UUID)) %}
            when {{column.name.stringify}}
              true
          {% end %}
        {% end %}
        else
          false
        end
      {% end %}
    end

    # What the column *name* declares about a decimal: `Grant::Decimal128` and
    # `Grant::Money` with their precision and scale, `BigDecimal`, or nothing.
    # A converter of the application stores what it likes, so its column
    # declares nothing.
    #
    # :nodoc:
    # collar: none, DecimalReading.declaration alone asks it; decimal_reading_spec.cr reads the answer for a column of every kind
    def __decimal_declaration(name : String, *, decimal_only : Bool = false) : Grant::Query::DecimalReading::Declaration
      {% begin %}
        case name
        {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
          {% ann = column.annotation(Grant::Column) %}
          {% converter = ann[:converter] %}
          # The converter may be written as `::Grant::...` or through an alias.
          {% family = converter ? converter.resolve.name(generic_args: false).stringify : "" %}
          {% if ["Grant::Converters::Decimal128Column", "Grant::Converters::MoneyColumn"].includes?(family) %}
            when {{column.name.stringify}}
              {% if family == "Grant::Converters::MoneyColumn" %}
                return Grant::Query::DecimalReading::Declaration.new if decimal_only
              {% end %}
              Grant::Query::DecimalReading::Declaration.new(:fixed, {{ann[:precision]}}_u8, {{ann[:scale]}}_u8)
          {% elsif family == "Grant::Converters::Decimal" %}
            when {{column.name.stringify}}
              Grant::Query::DecimalReading::Declaration.new(:big)
          {% end %}
        {% end %}
        else
          Grant::Query::DecimalReading::Declaration.new
        end
      {% end %}
    end

    # Maps the columns of *result* to this model's columns once, so hydrating
    # many rows from one result set does not repeat the work per row.
    #
    # :nodoc:
    @[TypeOnce]
    def __column_plan(result : DB::ResultSet, adapter : Grant::Adapter::Base) : Grant::ColumnPlan
      names = result.column_names
      ordinals = Array(Int32).new(names.size)
      names.each { |name| ordinals << __column_ordinal(name) }
      Grant::ColumnPlan.new(names, ordinals, adapter)
    end

    # Columns minus the PK
    def content_fields : Array(String)
      {% begin %}
        {% columns = @type.instance_vars.select { |ivar| (ann = ivar.annotation(Grant::Column)) && !ann[:primary] }.map(&.name.stringify) %}
        {{columns.empty? ? "[] of String".id : columns}}
      {% end %}
    end

    # Returns the list of column names declared read-only via `attr_readonly`.
    #
    # Read-only columns may be set when a record is created. Direct writes via
    # `update_columns` reject them; normal updates omit them.
    @[TypeOnce]
    def readonly_attributes : Array(String)
      [] of String
    end
  end

  def content_values : Array(Grant::Columns::Type)
    parsed_params = [] of Type
    {% for column in @type.instance_vars.select { |ivar| (ann = ivar.annotation(Grant::Column)) && !ann[:primary] } %}
      {% ann = column.annotation(Grant::Column) %}
      parsed_params << {% if ann[:converter] %} {{ann[:converter]}}.to_db {{column.name.id}} {% else %} {{column.name.id}} {% end %}
    {% end %}
    parsed_params
  end

  # Captures typed column values for transaction rollback. The tuple keeps
  # custom converter values at their application types.
  protected def capture_column_values_for_transaction
    {% begin %}
    Tuple.new(
      {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
        @{{column.id}},
      {% end %}
    )
    {% end %}
  end

  # Restores a tuple produced by `capture_column_values_for_transaction`.
  protected def restore_column_values_for_transaction(values)
    {% for column, index in @type.instance_vars.select(&.annotation(Grant::Column)) %}
      @{{column.id}} = values[{{index}}]
    {% end %}
  end

  # Consumes the result set to set self's property values.
  @[TypeOnce]
  def from_rs(result : DB::ResultSet) : Nil
    from_rs(result, self.class.__column_plan(result, self.class.adapter))
  end

  # Consumes the result set using a *plan* built once for the whole result set,
  # so a row costs no column-name lookups and no adapter resolution.
  def from_rs(result : DB::ResultSet, plan : Grant::ColumnPlan) : Nil
    {% begin %}
      {% mapped_columns = @type.instance_vars.select(&.annotation(Grant::Column)) %}
      {% money_columns = mapped_columns.select { |column| column.annotation(Grant::Column)[:money] } %}
      {% for column in money_columns %}
        # A Money column's amount, kept until its currency is read too.
        loaded_amount_{{column.id}} : Grant::Decimal128? = nil
        amount_was_read_{{column.id}} = false
      {% end %}
      ordinals = plan.ordinals
      position = 0
      while position < ordinals.size
        case ordinals.unsafe_fetch(position)
        {% for column, index in mapped_columns %}
          {% ann = column.annotation(Grant::Column) %}
          when {{index}}
            {% if ann[:money] %}
              loaded_amount_{{column.id}} = Grant::Converters::Decimal128Column({{ann[:precision]}}, {{ann[:scale]}}).from_rs(result)
              amount_was_read_{{column.id}} = true
            {% elsif ann[:converter] %}
              @{{column.id}} = {{ann[:converter]}}.from_rs result
            {% else %}
              # A stored NULL loads as nil, even in a column with a default: the
              # default initializes new records only. Every branch assigns and
              # falls through, so the loop reads each later column (issue #186).
              @{{column.id}} = Grant::Type.from_rs(result, {{ann[:nilable] ? column.type : column.type.union_types.reject { |t| t == Nil }.first}}, plan.adapter)
            {% end %}
        {% end %}
        else
          # Not a mapped column: a computed `select` expression. Read it so the
          # columns after it stay aligned, and keep it as an extra attribute.
          value = result.read
          store_extra_attribute(plan.names[position], value.is_a?(Grant::Columns::Type) ? value : value.to_s)
        end
        position += 1
      end

      # Each Money column composes its amount with its fixed currency or the
      # companion `<name>_currency` column read in the same row.
      {% for column in money_columns %}
        {% ann = column.annotation(Grant::Column) %}
        if amount_was_read_{{column.id}}
          @{{column.id}} = if amount = loaded_amount_{{column.id}}
            {% if ann[:money_currency] %}
              Grant::Money.new(amount, Grant::Currency.find({{ann[:money_currency]}}))
            {% else %}
              currency_code = @{{column.id}}_currency
              currency_code ? Grant::Money.new(amount, Grant::Currency.find(currency_code)) : nil
            {% end %}
          end
        end
      {% end %}
    {% end %}

    # Serialized columns compare their raw value with the value loaded, so they
    # keep a baseline, as do the columns in-place mutation detection watches.
    # Every other column captures its original lazily, when its setter first
    # changes it.
    __capture_loaded_serialized_baselines
    capture_mutation_baselines
  end

  # Stores the loaded raw value of each serialized column as its baseline.
  private def __capture_loaded_serialized_baselines : Nil
    {% begin %}
      {% for column in @type.instance_vars.select { |ivar| ivar.annotation(Grant::Column) && ivar.name.stringify.starts_with?("_serialized_") } %}
        dirty_tracking_hashes[0][{{column.name.stringify}}] = @{{column.name.id}}.as(Grant::Base::DirtyValue)
      {% end %}
    {% end %}
  end

  # Defines a column *decl* with the given *options*.
  macro column(decl, **options)
    {% type = decl.type %}
    {% unless Grant::BIG_DECIMAL_SUPPORT %}
      {% for declared_type in (type.is_a?(Union) ? type.types : [type]) %}
        {% if ["BigDecimal", "::BigDecimal", "Array(BigDecimal)", "Array(::BigDecimal)", "::Array(BigDecimal)", "::Array(::BigDecimal)"].includes?(declared_type.stringify) %}
          {% raise "The column #{@type.name}##{decl.var} is a BigDecimal, and Grant's BigDecimal support is opt-in: add `require \"grant/big_decimal\"` before `require \"grant\"`." %}
        {% end %}
      {% end %}
    {% end %}
    {% not_nilable_type = type.is_a?(Path) ? type.resolve : (type.is_a?(Union) ? type.types.reject(&.resolve.nilable?).first : (type.is_a?(Generic) ? type.resolve : type)) %}

    # Raise an exception if the delc type has more than 2 union types or if it has 2 types without nil
    # This prevents having a column typed to String | Int32 etc.
    {% if type.is_a?(Union) && (type.types.size > 2 || (type.types.size == 2 && !type.types.any?(&.resolve.nilable?))) %}
      {% raise "The column #{@type.name}##{decl.var} cannot consist of a Union with a type other than `Nil`." %}
    {% end %}

    {% column_type = (options[:column_type] && !options[:column_type].nil?) ? options[:column_type] : nil %}
    {% converter = (options[:converter] && !options[:converter].nil?) ? options[:converter] : nil %}
    {% primary_option = options[:primary] ? true : false %}
    # A JSON::Any column stores a JSON document: a native jsonb column on
    # PostgreSQL and JSON text elsewhere. No converter needs to be declared.
    {% converter = "Grant::Converters::JsonDocument".id if converter == nil && not_nilable_type.resolve == JSON::Any %}
    # A BigDecimal column stores exact decimal text; `scale:` also rounds on assignment.
    {% big_decimal_column = Grant::BIG_DECIMAL_SUPPORT && not_nilable_type.resolve.name.stringify == "BigDecimal" %}
    {% converter = "Grant::Converters::Decimal".id if converter == nil && big_decimal_column %}
    # A Grant::Decimal128 or Grant::Money column keeps every value at its
    # `scale:` exactly (see `Grant::Converters::Decimal128Column`); a value
    # that does not fit raises `Grant::DecimalColumnError` instead of rounding.
    {% exact_type_name = not_nilable_type.resolve.name.stringify %}
    {% decimal128_column = exact_type_name == "Mica::Decimal128" %}
    {% money_column = exact_type_name == "Mica::Money" %}
    {% column_precision = options[:precision] %}
    {% column_scale = options[:scale] %}
    {% money_currency = nil %}
    {% if decimal128_column || money_column %}
      {% column_precision = 18 if column_precision == nil %}
      {% column_scale = 4 if column_scale == nil %}
      {% unless column_precision.is_a?(NumberLiteral) && column_precision >= 1 && column_precision <= 38 %}
        {% raise "The column #{@type.name}##{decl.var} has `precision: #{column_precision}`; a #{exact_type_name.gsub(/Mica::/, "")} column takes a precision from 1 to 38" %}
      {% end %}
      {% unless column_scale.is_a?(NumberLiteral) && column_scale >= 0 && column_scale <= column_precision %}
        {% raise "The column #{@type.name}##{decl.var} has `scale: #{column_scale}`; a #{exact_type_name.gsub(/Mica::/, "")} column takes a scale from 0 to its precision (#{column_precision})" %}
      {% end %}
      {% if converter == nil %}
        {% converter = parse_type("Grant::Converters::#{money_column ? "MoneyColumn".id : "Decimal128Column".id}(#{column_precision}, #{column_scale})") %}
      {% end %}
      {% money_currency = options[:currency] if money_column %}
      {% if money_currency != nil && !money_currency.is_a?(StringLiteral) %}
        {% raise "The column #{@type.name}##{decl.var} has `currency: #{money_currency}`; give an ISO 4217 code as a string, such as `currency: \"USD\"`" %}
      {% end %}
    {% end %}
    {% if options[:currency] != nil && !money_column %}
      {% raise "The column #{@type.name}##{decl.var} has `currency:`, which only a Grant::Money column takes" %}
    {% end %}
    # Int8, Int16 and limited integers are bound and read as Int64 (drivers have nothing narrower).
    {% converter = parse_type("Grant::Converters::SmallInteger(#{not_nilable_type.resolve.id})") if converter == nil && !primary_option && (not_nilable_type.resolve == Int8 || not_nilable_type.resolve == Int16 || (options[:limit] && (not_nilable_type.resolve == Int32 || not_nilable_type.resolve == Int64))) %}
    {% if not_nilable_type.resolve == JSON::Any %}
      {% Grant::JsonStoreAccessor::JSON_COLUMNS["#{@type.name}##{decl.var}"] = true %}
    {% end %}
    # `type: :jsonb` spells the same JSON document column out; it is only valid on a JSON::Any column.
    {% if options[:type] != nil && (options[:type] != :jsonb || not_nilable_type.resolve != JSON::Any) %}
      {% raise "The column #{@type.name}##{decl.var} has `type: #{options[:type]}`; only `type: :jsonb` on a JSON::Any column is supported" %}
    {% end %}
    {% primary = (options[:primary] && !options[:primary].nil?) ? options[:primary] : false %}
    # An explicit `auto:` on a primary key wins. Without one, only integer and
    # UUID keys default to `auto: true`, since only they can be generated on
    # insert; any other key type (a String slug, say) defaults to `auto: false`.
    {% auto_generatable = not_nilable_type.resolve < Int || not_nilable_type.resolve == UUID %}
    {% auto = primary && (options[:auto] == nil ? auto_generatable : options[:auto]) %}

    {% nilable = (type.is_a?(Path) ? type.resolve.nilable? : (type.is_a?(Union) ? type.types.any?(&.resolve.nilable?) : (type.is_a?(Generic) ? type.resolve.nilable? : type.nilable?))) %}

    # ── Per-target column gating ───────────────────────────────────────────────
    # `targets:` restricts a column to one or more build targets. The active
    # target is the top-level `GRANT_COMPILE_TARGET` constant, set by
    # `require "grant/target/<name>"` (or by the app directly) BEFORE models
    # expand — there is no `-D` flag. When the active target is NOT among
    # `targets:`, the column is compiled out entirely (no ivar, accessors,
    # (de)serialization, or field-list entry) — it does not exist on that target,
    # at zero runtime cost. No `targets:`, or no target set at all, ⇒ present on
    # every target (the shared sync columns; the default/untargeted build keeps
    # every column).
    {% targets = (options[:targets] && !options[:targets].nil?) ? options[:targets] : nil %}

    # Read the active build target via the top-level namespace, nil-safe: an
    # untargeted build (constant absent) yields `nil`, so every gated column is
    # emitted. (`@top_level.has_constant?` / `.constant` — verified against the
    # compiler; see docs/compile_target_adapters.md.)
    {% active_target = @top_level.has_constant?("GRANT_COMPILE_TARGET") ? @top_level.constant("GRANT_COMPILE_TARGET") : nil %}

    {% if targets != nil %}
      # A column's identity (and especially the primary / sync key) must be the
      # same on every target so rows can be synchronised. Gating the primary key
      # would make it absent on some targets — forbidden.
      {% if primary %}
        {% raise "The primary key column #{@type.name}##{decl.var} cannot be gated with `targets:`. " \
                 "Primary and sync-key columns must be present on every build target." %}
      {% end %}

      {% unless targets.is_a?(ArrayLiteral) %}
        {% raise "The column #{@type.name}##{decl.var} `targets:` option must be an array of symbols, e.g. targets: [:web, :mobile]." %}
      {% end %}

      # Emit iff no target is set (untargeted build → keep everything) OR the
      # active target is one of this column's `targets`.
      {% emit = (active_target == nil) || targets.includes?(active_target) %}
    {% else %}
      # Ungated columns are present on every target (including the default build
      # where no target constant is set).
      {% emit = true %}
    {% end %}

    {% if emit %}
    @[Grant::Column(column_type: {{column_type}}, converter: {{converter}}, auto: {{auto}}, primary: {{primary}}, nilable: {{nilable}}, setter_type: {{not_nilable_type}}, null: {{options[:null]}}, limit: {{options[:limit]}}, precision: {{column_precision}}, scale: {{column_scale}}, comment: {{options[:comment]}}, collation: {{options[:collation]}}, default_sql: {{options[:default_sql]}}, uuid_version: {{options[:uuid_version]}}, exact_decimal: {{decimal128_column || money_column}}, money: {{money_column}}, money_currency: {{money_currency}})]
    {% if options[:money_companion] %}
      # The currency appears inside the Money column's JSON and YAML object.
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
    {% end %}
    @{{decl.var}} : {{decl.type}}? {% unless decl.value.is_a? Nop %} = {{decl.value}} {% end %}

    # The value assigned by mass assignment before conversion, when it
    # differed from the converted value; otherwise the current value.
    def {{decl.var.id}}_before_type_cast : Grant::Columns::Type
      attribute_before_type_cast({{decl.var.stringify}})
    end

    # Returns whether the next save will change this column.
    def will_save_change_to_{{decl.var.id}}? : Bool
      will_save_change_to_attribute?({{decl.var.stringify}})
    end

    # Tests the pending change against the supplied *from* and *to* values.
    # An omitted filter matches any value. An explicit nil matches only nil.
    def will_save_change_to_{{decl.var.id}}?(*, from = Grant::Dirty::UNFILTERED, to = Grant::Dirty::UNFILTERED) : Bool
      {% if converter %}
        __dirty_change_matches_{{decl.var.id}}(attribute_change_to_be_saved({{decl.var.stringify}}), from, to)
      {% else %}
        dirty_change_matches?(attribute_change_to_be_saved({{decl.var.stringify}}), from, to)
      {% end %}
    end

    {% if converter %}
      # Whether a stored change has the given `from:`/`to:` values. A filter may
      # be the column type (an enum member, say) or the stored representation.
      private def __dirty_change_matches_{{decl.var.id}}(change : Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)?, from, to) : Bool
        return false unless change
        __dirty_value_matches_{{decl.var.id}}(change[0], from) && __dirty_value_matches_{{decl.var.id}}(change[1], to)
      end

      private def __dirty_value_matches_{{decl.var.id}}(stored : Grant::Base::DirtyValue, filter) : Bool
        return true if filter.is_a?(Grant::Dirty::Unfiltered)
        return true if stored == filter
        {% resolved_filter_converter = parse_type(converter.stringify).resolve %}
        {% if resolved_filter_converter.has_method?(:from_db) || resolved_filter_converter.class.has_method?(:from_db) %}
          __typed_dirty_{{decl.var.id}}(stored) == filter
        {% else %}
          false
        {% end %}
      end
    {% end %}

    # Tests the last saved change against the supplied *from* and *to* values.
    # Converted columns also accept their typed values as filters.
    def saved_change_to_{{decl.var.id}}?(*, from = Grant::Dirty::UNFILTERED, to = Grant::Dirty::UNFILTERED) : Bool
      {% if converter %}
        __dirty_change_matches_{{decl.var.id}}(saved_change_to_attribute({{decl.var.stringify}}), from, to)
      {% else %}
        dirty_change_matches?(saved_change_to_attribute({{decl.var.stringify}}), from, to)
      {% end %}
    end

    def saved_change_to_{{decl.var.id}} : Tuple({{not_nilable_type}}?, {{not_nilable_type}}?)?
      if change = saved_change_to_attribute({{decl.var.stringify}})
        {__typed_dirty_{{decl.var.id}}(change[0]), __typed_dirty_{{decl.var.id}}(change[1])}
      end
    end

    def {{decl.var.id}}_previously_changed?(*, from = Grant::Dirty::UNFILTERED, to = Grant::Dirty::UNFILTERED) : Bool
      saved_change_to_{{decl.var.id}}?(from: from, to: to)
    end

    def {{decl.var.id}}_previously_was : {{not_nilable_type}}?
      if change = saved_change_to_attribute({{decl.var.stringify}})
        __typed_dirty_{{decl.var.id}}(change[0])
      else
        @{{decl.var.id}}
      end
    end

    def {{decl.var.id}}_in_database : {{not_nilable_type}}?
      if change = attribute_change_to_be_saved({{decl.var.stringify}})
        __typed_dirty_{{decl.var.id}}(change[0])
      else
        @{{decl.var.id}}
      end
    end

    def {{decl.var.id}}_change_to_be_saved : Tuple({{not_nilable_type}}?, {{not_nilable_type}}?)?
      if change = attribute_change_to_be_saved({{decl.var.stringify}})
        {__typed_dirty_{{decl.var.id}}(change[0]), __typed_dirty_{{decl.var.id}}(change[1])}
      end
    end

    def restore_{{decl.var.id}}! : Nil
      restore_attribute!({{decl.var.stringify}})
    end

    def {{decl.var.id}}_will_change! : Nil
      attribute_will_change!({{decl.var.stringify}})
    end

    {% if options[:scale] && converter && parse_type(converter.stringify).resolve.name(generic_args: false).stringify == "Grant::Converters::Decimal" %}
      # :nodoc:
      # The scale of this column, for its counters. It stands in the record,
      # like the setter, so every name means the same in both.
      # collar: none, a counter step calls it. decimal_scale_forms_spec.cr walks every form of a scale.
      def __decimal_scale_of_{{decl.var.id}} : Int32
        ({{options[:scale]}}).to_i32
      end

      # A number, a constant and arithmetic on them give each model below this
      # one the same scale, because a constant is looked up from here. Of
      # everything else an abstract model cannot know that.
      {% scale_is_shared = true; scale_nodes = [options[:scale]] %}
      {% for node in scale_nodes %}
        {% if node.is_a?(Expressions) %}
          {% node.expressions.each { |part| scale_nodes << part } %}
        {% elsif node.is_a?(Call) && node.receiver && !node.named_args && !node.block && !node.block_arg && %w(+ - * / // % **).includes?(node.name.stringify) %}
          {% scale_nodes << node.receiver; node.args.each { |part| scale_nodes << part } %}
        {% elsif !node.is_a?(NumberLiteral) && !node.is_a?(Path) %}
          {% scale_is_shared = false %}
        {% end %}
      {% end %}
      {% if scale_is_shared %}
        # :nodoc:
        # The scale of this column in every model below this one.
        # collar: none, a counter of an abstract model calls it. decimal_scale_forms_spec.cr walks every form of a scale.
        def self.__shared_decimal_scale_of_{{decl.var.id}} : Int32
          ({{options[:scale]}}).to_i32
        end
      {% end %}
    {% end %}

    # Assignment hook applied by the setter (see `normalizes`).
    private def __assign_hook_{{decl.var.id}}(value)
      {% if options[:scale] && big_decimal_column %}
        value.is_a?(BigDecimal) ? value.round({{options[:scale]}}, mode: :ties_away) : value
      {% elsif decimal128_column %}
        return value unless value.is_a?(Grant::Decimal128)
        if reason = {{converter}}.reason_value_does_not_fit(value)
          raise Grant::DecimalColumnError.new({{@type.name.stringify}}, {{decl.var.stringify}}, reason)
        end
        {{converter}}.at_column_scale(value)
      {% elsif money_column %}
        return value unless value.is_a?(Grant::Money)
        {% if money_currency %}
          unless value.currency.code == {{money_currency}}
            raise Grant::DecimalColumnError.new({{@type.name.stringify}}, {{decl.var.stringify}}, "holds #{{{money_currency}}} only, and #{value} is in #{value.currency.code}")
          end
        {% end %}
        amount_column = Grant::Converters::Decimal128Column({{column_precision}}, {{column_scale}})
        if reason = amount_column.reason_value_does_not_fit(value.amount)
          raise Grant::DecimalColumnError.new({{@type.name.stringify}}, {{decl.var.stringify}}, reason)
        end
        Grant::Money.new(amount_column.at_column_scale(value.amount), value.currency)
      {% else %}
        value
      {% end %}
    end

    # Called by the setter after the value is accepted (see `enum_attribute`).
    private def __after_assign_{{decl.var.id}}(value)
      {% if money_column && !money_currency %}
        # The companion column holds the currency of a Money column.
        self.{{decl.var.id}}_currency = value.try(&.currency.code)
      {% end %}
    end

    # Lets a column take over mass assignment of a raw value (see
    # `enum_attribute`); returns true when it consumed the value.
    private def __mass_assign_special_{{decl.var.id}}(value) : Bool
      {% if money_column %}
        # A String is "12.30 USD", or a bare amount in the column's fixed
        # currency (or the currency the record already holds).
        return false unless value.is_a?(String)
        begin
          amount_text, _, code = value.strip.partition(' ')
          code = code.strip
          {% if money_currency %}
            code = {{money_currency}} if code.empty?
          {% else %}
            code = @{{decl.var.id}}_currency.to_s if code.empty?
          {% end %}
          raise ArgumentError.new("#{value.inspect} names no currency") if code.empty?
          amount = Grant::Decimal128.parse?(amount_text) || raise ArgumentError.new("Invalid amount: #{value.inspect}")
          currency = Grant::Currency.find?(code) || raise ArgumentError.new("Unknown currency: #{code.inspect}")
          self.{{decl.var.id}} = Grant::Money.new(amount, currency)
        rescue ex : ArgumentError
          errors << Grant::ConversionError.new({{decl.var.stringify}}, ex.message)
        end
        true
      {% else %}
        false
      {% end %}
    end

    {% if decimal128_column || money_column %}
      # The value a query condition on this column binds for *value* (see
      # `Grant::Normalization::ClassMethods#coerce_where_value`).
      #
      # :nodoc:
      def self.__coerce_where_{{decl.var.id}}(value)
        __decimal_bind_{{decl.var.id}}(value)
      end

      # :nodoc:
      def self.__decimal_bind_{{decl.var.id}}(value)
        amount_column = Grant::Converters::Decimal128Column({{column_precision}}, {{column_scale}})
        if value.is_a?(Grant::Decimal128)
          amount_column.bind_value(value, adapter)
        elsif value.is_a?(Grant::Money)
          amount_column.bind_value(value.amount, adapter)
        elsif value.is_a?(Array(Grant::Decimal128))
          amount_column.bind_values(value, adapter)
        elsif value.is_a?(Array(Grant::Money))
          amount_column.bind_values(value.map(&.amount), adapter)
        else
          value
        end
      end
    {% end %}

    {% if money_column && !money_currency %}
      column {{decl.var.id}}_currency : String?, limit: 3, null: {{nilable ? true : false}}, money_companion: true
    {% end %}

    # Turns a value kept by dirty tracking (the database representation) back
    # into the column type. A converter must define `from_db` for this.
    private def __typed_dirty_{{decl.var.id}}(value : Grant::Base::DirtyValue) : {{not_nilable_type}}?
      {% if converter %}
        {% resolved_converter = parse_type(converter.stringify).resolve %}
        {% if resolved_converter.has_method?(:from_db) || resolved_converter.class.has_method?(:from_db) %}
          {{converter}}.from_db(value)
        {% else %}
          raise Grant::ConverterError.new({{@type.name.stringify}}, {{decl.var.stringify}}, {{converter.stringify}})
        {% end %}
      {% else %}
        value.as?({{not_nilable_type}})
      {% end %}
    end

    # True when the attribute was assigned since the record was loaded or last
    # saved (ActiveModel's `<attr>_came_from_user?`).
    def {{decl.var.id}}_came_from_user? : Bool
      attribute_came_from_user?({{decl.var.stringify}})
    end

    {% if nilable || primary %}
      def {{decl.var.id}}=(value : {{not_nilable_type}}?)
        __guard_readonly_attribute!({{decl.var.stringify}})
        # `normalizes` overrides this hook; unaffected columns pay an inlined identity call.
        value = __assign_hook_{{decl.var.id}}(value)
        # Dirty tracking records a change against the value the record held
        # before this assignment; nothing is captured until a value changes.
        unless @dirty_tracking_suspended
          {% if converter %}
            __record_column_dirty_change(
              {{decl.var.stringify}},
              {{converter}}.to_db(@{{decl.var.id}}).as(Grant::Base::DirtyValue),
              {{converter}}.to_db(value).as(Grant::Base::DirtyValue)
            )
          {% else %}
            old_value = @{{decl.var.id}}
            unless old_value == value
              __record_column_dirty_change(
                {{decl.var.stringify}},
                old_value.is_a?(Grant::Base::DirtyValue) ? old_value : old_value.to_s.as(Grant::Base::DirtyValue),
                value.is_a?(Grant::Base::DirtyValue) ? value : value.to_s.as(Grant::Base::DirtyValue)
              )
            end
          {% end %}
        end

        discard_before_type_cast({{decl.var.stringify}})
        @{{decl.var.id}} = value
        __after_assign_{{decl.var.id}}(value)
        value
      end

      def {{decl.var.id}} : {{not_nilable_type}}?
        @{{decl.var}}
      end

      # Returns the raw nullable value without asserting presence. This is
      # useful while building a new record (for example, when prefilling a
      # form) even when the persisted column is declared non-nilable.
      def {{decl.var.id}}? : {{not_nilable_type}}?
        @{{decl.var}}
      end

      def {{decl.var.id}}! : {{not_nilable_type}}
        raise NilAssertionError.new {{@type.name.stringify}} + "#" + {{decl.var.stringify}} + " cannot be nil" if @{{decl.var}}.nil?
        @{{decl.var}}.not_nil!
      end

      # Dirty tracking methods

      # Returns true if the {{decl.var.id}} attribute has been changed.
      #
      # This is a convenience method equivalent to `attribute_changed?({{decl.var.stringify}})`.
      #
      # ```
      # user.{{decl.var.id}} = "new value"
      # user.{{decl.var.id}}_changed? # => true
      # ```
      def {{decl.var.id}}_changed? : Bool
        refresh_dirty
        @changed_attributes.try(&.has_key?({{decl.var.stringify}})) || false
      end

      # Returns the original value of {{decl.var.id}} before it was changed.
      #
      # If the attribute hasn't changed, returns the current value.
      # This is a convenience method equivalent to `attribute_was({{decl.var.stringify}})`.
      #
      # ```
      # original_value = user.{{decl.var.id}}
      # user.{{decl.var.id}} = "new value"
      # user.{{decl.var.id}}_was # => original_value
      # ```
      def {{decl.var.id}}_was : {{not_nilable_type}}?
        refresh_dirty
        if change = @changed_attributes.try(&.[{{decl.var.stringify}}]?)
          __typed_dirty_{{decl.var.id}}(change[0])
        else
          @{{decl.var.id}}
        end
      end

      # Returns a tuple of the original and new values if {{decl.var.id}} has changed.
      #
      # Returns nil if the attribute hasn't changed.
      #
      # ```
      # user.{{decl.var.id}} # => "old value"
      # user.{{decl.var.id}} = "new value"
      # user.{{decl.var.id}}_change # => {"old value", "new value"}
      # ```
      def {{decl.var.id}}_change : Tuple({{not_nilable_type}}?, {{not_nilable_type}}?)?
        refresh_dirty
        if change = @changed_attributes.try(&.[{{decl.var.stringify}}]?)
          {__typed_dirty_{{decl.var.id}}(change[0]), __typed_dirty_{{decl.var.id}}(change[1])}
        end
      end

      # Returns the value of {{decl.var.id}} before the last save.
      #
      # If the attribute wasn't changed in the last save, returns current value.
      #
      # ```
      # user.{{decl.var.id}} = "new value"
      # user.save
      # user.{{decl.var.id}}_before_last_save # => "old value"
      # ```
      def {{decl.var.id}}_before_last_save : {{not_nilable_type}}?
        if change = @previous_changes.try(&.[{{decl.var.stringify}}]?)
          __typed_dirty_{{decl.var.id}}(change[0])
        else
          @{{decl.var.id}}
        end
      end
    {% else %}
      def {{decl.var.id}}=(value : {{type.id}})
        __guard_readonly_attribute!({{decl.var.stringify}})
        # `normalizes` overrides this hook; unaffected columns pay an inlined identity call.
        value = __assign_hook_{{decl.var.id}}(value)
        # Dirty tracking records a change against the value the record held
        # before this assignment; nothing is captured until a value changes.
        unless @dirty_tracking_suspended
          {% if converter %}
            __record_column_dirty_change(
              {{decl.var.stringify}},
              {{converter}}.to_db(@{{decl.var.id}}).as(Grant::Base::DirtyValue),
              {{converter}}.to_db(value).as(Grant::Base::DirtyValue)
            )
          {% else %}
            old_value = @{{decl.var.id}}
            unless old_value == value
              __record_column_dirty_change(
                {{decl.var.stringify}},
                old_value.is_a?(Grant::Base::DirtyValue) ? old_value : old_value.to_s.as(Grant::Base::DirtyValue),
                value.is_a?(Grant::Base::DirtyValue) ? value : value.to_s.as(Grant::Base::DirtyValue)
              )
            end
          {% end %}
        end

        discard_before_type_cast({{decl.var.stringify}})
        @{{decl.var.id}} = value
        __after_assign_{{decl.var.id}}(value)
        value
      end

      def {{decl.var.id}} : {{type.id}}
        raise NilAssertionError.new {{@type.name.stringify}} + "#" + {{decl.var.stringify}} + " cannot be nil" if @{{decl.var}}.nil?
        @{{decl.var}}.not_nil!
      end

      # Returns the raw nullable value without asserting presence. A new model
      # may not have received this required attribute yet.
      def {{decl.var.id}}? : {{type.id}}?
        @{{decl.var}}
      end

      # Dirty tracking methods

      # Returns true if the {{decl.var.id}} attribute has been changed.
      #
      # This is a convenience method equivalent to `attribute_changed?({{decl.var.stringify}})`.
      #
      # ```
      # user.{{decl.var.id}} = "new value"
      # user.{{decl.var.id}}_changed? # => true
      # ```
      def {{decl.var.id}}_changed? : Bool
        refresh_dirty
        @changed_attributes.try(&.has_key?({{decl.var.stringify}})) || false
      end

      # Returns the original value of {{decl.var.id}} before it was changed.
      #
      # If the attribute hasn't changed, returns the current value.
      # This is a convenience method equivalent to `attribute_was({{decl.var.stringify}})`.
      #
      # ```
      # original_value = user.{{decl.var.id}}
      # user.{{decl.var.id}} = "new value"
      # user.{{decl.var.id}}_was # => original_value
      # ```
      def {{decl.var.id}}_was : {{type.id}}
        refresh_dirty
        if change = @changed_attributes.try(&.[{{decl.var.stringify}}]?)
          __typed_dirty_{{decl.var.id}}(change[0]).not_nil!
        else
          @{{decl.var.id}}.not_nil!
        end
      end

      # Returns a tuple of the original and new values if {{decl.var.id}} has changed.
      #
      # Returns nil if the attribute hasn't changed.
      #
      # ```
      # user.{{decl.var.id}} # => "old value"
      # user.{{decl.var.id}} = "new value"
      # user.{{decl.var.id}}_change # => {"old value", "new value"}
      # ```
      def {{decl.var.id}}_change : Tuple({{type.id}}, {{type.id}})?
        refresh_dirty
        if change = @changed_attributes.try(&.[{{decl.var.stringify}}]?)
          {__typed_dirty_{{decl.var.id}}(change[0]).not_nil!, __typed_dirty_{{decl.var.id}}(change[1]).not_nil!}
        end
      end

      # Returns the value of {{decl.var.id}} before the last save.
      #
      # If the attribute wasn't changed in the last save, returns current value.
      #
      # ```
      # user.{{decl.var.id}} = "new value"
      # user.save
      # user.{{decl.var.id}}_before_last_save # => "old value"
      # ```
      def {{decl.var.id}}_before_last_save : {{type.id}}
        if change = @previous_changes.try(&.[{{decl.var.stringify}}]?)
          __typed_dirty_{{decl.var.id}}(change[0]).not_nil!
        else
          @{{decl.var.id}}.not_nil!
        end
      end
    {% end %}
    {% end %}
  end

  # include created_at and updated_at that will automatically be updated
  #
  # `precision:` (0 to 9) truncates every stamped value to that many fractional
  # digits, so the in-memory value equals what a column of that precision keeps.
  #
  # The same `precision:` shapes the DDL (`DATETIME(6)` / `TIMESTAMP(6)`), and
  # `null: false` makes both columns `NOT NULL` (the default stays nullable).
  macro timestamps(precision = nil, null = true)
    {% if precision %}
      column created_at : Time?, precision: {{ precision }}, null: {{ null }}
      column updated_at : Time?, precision: {{ precision }}, null: {{ null }}
    {% else %}
      column created_at : Time?, null: {{ null }}
      column updated_at : Time?, null: {{ null }}
    {% end %}
    {% if precision %}
      def self.timestamp_precision : Int32?
        {{ precision }}
      end
    {% end %}
  end

  def to_h
    fields = {{"Hash(String, Union(#{@type.instance_vars.select(&.annotation(Grant::Column)).map(&.type.id).splat})).new".id}}

    {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
      {% nilable = (column.type.is_a?(Path) ? column.type.resolve.nilable? : (column.type.is_a?(Union) ? column.type.types.any?(&.resolve.nilable?) : (column.type.is_a?(Generic) ? column.type.resolve.nilable? : column.type.nilable?))) %}

      begin
      {% if column.type.id == Time.id %}
        fields["{{column.name}}"] = {{column.name.id}}.try(&.in(Grant.settings.default_timezone).to_s(Grant::DATETIME_FORMAT))
      {% elsif column.type.id == Slice.id %}
        fields["{{column.name}}"] = {{column.name.id}}.try(&.to_s(""))
      {% else %}
        fields["{{column.name}}"] = {{column.name.id}}
      {% end %}
      rescue ex : NilAssertionError
        {% if nilable %}
        fields["{{column.name}}"] = nil
        {% end %}
      end
    {% end %}

    fields
  end

  def set_attributes(hash : Hash(String | Symbol, T)) : self forall T
    if self.class.has_attribute_aliases?
      hash = hash.transform_keys { |key| self.class.resolve_attribute_alias(key.to_s).as(String | Symbol) }
    end

    # True when the Hash can hold a value that a parser never makes, such as an
    # enum member or a record. Parsed data (column values, JSON, YAML, and lists
    # and Hashes of them) gives a new record no generated key here.
    holds_an_app_value = {% begin %}
      {% found = false %}
      {% for type in T.union_types %}
        {% is_a_list = type.stringify.starts_with?("Array(") || type.stringify.starts_with?("Set(") %}
        {% for item in is_a_list ? type.type_vars.first.union_types : [type] %}
          {% is_parsed = item.stringify == "JSON::Any" || item.stringify == "YAML::Any" || item.stringify.starts_with?("Hash(") %}
          {% found = true unless is_parsed || Grant::Columns::Type.resolve.union_types.includes?(item) %}
        {% end %}
      {% end %}
      {{ found }}
    {% end %}

    {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
      {% ann = column.annotation(Grant::Column) %}
      {% if ann[:nilable] == true %}
        {% setter_type = column.type %}
      {% else %}
        {% setter_type = ann[:setter_type] %}
      {% end %}
      # A new record takes the generated key given beside an app's own value, and
      # nil gives none; a saved record keeps its own.
      if hash.has_key?({{column.stringify}}){% if ann[:primary] && ann[:auto] != false %} && holds_an_app_value && new_record? && !hash[{{column.stringify}}].nil?{% end %} && !__mass_assign_special_{{column.name.id}}(hash[{{column.stringify}}])
        error = nil
        begin
          val = Grant::Type.convert_type hash[{{column.stringify}}], {{setter_type}}
        rescue ex : ArgumentError
          error =  Grant::ConversionError.new({{column.name.stringify}}, ex.message)
        end

        if error
          # Nothing to assign. `val` is shared by every column of this method,
          # so after a failed conversion it still holds the previous column's
          # value.
        elsif !val.is_a? {{setter_type}}
          error = Grant::ConversionError.new({{column.name.stringify}}, "Expected {{column.id}} to be {{setter_type}} but got #{typeof(val)}.")
        else
          begin
            self.{{column}} = val
            # Keep the raw input only when conversion changed it.
            raw_input = hash[{{column.stringify}}]
            if raw_input.is_a?(Grant::Columns::Type) && raw_input != val
              capture_before_type_cast({{column.stringify}}, raw_input)
            end
          rescue ex : ArgumentError
            # A setter that refuses the value (a decimal past its column's
            # scale, say) is a conversion error, as on the keyword path.
            error = Grant::ConversionError.new({{column.name.stringify}}, ex.message)
          end
        end

        if error
          errors << error
          # Keep the input that failed conversion for numericality validators.
          failed_input = hash[{{column.stringify}}]
          __record_unconvertible_input({{column.name.stringify}}, failed_input) if failed_input.is_a?(Grant::Columns::Type)
        end
      end
    {% end %}
    hash.each do |attribute_name, value|
      Grant::AssociationRegistry.assign(self, attribute_name.to_s, value)
    end
    self
  end

  # `set_attributes` for keyword arguments that all name assignable columns:
  # the same conversion, error recording and before-type-cast capture per
  # column, read straight from the named tuple, so `Model.new(name: "x")` does
  # not build an attribute Hash first. Arguments that name anything else (an
  # association, a virtual attribute, an alias, an auto-generated key) take the
  # Hash path.
  #
  # :nodoc:
  # collar: none, both forms of Base.new (with and without a block) reach this keyword path; attributes with an association object among them, and those that #assign_attributes, #update and .create take, go to #set_attributes; its boundary specs are the "an Int32 column given text" describe in w6_numericality_raw_value_spec.cr.
  def __set_named_attributes(args : T) : Nil forall T
    {% begin %}
      {% assignable = @type.instance_vars.select { |ivar| (ann = ivar.annotation(Grant::Column)) && (!ann[:primary] || (ann[:primary] && ann[:auto] == false)) } %}
      {% assignable_names = assignable.map(&.name.stringify) %}
      {% direct = !T.keys.empty? && T.keys.all? { |key| assignable_names.includes?(key.stringify) } %}
      {% if direct %}
        if self.class.has_attribute_aliases?
          set_attributes(Grant::Base.__string_keyed_attributes(args))
          return
        end

        {% for column in assignable %}
          {% if T.keys.map(&.stringify).includes?(column.name.stringify) %}
            {% ann = column.annotation(Grant::Column) %}
            {% if ann[:nilable] == true %}
              {% setter_type = column.type %}
            {% else %}
              {% setter_type = ann[:setter_type] %}
            {% end %}
            raw_input = args[{{column.name.symbolize}}]
            if !__mass_assign_special_{{column.name.id}}(raw_input)
              error = nil
              begin
                val = Grant::Type.convert_type raw_input, {{setter_type}}
              rescue ex : ArgumentError
                error = Grant::ConversionError.new({{column.name.stringify}}, ex.message)
              end

              if error
                # Nothing to assign. `val` is shared by every column of this
                # method, so after a failed conversion it still holds the
                # previous column's value.
              elsif !val.is_a? {{setter_type}}
                error = Grant::ConversionError.new({{column.name.stringify}}, "Expected {{column.id}} to be {{setter_type}} but got #{typeof(val)}.")
              else
                begin
                  self.{{column}} = val
                  # Keep the raw input only when conversion changed it.
                  if raw_input.is_a?(Grant::Columns::Type) && raw_input != val
                    capture_before_type_cast({{column.stringify}}, raw_input)
                  end
                rescue ex : ArgumentError
                  # A setter that refuses the value (an encrypted attribute's
                  # reserved prefix, say) is a conversion error, as on the Hash path.
                  error = Grant::ConversionError.new({{column.name.stringify}}, ex.message)
                end
              end

              if error
                errors << error
                # Keep the input that failed conversion for numericality validators.
                __record_unconvertible_input({{column.name.stringify}}, raw_input) if raw_input.is_a?(Grant::Columns::Type)
              end
            end
          {% end %}
        {% end %}
      {% else %}
        set_attributes(Grant::Base.__string_keyed_attributes(args))
      {% end %}
    {% end %}
  end

  # Converts and assigns one model column during value-object mass
  # assignment. Keeping this at the column boundary applies both the declared
  # conversion and the generated dirty-tracking setter.
  def assign_mass_assignment_column(attribute_name : String, value : Grant::Columns::Type) : Nil
    attribute_name = self.class.resolve_attribute_alias(attribute_name)
    return if Grant::Columns::VirtualAttributeRegistry.assign(self, attribute_name, value)

    {% begin %}
    case attribute_name
    {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
      {% ann = column.annotation(Grant::Column) %}
      when {{column.name.stringify}}
        {% if ann[:nilable] == true %}
          {% setter_type = column.type %}
        {% else %}
          {% setter_type = ann[:setter_type] %}
        {% end %}
        begin
          return if __mass_assign_special_{{column.name.id}}(value)
          converted_value = Grant::Type.convert_type(value, {{setter_type}})
          if converted_value.is_a?({{setter_type}})
            self.{{column.name.id}} = converted_value
            capture_before_type_cast({{column.name.stringify}}, value) if value != converted_value
          else
            errors << Grant::ConversionError.new({{column.name.stringify}}, "Expected {{column.name.id}} to be {{setter_type}} but got #{typeof(converted_value)}.")
            __record_unconvertible_input({{column.name.stringify}}, value)
          end
        rescue ex : ArgumentError
          errors << Grant::ConversionError.new({{column.name.stringify}}, ex.message)
          __record_unconvertible_input({{column.name.stringify}}, value)
        end
    {% end %}
    else
      if encrypted_attribute = self.class.encrypted_attributes[attribute_name]?
        case value
        when String
          encrypted_attribute.assign(self, value)
        when Nil
          encrypted_attribute.assign(self, nil)
        else
          errors << Grant::ConversionError.new(attribute_name, "Expected #{attribute_name} to be String? but got #{typeof(value)}.")
        end
      else
        raise "Cannot write attribute #{attribute_name}, invalid attribute"
      end
    end
    {% end %}
  end

  # Reads an association key as an amount, independent of the source adapter.
  # :nodoc:
  # collar: none, association readers and writers call it. decimal_key_lookup_spec.cr checks amounts transferred between declarations.
  def __read_key(column : String | Symbol) : Grant::Columns::Type
    value = read_attribute(column)
    value.is_a?(Grant::StoredDecimal) ? value.decimal : value
  end

  def read_attribute(attribute_name : Symbol | String) : Type
    {% begin %}
      case attribute_name.to_s
      {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
        {% ann = column.annotation(Grant::Column) %}
      when "{{ column.name }}"
        {% if ann[:converter] %}
          {{ann[:converter]}}.to_db @{{column.name.id}}
        {% else %}
          @{{ column.name.id }}
        {% end %}
      {% end %}
      else
        raise "Cannot read attribute #{attribute_name}, invalid attribute"
      end
    {% end %}
  end

  def write_attribute(attribute_name : String | Symbol, value : Grant::Columns::Type)
    {% begin %}
      case attribute_name.to_s
      {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
        when {{column.name.stringify}}
          if value.is_a?({{column.type}})
            self.{{column.name.id}} = value
          else
            raise "Cannot write attribute #{attribute_name}: expected {{column.type}} but got #{value.class}"
          end
      {% end %}
      else
        raise "Cannot write attribute #{attribute_name}, invalid attribute"
      end
    {% end %}
  end

  def primary_key_value
    {% begin %}
      {% primary_key = @type.instance_vars.find { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
      {% raise raise "A primary key must be defined for #{@type.name}." unless primary_key %}
      {{primary_key.id}}
    {% end %}
  end

  # Get all primary key columns for composite key support
  def self.primary_key_columns : Array(String)
    {% begin %}
      {% primary_keys = @type.instance_vars.select { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] }.map(&.name.stringify) %}
      {{primary_keys.empty? ? "[] of String".id : primary_keys}}
    {% end %}
  end

  # Get primary key values as a hash for composite key support
  def primary_key_values : Hash(String, Grant::Columns::Type)
    values = {} of String => Grant::Columns::Type
    {% for column in @type.instance_vars.select { |ivar| (ann = ivar.annotation(Grant::Column)) && ann[:primary] } %}
      values[{{column.name.stringify}}] = {{column.name.id}}
    {% end %}
    values
  end

  # Check if model has composite primary key
  @[TypeOnce]
  def self.composite_primary_key? : Bool
    primary_key_columns.size > 1
  end

  # Capture current values as original attributes after save
  protected def capture_original_attributes
    ensure_dirty_tracking_initialized
    {% for column in @type.instance_vars.select(&.annotation(Grant::Column)) %}
      {% column_name = column.name.id.stringify %}
      {% ann = column.annotation(Grant::Column) %}
      # Convert value for storage if there's a converter
      {% if ann[:converter] %}
        dirty_tracking_hashes[0][{{column_name}}] = {{ann[:converter]}}.to_db(@{{column.name.id}}).as(Grant::Base::DirtyValue)
      {% else %}
        # Store the raw value for dirty tracking
        raw_value = @{{column.name.id}}
        dirty_tracking_hashes[0][{{column_name}}] = baseline_dirty_value({{column_name}}, raw_value.is_a?(Grant::Base::DirtyValue) ? raw_value : raw_value.to_s.as(Grant::Base::DirtyValue))
      {% end %}
    {% end %}
  end
end
