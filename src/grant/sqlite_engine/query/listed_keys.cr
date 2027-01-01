module Grant::SQLiteEngine::Query
  # The keys that IN lists and equalities name for the first columns of an index:
  # each combination of one value for each column, in the order of a scan of the
  # index. A combination is made when it is asked for.
  class ListedKeys
    @columns : Array(Array(Value))
    @places : Array(UInt32)
    @key = [] of Value
    @constant : Array(Bool)
    @read_for : Frame? = nil
    @read_run = 0

    # *list_of_values* holds the values of each key column, each with the
    # affinity to convert it with. A reverse scan meets the keys backward.
    def initialize(@list_of_values : Array(Array({Expr, ExpressionAffinity})), @order : IndexOrder, @is_reverse_scan : Bool)
      @columns = Array.new(@list_of_values.size) { [] of Value }
      @places = Array.new(@list_of_values.size, 0_u32)
      @constant = @list_of_values.map(&.all? { |(value, _)| ExpressionWalk.constant_term?(value) })
    end

    # Evaluates the values, those of a constant list once for each run. False
    # when one raises an error: the plain plan then runs alone, which raises it
    # when it reads a row, as it does without a search. An interrupt ends the
    # statement, also while a subquery in the list is read.
    # collar: none, only IndexListSource#keys? calls it; "searches for the values bound now" in index_list_spec.cr covers it
    protected def read(frame : Frame) : Bool
      again = frame.same_run?(@read_for, @read_run)
      @read_for = nil
      @list_of_values.each_with_index(0_u32) do |values, column|
        read_column(values, column, frame) unless again && @constant.unsafe_fetch(column)
      end
      @read_for = frame
      @read_run = frame.run_number
      true
    rescue error : SQLError
      raise error if error.result_code == SQLError::INTERRUPT
      false
    end

    # collar: none, only #read calls it; "merged: a repeated value and NULL" and "merged: values of other types" in index_list_spec.cr cover it
    private def read_column(values : Array({Expr, ExpressionAffinity}), column : UInt32, frame : Frame) : Nil
      found = @columns[column]
      found.clear
      values.each do |expression, affinity|
        converted = ValueSemantics.apply_record_affinity(Expr.value_of(expression, frame), affinity)
        # `=` and IN never match a NULL; IS does.
        found << converted unless converted.nil? && !expression.is_a?(IsKeyExpr)
      end
      return if found.size < 2
      found.sort! { |left, right| compare(left, right, column) }
      kept = 1_u32
      (1...found.size).each do |index|
        next if compare(found[index], found[kept - 1], column) == 0
        found[kept] = found[index]
        kept += 1
      end
      found.truncate(0, kept.to_i)
    end

    # The most keys that the values can give, known before they are read.
    getter most_keys : UInt32 { @list_of_values.product(1_u32, &.size.to_u32) }

    # The number of different keys.
    def size : UInt32
      @columns.product(1_u32, &.size.to_u32)
    end

    # The key that a search asks for first: at or after *place*, which may hold
    # fewer columns, or none. With *strict* a key that holds the values of *place*
    # is passed over too. Nil when there is none. The array is filled again by the
    # next call.
    def first_key(place : Array(Value), strict : Bool = false) : Array(Value)?
      at_or_after(place, strict)
    end

    # The key to ask for once the index has shown *entry*, the one it holds or the
    # next. Nil when there is none.
    #
    # A search ends because its key only ever grows: *entry* lies at or after the
    # last key given, the new key at or after *entry*, and the cursor leaps only
    # to a larger key, of which the list has a finite number. An index out of order
    # can show an entry before the last key and send the search in a circle, so
    # that raises `CorruptDatabase`.
    def key_after(entry : Array(Value)) : Array(Value)?
      raise CorruptDatabase.new("an index entry lies before the key that a search asked for") if before_last_key?(entry)
      at_or_after(entry)
    end

    # collar: none, only #key_after asks it; listed_keys_spec.cr covers it there
    private def before_last_key?(entry : Array(Value)) : Bool
      @key.each_with_index(0_u32) do |value, column|
        comparison = compare(entry[column]?, value, column)
        return comparison < 0 unless comparison == 0
      end
      false
    end

    # collar: none, only #first_key and #key_after call it; listed_keys_spec.cr covers it there
    private def at_or_after(entry : Array(Value), strict : Bool = false) : Array(Value)?
      return if @columns.any?(&.empty?)
      column = 0_u32
      while column < @columns.size && column < entry.size
        values = @columns.unsafe_fetch(column)
        place = first_place(values, entry.unsafe_fetch(column), column)
        return after_column(column) if place == values.size
        @places[column] = place
        column += 1
        return key_from(column) unless compare(values.unsafe_fetch(place), entry.unsafe_fetch(column - 1), column - 1) == 0
      end
      strict ? after_column(column) : key_from(column)
    end

    # The next combination by the columns before *column*.
    # collar: none, only #at_or_after calls it; the kinds "along" in index_list_spec.cr cover it
    private def after_column(column : UInt32) : Array(Value)?
      while column > 0
        column -= 1
        @places[column] += 1
        return key_from(column + 1) if @places[column] < @columns[column].size
      end
    end

    # The key at the current places, the columns from *column* on at their first.
    private def key_from(column : UInt32) : Array(Value)
      (column...@places.size).each { |later| @places[later] = 0_u32 }
      @key.clear
      @columns.each_with_index { |values, index| @key << values[@places[index]] }
      @key
    end

    # Yields each key in the order of the scan, in the array of `first_key`.
    protected def each(& : Array(Value) ->) : Nil
      Indexable.each_cartesian(@columns) do |key|
        ValueBuffer.refill(@key, key)
        yield @key
      end
    end

    # collar: none, only #at_or_after calls it; the kinds "along" in index_list_spec.cr cover it
    private def first_place(values : Array(Value), wanted : Value, column : UInt32) : UInt32
      (values.bsearch_index { |value, _| compare(value, wanted, column) >= 0 } || values.size).to_u32
    end

    # Compares two values of one key column in the order of the scan.
    # collar: none, only this class calls it; "along: in the order of the index" in index_list_spec.cr covers it
    private def compare(left : Value, right : Value, column : UInt32) : Int32
      comparison = ValueSemantics.compare(left, right, @order.collations[column]? || Collation::Binary)
      @order.descending[column]? == !@is_reverse_scan ? -comparison : comparison
    end
  end
end
