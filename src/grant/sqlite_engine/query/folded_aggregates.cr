module Grant::SQLiteEngine::Query
  # An aggregate whose arguments read an outer query belongs to that query
  # (`aggregate_owner`). Where the outer query computes none, as the row of
  # a write, C still computes it if it folds a FROM subquery into a query
  # between the two: each fold moves the aggregate one query inward
  # (flattenSubquery; substExpr lowers Expr.op2), and an aggregate query it
  # reaches computes it over its own rows. A fold also leaves out the result
  # columns of the subquery that nothing reads.
  class Compiler
    # The query between *context* and *owner* that folds move an aggregate
    # of *owner* written in *context* to, or nil when C refuses it.
    # collar: none, only compile_aggregate calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    protected def query_of_folded_aggregate(context : QueryContext, owner : QueryContext) : QueryContext?
      list_of_queries = [] of QueryContext
      current = context
      until current.same?(owner)
        list_of_queries << current
        # C counts the query that reads a FROM subquery as a level too.
        current = current.reader || current.parent || return
      end
      undecided = nil
      level = list_of_queries.size
      (level - 1).downto(0) do |index|
        query = list_of_queries[index]
        level = Math.max(index, level - count_of_folds(query, innermost: index == 0))
        next unless level == index && (collector = query.aggregates) && !query.inside_aggregate_call?
        return query if !collector.list_of_calls.empty? || fold_reader(query).try(&.aggregate)
        # Whether it is an aggregate query can be known only once all its
        # result columns are resolved (`settle_folded_aggregates`): a later
        # subquery there may hand it an aggregate. C asks the outermost first.
        undecided ||= query unless query.from_item?
      end
      @codes_nothing ? nil : undecided
    end

    # collar: none, only query_of_folded_aggregate reaches it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def count_of_folds(query : QueryContext, innermost : Bool) : Int32
      reader = fold_reader(query, aggregate: innermost)
      reader ? count_of_folds(reader.clause.from, query.ctes, reader, joined: false) : 0
    end

    # How many FROM subqueries C folds into *reader* from this
    # FROM, those inside a folded one included.
    # collar: none, only query_of_folded_aggregate reaches it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def count_of_folds(from : SQL::From?, ctes : CteScope?, reader : FoldReader, joined : Bool) : Int32
      return 0 unless from
      joined ||= from.items.size > 1
      from.items.sum do |from_item|
        query, scope = subquery_of(from_item.source, ctes)
        next 0 unless query && folds?(query, from_item, from, reader, joined)
        list_of_clauses = query.cores.compact_map(&.as?(SQL::SelectClause))
        # A subquery with an aggregate of its own is folded nowhere; one over
        # a row further out leaves it an ordinary query.
        next 0 unless list_of_clauses.all? { |clause| own_aggregates_of(clause, scope).empty? }
        clause = list_of_clauses.first
        1 + count_of_folds(clause.from, scope, reader, joined)
      end
    end

    # What decides which FROM subqueries C folds into a query. *limited*:
    # it has a LIMIT or belongs to a compound. *keeps_order*: it computes an
    # aggregate other than count, min and max, which may read its rows in
    # the order of a subquery (SF_OrderByReqd).
    private record FoldReader, clause : SQL::SelectClause, list_of_ordering_terms : Array(SQL::OrderingTerm),
      aggregate : Bool, distinct : Bool, limited : Bool, keeps_order : Bool

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def fold_reader(context : QueryContext, aggregate : Bool = false) : FoldReader?
      clause = context.select_clause || return
      coded = context.codes_result?
      list_of_own_aggregates = own_aggregates_of(clause, context.ctes)
      FoldReader.new(clause, coded ? context.list_of_ordering_terms : NO_ORDERING_TERMS,
        aggregate: aggregate || !clause.group_by.empty? || !list_of_own_aggregates.empty?,
        distinct: computes_distinct?(clause, context), limited: context.limited?,
        keeps_order: list_of_own_aggregates.any? { |name| !name.in?("count", "min", "max") })
    end

    # Whether C computes the DISTINCT of *clause*, compiled in *context*.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def computes_distinct?(clause : SQL::SelectClause, context : QueryContext) : Bool
      context.codes_result? && !context.fills_set? && clause.distinct.distinct?
    end

    # The names of the aggregates in the result columns of *clause* that
    # belong to it: they read a column its own FROM offers, or none.
    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def own_aggregates_of(clause : SQL::SelectClause, ctes : CteScope?) : Array(String)
      names = [] of String
      clause.columns.each do |column|
        collect_own_aggregates(column.expression, clause.from, ctes, names) if column.is_a?(SQL::ExpressionColumn)
      end
      names
    end

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def collect_own_aggregates(expression : SQL::Expression, from : SQL::From?, ctes : CteScope?, names : Array(String)) : Nil
      if expression.is_a?(SQL::FunctionCall) && contains_aggregate?(expression) && expression.arguments.none? { |argument| contains_aggregate?(argument) }
        references = [] of SQL::ColumnReference
        each_child_of(expression) { |argument| collect_references(argument, ctes, references) }
        own = references.empty? || references.any? { |reference| offers_column?(from, ctes, reference) }
        names << expression.name.value.downcase if own
      else
        each_child_of(expression) { |child| collect_own_aggregates(child, from, ctes, names) }
      end
    end

    # Adds the columns *expression* reads, but not those a query inside it
    # finds in its own FROM.
    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def collect_references(expression : SQL::Expression, ctes : CteScope?, references : Array(SQL::ColumnReference)) : Nil
      case expression
      when SQL::ColumnReference                            then references << expression
      when SQL::ScalarSubquery, SQL::Exists, SQL::InSelect then collect_outer_references(expression.query, ctes, references)
      end
      each_child_of(expression) { |child| collect_references(child, ctes, references) }
    end

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def collect_outer_references(query : SQL::SelectStatement, ctes : CteScope?, references : Array(SQL::ColumnReference)) : Nil
      scope = cte_scope(query.with_clause, ctes)
      query.cores.each do |clause|
        next unless clause.is_a?(SQL::SelectClause)
        list = [] of SQL::ColumnReference
        clause.columns.each { |column| collect_references(column.expression, scope, list) if column.is_a?(SQL::ExpressionColumn) }
        clause.where.try { |expression| collect_references(expression, scope, list) }
        references.concat(list.reject { |reference| offers_column?(clause.from, scope, reference) })
      end
    end

    # Whether *reference* finds its column in *from*; true for an entry
    # whose columns are not known here.
    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def offers_column?(from : SQL::From?, ctes : CteScope?, reference : SQL::ColumnReference) : Bool
      return false unless from
      table = reference.table.try(&.value)
      from.items.any? do |from_item|
        source = from_item.source
        next false if table && (written = written_name_of(source)) && !same_text?(written, table)
        names = column_names_of(source, ctes) || next true
        names.any? { |name| same_text?(name, reference.column.value) } || (rowid_table?(source, ctes) && reference.column.value.downcase.in?("rowid", "_rowid_", "oid"))
      end
    end

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def same_text?(one : String, other : String) : Bool
      one.compare(other, case_insensitive: true).zero?
    end

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def written_name_of(source : SQL::TableSource) : String?
      case source
      when SQL::TableReference then (source.alias_name || source.name).value
      when SQL::SubquerySource then source.alias_name.try(&.value)
      end
    end

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def rowid_table?(source : SQL::TableSource, ctes : CteScope?) : Bool
      return false unless source.is_a?(SQL::TableReference) && subquery_of(source, ctes).first.nil?
      table = @session.table(source.name.value, source.schema.try(&.value))
      !table.nil? && !table.without_rowid?
    end

    # The most subqueries inside one another `column_names_of` reads.
    LARGEST_NAME_DEPTH = 32_u8

    # The columns a FROM entry offers, or nil when they are not known here.
    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def column_names_of(source : SQL::TableSource, ctes : CteScope?, depth : UInt8 = 0_u8) : Array(String)?
      return if depth == LARGEST_NAME_DEPTH
      case source
      when SQL::SubquerySource then result_names_of(source.query, cte_scope(source.query.with_clause, ctes), depth)
      when SQL::TableReference
        name = source.name.value
        if source.schema.nil? && (definition = ctes.try(&.find(name)))
          return definition.list_of_column_names || result_names_of(definition.query, cte_scope(definition.query.with_clause, definition.enclosing), depth)
        end
        if view = @session.view(name)
          return view.list_of_column_names || result_names_of(view.query, cte_scope(view.query.with_clause, nil), depth)
        end
        @session.table(name, source.schema.try(&.value)).try(&.list_of_column_names)
      end
    end

    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def result_names_of(query : SQL::SelectStatement, ctes : CteScope?, depth : UInt8) : Array(String)?
      clause = query.cores.first
      return unless clause.is_a?(SQL::SelectClause)
      names = [] of String
      clause.columns.each do |column|
        case column
        when SQL::ExpressionColumn
          names << (column.alias_value || column.expression.as?(SQL::ColumnReference).try(&.column.value) || "")
        when SQL::AllColumns
          table = column.table.try(&.value)
          clause.from.try &.items.each do |from_item|
            next if table && written_name_of(from_item.source).try { |written| !same_text?(written, table) }
            names.concat(column_names_of(from_item.source, ctes, depth + 1) || return)
          end
        end
      end
      names
    end

    # Whether C leaves out the ORDER BY of the FROM subquery *query*
    # (tag-select-0230).
    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def drops_order?(query : SQL::SelectStatement, reader : FoldReader, joined : Bool) : Bool
      query.limit.nil? && !reader.keeps_order && (joined || !reader.list_of_ordering_terms.empty?)
    end

    # The rules by which flattenSubquery takes *query*, an entry of *from*,
    # into *reader*. The caller knows whether *query* computes an aggregate
    # of its own, which C folds nowhere.
    # collar: none, only the methods of this file call it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def folds?(query : SQL::SelectStatement, from_item : SQL::FromItem, from : SQL::From, reader : FoldReader, joined : Bool) : Bool
      list_of_clauses = query.cores.compact_map(&.as?(SQL::SelectClause))
      return false unless list_of_clauses.size == query.cores.size
      return false unless list_of_clauses.all? { |clause| clause.from && !clause.distinct.distinct? && clause.group_by.empty? && !computes_window?(clause) }
      if limit = query.limit
        return false if limit.offset || joined || reader.limited || reader.aggregate || reader.distinct || reader.clause.where
      end
      left_join = from_item.join.try(&.keywords.any?(&.compare("left", case_insensitive: true).zero?)) || false
      if query.cores.size > 1
        return false unless query.operators.all?(&.union_all?) && query.order_by.empty?
        return false if reader.aggregate || reader.distinct || left_join
        return reader.list_of_ordering_terms.all? { |term| orders_by_result?(term.expression, reader.clause) }
      end
      return false if left_join && (reader.distinct || list_of_clauses.first.from.try(&.items.size) != 1)
      return true if query.order_by.empty? || drops_order?(query, reader, joined)
      # The ORDER BY moves to the reader.
      return false if reader.aggregate || !reader.list_of_ordering_terms.empty?
      !(from_item.same?(from.items.first) && complex_result?(reader.clause) && runs_first?(from))
    end

    # Whether C runs the first entry of *from* as a coroutine: it stands
    # alone, or a LEFT or CROSS JOIN follows it.
    # collar: none, only folds? calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def runs_first?(from : SQL::From) : Bool
      second = from.items[1]? || return true
      second.join.try(&.keywords.any? { |keyword| keyword.upcase.in?("LEFT", "CROSS") }) || false
    end

    # Whether an ORDER BY term is one of the result columns (iOrderByCol):
    # its number, its alias or the same column.
    # collar: none, only folds? calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def orders_by_result?(term : SQL::Expression, clause : SQL::SelectClause) : Bool
      while term.is_a?(SQL::Collate)
        term = term.operand
      end
      return true if constant_integer(term)
      return false unless term.is_a?(SQL::ColumnReference)
      name = term.column.value
      clause.columns.any? do |column|
        next true unless column.is_a?(SQL::ExpressionColumn)
        written = column.alias_value || column.expression.as?(SQL::ColumnReference).try(&.column.value)
        !written.nil? && written.compare(name, case_insensitive: true).zero?
      end
    end

    # SF_ComplexResult: the result columns call a function or hold a query.
    # collar: none, only folds? calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def complex_result?(clause : SQL::SelectClause) : Bool
      clause.columns.any? { |column| column.is_a?(SQL::ExpressionColumn) && calls_or_queries?(column.expression) }
    end

    # collar: none, only complex_result? calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def calls_or_queries?(expression : SQL::Expression) : Bool
      case expression
      when SQL::FunctionCall, SQL::LikeOperation, SQL::Exists, SQL::ScalarSubquery, SQL::InSelect, SQL::InTable then true
      else
        each_child_of(expression) { |child| return true if calls_or_queries?(child) }
        false
      end
    end

    # collar: none, only folds? calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def computes_window?(clause : SQL::SelectClause) : Bool
      clause.columns.any? { |column| column.is_a?(SQL::ExpressionColumn) && contains_window?(column.expression) }
    end

    # collar: none, only computes_window? calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def contains_window?(expression : SQL::Expression) : Bool
      return true if expression.is_a?(SQL::FunctionCall) && (expression.over || expression.over_name)
      each_child_of(expression) { |child| return true if contains_window?(child) }
      false
    end

    # The errors of the result columns of the FROM subquery just compiled,
    # for `compile_from` to settle; nil for none.
    @list_of_column_errors : Array(ColumnError)? = nil

    # In a FROM subquery, takes the errors recorded since *mark* out of the
    # statement's and keeps them with the result *column*, or its ORDER BY.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def keep_column_errors(context : QueryContext, column : Int32?, mark : Int32) : Nil
      return unless context.from_item? && (errors = @list_of_codegen_errors) && errors.size > mark
      kept = context.list_of_column_errors ||= [] of ColumnError
      errors[mark..].each { |error| kept << ColumnError.new(column, error) }
      errors.truncate(0, mark)
    end

    # Notes that the ORDER BY of a FROM subquery sorts by its *column*.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def order_reads_column(context : QueryContext, column : Int32) : Nil
      return unless errors = context.list_of_column_errors
      errors.concat(errors.compact_map { |kept| ColumnError.new(nil, kept.error) if kept.column == column })
    end

    # Hands the errors kept in *context* to the query that reads it; one
    # with an aggregate of its own is folded nowhere and raises them.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def hand_up_column_errors(context : QueryContext, folds : Bool = !context.aggregate_query?) : Nil
      return unless errors = context.list_of_column_errors
      if folds
        @list_of_column_errors = (@list_of_column_errors || [] of ColumnError).concat(errors)
      else
        errors.each { |kept| record_again(kept.error) }
      end
    end

    # The same for a compound: C folds it only when no SELECT aggregates and
    # each column has one affinity (compoundHasDifferentAffinities).
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def hand_up_compound_errors(plans : Array(CorePlan), contexts : Array(QueryContext)) : Nil
      return if contexts.all?(&.list_of_column_errors.nil?) && @list_of_unused_joins.nil?
      list_of_affinities = plans.map { |plan| plan.list_of_columns.map(&.affinity) }
      folds = contexts.none?(&.aggregate_query?) && list_of_affinities.uniq.size == 1
      contexts.each { |context| hand_up_column_errors(context, folds) }
      return if folds
      @list_of_unused_joins.try &.each { |join| settle_apart(join) }
      @list_of_unused_joins = nil
    end

    # Keeps the *errors* of a FROM subquery C folds into this query with
    # its *entry*, for the expressions that read the columns, and records
    # the others.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def settle_column_errors(entry : FromEntry, from_item : SQL::FromItem, errors : Array(ColumnError), from : SQL::From,
                                     context : QueryContext) : Nil
      query = subquery_of(from_item.source, context.ctes).first
      reader = fold_reader(context)
      joined = from.items.size > 1
      folded = dropped = false
      if query && reader
        folded = folds?(query, from_item, from, reader, joined)
        dropped = drops_order?(query, reader, joined) || (folded && !context.codes_result?)
      end
      kept = [] of ColumnError
      errors.each do |found|
        if found.column.nil?
          record_again(found.error) unless dropped
        elsif folded
          kept << found
        else
          record_again(found.error)
        end
      end
      entry.list_of_column_errors = kept unless kept.empty?
    end

    # The SELECT a FROM item stands for, with the WITH tables it sees: a
    # subquery's, a view's, or that of a CTE C does not compute apart.
    # collar: none, only query_of_folded_aggregate reaches it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def subquery_of(source : SQL::TableSource, ctes : CteScope?) : {SQL::SelectStatement?, CteScope?}
      case source
      when SQL::SubquerySource then {source.query, cte_scope(source.query.with_clause, ctes)}
      when SQL::TableReference
        name = source.name.value
        if source.schema.nil? && (definition = ctes.try(&.find(name)))
          fence = definition.materialized? || recursive_split(definition.query, definition.name)
          return {fence ? nil : definition.query, cte_scope(definition.query.with_clause, definition.enclosing)}
        end
        query = @session.view(name).try(&.query)
        {query, cte_scope(query.try(&.with_clause), nil)}
      else
        {nil, nil}
      end
    end

    # Hands the aggregates folds moved to this query to *collector* when it
    # is an aggregate query; C refuses them otherwise, where it codes them.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def settle_folded_aggregates(collector : AggregateCollector, aggregate : Bool) : Nil
      return unless list = collector.list_of_folded_calls
      collector.list_of_folded_calls = nil
      return unless aggregate
      list.each do |error, call|
        collector.list_of_calls << call
        error.dismiss
      end
    end
  end
end
