module Grant::SQLiteEngine::Query
  # A position in a b-tree that moves one entry at a time, for the query
  # executor: a stack of pages from the root to the current entry. Every
  # page is read through the pager and checked by `BTreePage`; a child that
  # is already on the stack (a cycle) or a tree deeper than
  # `Limits::MAX_BTREE_DEPTH` is `CorruptDatabase`.
  abstract class BTreeCursor
    @stack = CursorPath.new
    @valid = false

    # Where a cursor whose tree a write may change stands (BtCursor.eState).
    private enum Hold : UInt8
      # On its entry, or on none.
      None
      # It remembers its entry's key, not its pages (CURSOR_REQUIRESEEK).
      Saved
      # Its entry is gone and it rests on the one after, which the next
      # `advance` returns (CURSOR_SKIPNEXT).
      OnNextEntry
      # `Saved` while it was `OnNextEntry`.
      SavedOnNextEntry
      # A rollback of a schema change took the tree (CURSOR_FAULT).
      Aborted
    end

    @hold = Hold::None

    # Remembers the current entry's key and lets go of its pages, before
    # another statement of the connection writes (saveCursorPosition).
    def save_position : Nil
      return unless @valid || @hold.on_next_entry?
      keep_key
      @hold = @hold.on_next_entry? ? Hold::SavedOnNextEntry : Hold::Saved
      @valid = false
    end

    # Makes a saved cursor fail when it is used again, as
    # sqlite3BtreeTripAllCursors does after a schema change is rolled back.
    def abort_position : Nil
      @hold = Hold::Aborted if saved?
    end

    # Forgets the position: the next seek starts from the root.
    def forget_position : Nil
      @valid = false
      @hold = Hold::None
    end

    # Whether the cursor must seek its entry again before it is read.
    def saved? : Bool
      @hold.saved? || @hold.saved_on_next_entry? || @hold.aborted?
    end

    # Seeks the saved entry (btreeRestoreCursorPosition). True when the
    # cursor is on it again; when it is gone, the next `advance` moves to
    # the first entry after it.
    def restore_position : Bool
      raise SQLError.new("abort due to ROLLBACK", SQLError::ABORT, SQLError::ABORT_ROLLBACK) if @hold.aborted?
      return @valid unless saved?
      on_next_entry = @hold.saved_on_next_entry?
      return true if seek_kept_key && !on_next_entry
      if @valid
        @hold = Hold::OnNextEntry
        @valid = false
      end
      false
    end

    # `advance` for a cursor that is not on an entry of its own.
    # collar: none, only the subclasses' #advance calls it; held_cursor_spec.cr covers it there
    protected def advance_held : Bool
      if saved?
        return advance if restore_position
      end
      return false unless @hold.on_next_entry?
      @hold = Hold::None
      @valid = true
    end

    # Moves to the next entry; false when there is none.
    abstract def advance : Bool

    # Keeps the key of the entry the stack leads to.
    protected abstract def keep_key : Nil

    # Moves to the first entry at or after the kept key; true when it is
    # the entry with that key.
    protected abstract def seek_kept_key : Bool

    # Starts a cursor whose seeks and advances follow the same scan direction.
    def initialize(@database : Database, @root_page : UInt32, @is_reverse_scan : Bool = false)
    end

    # True while the cursor is on an entry.
    def valid? : Bool
      @valid
    end

    protected def pager : Pager
      @database.pager
    end

    protected def open_page(number : UInt32, table : Bool) : BTreePage
      if @stack.size >= Limits::MAX_BTREE_DEPTH
        raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", number)
      end
      if @stack.reaches?(number)
        raise CorruptDatabase.new("b-tree reaches the page twice", number)
      end
      page = BTreePage.read(pager, number)
      page.corrupt("#{page.page_type} page in a #{table ? "table" : "index"} b-tree") unless page.page_type.table? == table
      page
    end

    protected def child_of(page : BTreePage, index : Int32) : UInt32
      index < page.cell_count ? page.left_child(index) : page.right_child
    end

    # Leave the leaf one past its last cell. Interior levels remember
    # the child taken, just as they do for a seek.
    # collar: none, the subclasses call it through first and advance in held_cursor_spec.cr
    protected def descend_rightmost(number : UInt32, table : Bool) : Nil
      loop do
        page = open_page(number, table)
        @stack.push(page, page.cell_count)
        break if page.page_type.leaf?
        number = page.right_child
      end
    end

    # Move left from a cell or insertion point. An interior index cell
    # holds an entry of its own. A table separator only leads to a child.
    # collar: none, the subclasses call it through first, seek and advance in held_cursor_spec.cr
    protected def previous_cell(table : Bool) : Bool
      while level = @stack.top?
        if level.index == 0
          @stack.pop
          next
        end
        level.index -= 1
        if table && !level.page.page_type.leaf?
          descend_rightmost(child_of(level.page, level.index), table: true)
          next
        end
        @valid = true
        return true
      end
      @valid = false
    end
  end

  # sqlite3BtreeCount: the entries of a b-tree, counted from its pages'
  # cell counts without decoding a record. A table b-tree keeps its rows
  # in leaf cells; an index b-tree keeps entries in interior cells too.
  module BTreeCount
    #
    # The walk goes depth first, as C's does, keeping only the interior
    # pages from the root to the current page and the next child of each.
    # A child already on that path (a cycle) or a tree deeper than
    # `Limits::MAX_BTREE_DEPTH` is `CorruptDatabase`, as for a cursor; a walk
    # that reads more pages than the file holds has reached one twice.
    def self.entries(database : Database, root_page : UInt32, session : Session) : Int64
      pager = database.pager
      pager.check_page_number(root_page)
      total = 0_i64
      pages_read = 0_u32
      path = [] of {BTreePage, Int32}
      number = root_page
      while number
        if path.size >= Limits::MAX_BTREE_DEPTH
          raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", number)
        end
        pages_read += 1
        if pages_read > pager.page_count || path.any? { |(ancestor, _)| ancestor.number == number }
          raise CorruptDatabase.new("b-tree reaches the page twice", number)
        end
        session.tick
        page = BTreePage.read(pager, number)
        if page.page_type.leaf?
          total += page.cell_count
        else
          total += page.cell_count unless page.page_type.table?
          path << {page, 0}
        end
        number = next_child(path)
      end
      total
    end

    # The next page to read: the next child of the deepest interior page
    # that has one left (its left children in order, then its right child),
    # or nil once every page is read. Pages with none left come off the path.
    private def self.next_child(path : Array({BTreePage, Int32})) : UInt32?
      while entry = path.last?
        page, index = entry
        if index <= page.cell_count
          path[-1] = {page, index + 1}
          return index < page.cell_count ? page.left_child(index) : page.right_child
        end
        path.pop
      end
    end
  end

  # The pages from a b-tree's root to a cursor's entry, each with the cell
  # index the cursor took there. Levels are objects reused from one descent
  # to the next, so a step moves an index in place.
  class CursorPath
    # One page of the path and the cell index taken on it.
    class Level
      property page : BTreePage
      property index : Int32

      def initialize(@page : BTreePage, @index : Int32)
      end
    end

    @list_of_levels = [] of Level
    getter size = 0

    def push(page : BTreePage, index : Int32) : Nil
      if @size < @list_of_levels.size
        level = @list_of_levels.unsafe_fetch(@size)
        level.page = page
        level.index = index
      else
        @list_of_levels << Level.new(page, index)
      end
      @size += 1
    end

    def pop : Nil
      @size -= 1 if @size > 0
    end

    def clear : Nil
      @size = 0
    end

    def empty? : Bool
      @size == 0
    end

    # The deepest level; the path must not be empty.
    def top : Level
      @list_of_levels.unsafe_fetch(@size - 1)
    end

    def top? : Level?
      @size > 0 ? top : nil
    end

    # True when a level of the path is page *number*.
    def reaches?(number : UInt32) : Bool
      @size.times { |depth| return true if @list_of_levels.unsafe_fetch(depth).page.number == number }
      false
    end
  end

  # A cursor over a table b-tree, in rowid order.
  class TableCursor < BTreeCursor
    @row_header = RecordHeader.new

    # Moves to the first row. Returns false for an empty table.
    def first : Bool
      seek(@is_reverse_scan ? Int64::MAX : Int64::MIN)
    end

    # Moves to the first row at or beyond *rowid* in scan order.
    def seek(rowid : Int64) : Bool
      @hold = Hold::None
      @stack.clear
      number = @root_page
      # A zero-length file is an empty database: sqlite_schema has no rows.
      if number == 1_u32 && pager.page_count == 0_u32
        @valid = false
        return false
      end
      pager.check_page_number(number)
      loop do
        page = open_page(number, table: true)
        index = lower_bound(page, rowid)
        @stack.push(page, index)
        break if page.page_type.leaf?
        number = child_of(page, index)
      end
      if @is_reverse_scan
        top = @stack.top
        return previous_cell(table: true) if top.index == top.page.cell_count || top.page.rowid(top.index) != rowid
        @valid = true
        return true
      end
      settle
    end

    @kept_rowid = 0_i64

    protected def keep_key : Nil
      @kept_rowid = rowid
    end

    # collar: none, BTreeCursor#restore_position calls it; held_cursor_spec.cr covers it there
    protected def seek_kept_key : Bool
      seek(@kept_rowid) && rowid == @kept_rowid
    end

    # Moves to the next row.
    def advance : Bool
      return advance_held unless @valid
      return previous_cell(table: true) if @is_reverse_scan
      top = @stack.top
      index = top.index + 1
      top.index = index
      # The next cell of the same leaf needs no climb.
      return true if index < top.page.cell_count
      settle
    end

    def rowid : Int64
      top = @stack.top
      top.page.rowid(top.index)
    end

    def record : Array(Value)
      top = @stack.top
      page = top.page
      _rowid, location = page.table_leaf_cell(top.index)
      Record.decode(PayloadReader.read(pager, page, location), @database.text_encoding, page.number)
    end

    # Decodes the current row of *table* into *into* in declared column
    # order, with only the columns *use* marks; returns its rowid.
    def row(table : TableInfo, use : ColumnUse, into : Array(Value)) : Int64
      header = @row_header
      rowid = header(header)
      table.decode_row(rowid, header, @database.text_encoding, use, into)
      rowid
    end

    # Reads the current row's record header into *header*; returns its
    # rowid.
    def header(into header : RecordHeader) : Int64
      top = @stack.top
      page = top.page
      index = top.index
      if cell = page.local_table_leaf_cell(index)
        rowid, payload = cell
      else
        rowid, location = page.table_leaf_cell(index)
        payload = PayloadReader.read(pager, page, location)
      end
      header.parse(payload, page.number)
      rowid
    end

    # From a leaf position that may be past the leaf's end, moves to the
    # next row there is.
    private def settle : Bool
      loop do
        top = @stack.top
        if top.index < top.page.cell_count
          @valid = true
          return true
        end
        @stack.pop
        loop do
          if @stack.empty?
            @valid = false
            return false
          end
          parent = @stack.top
          child = parent.index
          if child < parent.page.cell_count
            parent.index = child + 1
            descend_leftmost(child_of(parent.page, child + 1))
            break
          end
          @stack.pop
        end
      end
    end

    private def descend_leftmost(number : UInt32) : Nil
      loop do
        page = open_page(number, table: true)
        @stack.push(page, 0)
        break if page.page_type.leaf?
        number = child_of(page, 0)
      end
    end

    # The first cell whose key is at least *rowid* (an interior cell's key
    # is the largest rowid of its left subtree).
    private def lower_bound(page : BTreePage, rowid : Int64) : Int32
      low = 0
      high = page.cell_count
      while low < high
        middle = (low + high) // 2
        if page.rowid(middle) < rowid
          low = middle + 1
        else
          high = middle
        end
      end
      low
    end
  end

  # How an index orders its records: the collation and direction of each
  # key column.
  record IndexOrder, collations : Array(Collation), descending : Array(Bool) do
    # Compares a record with a probe on the probe's columns.
    def compare(record : Array(Value), probe : Array(Value)) : Int32
      probe.each_with_index do |probe_value, position|
        stored = record[position]?
        comparison = ValueSemantics.compare(stored, probe_value, @collations[position]? || Collation::Binary)
        if comparison != 0
          return descending[position]? ? -comparison : comparison
        end
      end
      0
    end
  end

  # A cursor over an index b-tree, in key order. Interior pages hold
  # entries too, between their subtrees.
  class IndexCursor < BTreeCursor
    # Reads the physical index order forward or backward.
    def initialize(database : Database, root_page : UInt32, @order : IndexOrder, is_reverse_scan : Bool = false)
      super(database, root_page, is_reverse_scan)
    end

    # Moves to the first entry in scan order, returning false for an empty index.
    def first : Bool
      @built_generation = pager.generation
      @hold = Hold::None
      @stack.clear
      pager.check_page_number(@root_page)
      if @is_reverse_scan
        descend_rightmost(@root_page, table: false)
        return previous_cell(table: false)
      end
      descend_leftmost(@root_page)
      settle_leaf
    end

    # The probe of the seek under way when it is one integer on an
    # ascending column; `compare_entry` then reads stored integer keys
    # straight from the page.
    @integer_target : Int64? = nil

    # Moves to the first entry at or beyond *probe* in scan order, skipping
    # equal entries when *strict*. *current_below* is a forward seek hint.
    def seek(probe : Array(Value), strict : Bool = false, current_below : Bool = false) : Bool
      key = probe.size == 1 ? probe.unsafe_fetch(0) : nil
      @integer_target = key.is_a?(Int64) && !@order.descending[0]? ? key : nil
      if !@is_reverse_scan && positioned? && (top = @stack.top?) && top.page.page_type.leaf?
        return settle_leaf if seek_in_leaf(top, probe, strict, current_below)
      end
      @built_generation = pager.generation
      @hold = Hold::None
      @stack.clear
      number = @root_page
      pager.check_page_number(number)
      # For <= take the predecessor of the first greater key. For < take
      # the predecessor of the first equal or greater key.
      strict = !strict if @is_reverse_scan
      loop do
        page = open_page(number, table: false)
        index = bound(page, probe, strict)
        @stack.push(page, index)
        break if page.page_type.leaf?
        number = child_of(page, index)
      end
      return previous_cell(table: false) if @is_reverse_scan
      settle_leaf
    end

    # A forward seek can stay in a leaf that spans the target. The
    # ascending probes of a join often land just after the last one.
    private def seek_in_leaf(top : CursorPath::Level, probe : Array(Value), strict : Bool, current_below : Bool) : Bool
      leaf = top.page
      index = top.index
      if index < leaf.cell_count
        if current_below || below?(leaf, index, probe, strict)
          # A join probes in ascending order, so the target is usually a
          # few entries past the current one.
          if forward = forward_bound(leaf, index, probe, strict)
            top.index = forward
            return true
          end
        elsif index > 0 && below?(leaf, index - 1, probe, strict)
          # The cursor already sits on the target: the previous probe
          # stopped at the first entry past its key, where this one starts.
          return true
        end
      end
      if leaf_spans?(leaf, probe, strict)
        top.index = bound(leaf, probe, strict)
        return true
      end
      false
    end

    @kept_key = [] of Value

    # The key columns and the value after them, which is the rowid in an
    # index of a rowid table. C compares one value past a unique key too
    # (sqlite3VdbeAllocUnpackedRecord), so a WITHOUT ROWID row whose first
    # other column grew counts as another row.
    protected def keep_key : Nil
      @kept_key = record.first(@order.collations.size + 1)
    end

    # collar: none, BTreeCursor#restore_position calls it; held_cursor_spec.cr covers it there
    protected def seek_kept_key : Bool
      seek(@kept_key) && @order.compare(record, @kept_key) == 0
    end

    def advance : Bool
      return advance_held unless @valid
      top = @stack.top
      if @is_reverse_scan
        descend_rightmost(child_of(top.page, top.index), table: false) unless top.page.page_type.leaf?
        return previous_cell(table: false)
      end
      index = top.index + 1
      top.index = index
      return settle_leaf if top.page.page_type.leaf?
      # On an interior cell: continue in the subtree to its right.
      descend_leftmost(child_of(top.page, index))
      settle_leaf
    end

    def record : Array(Value)
      top = @stack.top
      Record.decode(entry_payload(top.page, top.index), @database.text_encoding, top.page.number)
    end

    # The current entry decoded into *into*.
    def record(into : Array(Value)) : Array(Value)
      top = @stack.top
      page = top.page
      RecordColumns.decode_into(entry_payload(page, top.index), @database.text_encoding, page.number, into)
    end

    # The current entry's two values when it is an integer key and an
    # integer rowid held on the page; nil otherwise.
    def integer_pair : {Int64, Int64}?
      top = @stack.top
      payload = top.page.local_index_payload(top.index)
      payload ? RecordColumns.integer_pair(payload) : nil
    end

    # The payload of entry *index* of *page*: a slice of the page when it
    # does not spill, read through the overflow chain otherwise.
    private def entry_payload(page : BTreePage, index : Int32) : Bytes
      page.local_index_payload(index) || PayloadReader.read(pager, page, page.payload(index))
    end

    private def descend_leftmost(number : UInt32) : Nil
      loop do
        page = open_page(number, table: false)
        @stack.push(page, 0)
        break if page.page_type.leaf?
        number = child_of(page, 0)
      end
    end

    # From a leaf position, moves to the entry there: the leaf cell, or
    # the next interior cell up the stack once the leaf is used up.
    private def settle_leaf : Bool
      top = @stack.top
      if top.index < top.page.cell_count
        @valid = true
        return true
      end
      @stack.pop
      loop do
        if @stack.empty?
          @valid = false
          return false
        end
        parent = @stack.top
        if parent.index < parent.page.cell_count
          @valid = true
          return true
        end
        @stack.pop
      end
    end

    @built_generation = -1

    # True when the cursor is on an entry of the tree as it is now (no
    # write since it moved there).
    def positioned? : Bool
      @valid && @built_generation == pager.generation
    end

    # A new execution may follow writes this connection made.
    def forget_position : Nil
      super
      @built_generation = -1
    end

    # True when the first entry at least (with *strict*, greater than)
    # *probe* lies in *leaf*: its first key is below that and its last
    # key is not.
    private def leaf_spans?(leaf : BTreePage, probe : Array(Value), strict : Bool) : Bool
      count = leaf.cell_count
      return false if count == 0
      first = compare_entry(leaf, 0, probe)
      return false unless strict ? first <= 0 : first < 0
      last = compare_entry(leaf, count - 1, probe)
      strict ? last > 0 : last >= 0
    end

    # The first leaf entry at least (with *strict*, greater than) *probe*
    # when a later entry of *leaf* than *index* (an entry below it) is not
    # below it; nil otherwise. Steps ahead 1, 2, 4... entries, then
    # searches the last step.
    private def forward_bound(leaf : BTreePage, index : Int32, probe : Array(Value), strict : Bool) : Int32?
      count = leaf.cell_count
      if (target = @integer_target) && (last = integer_key_at(leaf, count - 1))
        return if strict ? last <= target : last < target
        first = integer_key_at(leaf, index)
        if first && count - index > 8 && last > first
          # Integer keys: start where the target would sit if the keys
          # between the current entry and the last were evenly spread.
          fraction = (target.to_f64 - first.to_f64) / (last.to_f64 - first.to_f64)
          span = count - 1 - index
          guess = index + (fraction * span).to_i32.clamp(1, span)
          return bound_from(leaf, index, guess, probe, strict)
        end
      end
      low = index + 1
      step = 1
      loop do
        candidate = index + step
        return if candidate >= count && below?(leaf, count - 1, probe, strict)
        if candidate >= count || !below?(leaf, candidate, probe, strict)
          return bound(leaf, probe, strict, low, Math.min(candidate, count - 1))
        end
        low = candidate + 1
        step *= 2
      end
    end

    # The first entry of *leaf* at least (with *strict*, greater than)
    # *probe*, searched from *guess*: entry *index* is below the probe and
    # the leaf's last entry is not. Steps 1, 2, 4... entries up or down from
    # the guess, then searches the last step.
    private def bound_from(leaf : BTreePage, index : Int32, guess : Int32, probe : Array(Value), strict : Bool) : Int32
      last = leaf.cell_count - 1
      step = 1
      if below?(leaf, guess, probe, strict)
        low = guess + 1
        loop do
          candidate = guess + step
          return bound(leaf, probe, strict, low, last) if candidate >= last
          return bound(leaf, probe, strict, low, candidate) unless below?(leaf, candidate, probe, strict)
          low = candidate + 1
          step *= 2
        end
      else
        high = guess
        loop do
          candidate = guess - step
          return bound(leaf, probe, strict, index + 1, high) if candidate <= index
          return bound(leaf, probe, strict, candidate + 1, high) if below?(leaf, candidate, probe, strict)
          high = candidate
          step *= 2
        end
      end
    end

    # The integer key of entry *index* of *leaf* (see
    # `RecordColumns.leading_integer`); nil when it is not one.
    private def integer_key_at(leaf : BTreePage, index : Int32) : Int64?
      payload = leaf.local_index_payload(index)
      payload ? RecordColumns.leading_integer(payload) : nil
    end

    # True when the entry at *index* sorts before the first entry *seek*
    # wants.
    private def below?(page : BTreePage, index : Int32, probe : Array(Value), strict : Bool) : Bool
      comparison = compare_entry(page, index, probe)
      comparison < 0 || (strict && comparison == 0)
    end

    # Compares entry *index* of *page* with *probe* in index order. A probe
    # of one integer against a stored integer compares the two directly
    # (vdbeRecordCompareInt); anything else goes through `compare_prefix`.
    private def compare_entry(page : BTreePage, index : Int32, probe : Array(Value)) : Int32
      if (target = @integer_target) && (payload = page.local_index_payload(index))
        if stored = RecordColumns.leading_integer(payload)
          return stored <=> target
        end
      end
      payload = entry_payload(page, index)
      if probe.size == 1 && (key = probe.unsafe_fetch(0)).is_a?(Int64)
        if comparison = RecordColumns.compare_integer_key(payload, key)
          return @order.descending[0]? ? -comparison : comparison
        end
      end
      RecordColumns.compare_prefix(payload, @database.text_encoding, page.number, probe, @order)
    end

    private def bound(page : BTreePage, probe : Array(Value), strict : Bool, low : Int32 = 0, high : Int32 = page.cell_count) : Int32
      while low < high
        middle = (low + high) // 2
        comparison = compare_entry(page, middle, probe)
        if comparison < 0 || (strict && comparison == 0)
          low = middle + 1
        else
          high = middle
        end
      end
      low
    end
  end
end
