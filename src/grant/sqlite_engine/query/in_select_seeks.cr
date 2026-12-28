module Grant::SQLiteEngine::Query
  # Which `column IN (SELECT ...)` terms C answers by seeking an index.
  #
  # The subquery's set compares with the collation sqlite3ExprCompareCollSeq
  # gives the IN, so testing a row uses that one. An index on the column may
  # serve the term when it has the column's own collation (whereScanNext),
  # and then each value of the set is looked up with the index's collation.
  # With a COLLATE in the subquery the two give different rows, so the engine
  # follows C here. Its own reads stay as they are: a sought term tests each
  # row the way the lookup would find it.
  #
  # C weighs an IN (SELECT ...) as 25 lookups: more than an equality or a
  # short list on another index, less than a range or a scan. So the term is
  # sought when every index that such other terms could use needs it too.
  class Compiler
    # The IN terms whose rows depend on the path, nil while there is none.
    @list_of_in_selects_to_seek : Array(InSelectExpr)? = nil

    # Has the planner decide whether an index looks up *membership*'s values.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    protected def follow_index_lookup_of(membership : InSelectExpr) : Nil
      (@list_of_in_selects_to_seek ||= [] of InSelectExpr) << membership
    end

    # A column of an index key: its position in the table (nil for the rowid)
    # and how it compares.
    private record SeekColumn, position : UInt16?, key : KeyColumn

    # Marks each term of *list_of_in_selects* that C looks up for its FROM
    # entry. *outer* tells the right sides of LEFT JOINs, which only their ON
    # terms can narrow.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def mark_in_selects_sought(list_of_in_selects : Array(InSelectExpr), steps : Array(JoinStep),
                                       where_terms : Array(Expr), outer : Array(Bool)?, context : QueryContext) : Nil
      steps.each_with_index do |step, index|
        table = step.entry.table
        next if table.nil? || step.reads_a_pseudo_table?
        automatic = false
        if outer && outer[index]
          terms = ExpressionWalk.conjuncts(step.on)
          available = steps.first(index).map(&.entry.slot).to_set
          automatic = automatic_index?(terms, step.entry, table, available, context)
        else
          # C puts the entry it can seek first, or after those it needs.
          terms = where_terms
          available = steps.map(&.entry.slot).to_set
        end
        whole = terms.any? { |term| reads_an_index_as_a_whole?(term, terms, step.entry, table, available, context) }
        sought, competing = in_select_sought(terms, step.entry, table, available, context)
        registered = list_of_in_selects.any?(&.same?(sought))
        if InRules.lookup?(registered, automatic, whole, competing) && sought
          sought.index_lookup = true
        end
      end
    end

    # Whether C builds an index of its own for the right side of a LEFT JOIN
    # (termCanDriveIndex), which costs less than looking the set up for each
    # row of the left side: an equality on a column that no index has.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def automatic_index?(terms : Array(Expr), entry : FromEntry, table : TableInfo, available : Set(Int32),
                                 context : QueryContext) : Bool
      return false if entry.not_indexed? || entry.indexed_by
      terms.any? do |term|
        oriented = oriented(term, entry, available, context)
        next false unless oriented && (oriented[0].equal? || oriented[0].is?)
        column = column_of(oriented[1], entry)
        !column.nil? && column != table.rowid_alias
      end
    end

    # The first membership an index seeks and whether another usable path competes.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def in_select_sought(terms : Array(Expr), entry : FromEntry, table : TableInfo, available : Set(Int32),
                                 context : QueryContext) : {InSelectExpr?, Bool}
      sought : InSelectExpr? = nil
      competing = false
      each_seek_index(terms, entry, table) do |list_of_columns|
        # An equality on an indexed expression is a path of its own.
        return {sought, true} if list_of_columns.nil? && terms.size > 1
        next unless list_of_columns
        next if terms.none? { |term| fixes?(without_wrapping(term), entry, table, list_of_columns[0], available, context) }
        term = first_in_select(list_of_columns, terms, entry, table, available, context)
        if term.nil? || (sought && !sought.same?(term))
          competing = true
          break
        end
        sought = term
      end
      {sought, competing}
    end

    # Whether *term* is an OR or compares a row value, and an index serves it:
    # the one an OR needs for each side (whereLoopAddOr), or the one a row
    # value needs for one of its columns.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def reads_an_index_as_a_whole?(term : Expr, terms : Array(Expr), entry : FromEntry, table : TableInfo,
                                           available : Set(Int32), context : QueryContext, side : Bool = false) : Bool
      term = without_wrapping(term)
      if term.is_a?(LogicalExpr)
        left = reads_an_index_as_a_whole?(term.left, terms, entry, table, available, context, side: true)
        return left if left == term.conjunction?
        return reads_an_index_as_a_whole?(term.right, terms, entry, table, available, context, side: true)
      end
      row_value = if term.is_a?(VectorComparisonExpr)
                    term.children
                  elsif term.is_a?(InSelectExpr) && term.list_of_operands.size > 1
                    term.list_of_operands
                  end
      return false unless row_value || side
      each_seek_index(terms, entry, table) do |list_of_columns|
        next unless list_of_columns
        column = list_of_columns[0]
        return true if row_value ? row_value.any? { |operand| column?(operand, column, entry) } : fixes?(term, entry, table, column, available, context)
      end
      false
    end

    # The first IN (SELECT ...) an index of *list_of_columns* looks up, alone
    # on its column and after columns other terms fix. A term in likely()
    # does not count: C then expects so many rows that it may read another way.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def first_in_select(list_of_columns : Array(SeekColumn), terms : Array(Expr), entry : FromEntry, table : TableInfo,
                                available : Set(Int32), context : QueryContext) : InSelectExpr?
      list_of_columns.each do |column|
        fixing_terms = terms.select { |term| fixes?(term, entry, table, column, available, context) }
        return if fixing_terms.empty?
        fixing_terms.each do |term|
          return (term if fixing_terms.size == 1) if term.is_a?(InSelectExpr)
        end
      end
      nil
    end

    # Yields the columns of the rowid's key and of each index C may use, nil
    # for an index on an expression. A WITHOUT ROWID table is the index of its
    # own primary key, and NOT INDEXED leaves such a table all of its indexes.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def each_seek_index(terms : Array(Expr), entry : FromEntry, table : TableInfo, & : Array(SeekColumn)? ->) : Nil
      rowid = SeekColumn.new(nil, KeyComparator::ASCENDING_BINARY)
      hint = entry.indexed_by
      yield [rowid] unless table.without_rowid? || hint
      return if entry.not_indexed? && !table.without_rowid?
      table.list_of_indexes.each do |layout|
        next if hint && layout.entry.object_name.compare(hint, case_insensitive: true) != 0
        next if layout.partial? && !PartialIndexUse.usable?(layout, entry, terms)
        next yield nil if layout.has_expressions?
        list_of_key_columns = layout.comparator.list_of_key_columns
        yield layout.list_of_key_positions.map_with_index { |position, column| SeekColumn.new(position.to_u16, list_of_key_columns[column]) }
      end
      return if hint || !table.without_rowid?
      yield IndexLayout.primary_key_columns(table.definition).map { |position, key| SeekColumn.new(position.to_u16, key) }
    end

    # Whether *term* gives *column* the values to look up: by an equality, IS
    # NULL or an IN.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def fixes?(term : Expr, entry : FromEntry, table : TableInfo, column : SeekColumn, available : Set(Int32),
                       context : QueryContext) : Bool
      if term.is_a?(InListExpr)
        ready = term.list.all? { |value| available?(value, entry.slot, available, context) }
        return members_fix?(term.operand, ExpressionAffinity::None, term.negated?, ready, entry, table, column)
      elsif term.is_a?(InSelectExpr)
        ready = term.list_of_outer_slots.all? { |slot| slot != entry.slot && (available.includes?(slot) || !context.owns_slot?(slot)) }
        return members_fix?(term.list_of_operands.first, term.list_of_affinities.first, term.negated?, ready, entry, table, column)
      end
      if position = column.position
        return !find_index_term([term], entry, position.to_i, column.key, table, available, context, equality: true).nil?
      end
      oriented = oriented(term, entry, available, context)
      return false unless oriented && rowid_of?(oriented[1], entry)
      oriented[0].equal? || oriented[0].is?
    end

    # A list takes the operand's affinity. A subquery supplies its own.
    private def members_fix?(operand : Expr, affinity : ExpressionAffinity, negated : Bool, ready : Bool,
                             entry : FromEntry, table : TableInfo, column : SeekColumn) : Bool
      collation = operand.collation_sequence || Collation::Binary
      while operand.is_a?(CollateExpr)
        operand = operand.operand
      end
      position = column.position
      column_affinity = position ? table.list_of_affinities[position] : ExpressionAffinity::Integer
      InRules.fixes_key?(negated, ready, column?(operand, column, entry), position.nil?,
        collation == column.key.collation, affinity, column_affinity)
    end

    # Whether *operand* is the table's column (or rowid) that *column* holds.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def column?(operand : Expr, column : SeekColumn, entry : FromEntry) : Bool
      position = column.position
      position ? column_of(operand, entry) == position : rowid_of?(operand, entry)
    end

    # sqlite3ExprSkipCollateAndLikely.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def without_wrapping(term : Expr) : Expr
      while term.is_a?(CollateExpr) || term.is_a?(PassThroughExpr)
        term = term.children.first
      end
      term
    end
  end
end
