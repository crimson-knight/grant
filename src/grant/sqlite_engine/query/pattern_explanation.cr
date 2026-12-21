module Grant::SQLiteEngine::Query
  class Compiler
    @sort_address : UInt32? = nil

    # The caller asks for the planner's decisions without opening any
    # cursors. OpenRead contributes one instruction for a covering search,
    # two when it must open the table as well.
    private def explain_access(entry : FromEntry, choice : AccessChoice, terms : Array(Expr)) : Nil
      rows = @explanation
      table = entry.table
      return unless rows && table
      return unless terms.any? { |term| pattern_term?(term) }
      detail = "SCAN #{entry.match_name}"
      cost = 216_u16
      address = @explain_start
      if source = choice.source.as?(IndexLookupSource)
        layout = table.list_of_indexes.find { |index| index.entry.root_page == source.root_page }
        return unless layout
        covering = covering?(entry, table, layout)
        address += 1 unless covering
        using = covering ? "COVERING INDEX" : "INDEX"
        via = "#{entry.match_name} USING #{using} #{layout.entry.object_name}"
        weight = RowWidth.index_scan_weight(table, layout).to_u16
        if pattern = source.pattern
          # isLikeOrGlob emits a dummy OP_Variable to retain the name
          # of a bound prefix whose wildcard consumes the entire tail.
          address += 1 if pattern.complete && pattern.named
          # In a single-key range loop the pass counter and two pairs
          # of load/seek instructions precede the row. Then come an
          # optional DeferredSeek and the residual LIKE on candidates.
          loop_start = address + 5_u32
          loop_start += 1 unless covering
          if !pattern.complete || pattern.no_case
            loop_start += 3 # Column, Function and IfNot
            loop_start += 1 if pattern.complete && !pattern.lower.ends_with?('@')
          end
          @sort_address = loop_start
          names = table.list_of_column_names
          fixed = choice.fixed.map { |position| "#{names[position]}=?" }
          column = names[layout.list_of_key_positions[fixed.size]]
          fixed << "#{column}>?" << "#{column}<?"
          detail = "SEARCH #{via} (#{fixed.join(" AND ")})"
          # whereRangeScanEst: two bounds reduce nOut by 60 LogEst
          # units, with a floor of 10 for a constrained equality prefix.
          size = layout.partial? ? 190_u16 : 200_u16
          count = choice.fixed.empty? ? size - 60_u16 : 10_u16
          seek = RowWidth.log_est(size.to_u64).to_u16 - 33_u16
          cost = add_estimates(seek, count + 1_u16 + weight)
          cost = add_estimates(cost, count + 16_u16) unless covering
        elsif choice.fixed.empty?
          detail = "SCAN #{via}"
          cost = 201_u16 + weight
        else
          return
        end
      elsif !choice.source.is_a?(TableScanSource)
        return
      end
      rows << [address.to_i64, 0_i64, cost.to_i64, detail] of Value
    end

    # The EQP row for an ORDER BY that the range cannot deliver.
    # Each result field is read once, including fields shared by the
    # sort key. The bounded sorter adds a sequence and a top-N check.
    private def explain_pattern_sort(entry : FromEntry, columns : Array(Expr), ordering : Array(OrderTerm),
                                     limited : Bool) : Nil
      rows = @explanation
      address = @sort_address
      return unless rows && address
      address += columns.size.to_u32
      ordering.each do |key|
        column = ordering_column(key.expression, entry)
        address += 1 unless column && columns.any? { |result| ordering_column(result, entry) == column }
      end
      # MakeRecord, SorterInsert, Next, DecrJumpZero and OpenPseudo.
      address += limited ? 10_u32 : 5_u32
      rows << [address.to_i64, 0_i64, 0_i64, "USE TEMP B-TREE FOR ORDER BY"] of Value
    end

    # sqlite3LogEstAdd, for rCostIdx and the additional rowid lookup.
    LOG_INCREMENTS = StaticArray[10_u8, 10_u8, 9_u8, 9_u8, 8_u8, 8_u8, 7_u8, 7_u8, 7_u8, 6_u8, 6_u8, 6_u8,
      5_u8, 5_u8, 5_u8, 4_u8, 4_u8, 4_u8, 4_u8, 3_u8, 3_u8, 3_u8, 3_u8, 3_u8, 3_u8, 2_u8, 2_u8, 2_u8, 2_u8, 2_u8, 2_u8, 2_u8]

    private def add_estimates(left : UInt16, right : UInt16) : UInt16
      left, right = right, left if right > left
      difference = left - right
      return left if difference > 49
      left + (LOG_INCREMENTS[difference]? || 1_u8)
    end
  end
end
