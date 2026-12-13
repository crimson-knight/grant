require "../strict_annotations"
require "./builder"

# Copies the relation components that need no model-specific interpretation.
# :nodoc:
class Grant::Query::RelationState
  # collar: none, Builder#merge! combines order terms. See w6_merge_order_spec.cr.
  def merge_order_fields!(other : Grant::Query::RelationState, replacing : Bool) : Nil
    if replacing
      self.order_fields = other.order_fields.dup
    else
      unless other.order_fields.empty?
        known = @order_fields.to_set
        other.order_fields.each do |term|
          own_order_fields << term if known.add?(term)
        end
      end
    end
  end

  # collar: none, Builder#merge! delegates the combined state change. See relation_components_spec.cr.
  def merge_components_from!(other : Grant::Query::RelationState, include_select : Bool = true, include_strict_loading : Bool = true) : Nil
    merge_group_fields_from!(other)
    merge_select_columns_from!(other) if include_select
    merge_limits_and_offsets_from!(other)
    merge_association_loads_from!(other)
    @strict_loading = true if include_strict_loading && other.strict_loading?
    merge_locking_from!(other)
    merge_join_clauses_from!(other)
    merge_simple_flags_from!(other)
  end

  # collar: none, Builder#merge! combines groups. See relation_components_spec.cr.
  private def merge_group_fields_from!(other : Grant::Query::RelationState) : Nil
    unless other.group_fields.empty?
      known = @group_fields.to_set
      other.group_fields.each do |field|
        own_group_fields << field if known.add?(field)
      end
    end
  end

  # collar: none, Builder#merge! combines projections. See relation_components_spec.cr.
  private def merge_select_columns_from!(other : Grant::Query::RelationState) : Nil
    if other_columns = other.select_columns
      if current_columns = @select_columns
        @select_columns = (current_columns + other_columns).uniq
      else
        @select_columns = other_columns.dup
      end
    end
  end

  # collar: none, Builder#merge! applies window precedence. See merge_spec.cr.
  private def merge_limits_and_offsets_from!(other : Grant::Query::RelationState) : Nil
    self.limit = other.limit if other.limit
    self.offset = other.offset if other.offset
  end

  private def merge_association_loads_from!(other : Grant::Query::RelationState) : Nil
    own_eager_load_associations.concat(other.eager_load_associations).uniq!
    own_preload_associations.concat(other.preload_associations).uniq!
    own_includes_associations.concat(other.includes_associations).uniq!
  end

  # collar: none, Builder#merge! inherits a lock. See relation_components_spec.cr.
  private def merge_locking_from!(other : Grant::Query::RelationState) : Nil
    if mode = other.lock_mode
      @lock_clause = nil
      @lock_mode = mode
    elsif clause = other.lock_clause
      @lock_mode = nil
      @lock_clause = clause
    end
  end

  # collar: none, Builder#merge! unifies joins. See relation_components_spec.cr.
  private def merge_join_clauses_from!(other : Grant::Query::RelationState) : Nil
    unless other.join_clauses.empty?
      known = @join_clauses.to_set
      other.join_clauses.each do |join_clause|
        own_join_clauses << join_clause if known.add?(join_clause)
      end
    end
  end

  # collar: none, Builder#merge! copies relation flags. See relation_components_spec.cr.
  private def merge_simple_flags_from!(other : Grant::Query::RelationState) : Nil
    @distinct = true if other.distinct?
    own_having_clauses.concat(other.having_clauses)
    @is_none = true if other.is_none?
    @readonly = true if other.readonly?
    @optimizer_hints = @optimizer_hints | other.optimizer_hints
  end

  def merge_scope_components_from!(other : Grant::Query::RelationState) : Nil
    merge_components_from!(other, include_select: false, include_strict_loading: false)
  end
end

# State and helpers behind `merge`, `reorder` and the later `unscope`
# components: whether the relation was reordered, and which clauses were
# unscoped, so merging a relation applies its unscoping as well.
# What a relation remembers beyond its clauses, kept in one object so a plain
# relation pays for a single nil pointer. Instances are never changed once
# built: every note builds a new one, so copies that share it cannot leak
# changes into each other.
class Grant::Query::RelationNotes
  EMPTY = new

  getter? reordering : Bool
  getter unscoped_components : Array(Symbol)
  getter unscoped_columns : Array(String)
  getter eager_load_joins : Array(Grant::Query::JoinSupport::Clause)
  getter? eager_load_distinct : Bool

  def initialize(@reordering : Bool = false,
                 @unscoped_components : Array(Symbol) = [] of Symbol,
                 @unscoped_columns : Array(String) = [] of String,
                 @eager_load_joins : Array(Grant::Query::JoinSupport::Clause) = [] of Grant::Query::JoinSupport::Clause,
                 @eager_load_distinct : Bool = false)
  end

  @[TypeOnce]
  def with(reordering : Bool = @reordering,
           unscoped_components : Array(Symbol) = @unscoped_components,
           unscoped_columns : Array(String) = @unscoped_columns,
           eager_load_joins : Array(Grant::Query::JoinSupport::Clause) = @eager_load_joins,
           eager_load_distinct : Bool = @eager_load_distinct) : RelationNotes
    RelationNotes.new(reordering, unscoped_components, unscoped_columns, eager_load_joins, eager_load_distinct)
  end

  # Removes only the JOIN clauses and DISTINCT that eager_load added. Nil
  # means no eager-load additions need to be removed.
  def drop_eager_load_joins_from : NamedTuple(join_clauses: Array(Grant::Query::JoinSupport::Clause), distinct: Bool, notes: RelationNotes)?
    return if eager_load_joins.empty? && !eager_load_distinct?

    empty_joins = [] of Grant::Query::JoinSupport::Clause
    {join_clauses: eager_load_joins, distinct: eager_load_distinct?, notes: self.with(eager_load_joins: empty_joins, eager_load_distinct: false)}
  end
