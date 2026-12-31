module Grant::SQLiteEngine::Query
  class Compiler
    # The most keys that the lists of one index may name together.
    INDEX_LIST_KEYS = 4_096_u32

    # An index with the values that lists and equalities name for its first key
    # columns. *has_whole_keys*: each combination of them is one row at most.
    private record IndexListChoice, layout : IndexLayout, list_of_values : Array(Array({Expr, ExpressionAffinity})),
      key_count : UInt32, has_whole_keys : Bool do
      def names_every_column? : Bool
        list_of_values.size == layout.key_count
      end

      # How well it narrows the rows, to be compared: whole keys that are few,
      # then the number of columns.
      # collar: none, only #choose_index_list compares it; "merged: a list alone" and "gathered: whole keys beside an equality" in index_list_spec.cr cover the choice
      def rank : {UInt8, Int32}
        {names_few_rows? ? 1_u8 : 0_u8, list_of_values.size}
      end

      # collar: none, only #rank and the planner ask it; "16 keys are read side by side" and "17 keys are gathered" in index_list_spec.cr cover its limit
      def names_few_rows? : Bool
        has_whole_keys && key_count <= ListPace::FEW_KEYS
      end
    end

    # The source of *choice*, or a search for the values of the IN lists among
    # *terms* in its place (see `IndexListSource`). The planner chooses without a
    # look at the lists, so the order of the rows is what it is without a search.
    # *condition* is the filter that a table scan applies by itself.
    private def with_index_list(choice : AccessChoice, step : JoinStep, terms : Array(Expr), available : Set(Int32),
                                context : QueryContext, condition : Expr? = nil) : RowSource
      source = choice.source
      entry = step.entry
      table = entry.table
      return source unless terms.any?(InListExpr) && source.is_a?(RestartableSource)
      return source if table.nil? || table.without_rowid? || entry.not_indexed? || single_row?(choice, table)
      lookup = source.as?(IndexLookupSource)
      plain_root = lookup.try(&.root_page)
      found = choose_index_list(entry, table, terms, available, context, plain_root)
      return source unless found
      layout = found.layout
      key_columns = layout.comparator.list_of_key_columns
      order = IndexOrder.new(key_columns.map(&.collation), key_columns.map(&.descending))
      target = IndexListSource::Target.new(table.database, table, entry.slot, entry.column_use, order, layout.entry.root_page,
        covering?(entry, table, layout) ? layout.list_of_key_positions : nil)
      keys = ListedKeys.new(found.list_of_values, order, source.is_reverse_scan?)
      return AlongIndexSource.new(target, keys, lookup) if lookup && plain_root == layout.entry.root_page

      # Matches that an equality has narrowed already stay the smaller part.
      narrows = choice.fixed.all? { |column| layout.list_of_key_positions.first(found.list_of_values.size).includes?(column) }
      if choice.order.none?(&.column) && narrows && found.names_every_column? && found.key_count <= ListPace::FEW_KEYS
        return MergedListSource.new(target, keys, condition, source, lookup.nil?)
      end
      row_order = row_order_of(table, plain_root) || return source
      GatheredListSource.new(target, keys, condition, source, row_order, found.names_few_rows?)
    end

    # Whether equalities name one whole key of a unique index already.
    private def single_row?(choice : AccessChoice, table : TableInfo) : Bool
      return false unless lookup = choice.source.as?(IndexLookupSource)
      layout = table.list_of_indexes.find { |candidate| candidate.entry.root_page == lookup.root_page }
      !layout.nil? && layout.unique? && choice.fixed.size == layout.key_count
    end

    # The order of the index at *plain_root*, or rowid order when that is nil. Nil
    # when the order needs a VIRTUAL column, whose value no row holds.
    private def row_order_of(table : TableInfo, plain_root : UInt32?) : GatheredListSource::RowOrder?
      layout = table.list_of_indexes.find { |candidate| candidate.entry.root_page == plain_root }
      return GatheredListSource::RowOrder.new([] of Int32, IndexOrder.new([] of Collation, [] of Bool)) unless plain_root && layout
      columns = layout.list_of_key_positions
      return if columns.any? { |column| table.virtual_column?(column) }
      key_columns = layout.comparator.list_of_key_columns
      GatheredListSource::RowOrder.new(columns, IndexOrder.new(key_columns.map(&.collation), key_columns.map(&.descending)))
    end

    # The index to search for the values of lists, like C's WO_IN: the one that
    # names a few whole keys, then the one with the most key columns that a list or
    # an equality fixes. On a tie the index at *plain_root*, which the statement
    # reads anyway, then the one without further columns, then the newest. Nil when
    # no list names a key column.
    private def choose_index_list(entry : FromEntry, table : TableInfo, terms : Array(Expr), available : Set(Int32),
                                  context : QueryContext, plain_root : UInt32?) : IndexListChoice?
      list_of_choices = [] of IndexListChoice
      table.list_of_indexes.reverse_each do |layout|
        next if layout.has_expressions?
        next if layout.partial? && !PartialIndexUse.usable?(layout, entry, terms)
        if hint = entry.indexed_by
          next unless layout.entry.object_name.compare(hint, case_insensitive: true) == 0
        end
        found = index_list_values(entry, table, layout, terms, available, context)
        list_of_choices << found if found
      end
      list_of_choices.max_by? do |choice|
        {choice.rank, choice.layout.entry.root_page == plain_root ? 1 : 0, choice.names_every_column? ? 1 : 0}
      end
    end

    # The values for the first key columns of *layout*, one list for each column
    # that an equality or an IN list fixes; nil without an IN list.
    private def index_list_values(entry : FromEntry, table : TableInfo, layout : IndexLayout, terms : Array(Expr),
                                  available : Set(Int32), context : QueryContext) : IndexListChoice?
      list_of_values = [] of Array({Expr, ExpressionAffinity})
      keys = 1_u32
      has_list = false
      finds_null = false
      layout.list_of_key_positions.each_with_index do |position, key_index|
        key = layout.comparator.list_of_key_columns[key_index]
        if found = find_index_term(terms, entry, position, key, table, available, context, equality: true)
          break unless repeatable?(found[0])
          finds_null ||= found[0].is_a?(IsKeyExpr)
          list_of_values << [{found[0], found[1]}]
          next
        end
        values = find_index_list(terms, entry, position, key, table, available, context) || break
        break if values.size > INDEX_LIST_KEYS // keys
        keys *= values.size.to_u32
        has_list = true
        list_of_values << values
      end
      return unless has_list
      # A unique index can hold many rows with a NULL.
      has_whole_keys = layout.unique? && !finds_null && list_of_values.size == layout.key_count
      IndexListChoice.new(layout, list_of_values, keys, has_whole_keys)
    end

    # The values of an IN list on the key column at table column *position*, usable
    # with the index as an equality would be.
    private def find_index_list(terms : Array(Expr), entry : FromEntry, position : Int32, key : KeyColumn, table : TableInfo,
                                available : Set(Int32), context : QueryContext) : Array({Expr, ExpressionAffinity})?
      column_affinity = table.list_of_affinities[position]
      terms.each do |term|
        next unless term.is_a?(InListExpr) && !term.negated? && !term.list.empty?
        next unless column_of(term.operand, entry) == position && term.collation == key.collation
        next unless term.list.all? { |value| available?(value, entry.slot, available, context) && repeatable?(value) }
        # IN converts its values as the column does, so the index always fits.
        conversion = column_affinity < ExpressionAffinity::Text ? ExpressionAffinity::None : column_affinity
        return term.list.map { |value| {value, conversion} }
      end
      nil
    end

    # Whether *expression* gives the same value to the search and to the filter
    # that checks each row after it.
    private def repeatable?(expression : Expr) : Bool
      return expression.list_of_outer_slots.empty? if expression.is_a?(SubqueryExpr)
      return false if expression.is_a?(UserFunctionExpr)
      return false if expression.is_a?(FunctionExpr) && ExpressionWalk::NONDETERMINISTIC.includes?(expression.function_name)
      expression.each_child { |child| return false unless repeatable?(child) }
      true
    end
  end
end
