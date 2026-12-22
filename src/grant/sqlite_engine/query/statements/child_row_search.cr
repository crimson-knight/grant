module Grant::SQLiteEngine::Query
  # Finds the child rows of a foreign key whose parent has a given key.
  #
  # C codes this search as `WHERE parent_key1 = child1 AND ...` (fkScanChildren,
  # fkActionTrigger) and gives it to the planner. So a child row is reached
  # through its rowid, through the PRIMARY KEY of a WITHOUT ROWID table or
  # through an index, and by reading the whole table when none of them serves.
  #
  # Which rows are children is `ParentLookup#child_of?`'s decision, the look-up of
  # the parent seen from the other side (#413): the parent column's affinity is
  # applied to the child's value alone. The search only narrows the rows down, so
  # it seeks every stored value that can become the key under that affinity, and
  # reads the table when it cannot name them all.
  class ChildRowSearch
    # How the child rows are reached.
    enum Path : UInt8
      # Every row of the table is read.
      Scan
      # A term names the INTEGER PRIMARY KEY.
      Rowid
      # Terms fix the leading columns of a WITHOUT ROWID table's PRIMARY KEY.
      PrimaryKey
      # Terms fix the leading columns of an index.
      Index
    end

    # From this size on, two integers can be one REAL.
    REAL_IS_EXACT_BELOW = 9007199254740992_i64

    getter path : Path = Path::Scan
    # The index of `Path::Index`.
    getter index : IndexLayout? = nil
    # The key term that fixes each leading column of the path.
    getter list_of_seek_terms = [] of UInt16
    # The order of the b-tree the terms search.
    @order : IndexOrder? = nil

    @list_of_child_positions : Array(Int32)

    # *lookup* pairs the columns of *child* with the terms of the parent key.
    def initialize(@child : WriteTable, @lookup : ParentLookup)
      @list_of_child_positions = @lookup.list_of_child_positions
      choose_path
    end

    # The child rows whose parent has *key* (one value for each parent key
    # term, none of them NULL), in the order C changes them: by rowid, or by
    # the PRIMARY KEY of a WITHOUT ROWID table. sqlite3DeleteFrom and
    # sqlite3Update collect the rows by that key before the first change,
    # because a child table always needs foreign key work itself.
    def rows_matching(run : WriteRun, key : Array(Value)) : Array({Int64?, Array(Value)})
      found = [] of {Int64?, Array(Value)}
      each_row_reached(run, key) do |rowid, row|
        found << {rowid, row} if @lookup.child_of?(row, key)
      end
      sort(found) if found.size > 1 && !@path.scan?
      found
    end

    # Every row the path reads for *key*, whether it matches or not.
    def each_row_reached(run : WriteRun, key : Array(Value), & : Int64?, Array(Value) ->) : Nil
      probes = probes_for(key)
      unless probes
        run.cursor_rows(@child) { |rowid, row| yield rowid, row }
        return
      end
      case @path
      in .scan?
      in .rowid?
        rowids = probes.compact_map { |probe| ChildRowSearch.rowid_of(probe[0]) }
        rowids.uniq.each do |rowid|
          next unless row = row_of(run, rowid)
          yield rowid, row
        end
      in .primary_key?
        each_entry(@child.table_info.root_page, probes) do |record|
          row = @child.table_info.row_from(nil, record)
          run.fill_virtual_columns(@child, row, nil)
          yield nil, row
        end
      in .index?
        index = @index || return
        each_entry(index.entry.root_page, probes) do |entry|
          rowid = @child.without_rowid? ? nil : entry.last.as?(Int64)
          row = rowid ? row_of(run, rowid) : row_of(run, index, entry)
          next unless row
          yield rowid, row
        end
      end
    end

    # What to seek for *key*: one list of values for the path's leading columns
    # for each combination that can match, or nil to read the whole table. A
    # term whose values cannot be named ends the list before it.
    private def probes_for(key : Array(Value)) : Array(Array(Value))?
      probes = [[] of Value]
      @list_of_seek_terms.each do |term|
        values = stored_values(key[term], term)
        break unless values
        probes = probes.flat_map { |probe| values.map { |value| probe + [value] } }
      end
      probes unless probes[0].empty?
    end

    private def stored_values(value : Value, term : UInt16) : Array(Value)?
      ChildRowSearch.stored_values(value, @lookup.parent_affinity(term), @child.table_info.list_of_affinities[@list_of_child_positions[term]])
    end

    # The values a column of *child_affinity* can hold that are equal to the
    # parent key value *value* once *parent_affinity* is applied to them, or nil
    # when they cannot be listed. It can list more, and `child_of?` decides.
    def self.stored_values(value : Value, parent_affinity : ExpressionAffinity, child_affinity : ExpressionAffinity) : Array(Value)?
      if parent_affinity.numeric?
        # Text such as '5', ' 5' and '5.0' all become 5.
        return unless child_affinity.numeric?
        return if parent_affinity.real? && !real_is_exact?(value)
      elsif parent_affinity.text? && !child_affinity.text? && value.is_a?(String)
        # A number becomes its text. Only an integer is known by it: a real is
        # written with 15 digits, so several have one text.
        number = ValueSemantics.apply_affinity(value, ExpressionAffinity::Numeric)
        return [value, number] of Value if number.is_a?(Int64) && number.to_s == value
        return if number.is_a?(Int64) || number.is_a?(Float64) || value.in?("Inf", "-Inf")
      end
      [value] of Value
    end

    private def self.real_is_exact?(value : Value) : Bool
      return true unless value.is_a?(Int64) || value.is_a?(Float64)
      -REAL_IS_EXACT_BELOW < value < REAL_IS_EXACT_BELOW
    end

    # The rowid that is equal to *value*, or nil when no integer is.
    def self.rowid_of(value : Value) : Int64?
      whole = ValueSemantics.apply_affinity(value, ExpressionAffinity::Integer) unless value.is_a?(String)
      whole.as?(Int64)
    end

    # The entries of the b-tree at *root_page* whose leading columns hold the
    # values of one of *probes*.
    private def each_entry(root_page : UInt32, probes : Array(Array(Value)), & : Array(Value) ->) : Nil
      order = @order || return
      cursor = IndexCursor.new(@child.database, root_page, order)
      probes.each do |probe|
        moved = cursor.seek(probe)
        while moved
          entry = cursor.record
          break unless order.compare(entry, probe) == 0
          yield entry
          moved = cursor.advance
        end
      end
    end

    private def row_of(run : WriteRun, rowid : Int64) : Array(Value)?
      readable(run, @child.database.row_at(@child.layout, rowid), rowid)
    end

    # The row of a WITHOUT ROWID table an index entry stands for: the entry holds
    # the PRIMARY KEY columns.
    private def row_of(run : WriteRun, index : IndexLayout, entry : Array(Value)) : Array(Value)?
      values = Array(Value).new(@child.list_of_columns.size, nil)
      index.list_of_key_positions.each_with_index do |position, offset|
        values[position] = entry[offset] unless position == IndexLayout::EXPRESSION
      end
      index.list_of_tail_positions.each_with_index do |position, offset|
        values[position] = entry[index.key_count + offset]
      end
      readable(run, @child.database.row_with_key_of(@child.layout, values), nil)
    end

    # *row* as `WriteRun#cursor_rows` yields it: with its virtual columns, and
    # the whole numbers of REAL columns, which are stored as integers, as reals.
    private def readable(run : WriteRun, row : Array(Value)?, rowid : Int64?) : Array(Value)?
      return unless row
      @child.table_info.list_of_affinities.each_with_index do |affinity, position|
        value = row[position]
        row[position] = value.to_f64 if value.is_a?(Int64) && affinity.real?
      end
      run.fill_virtual_columns(@child, row, rowid)
      row
    end

    # Puts rows found in another order into the order of the table.
    private def sort(found : Array({Int64?, Array(Value)})) : Nil
      unless @child.without_rowid?
        found.sort_by! { |(rowid, _)| rowid || 0_i64 }
        return
      end
      positions = @child.layout.list_of_primary_key_positions
      order = @child.table_info.primary_key_order
      found.sort! { |left, right| order.compare(values_at(left[1], positions), values_at(right[1], positions)) }
    end

    private def values_at(row : Array(Value), positions : Array(Int32)) : Array(Value)
      Array(Value).new(positions.size) { |offset| row[positions[offset]] }
    end

    # Takes the rowid when a term names it, and otherwise the b-tree whose
    # leading columns the most terms fix: a UNIQUE key they fix whole first,
    # then the narrower index, then the newer one, as the planner of a query
    # does (`Compiler#choose_index`).
    private def choose_path : Nil
      table_info = @child.table_info
      if (alias_position = table_info.rowid_alias) && (offset = @list_of_child_positions.index(alias_position))
        @path = Path::Rowid
        @list_of_seek_terms = [offset.to_u16]
        return
      end
      best_score = 0
      best_weight = 0
      if @child.without_rowid?
        order = table_info.primary_key_order
        positions = @child.layout.list_of_primary_key_positions
        terms = seek_terms(positions, order.collations)
        unless terms.empty?
          take(Path::PrimaryKey, terms, order)
          best_score = score(terms, positions.size, true)
        end
      end
      # Newest first: the first of equal indexes stays.
      table_info.list_of_indexes.reverse_each do |layout|
        next if layout.partial? && !implies_where_of?(layout)
        key_columns = layout.comparator.list_of_key_columns
        terms = seek_terms(layout.list_of_key_positions, key_columns.map(&.collation))
        next if terms.empty?
        score = score(terms, layout.key_count, layout.unique?)
        weight = RowWidth.index_scan_weight(table_info, layout)
        next unless score > best_score || (score == best_score && weight < best_weight)
        take(Path::Index, terms, IndexOrder.new(key_columns.map(&.collation), key_columns.map(&.descending)), layout)
        best_score = score
        best_weight = weight
      end
    end

    private def take(path : Path, terms : Array(UInt16), order : IndexOrder, index : IndexLayout? = nil) : Nil
      @path = path
      @list_of_seek_terms = terms
      @order = order
      @index = index
    end

    private def score(terms : Array(UInt16), key_count : Int32, unique : Bool) : Int32
      terms.size * 2 + (unique && terms.size == key_count ? 1 : 0)
    end

    # The terms that fix the leading columns of a key, up to the first
    # column no term fixes.
    private def seek_terms(list_of_positions : Array(Int32), list_of_key_collations : Array(Collation)) : Array(UInt16)
      terms = [] of UInt16
      list_of_positions.each_with_index do |position, key_index|
        term = seek_term(position, list_of_key_collations[key_index])
        break unless term
        terms << term
      end
      terms
    end

    # The first term on the child column at *position* that a key column
    # with *collation* can serve: the parent key compares with that collation,
    # and the values to seek can be listed.
    private def seek_term(position : Int32, collation : Collation) : UInt16?
      return if position == IndexLayout::EXPRESSION
      column_affinity = @child.table_info.list_of_affinities[position]
      @list_of_child_positions.each_with_index do |child_position, offset|
        term = offset.to_u16
        next unless child_position == position && @lookup.list_of_collations[offset] == collation
        return term if ChildRowSearch.serves?(@lookup.parent_affinity(term), column_affinity)
      end
      nil
    end

    # Whether an index on a column of *child_affinity* can find the children of
    # a key of *parent_affinity*. Under a numeric key, a column that keeps text
    # as it is can hold any spelling of the number; C reads the table too.
    def self.serves?(parent_affinity : ExpressionAffinity, child_affinity : ExpressionAffinity) : Bool
      !parent_affinity.numeric? || child_affinity.numeric?
    end

    # whereUsablePartialIndex: the key's terms are equalities, so they imply
    # a WHERE made of `column IS NOT NULL` tests on the key's own columns.
    private def implies_where_of?(layout : IndexLayout) : Bool
      where = PartialIndexUse.where_of(layout)
      where ? implies?(where) : false
    end

    private def implies?(where : SQL::Expression) : Bool
      if where.is_a?(SQL::BinaryOperation) && where.operator.and?
        return implies?(where.left) && implies?(where.right)
      end
      column = PartialIndexUse.not_null_operand(where)
      return false unless column.is_a?(SQL::ColumnReference)
      position = @child.table_info.column_index(column.column.value)
      !position.nil? && @list_of_child_positions.includes?(position)
    end
  end
end