end

class Grant::Query::Builder(Model)
  @notes : Grant::Query::RelationNotes? = nil

  @[TypeOnce]
  protected def notes : Grant::Query::RelationNotes
    @notes || Grant::Query::RelationNotes::EMPTY
  end

  # `true` after `reorder`, so a relation merged into another replaces its
  # ORDER BY instead of appending to it.
  @[TypeOnce]
  def reordering? : Bool
    notes.reordering?
  end

  # Clears the ORDER BY and marks the relation as reordered.
  @[TypeOnce]
  protected def start_reordering! : Nil
    clear_order_fields
    @notes = notes.with(reordering: true) unless reordering?
  end

  @[TypeOnce]
  protected def record_unscope(components : Array(Symbol)) : Nil
    return if components.empty?

    @notes = notes.with(unscoped_components: notes.unscoped_components | components)
  end

  @[TypeOnce]
  protected def record_unscoped_columns(names : Array(String)) : Nil
    return if names.empty?

    @notes = notes.with(unscoped_columns: notes.unscoped_columns | names)
  end

  @[TypeOnce]
  protected def unscoped_components : Array(Symbol)
    notes.unscoped_components
  end

  @[TypeOnce]
  protected def unscoped_columns : Array(String)
    notes.unscoped_columns
  end

  # Applies the unscoping *other* did (`other.unscope(:where, where: :id)`) to
  # this relation, as ActiveRecord's `merge` does.
  protected def merge_unscopes!(other : Builder(Model)) : Nil
    components = other.unscoped_components
    columns = other.unscoped_columns
    unscope_components!(components) unless components.empty?
    unscope_where_columns!(columns) unless columns.empty?
    record_unscope(components)
  end

  # Appends the ORDER BY terms of *other* (skipping terms already present), or
  # replaces ours with them when *other* was reordered.
  protected def merge_order!(other : Builder(Model)) : Nil
    if other.reordering?
      @relation_state.merge_order_fields!(other.relation_state, true)
      @notes = notes.with(reordering: true)
    else
      @relation_state.merge_order_fields!(other.relation_state, false)
    end
  end

  # Explicit joins and DISTINCT from either side survive unscoping. A note
  # can outlive a removed join, so intersect it with the live clauses first.
  protected def merge_eager_ownership!(other : Grant::Query::Builder(Model)) : Nil
    return if eager_load_associations.empty? && other.eager_load_associations.empty?

    own_eager = notes.eager_load_joins & join_clauses
    incoming_eager = other.notes.eager_load_joins & other.join_clauses
    explicit = (join_clauses - own_eager) | (other.join_clauses - incoming_eager)
    has_explicit_distinct = (distinct? && !notes.eager_load_distinct?) ||
                            (other.distinct? && !other.notes.eager_load_distinct?)
    @notes = notes.with(
      eager_load_joins: (own_eager | incoming_eager) - explicit,
      eager_load_distinct: (distinct? || other.distinct?) && !has_explicit_distinct
    )
  end

  # Remembers the JOIN clauses (and the DISTINCT) that `eager_load` added, so
  # `unscope(:eager_load)` can take them back.
  @[TypeOnce]
  protected def record_eager_load_joins(added : Array(Grant::Query::JoinSupport::Clause), distinct_added : Bool) : Nil
    return if added.empty? && !distinct_added

    @notes = notes.with(eager_load_joins: notes.eager_load_joins + added, eager_load_distinct: notes.eager_load_distinct? || distinct_added)
  end

  # Removes the joins and DISTINCT `eager_load` added, for `unscope(:eager_load)`.
  @[TypeOnce]
  protected def drop_eager_load_joins! : Nil
    if removal = notes.drop_eager_load_joins_from
      reset_load_state
      owned_joins = removal[:join_clauses].to_set
      @relation_state.own_join_clauses.reject! { |clause| owned_joins.includes?(clause) }
      @relation_state.distinct = false if removal[:distinct]
      @notes = removal[:notes]
    end
  end

  # Components `unscope` accepts that carry relation state of their own.
  @[TypeOnce]
  protected def unscope_relation_state!(component : Symbol) : Bool
    case component
    when :annotate
      @query_annotation = nil
    when :create_with
      @create_with_defaults = nil
    when :reordering
      @notes = notes.with(reordering: false) if reordering?
    when :strict_loading
      @relation_state.strict_loading = false
    when :extending
      # A relation holds no extension modules in Grant (`extending` is a model
      # macro, resolved at compile time), so there is nothing to remove.
    else
      return false
    end

    true
  end
end
