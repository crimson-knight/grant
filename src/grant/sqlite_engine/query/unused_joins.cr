module Grant::SQLiteEngine::Query
  # A LEFT JOIN that C leaves out when nothing but its own ON reads the
  # joined table and the join changes no result (whereOmitNoopJoin), with
  # the *list_of_errors* of generating code for that ON.
  #
  # *slot* is the joined table's or, once C folds the subquery holding the
  # join away, that subquery's; *columns* are then its result columns that
  # read the table, and nil stands for every column. *one_row*: the join
  # finds at most one row. *orders*: the subquery sorts by the table.
  record UnusedJoin, slot : Int32, columns : Set(Int32)?, one_row : Bool, orders : Bool, list_of_errors : Array(CodegenError) do
    # Whether *expression* reads the joined table.
    # collar: none, only the compiler calls it; unused_join_differential_spec.cr covers it through writes
    protected def read_by?(expression : Expr) : Bool
      return false unless ExpressionWalk.slots(expression).includes?(@slot)
      columns = @columns || return true
      read = ExpressionWalk.columns_of(expression, @slot)
      read.nil? || read.any? { |column| columns.includes?(column) }
    end

    # collar: none, only the compiler calls it; unused_join_differential_spec.cr covers it through writes
    protected def dismiss_errors : Nil
      @list_of_errors.each(&.dismiss)
    end
  end

  class Compiler
    # C keeps every join of a query with more ORDER BY terms than this
    # (WHERE_KEEP_ALL_JOINS).
    LARGEST_ORDER_BY = 63_u8

    # The joins of the FROM subquery just compiled that C may leave out, for
    # `compile_from` to settle; nil for none.
    @list_of_unused_joins : Array(UnusedJoin)? = nil

    # Finds the LEFT JOINs whose ON C never codes and dismisses the errors
    # of generating code for them. *omits*: the query is one C leaves joins
    # out of. A join of a FROM subquery that C may fold away is settled by
    # the query that reads it.
    # collar: none, only the compiler calls it; unused_join_differential_spec.cr covers it through writes
    private def settle_unused_joins(steps : Array(JoinStep), where : Expr?, expanded : Array(Expr), extras : Array(Expr), context : QueryContext,
                                    omits : Bool, distinct : Bool) : Nil
      return unless omits && extras.size <= LARGEST_ORDER_BY
      steps.each_with_index do |step, index|
        joins = step.entry.list_of_unused_joins
        if step.left_join? && (errors = step.list_of_on_errors)
          own = UnusedJoin.new(step.entry.slot, nil, finds_one_row?(step, steps.first(index), context), false, errors)
        end
        next unless joins || own
        joins = joins ? joins.dup : [] of UnusedJoin
        joins << own if own
        joins.each do |join|
          next if where && join.read_by?(where)
          next if steps.any? { |other| !(join == own && other.same?(step)) && other.on.try { |on| join.read_by?(on) } }
          settle_unused_join(join, expanded, extras.any? { |term| join.read_by?(term) }, context, distinct)
        end
      end
    end

    # collar: none, only settle_unused_joins calls it; unused_join_differential_spec.cr covers it through writes
    private def settle_unused_join(join : UnusedJoin, expanded : Array(Expr), orders : Bool, context : QueryContext, distinct : Bool) : Nil
      columns = Set(Int32).new
      expanded.each_with_index { |expression, column| columns << column if join.read_by?(expression) }
      if context.from_item? && !distinct
        (@list_of_unused_joins ||= [] of UnusedJoin) << UnusedJoin.new(-1, columns, join.one_row, orders, join.list_of_errors)
      elsif columns.empty? && !orders && (distinct || join.one_row)
        join.dismiss_errors
      end
    end

    # Hands the *joins* of the subquery *from_item* of *from* to its
    # *entry* when C folds the subquery into this query, and settles them
    # there otherwise.
    # collar: none, only compile_from calls it; unused_join_differential_spec.cr covers it through writes
    private def hand_over_unused_joins(joins : Array(UnusedJoin), entry : FromEntry, from_item : SQL::FromItem, from : SQL::From, context : QueryContext) : Nil
      query, _scope = subquery_of(from_item.source, context.ctes)
      reader = fold_reader(context) || return
      ordered = true
      folded = false
      if query
        joined = from.items.size > 1
        ordered = !drops_order?(query, reader, joined)
        folded = folds?(query, from_item, from, reader, joined)
      end
      joins.each do |join|
        next if ordered && join.orders
        if folded
          (entry.list_of_unused_joins ||= [] of UnusedJoin) << join.copy_with(slot: entry.slot, orders: false)
        else
          settle_apart(join)
        end
      end
    end

    # Settles the *join* of a query that C runs apart from its reader.
    # collar: none, only the compiler calls it; unused_join_differential_spec.cr covers it through writes
    private def settle_apart(join : UnusedJoin) : Nil
      join.dismiss_errors if join.one_row && !join.orders && join.columns.try(&.empty?)
    end

    # Whether C computes `SELECT DISTINCT ... ORDER BY` as a GROUP BY: the
    # ORDER BY is the result columns, each ascending (tag-select-0500).
    # collar: none, only the compiler calls it; unused_join_differential_spec.cr covers it through writes
    private def groups_distinct?(clause : SQL::SelectClause, order_by : Array(SQL::OrderingTerm), sort_keys : Array(SortKey), expanded : Array(Expr),
                                 extras : Array(Expr)) : Bool
      return false unless !extras.empty? && extras.size == expanded.size
      extras.each_with_index.all? do |term, index|
        key = sort_keys[index]
        written = order_by[index].expression
        next false if key.descending || !key.nulls_first || written.is_a?(SQL::Collate)
        next true if term.same?(expanded[index]) || same_column?(term, expanded[index])
        column = clause.columns[index]?.as?(SQL::ExpressionColumn)
        !column.nil? && same_text?(written.to_sql, column.expression.to_sql)
      end
    end

    # Whether the ON of *step* finds at most one row for each row of the
    # *list_of_earlier* steps: it gives the rowid, or every column of a
    # unique index C can use, a value (WHERE_ONEROW).
    # collar: none, only settle_unused_joins calls it; unused_join_differential_spec.cr covers it through writes
    private def finds_one_row?(step : JoinStep, list_of_earlier : Array(JoinStep), context : QueryContext) : Bool
      entry = step.entry
      found = table_read_by(entry, context)
      return false unless found
      table, positions = found
      available = list_of_earlier.map(&.entry.slot).to_set
      list_of_equalities = ExpressionWalk.conjuncts(step.on).compact_map do |term|
        equality = oriented(term, entry, available, context)
        equality if equality && (equality[0].equal? || equality[0].is?)
      end
      hint = entry.indexed_by
      if hint.nil? && !table.without_rowid?
        rowid = table.rowid_alias || ROWID_POSITION
        return true if list_of_equalities.any? { |equality| table_position(equality[1], table, positions) == rowid }
      end
      list_of_primary_key = table.without_rowid? ? IndexLayout.primary_key_columns(table.definition) : [] of {Int32, KeyColumn}
      if hint.nil? && !list_of_primary_key.empty?
        return true if list_of_primary_key.all? { |(position, key)| fixes_key?(list_of_equalities, table, positions, position, key, allows_is: true) }
      end
      return false if entry.not_indexed?
      table.list_of_indexes.any? do |layout|
        next false if !layout.unique? || layout.has_expressions?
        next false if layout.partial? && !PartialIndexUse.usable?(layout, entry, ExpressionWalk.conjuncts(step.on))
        next false if hint && !same_text?(layout.entry.object_name, hint)
        list_of_keys = layout.comparator.list_of_key_columns
        never_null = layout.list_of_key_positions.all? do |position|
          table.definition.list_of_columns[position].not_null? || list_of_primary_key.any? { |(column, _key)| column == position }
        end
        next false unless never_null || layout.key_count == 1
        layout.list_of_key_positions.each_with_index.all? do |(position, index)|
          fixes_key?(list_of_equalities, table, positions, position, list_of_keys[index], allows_is: never_null)
        end
      end
    end

    # Whether one of *list_of_equalities* gives the key column at the table
    # column *position* a value, by a comparison the index can use.
    # collar: none, only finds_one_row? calls it; unused_join_differential_spec.cr covers it through writes
    private def fixes_key?(list_of_equalities : Array({ComparisonOperator, Expr, Expr, ComparisonExpr}), table : TableInfo, positions : Array(Int32?)?,
                           position : Int32, key : KeyColumn, allows_is : Bool) : Bool
      list_of_equalities.any? do |(operator, column, _value, comparison)|
        next false unless (operator.equal? || allows_is) && table_position(column, table, positions) == position
        comparison.collation == key.collation && index_affinity_ok?(comparison.comparison_affinity, table.list_of_affinities[position])
      end
    end

    # sqlite3IndexAffinityOk: whether an index on a column of affinity
    # *column* finds what a comparison of affinity *comparison* does.
    # collar: none, only the planner calls it; unused_join_differential_spec.cr covers it through writes
    private def index_affinity_ok?(comparison : ExpressionAffinity, column : ExpressionAffinity) : Bool
      return true if comparison < ExpressionAffinity::Text
      comparison.text? ? column.text? : column.numeric?
    end

    # Stands for the rowid among a table's column positions.
    ROWID_POSITION = -1

    # The table column *column* of a FROM entry reads; *positions* are those
    # of the entry's columns, nil for the table itself.
    # collar: none, only finds_one_row? and fixes_key? call it; unused_join_differential_spec.cr covers it through writes
    private def table_position(column : Expr, table : TableInfo, positions : Array(Int32?)?) : Int32?
      case column
      when RowidExpr  then table.rowid_alias || ROWID_POSITION
      when ColumnExpr then positions ? positions[column.column]? : column.column
      end
    end

    # The table *entry* reads, and for a subquery that C folds into this
    # query the table columns its own columns are; nil for anything else.
    # collar: none, only finds_one_row? calls it; unused_join_differential_spec.cr covers it through writes
    private def table_read_by(entry : FromEntry, context : QueryContext) : {TableInfo, Array(Int32?)?}?
      if table = entry.table
        return {table, nil.as(Array(Int32?)?)}
      end
      from = context.select_clause.try(&.from)
      reader = fold_reader(context)
      index = context.list_of_entries.index(&.same?(entry))
      return unless from && reader && index
      table_under(from.items[index], from, context.ctes, reader)
    end

    # collar: none, only table_read_by calls it; unused_join_differential_spec.cr covers it through writes
    private def table_under(from_item : SQL::FromItem, from : SQL::From, ctes : CteScope?, reader : FoldReader) : {TableInfo, Array(Int32?)?}?
      source = from_item.source
      query, scope = subquery_of(source, ctes)
      unless query
        return nil unless source.is_a?(SQL::TableReference) && (source.schema || ctes.try(&.find(source.name.value)).nil?)
        base = @session.table(source.name.value, source.schema.try(&.value))
        return base ? {base, nil.as(Array(Int32?)?)} : nil
      end
      clause = query.cores.first.as?(SQL::SelectClause)
      return unless clause && query.cores.size == 1 && folds?(query, from_item, from, reader, joined: true) && own_aggregates_of(clause, scope).empty?
      inner_from = clause.from
      return unless inner_from && inner_from.items.size == 1
      inner = inner_from.items.first
      found = table_under(inner, inner_from, scope, reader)
      names = column_names_of(inner.source, scope)
      return unless found && names
      table, positions = found
      list_of_positions = positions || Array(Int32?).new(names.size, &.itself)
      result = [] of Int32?
      clause.columns.each do |column|
        case column
        when SQL::AllColumns       then result.concat(list_of_positions)
        when SQL::ExpressionColumn then result << position_named(column.expression, names, list_of_positions, positions.nil? ? table : nil)
        end
      end
      {table, result}
    end

    # The table column a result column is when it only names one: a column
    # called one of *names*, or the rowid of *table*.
    # collar: none, only table_under calls it; unused_join_differential_spec.cr covers it through writes
    private def position_named(expression : SQL::Expression, names : Array(String), positions : Array(Int32?), table : TableInfo?) : Int32?
      return unless expression.is_a?(SQL::ColumnReference)
      written = expression.column.value
      if index = names.index { |name| same_text?(name, written) }
        return positions[index]?
      end
      return unless table && !table.without_rowid? && written.downcase.in?("rowid", "_rowid_", "oid")
      table.rowid_alias || ROWID_POSITION
    end
  end
end
