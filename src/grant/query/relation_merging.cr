require "../strict_annotations"
require "./builder"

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
      clear_order_fields
      own_order_fields.concat(other.order_fields)
      @notes = notes.with(reordering: true)
    else
      other.order_fields.each do |term|
        own_order_fields << term unless @order_fields.includes?(term)
      end
    end
  end

  # A shared clause belongs to eager loading only if every request was eager.
  # Import the source's ownership along with the SQL in all same-model merges.
  protected def merge_join_state!(other : Builder(Model)) : Nil
    source = other.notes
    other.join_clauses.each do |clause|
      if source.eager_load_joins.includes?(clause)
        add_eager_join_clause(clause)
      else
        add_join_clause(clause)
      end
    end
    request_distinct!(source.eager_load_distinct?) if other.distinct?
  end

  # An explicit request keeps DISTINCT even if eager loading requested it first.
  @[TypeOnce]
  protected def request_distinct!(eager : Bool) : Nil
    reset_load_state
    if eager && !@distinct
      @notes = notes.with(eager_load_distinct: true)
    elsif !eager
      forget_eager_distinct!
    end
    @distinct = true
  end

  @[TypeOnce]
  private def forget_eager_distinct! : Nil
    @notes = notes.with(eager_load_distinct: false) if notes.eager_load_distinct?
  end

  # Removes the joins and DISTINCT `eager_load` added, for `unscope(:eager_load)`.
  @[TypeOnce]
  protected def drop_eager_load_joins! : Nil
    current = notes
    unless current.eager_load_joins.empty?
      added = current.eager_load_joins
      own_join_clauses.reject! { |clause| added.includes?(clause) }
    end
    @distinct = false if current.eager_load_distinct?
    @notes = current.with(eager_load_joins: [] of Grant::Query::JoinSupport::Clause, eager_load_distinct: false) if current.eager_load_distinct? || !current.eager_load_joins.empty?
  end

  # Drops the LEFT JOIN clauses (`left: true`) or every other join clause.
  @[TypeOnce]
  protected def drop_join_clauses!(left : Bool) : Nil
    return unless @join_clauses.any? { |clause| (clause[:type] == :left) == left }

    own_join_clauses.reject! { |clause| (clause[:type] == :left) == left }
    if left && !notes.eager_load_joins.empty?
      @notes = notes.with(eager_load_joins: Grant::Query::EmptyClauses::JOIN_CLAUSES)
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
      @strict_loading = false
    when :extending
      # A relation holds no extension modules in Grant (`extending` is a model
      # macro, resolved at compile time), so there is nothing to remove.
    else
      return false
    end

    true
  end
end
