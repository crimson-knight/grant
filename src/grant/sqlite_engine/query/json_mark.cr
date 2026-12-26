module Grant::SQLiteEngine::Query
  # Where a JSON value keeps its mark (C's subtype 74) on its way through a
  # scalar subquery, nullif(), min(), max(), unary plus or a cast to text.
  #
  # C keeps the mark while the value stays in a register, and loses it in a
  # sorter, a temporary table or an index. Which of these C uses can depend on
  # the plan it picks. This engine picks its own plan, so it keeps the mark only
  # where the text of the query and the schema prove that C keeps it, whatever
  # the plan. Everywhere else the value is plain text, as it always was here.
  class Compiler
    # True while the expression of an index or of a VIRTUAL column is compiled.
    # Entries of indexes hold its value, so it stays the text it always was.
    property? plain_json = false

    # Lets *carrier*, just compiled in *context*, hand on its operands' marks
    # where C is certain to.
    # collar: none, only ExpressionCompiler calls it; json_subtype_differential_spec.cr covers it through SELECT and writes
    private def settle_mark(carrier : UnaryPlusExpr | CastExpr | SubtypePassingFunctionExpr, context : QueryContext) : Expr
      carrier.carries_mark = !plain_json? && !groups_by_expression?(context) && mark_certain?(carrier, context)
      carrier
    end

    # :ditto:
    # collar: none, only ExpressionCompiler calls it; json_subtype_differential_spec.cr covers it through SELECT and writes
    private def settle_mark(result : MinMaxResultExpr, context : QueryContext) : Expr
      result.carries_mark = !plain_json? && !groups_by_expression?(context) && mark_certain?(result, context)
      result
    end

    # Whether the one column of *core*, *value*, reaches a scalar subquery
    # around it in a register.
    private def core_keeps_mark?(core : SQL::SelectClause, value : Expr, context : QueryContext, steps : Array(JoinStep),
                                 aggregate : Bool, ordered : Bool) : Bool
      parent = context.parent
      return false if plain_json? || (parent && groups_by_expression?(parent))
      kept = if !core.group_by.empty?
               # A sorter may hold the rows of the groups, never an aggregate's result.
               !ordered && !core.distinct.distinct? && mark_of_aggregate?(value)
             elsif aggregate
               # One row, which C neither sorts nor compares.
               true
             elsif core.from.nil?
               # C turns DISTINCT with the same ORDER BY into a GROUP BY.
               !(ordered && core.distinct.distinct?)
             else
               !ordered && steps.size == 1 && !steps[0].entry.table.nil?
             end
      kept && mark_certain?(value, context)
    end

    # Whether every mark *value* can have is one C computes into a register:
    # no index holds the part of it that sets or hands on the mark.
    private def mark_certain?(value : Expr, context : QueryContext) : Bool
      case value
      when MinMaxResultExpr
        value.list_of_arguments.all? { |argument| mark_certain?(argument, context) }
      when SubtypeReadingFunctionExpr
        !held_by_index?(value, context)
      when CollateExpr, UnaryPlusExpr, CastExpr, PassThroughExpr, CaseExpr, CoalesceExpr, IifExpr, SubtypePassingFunctionExpr
        !held_by_index?(value, context) && value.children.all? { |child| mark_certain?(child, context) }
      when FunctionExpr
        !held_by_index?(value, context)
      else
        true
      end
    end

    # Whether the mark of *value* is set by an aggregate, or by a function
    # over one, which no GROUP BY term can be.
    private def mark_of_aggregate?(value : Expr) : Bool
      case value
      when JsonAggregateResultExpr                                             then true
      when CollateExpr, UnaryPlusExpr, CastExpr, PassThroughExpr, CoalesceExpr then value.children.all? { |child| mark_of_aggregate?(child) }
      when SubtypeReadingFunctionExpr                                          then value.children.any? { |child| reads_aggregate?(child) }
      else                                                                          false
      end
    end

    private def reads_aggregate?(expression : Expr) : Bool
      expression.is_a?(AggregateResultExpr) || expression.children.any? { |child| reads_aggregate?(child) }
    end

    # Whether GROUP BY here or in a query around names anything but columns:
    # C then reads each equal expression from the group's row.
    private def groups_by_expression?(context : QueryContext) : Bool
      query : QueryContext? = context
      while query
        core = query.select_clause
        return true if core && core.group_by.any? { |term| !plain_column?(term, query) }
        query = query.parent
      end
      false
    end

    private def plain_column?(term : SQL::Expression, context : QueryContext) : Bool
      return false unless term.is_a?(SQL::ColumnReference)
      !term.table.nil? || context.list_of_aliases.none? { |name, _| name.compare(term.column.value, case_insensitive: true) == 0 }
    end

    # Whether C can read the value of *expression*, or a part of it, from an
    # index (sqlite3IndexedExprLookup). It can when a table the value reads, of
    # this query or of one around it, has an index with an expression in it. No
    # index holds a subquery's or an aggregate's result.
    private def held_by_index?(expression : Expr, context : QueryContext) : Bool
      slots = Set(Int32).new
      return false unless collect_slots_read(expression, slots)
      slots.any? do |slot|
        entry = entry_in_slot(slot, context)
        next true unless entry
        table = entry.table
        # The columns of a table-valued function are in no index. Those of a
        # subquery or a view may stand for a table's.
        table ? expression_index?(table) : entry.rowid_column.nil?
      end
    end

    # Adds the slots of the columns *expression* reads to *slots*. False when it
    # holds a subquery or an aggregate.
    private def collect_slots_read(expression : Expr, slots : Set(Int32)) : Bool
      return false if expression.is_a?(SubqueryExpr) || expression.is_a?(SubqueryColumnExpr) || expression.is_a?(AggregateResultExpr)
      slots << expression.slot if expression.is_a?(ColumnExpr) || expression.is_a?(RowidExpr)
      expression.children.all? { |child| collect_slots_read(child, slots) }
    end

    # Whether an index of *table* has an expression or a VIRTUAL column in it,
    # or a WHERE that calls a function.
    private def expression_index?(table : TableInfo) : Bool
      known = table.expression_index?
      return known unless known.nil?
      table.expression_index = table.list_of_indexes.any? do |index|
        index.has_expressions? ||
          index.list_of_key_positions.any? { |position| table.virtual_column?(position) } ||
          (PartialIndexUse.where_of(index).try { |where| calls_function?(where) } || false)
      end
    end

    private def calls_function?(expression : SQL::Expression) : Bool
      return true if expression.is_a?(SQL::FunctionCall)
      each_child_of(expression) { |child| return true if calls_function?(child) }
      false
    end

    # The FROM entry whose rows are in *slot*, of this query or one around it.
    private def entry_in_slot(slot : Int32, context : QueryContext) : FromEntry?
      query : QueryContext? = context
      while query
        found = query.list_of_entries.find { |entry| entry.slot == slot }
        return found if found
        query = query.parent
      end
      nil
    end
  end

  # A table also remembers whether one of its indexes can hold a value that
  # an expression reads.
  class TableInfo
    # `Compiler#expression_index?` of this table; nil until it is asked for.
    property? expression_index : Bool? = nil
  end
end
