module Grant::SQLiteEngine::Query
  # The rows of a rowid table that an index holds for the keys of IN lists, in
  # place of a plain source: the one that the statement has without the search.
  #
  # The rows come in the order of the plain source, for its order shows: in rows
  # that tie in ORDER BY, in group_concat, in the bare columns of a group and
  # under LIMIT. So a search never changes an answer. It may leave rows out only
  # because the WHERE or ON terms reject them, which are still checked on each row.
  #
  # Three searches keep that order, each at its price:
  # - `AlongIndexSource`: the plain source reads the same index. The search leaps
  #   from key to key and never reads an entry that the plain source does not.
  # - `MergedListSource`: the plain source gives rowid order, which the entries of
  #   one whole key have too. One cursor for each of a few keys gives it at once.
  # - `GatheredListSource`: any other order needs all matches before the first
  #   row. The plain source goes on meanwhile, so a statement that stops early,
  #   or a list with common values, never waits for them.
  abstract class IndexListSource < TableSource
    # What a search reads: the index at *root_page* of the table, and the key
    # columns when they hold every column that the statement reads.
    record Target, database : Database, table : TableInfo, slot : Int32, use : ColumnUse, order : IndexOrder,
      root_page : UInt32, covering : Array(Int32)?

    @table_cursor : TableCursor? = nil
    @buffer = [] of Value
    @entry = [] of Value
    # The rowid of the row in the slot when the search put it there.
    @given_rowid : Int64? = nil
    @registered = false
    @saved = false
    @aborted = false
    # Whether the plain source gives the rows now.
    @plain = true
    @balance = ReadBalance.new
    @balance_for : Frame? = nil
    @balance_run = 0
    # The rows that the plain source was given before its pause.
    @rows_to_pause = 0_u32

    # *condition* is the filter that the plain source applies by itself; nil when
    # it is applied around this source.
    def initialize(@target : Target, @keys : ListedKeys, @condition : Expr?)
    end

    def open(frame : Frame) : Nil
      unless @registered
        @registered = true
        frame.add_table_source(self)
      end
      forget_position
      # Its cursor can rest where a stretch of the run before ended. A write would
      # put that row in the slot again, over the one that the search gives now.
      plain_source.forget_position
      plain_source.open(frame)
      @keys_read = false
      @balance.restart unless frame.same_run?(@balance_for, @balance_run)
      @balance_for = frame
      @balance_run = frame.run_number
      @balance.next_run
    end

    @keys_read = false
    @has_keys = false

    # Reads the values of the lists unless this run has done so: a run that ends
    # before its search starts never needs them. False when one raises an error;
    # the plain source then goes on alone.
    # collar: none, only #open and #advance of the subclasses call it; "a value that raises an error on a table without rows" in index_list_spec.cr covers it
    private def keys?(frame : Frame) : Bool
      return @has_keys if @keys_read
      @keys_read = true
      @has_keys = @keys.read(frame)
    end

    # Lets the plain source read *rows* more rows.
    private def pause_plain_after(rows : UInt32) : Nil
      @rows_to_pause = rows
      plain_source.pause_after(rows)
    end

    protected abstract def plain_source : RestartableSource

    protected def rows_cursor : TableCursor?
      @table_cursor
    end

    protected def entries_cursor : IndexCursor?
    end

    def save_position : Nil
      @saved = true
      @balance.table_changed
    end

    def forget_position : Nil
      @saved = false
      @aborted = false
      @given_rowid = nil
    end

    def abort_position : Nil
      @aborted = @saved
    end

    # Reads the row again that the search gave last. The plain source restores
    # its own.
    def restore_row(frame : Frame) : Nil
      return unless @saved
      @saved = false
      return unless rowid = @given_rowid
      raise SQLError.new("abort due to ROLLBACK", SQLError::ABORT, SQLError::ABORT_ROLLBACK) if @aborted
      put_restored_row(frame, @target.slot, rowid, row_after_write(rowid))
    end

    # The row at *rowid* as it stands in the table now; nil when it is gone.
    # collar: none, only #restore_row calls it; "after a write on the row that a read stands on" in index_list_rules_spec.cr covers it
    private def row_after_write(rowid : Int64) : Array(Value)?
      cursor = table_cursor
      return unless cursor.seek(rowid) && cursor.rowid == rowid
      cursor.row(@target.table, @target.use, @buffer)
      @buffer
    end

    private def table_cursor : TableCursor
      @table_cursor ||= TableCursor.new(@target.database, @target.table.root_page)
    end

    private def new_index_cursor : IndexCursor
      IndexCursor.new(@target.database, @target.root_page, @target.order, plain_source.is_reverse_scan?)
    end

    # collar: none, only the subclasses' #advance calls it; "ends once, also when it is asked for another row" in index_list_spec.cr covers it
    private def advance_plain(frame : Frame) : Bool
      @given_rowid = nil
      source = plain_source
      return true if source.advance(frame)
      # A pause after the end would have no row to go on from.
      source.pause_after(UInt32::MAX) unless source.paused?
      false
    end

    @covers : Bool? = nil

    # Rechecks at run time that the key columns hold every column read.
    # collar: none, only #put_row? asks it; "merged: a list whose columns the index holds" in index_list_spec.cr covers it
    private def covers?(positions : Array(Int32)) : Bool
      covers = @covers
      return covers unless covers.nil?
      @covers = entry_holds_all?(@target.table, @target.use, positions)
    end

    # Whether an entry of the index holds all that the statement reads.
    # collar: none, only the subclasses ask it; "merged: a list whose columns the index holds" in index_list_spec.cr covers it
    private def entry_is_enough? : Bool
      covering = @target.covering
      !covering.nil? && covers?(covering)
    end

    # Puts the row at *rowid* in its slot, from the index *entry* when that holds
    # all that the statement reads. False when the condition rejects it.
    # collar: none, only the subclasses' #advance calls it; each kind but "plain" in index_list_spec.cr covers it
    private def put_row?(frame : Frame, rowid : Int64, entry : Array(Value)?) : Bool
      target = @target
      covering = target.covering
      if entry && covering && covers?(covering)
        target.table.row_from_index(rowid, entry, covering, @buffer)
      else
        cursor = table_cursor
        return false unless cursor.seek(rowid) && cursor.rowid == rowid
        cursor.row(target.table, target.use, @buffer)
      end
      frame.list_of_rows[target.slot] = @buffer
      frame.list_of_rowids[target.slot] = rowid
      @given_rowid = rowid
      condition = @condition
      condition.nil? || condition.holds?(frame)
    end
  end

  # A search of the index that the plain source reads, in its order and within
  # its bounds. Each entry it meets either holds a key or shows the next one.
  class AlongIndexSource < IndexListSource
    @index_cursor : IndexCursor? = nil
    @started = false
    @done = false

    def initialize(target : Target, keys : ListedKeys, @lookup : IndexLookupSource)
      super(target, keys, nil)
    end

    protected def plain_source : RestartableSource
      @lookup
    end

    protected def entries_cursor : IndexCursor?
      @index_cursor
    end

    def open(frame : Frame) : Nil
      super
      @plain = !keys?(frame)
      @started = false
      @done = @lookup.matches_nothing?
    end

    def save_position : Nil
      super
      @index_cursor.try &.save_position
    end

    def forget_position : Nil
      super
      @index_cursor.try &.forget_position
    end

    def abort_position : Nil
      super
      @index_cursor.try &.abort_position
    end

    def advance(frame : Frame) : Bool
      return advance_plain(frame) if @plain
      cursor = @index_cursor ||= new_index_cursor
      until @done
        return true if move_to_key(frame, cursor) && put_entry?(frame)
      end
      false
    end

    # A row that its entry gave comes from the entry again, as in the plain source:
    # nil when a write took the entry away, also if the table still has the row.
    # collar: none, only #restore_row calls it; "after a write on the row that a read stands on" in index_list_rules_spec.cr covers it
    private def row_after_write(rowid : Int64) : Array(Value)?
      cursor = @index_cursor
      covering = @target.covering
      return super unless cursor && covering && covers?(covering)
      return unless cursor.restore_position
      @target.table.row_from_index(rowid, cursor.record(@entry), covering, @buffer)
    end

    private def put_entry?(frame : Frame) : Bool
      rowid = @entry.last?
      rowid.is_a?(Int64) && put_row?(frame, rowid, @entry)
    end

    # Moves to the next entry that holds a key; false when there is none. Why it
    # ends also in a damaged index: see `ListedKeys#key_after`.
    private def move_to_key(frame : Frame, cursor : IndexCursor) : Bool
      if @started
        moved = cursor.advance
      else
        @started = true
        first = @keys.first_key(@lookup.first_place, strict: @lookup.skips_first_place?)
        moved = first ? cursor.seek(first) : false
      end
      while moved
        frame.session.tick
        entry = cursor.record(@entry)
        key = @keys.key_after(entry)
        break if key.nil? || @lookup.past_last?(key)
        return true if @target.order.compare(entry, key) == 0
        moved = cursor.seek(key)
      end
      @done = true
      false
    end
  end

  # A search for a few whole keys of an index at once, in rowid order. Where the
  # matches lie close, the scan of the table reads that stretch (`DensityPace`).
  class MergedListSource < IndexListSource
    # The entries of one key: they are in rowid order.
    private class Run
      getter cursor : IndexCursor
      getter key = [] of Value
      getter entry = [] of Value
      # The rowid of the entry it is on; nil when none is left.
      property rowid : Int64? = nil

      def initialize(@cursor : IndexCursor)
      end
    end

    @list_of_runs = [] of Run
    # The runs in use; 0: none has its key yet.
    @run_count = 0_u32
    @placed = false
    # The run whose entry was used last: it moves on before the next row.
    @used : Run? = nil
    @bounds : {Int64, Int64} = {Int64::MIN, Int64::MAX}
    @pace = DensityPace.new

    # *measured*: the plain source reads the whole table or a range of rowids, not
    # the entries of an equality.
    def initialize(target : Target, keys : ListedKeys, condition : Expr?, @source : RestartableSource, @measured : Bool)
      super(target, keys, condition)
    end

    protected def plain_source : RestartableSource
      @source
    end

    def open(frame : Frame) : Nil
      super
      @placed = false
      @used = nil
      @pace.restart
      @bounds = @source.rowid_bounds
      @run_count = 0_u32
      first = @balance.goes_first?
      @plain = !first || !keys?(frame)
      pause_plain_after(@balance.rows_before(@keys.most_keys)) unless first
    end

    private def give_keys_to_runs : Nil
      @keys.each do |key|
        run = @list_of_runs[@run_count]? || Run.new(new_index_cursor).tap { |added| @list_of_runs << added }
        ValueBuffer.refill(run.key, key)
        @run_count += 1
      end
    end

    # After a write the runs find their places again behind the last row: at once
    # when nothing is owed, else the plain source goes on there until its rows have
    # paid for them, as in `#open`.
    def save_position : Nil
      super
      return if @plain
      @placed = false
      if rowid = @used.try(&.rowid)
        start_after(rowid)
        unless @balance.goes_first?
          @source.resume_after(@source.place_of(rowid))
          pause_plain_after(@balance.rows_before(@keys.most_keys))
          @plain = true
        end
      end
      @used = nil
    end

    def advance(frame : Frame) : Bool
      loop do
        if @plain
          return true if advance_plain(frame)
          return false unless @source.paused?
          @balance.plain_reads(@rows_to_pause)
          unless keys?(frame)
            pause_plain_after(UInt32::MAX)
            next
          end
          last = @source.last_place.last?
          @source.forget_position
          return false unless last.is_a?(Int64)
          @pace.stretch_read(last, @rows_to_pause)
          start_after(last)
          @plain = @placed = false
        end
        run = next_run(frame)
        unless run && (rowid = run.rowid)
          @balance.whole_table_read if @source.reads_whole_table?
          return false
        end
        next if @measured && left_to_scan?(rowid)
        @used = run
        @balance.row_given
        # Beside an equality the plain plan reads an entry and the row as well.
        @balance.search_reads if @measured && !entry_is_enough?
        return true if put_row?(frame, rowid, run.entry)
      end
    end

    # The run with the nearest rowid.
    private def next_run(frame : Frame) : Run?
      if used = @used
        @used = nil
        settle(frame, used, used.cursor.advance, previous: used.rowid)
      elsif !@placed
        @placed = true
        give_keys_to_runs if @run_count == 0
        place_runs(frame)
      end
      nearest = nil
      reverse = @source.is_reverse_scan?
      @run_count.times do |index|
        run = @list_of_runs.unsafe_fetch(index)
        next unless rowid = run.rowid
        best = nearest.try(&.rowid)
        nearest = run if best.nil? || (reverse ? rowid > best : rowid < best)
      end
      nearest
    end

    private def place_runs(frame : Frame) : Nil
      low, high = @bounds
      @run_count.times do |index|
        run = @list_of_runs.unsafe_fetch(index)
        run.rowid = nil
        next if low > high
        run.cursor.forget_position
        run.key << (@source.is_reverse_scan? ? high : low)
        moved = run.cursor.seek(run.key)
        run.key.pop
        settle(frame, run, moved)
      end
    end

    # Notes the rowid of the entry that *run* has moved to, if it holds the key and
    # lies within the bounds. The entries of one key are in rowid order, so each lies
    # after the *previous* one. That is why the search ends; an index where it does
    # not hold raises `CorruptDatabase`.
    # collar: none, only #next_run and #place_runs call it; "raises when the rowids of a key are out of order" in index_list_rules_spec.cr covers it
    private def settle(frame : Frame, run : Run, moved : Bool, previous : Int64? = nil) : Nil
      run.rowid = nil
      return unless moved
      frame.session.tick
      @balance.search_reads
      entry = run.cursor.record(run.entry)
      rowid = entry.last?
      return unless rowid.is_a?(Int64) && @target.order.compare(entry, run.key) == 0
      if lies_before_bounds?(rowid) || (previous && !comes_after?(rowid, previous))
        raise CorruptDatabase.new("an index entry lies before the rowid that a search asked for")
      end
      run.rowid = rowid if @bounds[0] <= rowid <= @bounds[1]
    end

    # Whether *rowid* comes after *other* in the order of the scan.
    # collar: none, only #settle asks it; "raises when the rowids of a key are out of order" in index_list_rules_spec.cr covers it
    private def comes_after?(rowid : Int64, other : Int64) : Bool
      @source.is_reverse_scan? ? rowid < other : rowid > other
    end

    # collar: none, only #settle and #start_after ask it; "raises when the rowids of a key are out of order" in index_list_rules_spec.cr covers it
    private def lies_before_bounds?(rowid : Int64) : Bool
      @source.is_reverse_scan? ? rowid > @bounds[1] : rowid < @bounds[0]
    end

    # Narrows the bounds to the rowids after *rowid*, where the search or the scan
    # stands. They never widen, so the two come to an end in turns; a table whose
    # rows are out of order raises `CorruptDatabase`.
    private def start_after(rowid : Int64) : Nil
      raise CorruptDatabase.new("a row lies before the rowid that a scan has reached") if lies_before_bounds?(rowid)
      following = @source.rowid_beside(rowid)
      low, high = @bounds
      @bounds = if following.nil?
                  {Int64::MAX, Int64::MIN}
                else
                  @source.is_reverse_scan? ? {low, following} : {following, high}
                end
    end

    # Whether the scan reads the next stretch of the table, from *rowid* on.
    # collar: none, only #advance asks it; "merged: a list with most rows, counted" in index_list_spec.cr covers it
    private def left_to_scan?(rowid : Int64) : Bool
      is_paid = @balance.allows_a_match?(reads_the_row: !entry_is_enough?)
      rows = @pace.rows_for_the_scan(rowid, is_paid, @balance.rows_before(@keys.most_keys))
      return false if rows == 0
      low, high = @bounds
      @bounds = @source.is_reverse_scan? ? {low, rowid} : {rowid, high}
      @source.resume_at(rowid)
      pause_plain_after(rows)
      @plain = true
    end
  end

  # A search whose matches are sorted into the order of the plain source. It takes
  # turns with that source (`ListPace`), as far as its rows pay for the search
  # (`ReadBalance`), and gives the rows as soon as it has found all of them.
  class GatheredListSource < IndexListSource
    # The key columns of the index that gives the order; none: rowid order.
    record RowOrder, columns : Array(Int32), order : IndexOrder

    @index_cursor : IndexCursor? = nil
    @list_of_rowids = [] of Int64
    # The matches after the plain source's last row, each by its place in the order.
    @list_of_places = [] of Array(Value)
    @position = 0_u32
    # The key to leap to with the next read; nil: the next entry is read.
    @wanted : Array(Value)? = nil
    @started = false
    @complete = false
    @rows = 0_u64

    # *at_once*: each key has one row at most and they are few, so the search
    # does not take turns, and goes first when it may.
    def initialize(target : Target, keys : ListedKeys, condition : Expr?, @source : RestartableSource, @row_order : RowOrder,
                   @at_once : Bool)
      super(target, keys, condition)
    end

    protected def plain_source : RestartableSource
      @source
    end

    def open(frame : Frame) : Nil
      super
      @last_place = nil
      restart_search
      @plain = true
    end

    # Where the plain source stood when the search was complete.
    @last_place : Array(Value)? = nil

    private def restart_search(fewest_rows : UInt32 = 0_u32) : Nil
      @list_of_rowids.clear
      @started = @complete = false
      @rows = 0_u64
      return if @keys_read && !@has_keys
      # One entry of each key and the look past the last, and the row of each when
      # its place is there.
      reads = (@keys.most_keys + 1) * (@at_once && !@row_order.columns.empty? ? 2 : 1)
      rows = @at_once && @balance.goes_first? ? fewest_rows : @balance.rows_before(reads)
      pause_plain_after(rows)
      @rows = rows.to_u64
    end

    # The write can move entries that the search has passed, so it starts again,
    # and the plain source goes on after the last row.
    def save_position : Nil
      super
      unless @plain
        place = @position > 0 ? @list_of_places[@position - 1] : @last_place
        @source.resume_after(place) if place
        @plain = true
      end
      # The plain source reads one row at least after a write (see its method of
      # this name), and `@rows` has to know of it.
      restart_search(fewest_rows: 1_u32)
    end

    def advance(frame : Frame) : Bool
      while @plain
        return true if advance_plain(frame)
        return false unless @source.paused?
        take_turn(frame)
      end
      while place = @list_of_places[@position]?
        @position += 1
        frame.session.tick
        @balance.search_reads
        @balance.row_given
        rowid = place.last?
        return true if rowid.is_a?(Int64) && put_row?(frame, rowid, nil)
      end
      @balance.whole_table_read if @source.reads_whole_table?
      false
    end

    private def take_turn(frame : Frame) : Nil
      @balance.plain_reads(@rows_to_pause)
      return pause_plain_after(UInt32::MAX) unless keys?(frame)
      gather(frame)
      if @complete
        @last_place = @source.last_place if @rows > 0
        @source.forget_position
        sort_places(frame)
        @plain = false
      else
        rows = ListPace.rows_before_next_turn(@rows)
        pause_plain_after(rows)
        @rows += rows
      end
    end

    # Reads as many more entries as it may.
    private def gather(frame : Frame) : Nil
      cursor = @index_cursor ||= new_index_cursor
      unless @started
        cursor.forget_position
        @wanted = @keys.first_key([] of Value)
      end
      while @at_once || @balance.allows_a_read?
        moved = if wanted = @wanted
                  cursor.seek(wanted)
                else
                  @started && cursor.advance
                end
        @started = true
        return @complete = true unless moved
        frame.session.tick
        @balance.search_reads
        entry = cursor.record(@entry)
        @wanted = wanted = @keys.key_after(entry)
        return @complete = true unless wanted
        next unless @target.order.compare(entry, wanted) == 0
        @wanted = nil
        rowid = entry.last?
        @list_of_rowids << rowid if rowid.is_a?(Int64)
        # The read of the row for its place, which comes when the search is complete.
        @balance.search_reads unless @row_order.columns.empty?
      end
    end

    private def sort_places(frame : Frame) : Nil
      @position = 0_u32
      @list_of_places.clear
      last = @last_place
      @list_of_rowids.each do |rowid|
        next unless place = place_of(frame, rowid)
        @list_of_places << place if last.nil? || compare(place, last) > 0
      end
      @list_of_places.sort! { |left, right| compare(left, right) }
    end

    # Compares two places in the order of the plain source, the rowid last.
    private def compare(left : Array(Value), right : Array(Value)) : Int32
      comparison = @row_order.order.compare(left, right)
      @source.is_reverse_scan? ? -comparison : comparison
    end

    @place_use : ColumnUse? = nil

    private def place_of(frame : Frame, rowid : Int64) : Array(Value)?
      columns = @row_order.columns
      place = Array(Value).new(columns.size + 1)
      unless columns.empty?
        frame.session.tick
        cursor = table_cursor
        return unless cursor.seek(rowid) && cursor.rowid == rowid
        use = @place_use ||= ColumnUse.new.tap { |wanted| columns.each { |column| wanted.mark(column) } }
        cursor.row(@target.table, use, @buffer)
        columns.each { |column| place << @buffer[column] }
      end
      place << rowid
    end
  end
end
