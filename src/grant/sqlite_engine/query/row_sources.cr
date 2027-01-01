module Grant::SQLiteEngine::Query
  # Where a SELECT's rows come from: the FROM clause compiled to a tree of
  # sources pulled one row at a time. A source that moves puts its row in
  # its frame slot (`Frame#list_of_rows`) and its rowid beside it.
  abstract class RowSource
    # Starts (or restarts) the source for the current outer row.
    abstract def open(frame : Frame) : Nil

    # Moves to the next row; false when there are no more.
    abstract def advance(frame : Frame) : Bool
  end

  # One row with no columns: a SELECT without FROM.
  class SingleRowSource < RowSource
    @done = false

    def open(frame : Frame) : Nil
      @done = false
    end

    def advance(frame : Frame) : Bool
      return false if @done
      @done = true
    end
  end

  # A source that reads a table's b-trees through cursors, which a write by
  # another statement can move while the query waits between two rows.
  abstract class TableSource < RowSource
    # :nodoc:
    # The planner sets the direction before the first open. Only the
    # driving cursor follows it. A lookup by exact rowid always seeks forward.
    property? is_reverse_scan : Bool = false

    # The cursor on the table's rows and the one on an index (or on a
    # WITHOUT ROWID table), once made.
    protected abstract def rows_cursor : TableCursor?
    protected abstract def entries_cursor : IndexCursor?

    # Reads the current row again from the restored cursors.
    abstract def restore_row(frame : Frame) : Nil

    # Each cursor remembers its entry's key.
    def save_position : Nil
      rows_cursor.try &.save_position
      entries_cursor.try &.save_position
    end

    def forget_position : Nil
      rows_cursor.try &.forget_position
      entries_cursor.try &.forget_position
    end

    def abort_position : Nil
      rows_cursor.try &.abort_position
      entries_cursor.try &.abort_position
    end

    # Puts *row* in *slot* as the row a restored cursor is on. A nil *row*
    # is one the write deleted: its columns read NULL (VdbeCursor.nullRow).
    # A slot without a table's row (a LEFT JOIN's NULL row) stays so.
    # collar: none, only the subclasses' #restore_row calls it; paused_read_spec.cr covers it there
    protected def put_restored_row(frame : Frame, slot : Int32, rowid : Int64?, row : Array(Value)?) : Nil
      current = frame.list_of_rows[slot]
      return if current.same?(JoinSource::NULL_ROW) || current.same?(Frame::NO_ROW_YET)
      frame.list_of_rows[slot] = row || JoinSource::NULL_ROW
      frame.list_of_rowids[slot] = row ? rowid : nil
      frame.list_of_pending[slot] = nil
    end

    # Whether an index entry with the columns at *positions* holds all of *use*.
    # collar: none, only the subclasses call it before they read a row from an entry; index_list_spec.cr covers it there
    protected def entry_holds_all?(table : TableInfo, use : ColumnUse, positions : Array(Int32)) : Bool
      alias_index = table.rowid_alias
      !use.all? && (0...table.list_of_column_names.size).all? do |column|
        !use.includes?(column) || column == alias_index || positions.includes?(column)
      end
    end

    # `put_restored_row` for a rowid table read through *cursor*.
    # collar: none, only the subclasses' #restore_row calls it; paused_read_spec.cr covers it there
    protected def restore_table_row(frame : Frame, slot : Int32, cursor : TableCursor, table : TableInfo, use : ColumnUse,
                                    buffer : Array(Value)) : Nil
      return unless cursor.saved?
      if cursor.restore_position
        put_restored_row(frame, slot, cursor.row(table, use, buffer), buffer)
      else
        put_restored_row(frame, slot, nil, nil)
      end
    end
  end

  # A source that can stop between two rows and start again from a given one, so
  # that a list search takes its place for a while (`IndexListSource`).
  abstract class RestartableSource < TableSource
    # The rows it still reads before it pauses; the largest number: no pause.
    @rows_until_pause = UInt32::MAX
    # Whether the last `advance` ended in a pause, not at the end of the rows.
    getter? paused = false

    # Reads *rows* more rows, then `advance` answers false and `paused?` is true.
    protected def pause_after(rows : UInt32) : Nil
      @paused = false
      @rows_until_pause = rows
    end

    # A write can take the row that its cursor is on. The next row it reads shows
    # its place again, so it pauses after that one at the earliest.
    def save_position : Nil
      super
      @rows_until_pause = 1 if @rows_until_pause == 0
    end

    @[AlwaysInline]
    # collar: none, only the subclasses' #advance calls it; "keeps the limit that 17 keys are gathered" in index_list_spec.cr covers it
    protected def pause_now? : Bool
      return false if @rows_until_pause == UInt32::MAX
      return @paused = true if @rows_until_pause == 0
      @rows_until_pause -= 1
      false
    end

    # Where the row it read last lies in its order: the key columns of the index
    # that gives the order, then the rowid.
    abstract def last_place : Array(Value)

    # The place of the row at *rowid*, for a source that gives rowid order.
    # collar: none, only MergedListSource asks it; "a write after each of 250 rows" in index_list_spec.cr covers it
    protected def place_of(rowid : Int64) : Array(Value)
      [rowid] of Value
    end

    # Starts again with the first row after *place* (see `last_place`).
    protected abstract def resume_after(place : Array(Value)) : Nil

    # Starts again with the first row at or after *rowid*, in rowid order.
    # collar: none, the sources that MergedListSource starts again replace it, so no statement comes here
    protected def resume_at(rowid : Int64) : Nil
      raise UnsupportedSQL.new("a start by rowid in the order of an index")
    end

    # The rowid after *rowid* in the direction of the scan; nil past the last one.
    # collar: none, only the sources call it; "goes on after a write between two rows" in index_list_spec.cr covers it
    protected def rowid_beside(rowid : Int64) : Int64?
      return if rowid == (is_reverse_scan? ? Int64::MIN : Int64::MAX)
      is_reverse_scan? ? rowid - 1 : rowid + 1
    end

    # Whether it reads the whole table each time that it is opened.
    def reads_whole_table? : Bool
      false
    end

    # The lowest and the highest rowid that it reads.
    def rowid_bounds : {Int64, Int64}
      {Int64::MIN, Int64::MAX}
    end
  end

  # Every row of a table, in rowid (or primary key) order.
  class TableScanSource < RestartableSource
    @table_cursor : TableCursor? = nil
    @key_cursor : IndexCursor? = nil
    @started = false

    # The row array this source fills for each row it moves to.
    @buffer = [] of Value

    def initialize(@database : Database, @table : TableInfo, @slot : Int32, @use : ColumnUse = ColumnUse.new.tap(&.mark_all))
    end

    def open(frame : Frame) : Nil
      @table.check_readable
      unless @table_cursor || @key_cursor
        if @table.without_rowid?
          @key_cursor = IndexCursor.new(@database, @table.root_page, @table.primary_key_order)
        else
          @table_cursor = TableCursor.new(@database, @table.root_page, @is_reverse_scan)
        end
        frame.add_table_source(self)
      end
      @started = false
      @first_rowid = nil
      @exhausted = false
      pause_after(UInt32::MAX)
    end

    def reads_whole_table? : Bool
      true
    end

    # The rowid to start from; nil: the first row.
    @first_rowid : Int64? = nil
    @exhausted = false

    # collar: none, only the sources of a list ask it; "17 keys are gathered" in index_list_spec.cr covers it
    def last_place : Array(Value)
      cursor = @table_cursor
      cursor ? [cursor.rowid] of Value : [] of Value
    end

    # collar: none, only GatheredListSource calls it; "goes on after a write between two rows" in index_list_spec.cr covers it
    protected def resume_after(place : Array(Value)) : Nil
      rowid = place.last?
      following = rowid.is_a?(Int64) ? rowid_beside(rowid) : nil
      return resume_at(following) if following
      @exhausted = true
    end

    protected def resume_at(rowid : Int64) : Nil
      @first_rowid = rowid
      @started = false
    end

    private def move(cursor : TableCursor) : Bool
      return false if @exhausted
      return cursor.advance if @started
      @started = true
      first_rowid = @first_rowid
      first_rowid ? cursor.seek(first_rowid) : cursor.first
    end

    protected def rows_cursor : TableCursor?
      @table_cursor
    end

    protected def entries_cursor : IndexCursor?
      @key_cursor
    end

    def restore_row(frame : Frame) : Nil
      if cursor = @table_cursor
        restore_table_row(frame, @slot, cursor, @table, @use, @buffer)
      elsif (cursor = @key_cursor) && cursor.saved?
        put_restored_row(frame, @slot, nil, cursor.restore_position ? @table.row_from(nil, cursor.record) : nil)
      end
    end

    # WHERE terms on this table's rows, tested as each row is read: each
    # term's columns are decoded just before it is tested, so a row a term
    # rejects never has its other columns decoded (OP_Column reads a
    # column when it is needed). Each term comes with the columns it
    # reads, nil when it reads the whole row.
    @list_of_terms = [] of {Expr, Set(Int32)?}
    @list_of_term_positions = [] of Array(Int32)
    @rest_positions = [] of Int32
    # Per term, the test that decides it from the stored record when the
    # stored value allows (`ScanTest`), so a row a term rejects is often
    # rejected before any of its values is decoded.
    @list_of_tests = [] of ScanTest?
    # Terms of the current row a test passed without decoding their
    # columns; those columns are decoded before a later term or the query
    # reads them.
    @list_of_undecoded = [] of Int32
    @pending_rowid = 0_i64
    @masks_ready = false
    @header = RecordHeader.new

    def filter_by(list_of_terms : Array({Expr, Set(Int32)?})) : Nil
      @list_of_terms = list_of_terms
      @masks_ready = false
    end

    def filtering? : Bool
      !@list_of_terms.empty?
    end

    # Splits the stored columns the query reads among the terms, each
    # term taking the columns no earlier term decoded.
    private def prepare_masks : Nil
      wanted = @use.stored_mask(@table)
      decoded = Array(Bool).new(wanted.size, false)
      @list_of_term_positions = @list_of_terms.map do |(_, columns)|
        needed = @table.stored_mask_for(columns)
        positions = (0...wanted.size).select { |position| needed[position] && !decoded[position] }
        positions.each { |position| decoded[position] = true }
        positions
      end
      @rest_positions = (0...wanted.size).select { |position| wanted[position] && !decoded[position] }
      encoding = @database.text_encoding
      @list_of_tests = @list_of_terms.map { |(term, _)| ScanTest.for(term, @slot, @table, encoding) }
      @masks_ready = true
    end

    def advance(frame : Frame) : Bool
      if cursor = @table_cursor
        return advance_filtered(frame, cursor) unless @list_of_terms.empty?
        return false if pause_now?
        frame.session.tick
        return false unless move(cursor)
        frame.list_of_rowids[@slot] = cursor.row(@table, @use, @buffer)
        frame.list_of_rows[@slot] = @buffer
        return true
      end
      frame.session.tick
      cursor = @key_cursor
      return false unless cursor
      moved = @started ? cursor.advance : cursor.first
      @started = true
      return false unless moved
      frame.list_of_rows[@slot] = @table.row_from(nil, cursor.record)
      frame.list_of_rowids[@slot] = nil
      true
    end

    private def advance_filtered(frame : Frame, cursor : TableCursor) : Bool
      prepare_masks unless @masks_ready
      encoding = @database.text_encoding
      undecoded = @list_of_undecoded
      frame.list_of_pending[@slot] = nil if frame.list_of_pending.unsafe_fetch(@slot)
      loop do
        return false if pause_now?
        frame.session.tick
        return false unless move(cursor)
        rowid = cursor.header(@header)
        # Every column a term or the query reads is written before it is
        # read, so the buffer needs clearing only when its size is wrong.
        @table.clear_row(@buffer) unless @buffer.size == @table.list_of_column_names.size
        frame.list_of_rowids[@slot] = rowid
        frame.list_of_rows[@slot] = @buffer
        undecoded.clear unless undecoded.empty?
        if passes_terms?(frame, rowid, encoding, undecoded)
          # The columns of terms a test decided are decoded only when
          # something reads the row (`complete_row`); a column only such a
          # term reads is never decoded, as with C's OP_Column.
          unless undecoded.empty?
            frame.list_of_pending[@slot] = self
            @pending_rowid = rowid
          end
          @table.fill_columns(@header, rowid, @rest_positions, encoding, @buffer)
          return true
        end
      end
    end

    # True when *column* is one a test passed without decoding on the
    # current row (a term that reads the whole row lacks every column).
    def lacks?(column : Int32) : Bool
      @list_of_undecoded.any? do |index|
        columns = @list_of_terms.unsafe_fetch(index)[1]
        columns.nil? || columns.includes?(column)
      end
    end

    # Decodes the columns of the current row that tests passed without
    # decoding (see `Frame#complete_row`).
    def complete_row(frame : Frame) : Nil
      frame.list_of_pending[@slot] = nil
      encoding = @database.text_encoding
      @list_of_undecoded.each { |index| fill_term_columns(index, @pending_rowid, encoding) }
      @list_of_undecoded.clear
    end

    # Tests the current row against every term in order, as C codes them.
    private def passes_terms?(frame : Frame, rowid : Int64, encoding : TextEncoding, undecoded : Array(Int32)) : Bool
      @list_of_terms.each_with_index do |(term, _), index|
        if test = @list_of_tests.unsafe_fetch(index)
          verdict = test.verdict(@header, frame)
          return false if verdict == false
          if verdict
            undecoded << index
            next
          end
        end
        unless undecoded.empty?
          undecoded.each { |earlier| fill_term_columns(earlier, rowid, encoding) }
          undecoded.clear
        end
        fill_term_columns(index, rowid, encoding)
        return false unless term.holds?(frame)
      end
      true
    end

    private def fill_term_columns(index : Int32, rowid : Int64, encoding : TextEncoding) : Nil
      @table.fill_columns(@header, rowid, @list_of_term_positions.unsafe_fetch(index), encoding, @buffer)
    end
  end

  # The rows of a rowid table whose rowid equals one of some values: `rowid
  # = x`, `rowid IN (...)` (OP_SeekRowid: a value that is not an integer
  # after NUMERIC affinity matches nothing).
  class RowidLookupSource < TableSource
    @keys = [] of Int64
    @position = 0
    @cursor : TableCursor? = nil
    @buffer = [] of Value

    def initialize(@database : Database, @table : TableInfo, @slot : Int32, @key_expressions : Array(Expr),
                   @use : ColumnUse = ColumnUse.new.tap(&.mark_all))
    end

    def open(frame : Frame) : Nil
      @table.check_readable
      if @key_expressions.size == 1
        # One key (rowid = ?): the list is refilled, nothing allocated.
        @keys.clear
        key = ValueSemantics.apply_affinity(@key_expressions[0].evaluate(frame), ExpressionAffinity::Numeric)
        @keys << key if key.is_a?(Int64)
        @position = 0
        open_cursor(frame)
        return
      end
      keys = Set(Int64).new
      @key_expressions.each do |expression|
        key = ValueSemantics.apply_affinity(expression.evaluate(frame), ExpressionAffinity::Numeric)
        keys << key if key.is_a?(Int64)
      end
      @keys = keys.to_a.sort!
      @keys.reverse! if @is_reverse_scan
      @position = 0
      open_cursor(frame)
    end

    private def open_cursor(frame : Frame) : Nil
      return if @cursor
      @cursor = TableCursor.new(@database, @table.root_page)
      frame.add_table_source(self)
    end

    protected def rows_cursor : TableCursor?
      @cursor
    end

    protected def entries_cursor : IndexCursor?
    end

    def restore_row(frame : Frame) : Nil
      @cursor.try { |cursor| restore_table_row(frame, @slot, cursor, @table, @use, @buffer) }
    end

    def advance(frame : Frame) : Bool
      cursor = @cursor
      return false unless cursor
      while @position < @keys.size
        key = @keys[@position]
        @position += 1
        next unless cursor.seek(key) && cursor.rowid == key
        cursor.row(@table, @use, @buffer)
        frame.list_of_rows[@slot] = @buffer
        frame.list_of_rowids[@slot] = key
        return true
      end
      false
    end
  end

  # The rows of a rowid table within rowid bounds. The bounds only narrow
  # the scan; the WHERE clause is still checked on every row.
  class RowidRangeSource < RestartableSource
    @cursor : TableCursor? = nil
    @started = false
    @high : Int64? = nil
    @empty = false
    @buffer = [] of Value

    def initialize(@database : Database, @table : TableInfo, @slot : Int32, @low : Expr?, @high_expression : Expr?,
                   @use : ColumnUse = ColumnUse.new.tap(&.mark_all))
    end

    def open(frame : Frame) : Nil
      @table.check_readable
      unless @cursor
        @cursor = TableCursor.new(@database, @table.root_page, @is_reverse_scan)
        frame.add_table_source(self)
      end
      @started = false
      @empty = false
      set_lower_bound(frame)
      set_upper_bound(frame)
      pause_after(UInt32::MAX)
    end

    # collar: none, only the sources of a list ask it; "ends once, also when it is asked for another row" in index_list_spec.cr covers it
    def last_place : Array(Value)
      cursor = @cursor
      cursor ? [cursor.rowid] of Value : [] of Value
    end

    # collar: none, only GatheredListSource calls it; "goes on after a write between two rows" in index_list_spec.cr covers it
    protected def resume_after(place : Array(Value)) : Nil
      rowid = place.last?
      following = rowid.is_a?(Int64) ? rowid_beside(rowid) : nil
      return resume_at(following) if following
      @empty = true
    end

    # collar: none, only MergedListSource and #resume_after call it; "merged: a batch" in index_list_spec.cr covers it
    protected def resume_at(rowid : Int64) : Nil
      is_reverse_scan? ? (@high = rowid) : (@start = rowid)
      @started = false
    end

    # collar: none, only MergedListSource asks it; "merged: beside a range of ids" in index_list_spec.cr covers it
    def rowid_bounds : {Int64, Int64}
      # No rowid lies between these two.
      return {Int64::MAX, Int64::MIN} if @empty
      {@start, @high || Int64::MAX}
    end

    private def set_lower_bound(frame : Frame) : Nil
      @start = Int64::MIN
      if low = @low
        value = ValueSemantics.apply_affinity(low.evaluate(frame), ExpressionAffinity::Numeric)
        case value
        when Nil     then @empty = true
        when Int64   then @start = value
        when Float64 then @start = value <= -9.2233720368547758e18 ? Int64::MIN : (value >= 9.2233720368547758e18 ? Int64::MAX : value.floor.to_i64)
        end
      end
    end

    private def set_upper_bound(frame : Frame) : Nil
      @high = nil
      if high = @high_expression
        value = ValueSemantics.apply_affinity(high.evaluate(frame), ExpressionAffinity::Numeric)
        case value
        when Nil     then @empty = true
        when Int64   then @high = value
        when Float64 then @high = value >= 9.2233720368547758e18 ? Int64::MAX : (value <= -9.2233720368547758e18 ? Int64::MIN : value.ceil.to_i64)
        end
      end
    end

    @start = Int64::MIN

    protected def rows_cursor : TableCursor?
      @cursor
    end

    protected def entries_cursor : IndexCursor?
    end

    def restore_row(frame : Frame) : Nil
      @cursor.try { |cursor| restore_table_row(frame, @slot, cursor, @table, @use, @buffer) }
    end

    def advance(frame : Frame) : Bool
      return false if pause_now?
      frame.session.tick
      return false if @empty
      cursor = @cursor
      return false unless cursor
      start = @is_reverse_scan ? (@high || Int64::MAX) : @start
      moved = @started ? cursor.advance : cursor.seek(start)
      @started = true
      return false unless moved
      rowid = cursor.rowid
      if rowid < @start || ((high = @high) && rowid > high)
        @empty = true
        return false
      end
      cursor.row(@table, @use, @buffer)
      frame.list_of_rows[@slot] = @buffer
      frame.list_of_rowids[@slot] = rowid
      true
    end
  end

  # The rows of a rowid table found through an index: equal values on the
  # first key columns, optionally bounded on the next. Values are converted
  # with the comparison's affinity before the seek, as SQLite does; the
  # WHERE clause is still checked on every row.
  class IndexLookupSource < RestartableSource
    @index_cursor : IndexCursor? = nil
    @table_cursor : TableCursor? = nil
    @buffer = [] of Value
    @probe = [] of Value
    @high : Value = nil
    @has_high = false
    # A `>` or `<` bound: entries equal to it are skipped, as the WHERE
    # term (still checked) would reject them.
    @strict_low = false
    @strict_high = false
    @started = false
    @empty = false

    # *equal* holds the value and the affinity to convert it with, per key
    # column; *low* and *high* bound the key column after them.
    def initialize(@database : Database, @table : TableInfo, @slot : Int32, @order : IndexOrder, @root_page : UInt32,
                   @equal : Array({Expr, ExpressionAffinity}), @low : {Expr, ExpressionAffinity, Bool}?,
                   @high_bound : {Expr, ExpressionAffinity, Bool}?, @use : ColumnUse = ColumnUse.new.tap(&.mark_all),
                   @covering : Array(Int32)? = nil)
    end

    def open(frame : Frame) : Nil
      @table.check_readable
      @started = false
      @empty = false
      prepare_probe(frame)
      prepare_range(frame)
      open_cursors(frame)
      pause_after(UInt32::MAX)
    end

    # collar: none, only GatheredListSource asks it; "gathered: whole keys beside an equality" in index_list_spec.cr covers it
    def last_place : Array(Value)
      cursor = @index_cursor
      cursor ? cursor.record : [] of Value
    end

    # Entries with the values of the equalities lie in rowid order.
    # collar: none, only MergedListSource asks it; "a write after each of 250 rows" in index_list_spec.cr covers it
    protected def place_of(rowid : Int64) : Array(Value)
      @probe + [rowid] of Value
    end

    protected def resume_after(place : Array(Value)) : Nil
      ValueBuffer.refill(@seek_key, place)
      @strict_low = true
      @started = false
      @resume = false
    end

    # The values that its first entry holds or sorts after.
    def first_place : Array(Value)
      @seek_key
    end

    # Whether it starts behind the entries with these values: a `>` or `<` bound.
    # collar: none, only AlongIndexSource asks it; "goes on within a strict bound" in index_list_spec.cr covers it
    def skips_first_place? : Bool
      @strict_low
    end

    # Whether no entry can match: a value to compare with is NULL.
    def matches_nothing? : Bool
      @empty
    end

    private def prepare_probe(frame : Frame) : Nil
      # The probe, seek key and cursors are kept from one open to the next
      # (an inner join opens this source once per outer row).
      probe = @probe
      in_place = probe.size == @equal.size
      probe.clear unless in_place
      @key_was_integer = false
      @equal.each_with_index do |(expression, affinity), position|
        raw = Expr.value_of(expression, frame)
        converted = ValueSemantics.apply_record_affinity(raw, affinity)
        @empty = true if converted.nil? && !expression.is_a?(IsKeyExpr)
        @key_was_integer = raw.is_a?(Int64) && converted == raw if position == 0
        if in_place
          probe.unsafe_put(position, converted)
        else
          probe << converted
        end
      end
      set_integer_probe(probe)
    end

    private def set_integer_probe(probe : Array(Value)) : Nil
      # One integer key on an ascending column, no range: entries holding an
      # integer key and the rowid are read without building values.
      first_key = probe.first?
      @integer_probe = probe.size == 1 && first_key.is_a?(Int64) && @low.nil? && @high_bound.nil? &&
                       !@order.descending[0]? ? first_key : nil
    end

    private def prepare_range(frame : Frame) : Nil
      @strict_low = false
      seek_key = @seek_key
      ValueBuffer.refill(seek_key, @probe)
      # A reverse scan seeks from the upper bound and stops at the lower.
      if low = @is_reverse_scan ? @high_bound : @low
        raw = low[0].evaluate(frame)
        value = ValueSemantics.apply_record_affinity(raw, low[1])
        if value.nil?
          @empty = true
        else
          seek_key << value
          @strict_low = low[2] && unchanged?(raw, value)
        end
      end
      @has_high = false
      @strict_high = false
      if high = @is_reverse_scan ? @low : @high_bound
        raw = high[0].evaluate(frame)
        value = ValueSemantics.apply_record_affinity(raw, high[1])
        if value.nil?
          @empty = true
        else
          @high = value
          @has_high = true
          @strict_high = high[2] && unchanged?(raw, value)
        end
      end
    end

    private def open_cursors(frame : Frame) : Nil
      index_cursor = @index_cursor ||= IndexCursor.new(@database, @root_page, @order, @is_reverse_scan)
      # Start over after a write. A subquery of a SET list or RETURNING opens
      # this source between the writes of two rows, which can put an entry
      # behind the cursor (#392).
      change_count = @database.pager.change_count
      unless frame.same_run?(@opened_for, @opened_run) && @opened_at_change == change_count
        index_cursor.forget_position
        @opened_for = frame
        @opened_run = frame.run_number
        @opened_at_change = change_count
      end
      unless @table_cursor
        @table_cursor = TableCursor.new(@database, @table.root_page)
        frame.add_table_source(self)
      end
      # A join probes in ascending key order: the last lookup stopped on
      # the first entry past its key, so when this key is larger, every
      # entry before the cursor is below it and the cursor is where the
      # seek would start (OP_SeekGE on a cursor already in place).
      @resume = !@is_reverse_scan && @can_resume && !@empty && !@probe.empty? && @low.nil? && @high_bound.nil? &&
                index_cursor.positioned? && probe_after_last?(@probe)
      @can_resume = false
    end

    protected def rows_cursor : TableCursor?
      @table_cursor
    end

    protected def entries_cursor : IndexCursor?
      @index_cursor
    end

    # A covering index gives the row from its entry, any other from the
    # table; both cursors return to where they were.
    def restore_row(frame : Frame) : Nil
      index_cursor = @index_cursor
      table_cursor = @table_cursor
      return unless index_cursor && table_cursor
      covering = @covering
      unless covering && covering_holds?(covering)
        index_cursor.restore_position
        restore_table_row(frame, @slot, table_cursor, @table, @use, @buffer)
        return
      end
      return unless index_cursor.saved?
      entry = index_cursor.restore_position ? index_cursor.record(@entry) : nil
      rowid = entry.try(&.last?).as?(Int64)
      put_restored_row(frame, @slot, rowid, entry && rowid ? @table.row_from_index(rowid, entry, covering, @buffer) : nil)
    end

    @integer_probe : Int64? = nil
    # The first key value was an integer before affinity conversion.
    @key_was_integer = false
    # The current row's integer key equals the probe's unconverted integer
    # value, so `column = value` on the seek's own terms holds for it.
    getter? equality_verified = false
    @integer_covering : Int32? = nil
    @integer_covering_known = false

    # The one key column a covering index gives when its entries are an
    # integer key and the rowid; nil otherwise.
    private def integer_covering_column : Int32?
      return @integer_covering if @integer_covering_known
      @integer_covering_known = true
      covering = @covering
      return unless covering && covering.size == 1 && covering_holds?(covering)
      column = covering[0]
      @integer_covering = @table.list_of_affinities[column].real? ? nil : column
    end

    # True when *probe* sorts after the key the last lookup stopped past;
    # one integer against one integer on an ascending column compares
    # directly.
    private def probe_after_last?(probe : Array(Value)) : Bool
      key = probe.first?
      last = @resume_after.first?
      if probe.size == 1 && @resume_after.size == 1 && key.is_a?(Int64) && last.is_a?(Int64) && !@order.descending[0]?
        return key > last
      end
      @order.compare(probe, @resume_after) > 0
    end

    # True when the cursor's entry sorts before the probe.
    private def entry_below_probe?(cursor : IndexCursor) : Bool
      if (probe_key = @integer_probe) && (pair = cursor.integer_pair)
        return pair[0] < probe_key
      end
      @order.compare(cursor.record(@entry), @probe) < 0
    end

    # True when *term* is `column = value` (or IS) on the index's one key
    # column with the very value expression the seek uses: for a row read
    # with `equality_verified?`, both sides are the same integer.
    def seek_equality?(term : Expr) : Bool
      return false unless @equal.size == 1 && term.is_a?(ComparisonExpr)
      return false unless term.operator.equal? || term.operator.is?
      covering = @covering
      return false unless covering && covering.size >= 1
      value = @equal[0][0]
      key_column = covering[0]
      left = term.left
      right = term.right
      key_side?(left, key_column) && right.same?(value) || key_side?(right, key_column) && left.same?(value)
    end

    private def key_side?(expression : Expr, key_column : Int32) : Bool
      expression.is_a?(ColumnExpr) && expression.slot == @slot && expression.column == key_column
    end

    # Ends the lookup on an entry past the key; the cursor rests there.
    private def stop_past_key : Bool
      @empty = true
      @can_resume = true
      ValueBuffer.refill(@resume_after, @probe)
      false
    end

    @opened_for : Frame? = nil
    @opened_run = 0
    # The pager's change count when this source was opened last.
    @opened_at_change = 0_u64
    @resume = false
    @can_resume = false
    @resume_after = [] of Value

    # True when converting a bound kept its value exactly: an entry equal
    # to a rounded bound may still pass the WHERE term, so only an exact
    # bound skips the entries equal to it.
    private def unchanged?(raw : Value, converted : Value) : Bool
      case raw
      when Int64   then converted.is_a?(Int64) && converted == raw
      when Float64 then converted.is_a?(Float64) && converted == raw
      when String  then converted.is_a?(String) && converted == raw
      else              false
      end
    end

    @seek_key = [] of Value
    @entry = [] of Value
    @covering_checked : Bool? = nil

    # Rechecks at run time that the key columns hold every column read.
    private def covering_holds?(positions : Array(Int32)) : Bool
      checked = @covering_checked
      return checked unless checked.nil?
      @covering_checked = entry_holds_all?(@table, @use, positions)
    end

    def advance(frame : Frame) : Bool
      return false if pause_now?
      frame.session.tick
      return false if @empty
      index_cursor = @index_cursor
      table_cursor = @table_cursor
      return false unless index_cursor && table_cursor
      read_next_row(frame, index_cursor, table_cursor)
    end

    private def read_next_row(frame : Frame, index_cursor : IndexCursor, table_cursor : TableCursor) : Bool
      while move_index(index_cursor)
        if (probe_key = @integer_probe) && (pair = index_cursor.integer_pair)
          key, rowid = pair
          return stop_past_key unless key == probe_key
          @equality_verified = @key_was_integer
          return true if put_integer_row?(frame, key, rowid)
        else
          @equality_verified = false
          entry = index_cursor.record(@entry)
          return false unless in_range?(entry)
          rowid = entry.last?
          next unless rowid.is_a?(Int64)
          return true if put_covering_row?(frame, rowid, entry)
        end
        return true if read_table_row?(frame, table_cursor, rowid)
      end
      false
    end

    private def put_covering_row?(frame : Frame, rowid : Int64, entry : Array(Value)) : Bool
      covering = @covering
      return false unless covering && covering_holds?(covering)
      frame.list_of_rows[@slot] = @table.row_from_index(rowid, entry, covering, @buffer)
      frame.list_of_rowids[@slot] = rowid
      true
    end

    private def read_table_row?(frame : Frame, cursor : TableCursor, rowid : Int64) : Bool
      return false unless cursor.seek(rowid) && cursor.rowid == rowid
      cursor.row(@table, @use, @buffer)
      frame.list_of_rows[@slot] = @buffer
      frame.list_of_rowids[@slot] = rowid
      true
    end

    private def move_index(cursor : IndexCursor) : Bool
      return cursor.advance if @started
      @started = true
      if @resume
        @resume = false
        return true unless entry_below_probe?(cursor)
        return cursor.seek(@seek_key, @strict_low, current_below: true)
      end
      @seek_key.empty? ? cursor.first : cursor.seek(@seek_key, @strict_low)
    end

    private def in_range?(entry : Array(Value)) : Bool
      return stop_past_key unless @probe.empty? || @order.compare(entry, @probe) == 0
      return true unless past_last?(entry)
      @empty = true
      false
    end

    # Whether *entry*, or the first values of one, lies past the bound at which
    # the scan ends.
    protected def past_last?(entry : Array(Value)) : Bool
      return false unless @has_high
      position = @probe.size
      collation = @order.collations[position]? || Collation::Binary
      beyond = ValueSemantics.compare(entry[position]?, @high, collation)
      beyond = -beyond if @is_reverse_scan
      beyond > 0 || (@strict_high && beyond == 0)
    end

    private def put_integer_row?(frame : Frame, key : Int64, rowid : Int64) : Bool
      column = integer_covering_column
      return false unless column
      buffer = @buffer
      @table.clear_row(buffer) unless buffer.size == @table.list_of_column_names.size
      buffer.unsafe_put(column, key)
      if alias_index = @table.rowid_alias
        buffer.unsafe_put(alias_index, rowid)
      end
      frame.list_of_rows[@slot] = buffer
      frame.list_of_rowids[@slot] = rowid
      true
    end
  end

  # Rows computed by a query (a subquery or view in FROM, a CTE, VALUES,
  # a table-valued function), kept for the execution unless the query
  # refers to an outer row.
  # Rows are read from the producer as the outer query asks for them (a
  # co-routine, so an outer LIMIT stops an unbounded recursive CTE) and
  # kept, so a later pass for the next outer row reads them again.
  class MaterializedSource < RowSource
    @rows = [] of Array(Value)
    @exhausted = false
    @computed_for : Frame? = nil
    @computed_run = 0
    @position = 0

    def initialize(@slot : Int32, @producer : Producer, @correlated : Bool)
    end

    def open(frame : Frame) : Nil
      if @correlated || !frame.same_run?(@computed_for, @computed_run)
        @rows = [] of Array(Value)
        @exhausted = false
        @producer.open(frame)
        @computed_for = frame
        @computed_run = frame.run_number
      end
      @position = 0
    end

    def advance(frame : Frame) : Bool
      frame.session.tick
      if @position >= @rows.size
        return false if @exhausted
        row = @producer.next_row(frame)
        unless row
          @exhausted = true
          return false
        end
        @rows << row
      end
      frame.list_of_rows[@slot] = @rows[@position]
      frame.list_of_rowids[@slot] = nil
      @position += 1
      true
    end
  end

  # The one row a recursive CTE's recursive step sees: the row just taken
  # from the queue.
  class QueueRowSource < RowSource
    property current : Array(Value)? = nil
    @done = false

    def initialize(@slot : Int32)
    end

    def open(frame : Frame) : Nil
      @done = false
    end

    def advance(frame : Frame) : Bool
      frame.session.tick
      row = @current
      return false if @done || row.nil?
      @done = true
      frame.list_of_rows[@slot] = row
      frame.list_of_rowids[@slot] = nil
      true
    end
  end

  # Rows of a source that satisfy a condition.
  class FilterSource < RowSource
    # The index lookup whose seek equality is this whole condition, so a
    # row it verified passes without evaluating it (C codes no test for a
    # term the index seek consumed).
    @verifying_lookup : IndexLookupSource? = nil

    def initialize(@source : RowSource, @condition : Expr)
      source = @source
      if source.is_a?(IndexLookupSource) && source.seek_equality?(@condition)
        @verifying_lookup = source
      end
    end

    def open(frame : Frame) : Nil
      @source.open(frame)
    end

    def advance(frame : Frame) : Bool
      lookup = @verifying_lookup
      while @source.advance(frame)
        return true if lookup && lookup.equality_verified?
        return true if @condition.holds?(frame)
      end
      false
    end
  end

  # The WHERE terms that read no row, checked once before the first row is
  # read (sqlite3WhereBegin codes constant terms ahead of the loops): when
  # they do not hold, the source is empty.
  class ConstantGateSource < RowSource
    @open = false

    def initialize(@source : RowSource, @condition : Expr)
    end

    def open(frame : Frame) : Nil
      @open = @condition.holds?(frame)
      @source.open(frame) if @open
    end

    def advance(frame : Frame) : Bool
      @open && @source.advance(frame)
    end
  end

  # A nested-loop join. For each left row the right source restarts; a
  # LEFT join emits the left row once with NULL right columns when no right
  # row satisfied the ON condition.
  class JoinSource < RowSource
    @left_ready = false
    @matched = false

    def initialize(@left : RowSource, @right : RowSource, @condition : Expr?, @left_join : Bool,
                   @right_slots : Array(Int32))
    end

    def open(frame : Frame) : Nil
      @left.open(frame)
      @left_ready = false
    end

    def advance(frame : Frame) : Bool
      loop do
        unless @left_ready
          return false unless @left.advance(frame)
          @right.open(frame)
          @left_ready = true
          @matched = false
        end
        while @right.advance(frame)
          condition = @condition
          if condition.nil? || condition.holds?(frame)
            @matched = true
            return true
          end
        end
        @left_ready = false
        if @left_join && !@matched
          @right_slots.each do |slot|
            frame.list_of_rows[slot] = NULL_ROW
            frame.list_of_rowids[slot] = nil
            frame.list_of_pending[slot] = nil
          end
          return true
        end
      end
    end

    # A row with no columns reads NULL for every column.
    NULL_ROW = [] of Value
  end
end

module Grant::SQLiteEngine::Query
  # The value of an index equality that came from `x IS NULL` or `x IS y`
  # (WO_ISNULL, WO_IS): a NULL here seeks the index's NULL entries, where
  # a NULL from `x = y` finds no rows.
  class IsKeyExpr < Expr
    getter operand : Expr

    def initialize(@operand : Expr)
    end

    def evaluate(frame : Frame) : Value
      @operand.evaluate(frame)
    end

    def children : Array(Expr)
      [@operand] of Expr
    end

    def constant? : Bool
      @operand.constant?
    end
  end
end
