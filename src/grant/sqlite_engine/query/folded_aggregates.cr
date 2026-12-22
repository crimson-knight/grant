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
      level = list_of_queries.size
      (level - 1).downto(0) do |index|
        query = list_of_queries[index]
        level = Math.max(index, level - count_of_folds(query, innermost: index == 0))
        next unless level == index && (collector = query.aggregates) && !query.inside_aggregate_call?
        # Whether the innermost query is an aggregate one is known once its
        # result columns are resolved (`settle_folded_aggregates`).
        return query if (index == 0 && !query.from_item?) || !collector.list_of_calls.empty?
        return query if fold_reader(query).try(&.aggregate)
      end
      nil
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
        clause = query.cores.first
        next 0 unless clause.is_a?(SQL::SelectClause)
        next 0 if clause.columns.any? { |column| column.is_a?(SQL::ExpressionColumn) && contains_aggregate?(column.expression) }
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
      list_of_own_aggregates = [] of String
      clause.columns.each do |column|
        collect_own_aggregates(column.expression, context, list_of_own_aggregates) if column.is_a?(SQL::ExpressionColumn)
      end
      FoldReader.new(clause, coded ? context.list_of_ordering_terms : NO_ORDERING_TERMS,
        aggregate: aggregate || !clause.group_by.empty? || !list_of_own_aggregates.empty?,
        distinct: coded && clause.distinct.distinct?, limited: context.limited?,
        keeps_order: list_of_own_aggregates.any? { |name| !name.in?("count", "min", "max") })
    end

    # Adds the names of the aggregates of *expression* that belong to
    # *context*: they read one of its FROM entries, or no column.
    # collar: none, only fold_reader calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def collect_own_aggregates(expression : SQL::Expression, context : QueryContext, names : Array(String)) : Nil
      if expression.is_a?(SQL::FunctionCall) && contains_aggregate?(expression) && expression.arguments.none? { |argument| contains_aggregate?(argument) }
        references = [] of SQL::ColumnReference
        expression.arguments.each { |argument| collect_references(argument, references) }
        own = references.empty? || references.any? do |reference|
          table = reference.table.try(&.value)
          context.list_of_entries.any? do |entry|
            (table.nil? || entry.match_name.compare(table, case_insensitive: true).zero?) && entry.column_index(reference.column.value)
          end
        end
        names << expression.name.value.downcase if own
      else
        each_child_of(expression) { |child| collect_own_aggregates(child, context, names) }
      end
    end

    # collar: none, only collect_own_aggregates calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def collect_references(expression : SQL::Expression, references : Array(SQL::ColumnReference)) : Nil
      references << expression if expression.is_a?(SQL::ColumnReference)
      each_child_of(expression) { |child| collect_references(child, references) }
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
      errors[mark..].each { |message| kept << ColumnError.new(column, message) }
      errors.truncate(0, mark)
    end

    # Notes that the ORDER BY of a FROM subquery sorts by its *column*.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def order_reads_column(context : QueryContext, column : Int32) : Nil
      return unless errors = context.list_of_column_errors
      errors.concat(errors.compact_map { |error| ColumnError.new(nil, error.message) if error.column == column })
    end

    # Hands the errors kept in *context* to the query that reads it; one
    # with an aggregate of its own is folded nowhere and raises them.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def hand_up_column_errors(context : QueryContext, folds : Bool = !context.aggregate_query?) : Nil
      return unless errors = context.list_of_column_errors
      if folds
        @list_of_column_errors = (@list_of_column_errors || [] of ColumnError).concat(errors)
      else
        errors.each { |error| record_codegen_error(error.message) }
      end
    end

    # The same for a compound: C folds it only when no SELECT aggregates and
    # each column has one affinity (compoundHasDifferentAffinities).
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def hand_up_compound_errors(plans : Array(CorePlan), contexts : Array(QueryContext)) : Nil
      return if contexts.all?(&.list_of_column_errors.nil?)
      list_of_affinities = plans.map { |plan| plan.list_of_columns.map(&.affinity) }
      folds = contexts.none?(&.aggregate_query?) && list_of_affinities.uniq.size == 1
      contexts.each { |context| hand_up_column_errors(context, folds) }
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
      errors.each do |error|
        column = error.column
        if column.nil?
          record_codegen_error(error.message) unless dropped
        elsif folded && !entry.column_use.includes?(column)
          kept << error
        else
          record_codegen_error(error.message)
        end
      end
      entry.list_of_column_errors = kept unless kept.empty?
    end

    # The SELECT a FROM item stands for, with the WITH tables it sees: a
    # subquery's, a view's, or that of a CTE C does not compute apart.
    # collar: none, only query_of_folded_aggregate reaches it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def subquery_of(source : SQL::TableSource, ctes : CteScope?) : {SQL::SelectStatement?, CteScope?}
      case source
      when SQL::SubquerySource then {source.query, ctes}
      when SQL::TableReference
        name = source.name.value
        if source.schema.nil? && (definition = ctes.try(&.find(name)))
          fence = definition.materialized? || recursive_split(definition.query, definition.name)
          return {fence ? nil : definition.query, definition.enclosing}
        end
        {@session.view(name).try(&.query), nil}
      else
        {nil, nil}
      end
    end

    # Hands the aggregates folds moved to this query to *collector* when it
    # is an aggregate query; C refuses them otherwise, if it codes them.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def settle_folded_aggregates(collector : AggregateCollector, aggregate : Bool, coded : Bool = true) : Nil
      return unless list = collector.list_of_folded_calls
      collector.list_of_folded_calls = nil
      list.each do |name, call|
        if aggregate
          collector.list_of_calls << call
        elsif coded
          record_codegen_error("misuse of aggregate: #{name}()")
        end
      end
    end
  end
end
