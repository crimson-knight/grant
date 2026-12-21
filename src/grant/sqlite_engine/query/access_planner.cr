module Grant::SQLiteEngine::Query
  # Expression helpers the planner uses to see what a term refers to.
  module ExpressionWalk
    # The direct operands of a compiled expression.
    def self.children(expression : Expr) : Array(Expr)
      expression.children
    end

    # Every frame slot *expression* reads, including the outer slots its
    # subqueries read.
    def self.slots(expression : Expr, into : Set(Int32) = Set(Int32).new) : Set(Int32)
      case expression
      when ColumnExpr then into << expression.slot
      when RowidExpr  then into << expression.slot
      when SubqueryExpr
        expression.list_of_outer_slots.each { |slot| into << slot }
        expression.each_child { |child| slots(child, into) }
      else
        expression.each_child { |child| slots(child, into) }
      end
      into
    end

    # The columns of the entry in *slot* that *expression* reads; nil when
    # a subquery in it reads that entry (its columns are not visible here).
    def self.columns_of(expression : Expr, slot : Int32, into : Set(Int32) = Set(Int32).new) : Set(Int32)?
      case expression
      when ColumnExpr
        into << expression.column if expression.slot == slot
        # A VIRTUAL generated column reads the columns of its expression.
        expression.each_child { |child| return unless columns_of(child, slot, into) }
      when SubqueryExpr
        return if expression.list_of_outer_slots.includes?(slot)
        expression.each_child { |child| return unless columns_of(child, slot, into) }
      else
        expression.each_child { |child| return unless columns_of(child, slot, into) }
      end
      into
    end

    NONDETERMINISTIC = %w[random randomblob changes total_changes last_insert_rowid]

    # sqlite3ExprIsConstantNotJoin: a term that reads no row, no subquery,
    # no aggregate and no function whose value can change between calls.
    def self.constant_term?(expression : Expr) : Bool
      return false if expression.is_a?(ColumnExpr) || expression.is_a?(RowidExpr) || expression.is_a?(SubqueryExpr) ||
                      expression.is_a?(AggregateResultExpr) || expression.is_a?(UserFunctionExpr)
      return false if expression.is_a?(FunctionExpr) && NONDETERMINISTIC.includes?(expression.function_name)
      expression.each_child { |child| return false unless constant_term?(child) }
      true
    end

    # sqlite3ExprImpliesNonNullRow (expr.c): true when *expression* cannot
    # be true while the row in *slot* is the NULL row a LEFT JOIN supplies.
    # At the top an AND needs one side to; inside, both sides of an AND or
    # OR must, and functions, CASE, IS and NULL tests stop the search.
    def self.implies_non_null_row?(expression : Expr, slot : Int32) : Bool
      while expression.is_a?(CollateExpr) || expression.is_a?(PassThroughExpr)
        expression = expression.children.first
      end
      if expression.is_a?(NullTestExpr) && expression.negated?
        return walk_non_null(expression.operand, slot)
      end
      while expression.is_a?(LogicalExpr) && expression.conjunction? && !expression.between?
        return true if implies_non_null_row?(expression.left, slot)
        expression = expression.right
      end
      walk_non_null(expression, slot)
    end

    private def self.walk_non_null(expression : Expr, slot : Int32) : Bool
      case expression
      when ColumnExpr then expression.slot == slot
      when RowidExpr  then expression.slot == slot
      when LogicalExpr
        if expression.between?
          low = expression.left.as?(ComparisonExpr)
          high = expression.right.as?(ComparisonExpr)
          return false unless low && high
          walk_non_null(low.left, slot) || (walk_non_null(low.right, slot) && walk_non_null(high.right, slot))
        else
          walk_non_null(expression.left, slot) && walk_non_null(expression.right, slot)
        end
      when ComparisonExpr
        return false if expression.operator.null_safe?
        walk_non_null(expression.left, slot) || walk_non_null(expression.right, slot)
      when InListExpr
        !expression.list.empty? && walk_non_null(expression.operand, slot)
      when NotExpr, ArithmeticExpr, BitwiseExpr, ConcatExpr, NegateExpr, BitNotExpr, CollateExpr, UnaryPlusExpr, CastExpr
        expression.each_child { |child| return true if walk_non_null(child, slot) }
        false
      else
        false
      end
    end

    # The conjuncts of an AND tree.
    def self.conjuncts(expression : Expr?, into : Array(Expr) = [] of Expr) : Array(Expr)
      return into unless expression
      if expression.is_a?(LogicalExpr) && expression.conjunction?
        conjuncts(expression.left, into)
        conjuncts(expression.right, into)
      else
        into << expression
      end
      into
    end

    def self.conjunction(terms : Array(Expr)) : Expr?
      return if terms.empty?
      terms.reduce { |all, term| LogicalExpr.new(true, all, term).as(Expr) }
    end
  end

  class Compiler
    # Builds the join tree for a core's FROM entries: each entry read by
    # the best rowid or index path its WHERE or ON terms allow, WHERE terms
    # applied as soon as every entry they read has a row (but never inside
    # the right side of a LEFT JOIN, where NULL rows must reach them).
    # Returns the source, the WHERE terms left for after the joins, and
    # whether the rows come in *ordering* (the first entry is read in an
    # order that gives it when that is cheaper than sorting).
    private def plan_access(steps : Array(JoinStep), where : Expr?, context : QueryContext,
                            ordering : Array(OrderTerm) = [] of OrderTerm, limit_rows : Float64? = nil) : {RowSource, Expr?, Bool}
      return {SingleRowSource.new.as(RowSource), where, false} if steps.empty?
      check_partial_index_hints(steps, where)
      ordered = false
      # sqlite3ProcessJoin ANDs every inner join's ON onto the end of WHERE.
      where_terms = ExpressionWalk.conjuncts(where)
      steps.each { |step| ExpressionWalk.conjuncts(step.on, where_terms) unless step.left_join? }
      # sqlite3SimplifyJoin... (select.c, "LEFT JOIN simplification"): a
      # LEFT JOIN whose right table a WHERE term needs non-NULL runs as an
      # inner join, its ON terms joining the WHERE terms. Nil when no step
      # is a LEFT JOIN.
      outer = if steps.any?(&.left_join?)
                steps.map_with_index do |step, index|
                  step.left_join? && index > 0 && where_terms.none? { |term| ExpressionWalk.implies_non_null_row?(term, step.entry.slot) }
                end
              end
      if outer
        steps.each_with_index do |step, index|
          ExpressionWalk.conjuncts(step.on, where_terms) if step.left_join? && !outer[index]
        end
      end
      # Most queries have one FROM entry and only terms it can test, so the
      # lists of constant and residual terms start empty and nil.
      constant_terms = nil
      residual = nil
      pushed = Array(Array(Expr)).new(steps.size) { [] of Expr }
      where_terms.each do |term|
        if ExpressionWalk.constant_term?(term)
          (constant_terms ||= [] of Expr) << term
          next
        end
        # The last step whose row the term reads (the first when it reads none).
        owner = 0
        slots_read_by(term).each do |slot|
          position = steps.index { |step| step.entry.slot == slot }
          owner = position if position && position > owner
        end
        if (outer && outer[owner]) || term.is_a?(AggregateResultExpr)
          (residual ||= [] of Expr) << term
        else
          pushed[owner] << term
        end
      end
      # The rows of the steps so far: nil before the first, which is never
      # a LEFT JOIN's right side (outer[0] is false).
      joined = nil.as(RowSource?)
      # The slots of the steps before the current one, filled as the loop
      # moves on (none before a lone step).
      available = steps.size > 1 ? Set(Int32).new : NO_SLOTS
      steps.each_with_index do |step, index|
        available << steps[index - 1].entry.slot if index > 0
        if outer && outer[index]
          access = choose_access(step, ExpressionWalk.conjuncts(step.on), available, context).source
          joined = JoinSource.new(joined || SingleRowSource.new, access, step.on, true, [step.entry.slot])
          next
        end
        # The WHERE terms this step completes (ON terms of inner joins among
        # them, after the WHERE's own); the equalities an index or rowid
        # seek would use first, since SQLite consumes those in the seek.
        step_terms = pushed[index]
        if index == 0
          # A LIMIT stops a join only through its first entry's rows.
          choice, ordered = choose_ordered_access(step, step_terms, available, context, ordering,
            steps.size == 1 ? limit_rows : nil)
          explain_access(step.entry, choice, step_terms) if @explanation && steps.size == 1
          access = choice.source
        else
          access = choose_access(step, step_terms, available, context).source
        end
        filter_terms = seeks_first(step_terms, step.entry, available, context)
        if (lookup = access.as?(IndexLookupSource)) && (consumed = lookup.consumed_equality)
          filter_terms = filter_terms.reject(&.same?(consumed))
        end
        scan = access.as?(TableScanSource)
        if scan && !filter_terms.empty? && (table = step.entry.table) && !table.without_rowid?
          slot = step.entry.slot
          scan.filter_by(filter_terms.map { |term| {term, ExpressionWalk.columns_of(term, slot)} })
        elsif filter = ExpressionWalk.conjunction(filter_terms)
          access = FilterSource.new(access, filter)
        end
        joined = joined ? JoinSource.new(joined, access, nil, false, [step.entry.slot]) : access
      end
      source = joined || SingleRowSource.new
      if gate = constant_terms.try { |terms| ExpressionWalk.conjunction(terms) }
        source = ConstantGateSource.new(source, gate)
      end
      {source, residual.try { |terms| ExpressionWalk.conjunction(terms) }, ordered}
    end

    # *terms* with the equalities a seek would use first (SQLite consumes
    # those in the seek), each group in its own order; *terms* itself when
    # it is already in that order.
    private def seeks_first(terms : Array(Expr), entry : FromEntry, available : Set(Int32),
                            context : QueryContext) : Array(Expr)
      other_seen = false
      in_order = terms.all? do |term|
        seek = seek_term?(term, entry, available, context)
        other_seen ||= !seek
        !(seek && other_seen)
      end
      return terms if in_order
      seeks, others = terms.partition { |term| seek_term?(term, entry, available, context) }
      seeks.concat(others)
    end

    # The slots before a FROM entry with none before it, shared: nothing
    # adds to it.
    NO_SLOTS = Set(Int32).new

    # Scratch set of `slots_read_by`, cleared on every call.
    @slots_scratch = Set(Int32).new

    # The slots *expression* reads (`ExpressionWalk.slots`), in a set the
    # compiler reuses: it holds until the next call.
    private def slots_read_by(expression : Expr) : Set(Int32)
      @slots_scratch.clear
      ExpressionWalk.slots(expression, @slots_scratch)
    end

    # An equality between a column (or rowid) of *entry* and a value known
    # before *entry* is read.
    private def seek_term?(term : Expr, entry : FromEntry, available : Set(Int32), context : QueryContext) : Bool
      oriented = oriented(term, entry, available, context)
      return false unless oriented
      oriented[0].equal?
    end

    # True when *expression* can be evaluated before the entry in *slot*
    # has a row: it reads only earlier entries, outer queries, parameters
    # and constants.
    private def available?(expression : Expr, slot : Int32, available : Set(Int32), context : QueryContext) : Bool
      slots_read_by(expression).all? do |used|
        used != slot && (available.includes?(used) || !context.owns_slot?(used))
      end
    end

    private def rowid_of?(expression : Expr, entry : FromEntry) : Bool
      expression.is_a?(RowidExpr) && expression.slot == entry.slot
    end

    private def column_of(expression : Expr, entry : FromEntry) : Int32?
      if expression.is_a?(ColumnExpr) && expression.slot == entry.slot
        return expression.column
      end
      if expression.is_a?(RowidExpr) && expression.slot == entry.slot
        return entry.table.try(&.rowid_alias)
      end
      nil
    end

    # A comparison term as `entry column OP other side`, or nil.
    private def oriented(term : Expr, entry : FromEntry, available : Set(Int32),
                         context : QueryContext) : {ComparisonOperator, Expr, Expr, ComparisonExpr}?
      return unless term.is_a?(ComparisonExpr)
      left = term.left
      right = term.right
      if (rowid_of?(left, entry) || column_of(left, entry)) && available?(right, entry.slot, available, context)
        return {term.operator, left, right, term}
      end
      if (rowid_of?(right, entry) || column_of(right, entry)) && available?(left, entry.slot, available, context)
        return {term.operator.commuted, right, left, term}
      end
      nil
    end

    private def choose_access(step : JoinStep, terms : Array(Expr), available : Set(Int32), context : QueryContext) : AccessChoice
      entry = step.entry
      table = entry.table
      rows_order = [OrderElement.new(entry.slot, nil, Collation::Binary, false, true)]
      if table.nil? || table.without_rowid?
        return AccessChoice.new(step.base_source, DEFAULT_TABLE_ROWS, DEFAULT_TABLE_ROWS, NO_ORDER, NO_FIXED_COLUMNS)
      end
      database = table.database
      seek_cost = Math.log2(DEFAULT_TABLE_ROWS)
      low = nil.as(Expr?)
      high = nil.as(Expr?)
      terms.each do |term|
        if term.is_a?(InListExpr) && !term.negated? && rowid_of?(term.operand, entry) &&
           term.list.all? { |value| available?(value, entry.slot, available, context) }
          keys = term.list.size.to_f64
          return AccessChoice.new(RowidLookupSource.new(database, table, entry.slot, term.list, entry.column_use),
            keys * seek_cost, keys, rows_order, NO_FIXED_COLUMNS)
        end
        oriented = oriented(term, entry, available, context)
        next unless oriented
        operator, column, other, _comparison = oriented
        next unless rowid_of?(column, entry)
        case operator
        when .equal?
          return AccessChoice.new(RowidLookupSource.new(database, table, entry.slot, [other], entry.column_use),
            seek_cost, 1.0, rows_order, NO_FIXED_COLUMNS)
        when .greater?, .greater_or_equal?
          low ||= other
        when .less?, .less_or_equal?
          high ||= other
        end
      end
      unless entry.not_indexed?
        if index_access = choose_index(step, table, terms, available, context)
          return index_access
        end
      end
      if low || high
        rows = DEFAULT_TABLE_ROWS
        rows /= 4.0 if low
        rows /= 4.0 if high
        rows /= 4.0 if low && high
        return AccessChoice.new(RowidRangeSource.new(database, table, entry.slot, low, high, entry.column_use),
          3.0 * rows + seek_cost, rows, rows_order, NO_FIXED_COLUMNS)
      end
      unless entry.not_indexed?
        if terms.any? { |term| pattern_term?(term) } && (scan = covering_pattern_scan(entry, table))
          return scan
        end
        if partial = partial_index_scan(entry, table, terms)
          return partial
        end
      end
      AccessChoice.new(step.base_source, 3.0 * DEFAULT_TABLE_ROWS, DEFAULT_TABLE_ROWS, rows_order, NO_FIXED_COLUMNS)
    end

    private def pattern_term?(term : Expr) : Bool
      term.is_a?(LikeExpr) || (term.is_a?(FunctionExpr) && (term.function_name == "like" || term.function_name == "glob"))
    end

    # A wildcard or mismatched collation may still leave a cheaper
    # covering scan (whereLoopAddBtree, szIdxRow < szTabRow).
    private def covering_pattern_scan(entry : FromEntry, table : TableInfo) : AccessChoice?
      best = nil
      weight = 15
      table.list_of_indexes.reverse_each do |layout|
        next if layout.needs_evaluation?
        if hint = entry.indexed_by
          next unless layout.entry.object_name.compare(hint, case_insensitive: true) == 0
          return index_choice(entry, table, layout, [] of {Expr, ExpressionAffinity}, nil, nil)
        end
        next unless covering?(entry, table, layout)
        candidate = RowWidth.index_scan_weight(table, layout)
        next unless candidate < weight
        best = layout
        weight = candidate
      end
      index_choice(entry, table, best, [] of {Expr, ExpressionAffinity}, nil, nil) if best
    end

    # A full scan of a partial index the WHERE implies, which costs less
    # than a table scan since the index holds half the rows by C's default
    # estimate; the newest such index on a tie.
    private def partial_index_scan(entry : FromEntry, table : TableInfo, terms : Array(Expr)) : AccessChoice?
      best = nil
      table.list_of_indexes.reverse_each do |layout|
        next if !layout.partial? || layout.has_expressions?
        if hint = entry.indexed_by
          next unless layout.entry.object_name.compare(hint, case_insensitive: true) == 0
        end
        next unless PartialIndexUse.usable?(layout, entry, terms)
        candidate = index_choice(entry, table, layout, [] of {Expr, ExpressionAffinity}, nil, nil)
        best = candidate if best.nil? || candidate.cost < best.cost
      end
      best
    end

    # INDEXED BY a partial index needs a WHERE that implies the index's
    # WHERE (whereLoopAddBtree skips it otherwise), so with no WHERE at all
    # the query has no plan.
    private def check_partial_index_hints(steps : Array(JoinStep), where : Expr?) : Nil
      return if where
      steps.each do |step|
        hint = step.entry.indexed_by
        table = step.entry.table
        next unless hint && table
        layout = table.list_of_indexes.find { |candidate| candidate.entry.object_name.compare(hint, case_insensitive: true) == 0 }
        next unless layout && layout.partial?
        raise SQLError.new("no query solution")
      end
    end

    # The index whose leading key columns the most equality terms fix. On a
    # tie the newest index wins, as C walks pTab->pIndex (newest first) and
    # keeps the first of equal cost.
    private def choose_index(step : JoinStep, table : TableInfo, terms : Array(Expr), available : Set(Int32),
                             context : QueryContext) : AccessChoice?
      entry = step.entry
      best = nil
      best_score = 0
      best_weight = 0
      table.list_of_indexes.reverse_each do |layout|
        next if layout.partial? && !PartialIndexUse.usable?(layout, entry, terms)
        if hint = entry.indexed_by
          next unless layout.entry.object_name.compare(hint, case_insensitive: true) == 0
        end
        if layout.has_expressions?
          if entry.indexed_by && (lookup = like_expression_lookup(entry, table, layout, terms, available, context))
            return lookup
          end
          next
        end
        key_columns = layout.comparator.list_of_key_columns
        equal = [] of {Expr, ExpressionAffinity}
        range_low = nil
        range_high = nil
        pattern = nil
        layout.list_of_key_positions.each_with_index do |position, key_index|
          key = key_columns[key_index]
          found = find_index_term(terms, entry, position, key, table, available, context, equality: true)
          if found
            equal << {found[0], found[1]}
            next
          end
          pattern = pattern_range(terms, entry, position.to_u16, key, table) if position >= 0
          unless pattern || key.descending
            range_low = find_index_term(terms, entry, position, key, table, available, context, equality: false, lower: true)
            range_high = find_index_term(terms, entry, position, key, table, available, context, equality: false, lower: false)
          end
          break
        end
        @session.note_statistics_use(table, layout, equal.size, !(pattern || range_low || range_high).nil?)
        score = equal.size * 4 + (pattern || range_low ? 1 : 0) + (pattern || range_high ? 1 : 0)
        score += 2 if layout.unique? && equal.size == layout.key_count
        next if score == 0
        # On equal scores the estimate decides (whereLoopAddBtreeIndex
        # costs): a partial index holds half the rows (sqlite3DefaultRowEst).
        candidate = index_choice(entry, table, layout, equal, range_low, range_high, pattern)
        weight = RowWidth.index_scan_weight(table, layout)
        better = score > best_score
        if best && score == best_score
          # Equal rows: the narrower index costs less (rCostIdx).
          better = candidate.rows < best.rows || (candidate.rows == best.rows && weight < best_weight)
        end
        if better
          best_score = score
          best = candidate
          best_weight = weight
        end
      end
      best
    end

    # An equality on an indexed LIKE expression reads the stored key.
    # Recomputing the equality would silently change a stale key when
    # PRAGMA case_sensitive_like changes, before REINDEX refreshes it.
    private def like_expression_lookup(entry : FromEntry, table : TableInfo, layout : IndexLayout, terms : Array(Expr),
                                       available : Set(Int32), context : QueryContext) : AccessChoice?
      expression = indexed_like(layout)
      return unless expression
      terms.each do |term|
        next unless term.is_a?(ComparisonExpr) && term.operator.equal?
        operand, value = term.left, term.right
        operand, value = value, operand unless operand.is_a?(LikeExpr)
        next unless operand.is_a?(LikeExpr) && same_like?(operand, expression, entry, table)
        next unless available?(value, entry.slot, available, context)
        equal = [{value, ExpressionAffinity::None}]
        choice = index_choice(entry, table, layout, equal, nil, nil)
        if lookup = choice.source.as?(IndexLookupSource)
          lookup.consumed_equality = term
        end
        return choice
      end
      nil
    end

    private def indexed_like(layout : IndexLayout) : SQL::LikeOperation?
      return unless layout.list_of_key_positions.first? == IndexLayout::EXPRESSION
      sql = layout.entry.sql
      return unless sql
      index = SQL::Parser.parse_schema(sql)
      return unless index.is_a?(SQL::CreateIndex)
      expression = index.columns.first.expression
      expression if expression.is_a?(SQL::LikeOperation) && expression.operator == "LIKE"
    end

    private def same_like?(operand : LikeExpr, expression : SQL::LikeOperation, entry : FromEntry, table : TableInfo) : Bool
      return false if operand.glob? || operand.negated? != expression.negated
      return false unless PartialIndexUse.same?(operand.operand, expression.operand, entry, table)
      return false unless PartialIndexUse.same?(operand.pattern, expression.pattern, entry, table)
      escape = operand.escape
      literal = expression.escape
      return escape.nil? unless literal
      return false unless escape
      PartialIndexUse.same?(escape, literal, entry, table)
    end

    # A term comparing the key column at table column *position* with a
    # value available before this entry, usable with the index: same
    # collation, and an affinity indexAffinityOk accepts. Returns the value
    # and the affinity to convert it with before seeking.
    private def find_index_term(terms : Array(Expr), entry : FromEntry, position : Int32, key : KeyColumn, table : TableInfo,
                                available : Set(Int32), context : QueryContext, equality : Bool,
                                lower : Bool = true) : {Expr, ExpressionAffinity, Bool}?
      column_affinity = table.list_of_affinities[position]
      terms.each do |term|
        # `x IS NULL` seeks the NULL entries (WO_ISNULL); the third element
        # is false, as for every equality.
        if equality && term.is_a?(NullTestExpr) && !term.negated? && column_of(term.operand, entry) == position
          return {IsKeyExpr.new(ConstantExpr.new(nil)).as(Expr), ExpressionAffinity::None, false}
        end
        oriented = oriented(term, entry, available, context)
        next unless oriented
        operator, column, other, comparison = oriented
        next unless column_of(column, entry) == position
        if equality
          next unless operator.equal? || operator.is?
        elsif lower
          next unless operator.greater? || operator.greater_or_equal?
        else
          next unless operator.less? || operator.less_or_equal?
        end
        next unless comparison.collation == key.collation
        affinity = comparison.comparison_affinity
        usable = if affinity < ExpressionAffinity::Text
                   true
                 elsif affinity.text?
                   column_affinity.text?
                 else
                   column_affinity.numeric?
                 end
        next unless usable
        conversion = affinity < ExpressionAffinity::Text ? ExpressionAffinity::None : column_affinity
        return {IsKeyExpr.new(other).as(Expr), conversion, false} if operator.is?
        return {other, conversion, operator.greater? || operator.less?}
      end
      nil
    end
  end
end
