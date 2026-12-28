module Grant::SQLiteEngine
  # A b-tree page read whole: its cells (content bytes, without padding)
  # and, for interior pages, the right child.
  class TreeNode
    property page_number : UInt32
    property page_type : PageType
    property list_of_cells : Array(Bytes)
    property right_child : UInt32

    def initialize(@page_number : UInt32, @page_type : PageType, @list_of_cells : Array(Bytes), @right_child : UInt32)
    end
  end

  # A b-tree page a change is editing, with the cells that did not fit on
  # it (btree.c's MemPage and its apOvfl[] and aiOvfl[]): each waiting cell
  # and the cell index it takes. Balancing moves them onto pages.
  class BalancePage
    getter editor : PageEditor
    getter list_of_waiting_cells = [] of {UInt16, Bytes}

    def initialize(@editor : PageEditor)
    end

    def number : UInt32
      @editor.number
    end
  end

  # The cells balance_nonroot spreads over the new pages, in key order
  # (btree.c's CellArray): each cell's bytes as a page stores them (at
  # least four), and for a cell stored on one of the old pages, that
  # page's position among them and the cell's offset there; a waiting cell
  # or a divider from the parent has source -1.
  class CellRun
    getter list_of_cells = [] of Bytes
    getter list_of_sources = [] of Int8
    getter list_of_offsets = [] of UInt16

    def clear : Nil
      @list_of_cells.clear
      @list_of_sources.clear
      @list_of_offsets.clear
    end

    def add(cell : Bytes, source : Int8, offset : UInt16) : Nil
      @list_of_cells << cell
      @list_of_sources << source
      @list_of_offsets << offset
    end

    def size : Int32
      @list_of_cells.size
    end
  end

  # Inserts and deletes cells of table and index b-trees
  # (fileformat2.html §1.6), allocating and releasing overflow chains, and
  # keeps every page within its size by balancing as btree.c does, step for
  # step, so the same writes leave the same bytes on every page: a cell
  # that does not fit waits on its page, and the page and up to two
  # siblings share out their cells (balance_nonroot), a page left more
  # than two thirds free does the same, a full root moves its contents
  # into a new child (balance_deeper), an appended row past a full
  # rightmost leaf starts a new leaf (balance_quick), and an empty interior
  # root takes its only child's contents back.
  class BTreeWriter
    # A path entry: a page and the child taken from it (a cell index, or
    # the cell count for the right child).
    alias PathEntry = {UInt32, Int32}

    def initialize(@pager : Pager, @encoding : TextEncoding, @schema_format : UInt32 = 4_u32,
                   @scratch : BTreeScratch = BTreeScratch.new)
    end

    # Whether this writer encodes text as *encoding* under *schema_format*.
    def writes?(encoding : TextEncoding, schema_format : UInt32) : Bool
      @encoding == encoding && @schema_format == schema_format
    end

    # Runs one change of the tree; the page copies and cell lists it borrows
    # go back to the scratch space when it ends. The outermost change tells
    # the pager it starts (`Pager#start_change`), which is when pages a cache
    # spill synced are written: no page of an earlier change is being edited.
    private def borrowing_scratch(&)
      @pager.start_change if @change_depth == 0
      @change_depth += 1
      mark = @scratch.mark
      begin
        yield
      ensure
        @scratch.release(mark)
        @change_depth -= 1
      end
    end

    @change_depth = 0
    @cell_run = CellRun.new

    private def usable : Int32
      @pager.usable_size
    end

    # --- Trees ----------------------------------------------------------

    # A new empty b-tree: a table leaf or an index leaf page.
    def create_tree(table : Bool) : UInt32
      @pager.start_change if @change_depth == 0
      # btreeCreateTable asks for a page near page 1 and zeroPage writes
      # only its header.
      root = @pager.allocate_page(1_u32)
      PageEditor.new(@pager.page_for_write(root), root, usable, @pager.fast_secure?).zero_page(table ? PageType::LeafTable : PageType::LeafIndex)
      root
    end

    # Releases every page of the b-tree rooted at *root*, its overflow
    # chains, and the root itself, to the freelist.
    def free_tree(root : UInt32) : Nil
      borrowing_scratch do
        clear_tree(root)
        @pager.free_page(root)
      end
    end

    # Empties *root* in place and returns its row count. Only index
    # trees store records on interior pages (WITHOUT ROWID included).
    def clear_tree(root : UInt32) : UInt64
      @pager.rightmost_path_hint = nil
      clear_database_page(root, root, 0_u8, Set(UInt32).new)
    end

    # clearDatabasePage visits each child before its divider's overflow,
    # then the right child, and frees the page last. Release each subtree's
    # scratch on return, while its parent still holds its own cell list.
    private def clear_database_page(root : UInt32, page_number : UInt32, depth : UInt8, seen : Set(UInt32)) : UInt64
      raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", root) if depth >= Limits::MAX_BTREE_DEPTH
      raise CorruptDatabase.new("b-tree reaches the page twice", page_number) unless seen.add?(page_number)
      @pager.check_page_number(page_number)
      borrowing_scratch do
        node = load_node(page_number)
        type = node.page_type
        rows = type.interior_table? ? 0_u64 : node.list_of_cells.size.to_u64
        node.list_of_cells.each do |cell|
          rows += clear_database_page(root, get_u32(cell, 0), depth + 1_u8, seen) if type.interior?
          free_overflow(cell, type) unless type.interior_table?
        end
        rows += clear_database_page(root, node.right_child, depth + 1_u8, seen) if type.interior?
        if page_number == root
          open_page(root).editor.zero_page(type.table? ? PageType::LeafTable : PageType::LeafIndex)
        else
          @pager.free_page(page_number)
        end
        rows
      end
    end

    # --- Table b-trees ----------------------------------------------------

    # Stores *record* under *rowid*, replacing the row with that rowid.
    def table_insert(root : UInt32, rowid : Int64, record : Bytes) : Nil
      table_insert(root, rowid, record, replace: true)
    end

    # Adds the row unless *rowid* is already present, in one descent of the
    # tree; returns false (changing nothing) when it is.
    def table_insert_new(root : UInt32, rowid : Int64, record : Bytes) : Bool
      table_insert(root, rowid, record, replace: false)
    end

    # Replaces the record stored under *rowid* in one descent of the tree;
    # returns false (changing nothing) when there is no such row.
    def table_replace(root : UInt32, rowid : Int64, record : Bytes) : Bool
      borrowing_scratch { table_insert_borrowing(root, rowid, record, Placement::Existing) }
    end

    # Writes *record* as the row with *rowid*, as an UPDATE that keeps the
    # rowid does: C's cursor already points at the row, so sqlite3BtreeInsert
    # writes a record whose payload is the old one's size over it
    # (btreeOverwriteCell), and a record of another size replaces the cell.
    # Returns false (changing nothing) when there is no such row.
    def table_overwrite(root : UInt32, rowid : Int64, record : Bytes) : Bool
      borrowing_scratch do
        _path, leaf, index, found = seek_rowid(root, rowid)
        next false unless found
        next true if overwrite_payload(leaf, PageType::LeafTable, index.to_u16, record)
        table_insert_borrowing(root, rowid, record, Placement::Existing)
      end
    end

    # Which rows a table insert may land on: only an absent rowid, either,
    # or only a present one.
    private enum Placement
      New
      Any
      Existing
    end

    private def table_insert(root : UInt32, rowid : Int64, record : Bytes, *, replace : Bool) : Bool
      borrowing_scratch { table_insert_borrowing(root, rowid, record, replace ? Placement::Any : Placement::New) }
    end

    private def table_insert_borrowing(root : UInt32, rowid : Int64, record : Bytes, placement : Placement) : Bool
      path, leaf, index, found = seek_rowid(root, rowid)
      return false if found ? placement.new? : placement.existing?
      cell = build_cell(PageType::LeafTable, record, rowid, scratch: true)
      if found
        replace_cell(path, leaf, index.to_u16, PageType::LeafTable, cell)
      else
        insert_and_balance(path, open_page(leaf), index.to_u16, cell)
      end
      true
    end

    # sqlite3BtreeInsert with the cursor on an existing entry: *cell*, whose
    # overflow chain is already written, takes the place of cell *index* on
    # the page that holds it. An entry on an interior index page keeps its
    # page and its left child. An old cell kept whole on the page and as
    # long as the new one is written over; any other gives its space back
    # before the new cell looks for room.
    private def replace_cell(path : Array(PathEntry), page_number : UInt32, index : UInt16, page_type : PageType, cell : Bytes) : Nil
      page = open_page(page_number)
      editor = page.editor
      old = editor.cell(index.to_i32)
      cell = with_child(get_u32(old, 0), cell) if page_type.interior_index?
      if old.size == cell.size && !spills?(old, page_type)
        old.copy_from(cell.to_unsafe, cell.size)
        return
      end
      free_overflow(old, page_type)
      editor.remove_cell(index.to_i32)
      insert_and_balance(path, page, index, cell)
    end

    # Puts *cell* at *index* of *page*. sqlite3BtreeInsert balances only a
    # page left holding a waiting cell; a smaller cell in place of a larger
    # one leaves the page as it is.
    private def insert_and_balance(path : Array(PathEntry), page : BalancePage, index : UInt16, cell : Bytes) : Nil
      insert_into(page, index, cell)
      balance(path, page) unless page.list_of_waiting_cells.empty?
    end

    # Deletes the row with *rowid*. Returns false when there is none.
    def table_delete(root : UInt32, rowid : Int64) : Bool
      borrowing_scratch { table_delete_borrowing(root, rowid) }
    end

    private def table_delete_borrowing(root : UInt32, rowid : Int64) : Bool
      path, leaf, index, found = seek_rowid(root, rowid)
      return false unless found
      page = open_page(leaf)
      editor = page.editor
      free_overflow(editor.cell(index), PageType::LeafTable)
      editor.remove_cell(index)
      balance(path, page) if underfull?(editor)
      true
    end

    # The record stored under *rowid*, or nil.
    def table_record(root : UInt32, rowid : Int64) : Bytes?
      _path, leaf, index, found = borrowing_scratch { seek_rowid(root, rowid) }
      return unless found
      page = BTreePage.read(@pager, leaf)
      PayloadReader.read(@pager, page, page.payload(index)).dup
    end

    # The values of the row stored under *rowid*, or nil: decoded where the
    # record lies, without copying it or keeping the path to it (*page*
    # names the table in a corruption report). With *buffer* the values are
    # decoded into it (see `Record.decode`).
    def table_values(root : UInt32, rowid : Int64, page : UInt32, buffer : Array(Value)? = nil) : Array(Value)?
      page_number = root
      Limits::MAX_BTREE_DEPTH.times do
        node = BTreePage.read(@pager, page_number)
        node.corrupt("#{node.page_type} page in a table b-tree") unless node.page_type.table?
        low = 0
        high = node.cell_count
        while low < high
          middle = (low + high) // 2
          if node.rowid(middle) < rowid
            low = middle + 1
          else
            high = middle
          end
        end
        if node.page_type.leaf_table?
          return unless low < node.cell_count && node.rowid(low) == rowid
          return Record.decode(PayloadReader.read(@pager, node, node.payload(low)), @encoding, page, buffer)
        end
        page_number = low < node.cell_count ? node.left_child(low) : node.right_child
      end
      raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", root)
    end

    # Whether the table holds a row with *rowid*.
    def table_contains?(root : UInt32, rowid : Int64) : Bool
      borrowing_scratch { seek_rowid(root, rowid)[3] }
    end

    # The largest rowid of the table, or nil when it is empty.
    def table_max_rowid(root : UInt32) : Int64?
      largest_rowid(root, 0)
    end

    private def largest_rowid(page_number : UInt32, depth : Int32) : Int64?
      raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", page_number) if depth >= Limits::MAX_BTREE_DEPTH
      page = BTreePage.read(@pager, page_number)
      page.corrupt("#{page.page_type} page in a table b-tree") unless page.page_type.table?
      if page.page_type.leaf_table?
        return page.cell_count > 0 ? page.rowid(page.cell_count - 1) : nil
      end
      if found = largest_rowid(page.right_child, depth + 1)
        return found
      end
      (page.cell_count - 1).downto(0) do |index|
        if found = largest_rowid(page.left_child(index), depth + 1)
          return found
        end
      end
      nil
    end

    private def seek_rowid(root : UInt32, rowid : Int64) : {Array(PathEntry), UInt32, Int32, Bool}
      if appended = seek_past_rightmost(root, rowid)
        return appended
      end
      path = @scratch.path
      page_number = root
      rightmost = true
      Limits::MAX_BTREE_DEPTH.times do
        page = BTreePage.read(@pager, page_number)
        page.corrupt("#{page.page_type} page in a table b-tree") unless page.page_type.table?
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
        if page.page_type.leaf_table?
          @pager.rightmost_path_hint = {root, path.dup, page_number} if rightmost && low == page.cell_count
          return {path, page_number, low, low < page.cell_count && page.rowid(low) == rowid}
        end
        rightmost = false if low < page.cell_count
        path << {page_number, low}
        page_number = low < page.cell_count ? page.left_child(low) : page.right_child
      end
      raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", root)
    end

    # Appends (a rowid past every rowid in the table) skip the binary
    # searches when the last rightmost path still holds: each interior page
    # on it is still interior with that right child, and the leaf is still
    # a leaf whose largest rowid is below *rowid* (btree.c's BTREE_APPEND
    # shortcut, checked rather than trusted).
    private def seek_past_rightmost(root : UInt32, rowid : Int64) : {Array(PathEntry), UInt32, Int32, Bool}?
      hint = @pager.rightmost_path_hint
      return unless hint
      hint_root, hint_path, leaf = hint
      return unless hint_root == root
      expected = root
      path = @scratch.path
      hint_path.each do |page_number, _child_index|
        return unless page_number == expected
        page = BTreePage.read(@pager, page_number)
        return unless page.page_type.interior_table?
        path << {page_number, page.cell_count}
        expected = page.right_child
      end
      return unless leaf == expected
      page = BTreePage.read(@pager, leaf)
      return unless page.page_type.leaf_table?
      count = page.cell_count
      return unless count > 0 ? page.rowid(count - 1) < rowid : path.empty?
      {path, leaf, count, false}
    end

    # --- Index b-trees ----------------------------------------------------

    # Adds the entry *key* (already in stored form) to the index b-tree.
    # *bulk* follows SQLite's bulk cursor when refilling a sorted index.
    def index_insert(root : UInt32, key : Array(Value), comparator : KeyComparator, *, bulk : Bool = false) : Nil
      borrowing_scratch { index_insert_borrowing(root, key, comparator, bulk) }
    end

    private def index_insert_borrowing(root : UInt32, key : Array(Value), comparator : KeyComparator, bulk : Bool) : Nil
      path, page_number, index, found, _leaf = seek_key(root, key, comparator)
      raise CorruptDatabase.new("index b-tree already holds the entry", page_number) if found
      record = RecordEncoder.encode(key.size, @encoding, @schema_format, @scratch.record_buffer) { |position| key.unsafe_fetch(position) }
      cell = build_cell(PageType::LeafIndex, record, scratch: true)
      page = open_page(page_number)
      insert_into(page, index.to_u16, cell)
      balance(path, page, bulk: bulk) unless page.list_of_waiting_cells.empty?
    end

    # Writes the record of *row* over the entry whose key columns (the
    # first `comparator.list_of_key_columns.size` values) equal *row*'s, as
    # sqlite3BtreeInsert does when the cursor is on an equal entry (a
    # WITHOUT ROWID row whose primary key the UPDATE leaves alone): a
    # record of the old size goes over the old bytes (btreeOverwriteCell),
    # and a record of another size replaces the cell where it is, on a leaf
    # or an interior page (`#replace_cell`). Returns false, changing
    # nothing, when there is no such entry.
    def index_overwrite(root : UInt32, row : Array(Value), comparator : KeyComparator) : Bool
      borrowing_scratch do
        key = row[0, Math.min(row.size, comparator.list_of_key_columns.size)]
        path, page_number, index, found, leaf = seek_key(root, key, comparator)
        next false unless found
        record = RecordEncoder.encode(row.size, @encoding, @schema_format, @scratch.record_buffer) { |position| row.unsafe_fetch(position) }
        page_type = leaf ? PageType::LeafIndex : PageType::InteriorIndex
        next true if overwrite_payload(page_number, page_type, index.to_u16, record)
        replace_cell(path, page_number, index.to_u16, page_type, build_cell(PageType::LeafIndex, record, scratch: true))
        true
      end
    end

    # The stored bytes of the entry equal to *key*, good until the next
    # change, or nil when there is none.
    def index_payload(root : UInt32, key : Array(Value), comparator : KeyComparator) : Bytes?
      borrowing_scratch do
        _path, page_number, index, found, _leaf = seek_key(root, key, comparator)
        next unless found
        page = BTreePage.read(@pager, page_number)
        PayloadReader.read(@pager, page, page.payload(index))
      end
    end

    # Removes the entry equal to *key*. Returns false when there is none.
    # An entry on an interior page is replaced by its predecessor, the
    # largest entry of its left subtree, as sqlite3BtreeDelete does.
    def index_delete(root : UInt32, key : Array(Value), comparator : KeyComparator) : Bool
      borrowing_scratch { index_delete_borrowing(root, key, comparator) }
    end

    private def index_delete_borrowing(root : UInt32, key : Array(Value), comparator : KeyComparator) : Bool
      path, page_number, index, found, leaf = seek_key(root, key, comparator)
      return false unless found
      if leaf
        page = open_page(page_number)
        editor = page.editor
        free_overflow(editor.cell(index), PageType::LeafIndex)
        editor.remove_cell(index)
        balance(path, page) if underfull?(editor)
        return true
      end
      # sqlite3BtreeDelete: the entry leaves its interior page, and the
      # largest entry of its left subtree takes its place there (waiting
      # when it does not fit). The leaf is balanced first, then the
      # interior page if the leaf's balance stopped below it.
      depth = path.size
      interior = open_page(page_number)
      doomed = interior.editor.cell(index)
      left_child = get_u32(doomed, 0)
      free_overflow(doomed, PageType::InteriorIndex)
      interior.editor.remove_cell(index)
      predecessor_path = path.dup
      predecessor_path << {page_number, index}
      child = left_child
      Limits::MAX_BTREE_DEPTH.times do
        page = BTreePage.read(@pager, child)
        page.corrupt("#{page.page_type} page in an index b-tree") if page.page_type.table?
        break if page.page_type.leaf?
        predecessor_path << {child, page.cell_count}
        child = page.right_child
      end
      leaf_page = open_page(child)
      leaf_editor = leaf_page.editor
      raise CorruptDatabase.new("index leaf has no entries", child) unless leaf_editor.page_type.leaf_index? && leaf_editor.cell_count > 0
      last = leaf_editor.cell_count - 1
      insert_into(interior, index.to_u16, with_child(left_child, leaf_editor.cell(last)))
      leaf_editor.remove_cell(last)
      balance(predecessor_path, leaf_page, interior) if underfull?(leaf_editor)
      if predecessor_path.size > depth
        predecessor_path.pop(predecessor_path.size - depth)
        balance(predecessor_path, interior)
      end
      true
    end

    # The first entry whose leading *count* values are at least *prefix*,
    # or nil when every entry is smaller.
    def index_first_at_least(root : UInt32, prefix : Array(Value), count : Int32, comparator : KeyComparator) : Array(Value)?
      first_at_least(root, prefix, count, comparator, 0)
    end

    private def first_at_least(page_number : UInt32, prefix : Array(Value), count : Int32, comparator : KeyComparator, depth : Int32) : Array(Value)?
      raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", page_number) if depth >= Limits::MAX_BTREE_DEPTH
      page = BTreePage.read(@pager, page_number)
      page.corrupt("#{page.page_type} page in an index b-tree") if page.page_type.table?
      low = 0
      high = page.cell_count
      found = nil
      while low < high
        middle = (low + high) // 2
        entry = entry_record(page, middle)
        if comparator.compare(entry, prefix, count) < 0
          low = middle + 1
        else
          high = middle
          found = entry
        end
      end
      unless page.page_type.leaf?
        child = low < page.cell_count ? page.left_child(low) : page.right_child
        if deeper = first_at_least(child, prefix, count, comparator, depth + 1)
          return deeper
        end
      end
      low < page.cell_count ? (found || entry_record(page, low)) : nil
    end

    private def seek_key(root : UInt32, key : Array(Value), comparator : KeyComparator) : {Array(PathEntry), UInt32, Int32, Bool, Bool}
      path = @scratch.path
      page_number = root
      Limits::MAX_BTREE_DEPTH.times do
        page = BTreePage.read(@pager, page_number)
        page.corrupt("#{page.page_type} page in an index b-tree") if page.page_type.table?
        low = 0
        high = page.cell_count
        equal = false
        while low < high
          middle = (low + high) // 2
          # A key kept wholly on the page is read in place (the common
          # case); any other goes through the overflow chain and its checks.
          payload = page.local_index_payload(middle) || PayloadReader.read(@pager, page, page.payload(middle))
          result = comparator.compare_record(payload, key) || comparator.compare(Record.decode(payload, @encoding, page.number), key)
          if result < 0
            low = middle + 1
          else
            high = middle
            equal = result == 0
          end
        end
        equal = false unless low < page.cell_count
        return {path, page_number, low, equal, page.page_type.leaf?} if equal || page.page_type.leaf?
        path << {page_number, low}
        page_number = low < page.cell_count ? page.left_child(low) : page.right_child
      end
      raise CorruptDatabase.new("b-tree is deeper than #{Limits::MAX_BTREE_DEPTH} pages", root)
    end

    private def entry_record(page : BTreePage, index : Int32) : Array(Value)
      Record.decode(PayloadReader.read(@pager, page, page.payload(index)), @encoding, page.number)
    end

    # --- Cells and overflow chains ----------------------------------------

    # A leaf cell holding *payload*: its size, the rowid for a table leaf,
    # the bytes kept on the page and, when it spills, the first page of the
    # overflow chain that holds the rest.
    #
    # With *scratch*, the cell is borrowed from the scratch space (inside a
    # change that returns it).
    def build_cell(page_type : PageType, payload : Bytes, rowid : Int64 = 0_i64, *, scratch : Bool = false) : Bytes
      table_leaf = page_type.leaf_table?
      local = PageEditor.local_payload_size(usable, payload.size.to_i64, table_leaf)
      header = Varint.size(payload.size.to_i64) + (table_leaf ? Varint.size(rowid) : 0)
      spills = local < payload.size
      size = header + local + (spills ? 4 : 0)
      cell = scratch ? @scratch.page(size) : Bytes.new(size)
      position = Varint.encode(payload.size.to_i64, cell, 0)
      position += Varint.encode(rowid, cell, position) if table_leaf
      (cell + position).copy_from(payload.to_unsafe, local)
      put_u32(cell, position + local, write_overflow(payload, local)) if spills
      cell
    end

    # An interior table cell: the left child and the largest rowid in it.
    def interior_table_cell(child : UInt32, rowid : Int64) : Bytes
      cell = Bytes.new(4 + Varint.size(rowid))
      put_u32(cell, 0, child)
      Varint.encode(rowid, cell, 4)
      cell
    end

    private def with_child(child : UInt32, content : Bytes) : Bytes
      cell = Bytes.new(4 + content.size)
      put_u32(cell, 0, child)
      (cell + 4).copy_from(content.to_unsafe, content.size)
      cell
    end

    private def write_overflow(payload : Bytes, from : Int32) : UInt32
      first = 0_u32
      previous = nil
      position = from
      capacity = usable - 4
      page_number = 0_u32
      while position < payload.size
        # fillInCell asks for each page near the one before it.
        page_number = @pager.allocate_page(page_number)
        buffer = @pager.page_for_write(page_number)
        # fillInCell writes the next-page pointer (0 until the next page
        # exists) and the chunk; the rest of the page keeps its bytes.
        put_u32(buffer, 0, 0_u32)
        if previous
          put_u32(previous, 0, page_number)
        else
          first = page_number
        end
        chunk = Math.min(capacity, payload.size - position)
        (buffer + 4).copy_from((payload + position).to_unsafe, chunk)
        previous = buffer
        position += chunk
      end
      first
    end

    # Writes *payload* over the payload of cell *index* on *page_number*
    # when the old payload has the same size, as btreeOverwriteCell does:
    # the bytes kept on the page first, then each overflow page in chain
    # order. Returns false, changing nothing, when the sizes differ.
    # A cell index is below 65,536 (a page holds fewer cells than bytes).
    private def overwrite_payload(page_number : UInt32, page_type : PageType, index : UInt16, payload : Bytes) : Bool
      editor = PageEditor.new(@pager.read_page(page_number), page_number, usable)
      cell_offset = editor.cell_offset(index.to_i32)
      cell = editor.cell(index.to_i32)
      start = page_type.interior_index? ? 4 : 0
      size, length = Varint.decode(cell, start)
      return false unless size == payload.size
      position = start + length
      if page_type.leaf_table?
        _rowid, rowid_length = Varint.decode(cell, position)
        position += rowid_length
      end
      local = PageEditor.local_payload_size(usable, size, page_type.leaf_table?)
      next_page = local < size ? get_u32(cell, position + local) : 0_u32
      overwrite_content(page_number, (cell_offset + position).to_u16, payload, 0_u32, local.to_u16)
      written = local.to_u32
      capacity = (usable - 4).to_u32
      total = payload.size.to_u32
      while written < total
        raise CorruptDatabase.new("overflow chain ends early", page_number) if next_page == 0
        @pager.check_page_number(next_page)
        following = get_u32(@pager.read_page(next_page), 0)
        amount = Math.min(capacity, total - written)
        overwrite_content(next_page, 4_u16, payload, written, amount.to_u16)
        written += amount
        next_page = following
      end
      true
    end

    # Copies *amount* bytes of *payload* from *from* to *at* on
    # *page_number*, changing the page only when the bytes there differ
    # (btreeOverwriteContent compares before sqlite3PagerWrite), so a row
    # rewritten with its own bytes leaves the page clean and unjournaled.
    # *at* and *amount* fall within one page (below 65,536 bytes); *from* is
    # an offset into a payload (below 2^31 bytes).
    private def overwrite_content(page_number : UInt32, at : UInt16, payload : Bytes, from : UInt32, amount : UInt16) : Nil
      source = payload[from, amount]
      return if @pager.read_page(page_number)[at, amount] == source
      (@pager.page_for_write(page_number) + at).copy_from(source.to_unsafe, amount)
    end

    # Whether *cell* keeps part of its payload on overflow pages.
    private def spills?(cell : Bytes, page_type : PageType) : Bool
      start = page_type.interior_index? ? 4 : 0
      size, _length = Varint.decode(cell, start)
      PageEditor.local_payload_size(usable, size, page_type.leaf_table?) < size
    end

    # Releases the overflow chain of *cell*, if it has one.
    def free_overflow(cell : Bytes, page_type : PageType) : Nil
      start = page_type.interior_index? ? 4 : 0
      size, length = Varint.decode(cell, start)
      position = start + length
      if page_type.leaf_table?
        _rowid, rowid_length = Varint.decode(cell, position)
        position += rowid_length
      end
      local = PageEditor.local_payload_size(usable, size, page_type.leaf_table?)
      return unless local < size
      next_page = get_u32(cell, position + local)
      pages = ((size - local + usable - 5) // (usable - 4)).to_i32
      pages.times do
        raise CorruptDatabase.new("overflow chain ends early") if next_page == 0
        @pager.check_page_number(next_page)
        following = get_u32(@pager.read_page(next_page), 0)
        @pager.free_page(next_page)
        next_page = following
      end
    end

    # --- Balancing --------------------------------------------------------

    private def load_node(page_number : UInt32) : TreeNode
      data = @pager.read_page(page_number)
      editor = PageEditor.new(data, page_number, usable, @pager.fast_secure?)
      type = editor.page_type
      list_of_cells = editor.list_of_cells(@scratch.page(data.size), @scratch.cell_list)
      TreeNode.new(page_number, type, list_of_cells, type.interior? ? editor.right_child : 0_u32)
    end

    # The page *page_number*, made writable, to change in place.
    private def open_page(page_number : UInt32) : BalancePage
      BalancePage.new(PageEditor.new(@pager.page_for_write(page_number), page_number, usable, @pager.fast_secure?))
    end

    # insertCell: *cell* becomes cell *index* of *page* when the page has
    # room and no cell is waiting; otherwise a copy of it waits for
    # balancing.
    private def insert_into(page : BalancePage, index : UInt16, cell : Bytes) : Nil
      waiting = page.list_of_waiting_cells
      return if waiting.empty? && page.editor.insert_cell(index.to_i32, cell)
      waiting << {index, cell.dup}
    end

    # Whether *editor*'s page is more than two thirds free, when btree.c
    # balances a page that holds no waiting cell.
    private def underfull?(editor : PageEditor) : Bool
      editor.free_space * 3 > usable * 2
    end

    # balance: from *page* at the end of *path* upward, each page that has
    # cells waiting or is more than two thirds free is balanced with its
    # siblings under its parent, and then the parent is checked. A root
    # with waiting cells moves its content into a new child first
    # (balance_deeper); a root is never balanced for being underfull. A
    # table leaf whose one waiting cell is its new last row, under a
    # parent other than page 1 that it is the right child of, gets a new
    # right sibling holding that row (balance_quick). *held* is a page of
    # the path already open with waiting cells (an index entry moved up
    # from its leaf). Stops at the first page that needs nothing; *path*
    # then leads to that page.
    private def balance(path : Array(PathEntry), page : BalancePage, held : BalancePage? = nil, *, bulk : Bool = false) : Nil
      loop do
        waiting = page.list_of_waiting_cells
        return if waiting.empty? && !underfull?(page.editor)
        if path.empty?
          return if waiting.empty?
          child = balance_deeper(page)
          path << {page.number, 0}
          page = child
          next
        end
        parent_number, child_index = path.pop
        parent = held && held.number == parent_number ? held : open_page(parent_number)
        if page.editor.page_type.leaf_table? && waiting.size == 1 && waiting[0][0] == page.editor.cell_count &&
           parent_number != 1 && parent.editor.cell_count == child_index
          balance_quick(parent, page)
        else
          balance_nonroot(parent, child_index, page, path.empty?, bulk)
        end
        waiting.clear
        page = parent
      end
    end

    # balance_deeper: the root's content, waiting cells included, moves to a
    # new child page, and the root becomes an empty interior page whose
    # right child it is.
    private def balance_deeper(root : BalancePage) : BalancePage
      child = open_page(@pager.allocate_page(root.number))
      root.editor.copy_node_content_to(child.editor)
      child.list_of_waiting_cells.concat(root.list_of_waiting_cells)
      root.list_of_waiting_cells.clear
      type = root.editor.page_type
      root.editor.zero_page(type.table? ? PageType::InteriorTable : PageType::InteriorIndex)
      root.editor.right_child = child.number
      child
    end

    # balance_quick: a row appended past the end of the rightmost leaf goes
    # to a new right sibling of its own, leaving the full leaf full, as
    # SQLite does for ascending inserts. The divider (the leaf's largest
    # rowid) goes after the parent's last cell.
    private def balance_quick(parent : BalancePage, leaf : BalancePage) : Nil
      new_page = open_page(@pager.allocate_page)
      new_page.editor.zero_page(PageType::LeafTable)
      new_page.editor.rebuild_cells({padded(leaf.list_of_waiting_cells[0][1])})
      last_rowid = cell_rowid(leaf.editor.cell(leaf.editor.cell_count - 1))
      insert_into(parent, parent.editor.cell_count.to_u16, interior_table_cell(leaf.number, last_rowid))
      parent.editor.right_child = new_page.number
    end

    # *cell* as a page stores it: at least four bytes.
    private def padded(cell : Bytes) : Bytes
      return cell if cell.size >= PageEditor::MIN_CELL_SPACE
      copy = Bytes.new(PageEditor::MIN_CELL_SPACE)
      copy.copy_from(cell.to_unsafe, cell.size)
      copy
    end

    # The bytes the cell at *offset* of *page_bytes* (a copy of *editor*'s
    # page) takes, at least four. Both fit a 65,536-byte page.
    private def cell_space(page_bytes : Bytes, editor : PageEditor, offset : UInt32, type : PageType) : UInt32
      size = Math.max(PageEditor::MIN_CELL_SPACE, PageEditor.cell_content_size(page_bytes, offset.to_i32, type, usable, editor.number)).to_u32
      raise CorruptDatabase.new("cell at #{offset} runs past the usable size", editor.number) if offset + size > usable
      size
    end

    # A copy of *bytes* in the scratch space.
    private def scratch_copy(bytes : Bytes) : Bytes
      copy = @scratch.page(bytes.size)
      copy.copy_from(bytes.to_unsafe, bytes.size)
      copy
    end

    # SQLite's sorted refill takes at most one divider, ordinary writes
    # take two. The last child uses the dividers immediately to its left.
    private def sibling_dividers(child : UInt16, available : UInt16, bulk : Bool) : {UInt16, UInt8}
      return {0_u16, available.to_u8} if available < 2
      count = bulk ? 1_u8 : 2_u8
      return {0_u16, count} if child == 0
      first = child == available ? available - count : child - 1_u16
      {first, count}
    end

    # balance_nonroot, step for step: the child at *parent_index* of
    # *parent* (*page*, perhaps holding waiting cells) and up to two
    # neighbors give up their cells and the dividers between them; the
    # cells are spread over as many pages as they need, filled left to
    # right and then evened out right to left; the old pages are reused and
    # new ones allocated, and the page numbers are handed out in ascending
    # order; the dividers go back into *parent* (waiting there when they do
    # not fit); each page is edited in place (only the cells that leave or
    # join it move) or rebuilt when that fails. Under a *root* parent left
    # without cells, the one remaining child's content moves up into the
    # root.
    private def balance_nonroot(parent : BalancePage, parent_index : Int32, page : BalancePage, root : Bool, bulk : Bool) : Nil
      parent_editor = parent.editor
      parent_waiting = parent.list_of_waiting_cells
      waiting_count = parent_waiting.size
      first, count = sibling_dividers(parent_index.to_u16, (waiting_count + parent_editor.cell_count).to_u16, bulk)
      first_divider = first.to_i32
      sibling_count = count.to_i32
      old_count = sibling_count + 1
      right_index = sibling_count + first_divider - waiting_count
      right_offset = right_index == parent_editor.cell_count ? nil : parent_editor.cell_offset(right_index)
      page_number = right_offset ? get_u32(parent_editor.data, right_offset) : parent_editor.right_child
      list_of_old = StaticArray(BalancePage?, 3).new(nil)
      list_of_dividers = StaticArray(Bytes, 2).new(Bytes.empty)
      position = old_count - 1
      loop do
        list_of_old[position] = page_number == page.number ? page : BalancePage.new(PageEditor.new(@pager.read_page(page_number), page_number, usable, @pager.fast_secure?))
        break if position == 0
        position -= 1
        if !parent_waiting.empty? && position + first_divider == parent_waiting[0][0]
          divider = parent_waiting[0][1]
          parent_waiting.clear
          waiting_count = 0
        else
          index = position + first_divider - waiting_count
          offset = parent_editor.cell_offset(index)
          divider = scratch_copy(parent_editor.data[offset, cell_space(parent_editor.data, parent_editor, offset.to_u32, parent_editor.page_type)])
          parent_editor.remove_cell(index)
        end
        page_number = get_u32(divider, 0)
        list_of_dividers[position] = divider
      end
      list_of_pages = StaticArray(BalancePage, 3).new { |slot| list_of_old[slot] || page }
      type = list_of_pages[0].editor.page_type
      leaf_correction = type.leaf? ? 4 : 0
      leaf_data = type.leaf_table?
      run = @cell_run
      run.clear
      list_of_old_counts = StaticArray(Int32, 5).new(0)
      list_of_snapshots = StaticArray(Bytes, 3).new(Bytes.empty)
      old_count.times do |slot|
        old = list_of_pages[slot]
        editor = old.editor
        if editor.page_type != type
          raise CorruptDatabase.new("#{editor.page_type} page beside a #{type} page", editor.number)
        end
        snapshot = scratch_copy(editor.data)
        list_of_snapshots[slot] = snapshot
        count = editor.cell_count
        waiting = old.list_of_waiting_cells
        limit = waiting.empty? ? count : waiting[0][0].to_i32
        raise CorruptDatabase.new("waiting cell past the page's cells", editor.number) if limit > count
        limit.times { |index| add_page_cell(run, snapshot, editor, index.to_u16, type, slot.to_u8) }
        waiting.each { |_index, cell| run.add(padded(cell), -1_i8, 0_u16) }
        limit.upto(count - 1) { |index| add_page_cell(run, snapshot, editor, index.to_u16, type, slot.to_u8) }
        list_of_old_counts[slot] = run.size
        next if leaf_data || slot >= old_count - 1
        divider = list_of_dividers[slot]
        cell_size = Math.max(divider.size - leaf_correction, PageEditor::MIN_CELL_SPACE)
        cell = @scratch.page(cell_size)
        cell.to_unsafe.clear(cell_size)
        cell.copy_from((divider + leaf_correction).to_unsafe, divider.size - leaf_correction)
        put_u32(cell, 0, editor.right_child) unless type.leaf?
        run.add(cell, -1_i8, 0_u16)
      end
      total = run.size

      # Fill the pages left to right from their old contents, then move
      # cells right while the right page gains by it.
      usable_space = usable - 12 + leaf_correction
      list_of_sizes = StaticArray(Int32, 5).new(0)
      list_of_new_counts = StaticArray(Int32, 5).new(0)
      old_count.times do |slot|
        old = list_of_pages[slot]
        list_of_sizes[slot] = usable_space - old.editor.free_space
        old.list_of_waiting_cells.each { |_index, cell| list_of_sizes[slot] += 2 + Math.max(PageEditor::MIN_CELL_SPACE, cell.size) }
        list_of_new_counts[slot] = list_of_old_counts[slot]
      end
      new_count = old_count
      filling = 0
      while filling < new_count
        while list_of_sizes[filling] > usable_space
          if filling + 1 >= new_count
            new_count = filling + 2
            raise CorruptDatabase.new("balancing needs more than five pages", parent.number) if new_count > 5
            list_of_sizes[new_count - 1] = 0
            list_of_new_counts[new_count - 1] = total
          end
          size = 2 + run.list_of_cells[list_of_new_counts[filling] - 1].size
          list_of_sizes[filling] -= size
          unless leaf_data
            size = list_of_new_counts[filling] < total ? 2 + run.list_of_cells[list_of_new_counts[filling]].size : 0
          end
          list_of_sizes[filling + 1] += size
          list_of_new_counts[filling] -= 1
        end
        while list_of_new_counts[filling] < total
          size = 2 + run.list_of_cells[list_of_new_counts[filling]].size
          break if list_of_sizes[filling] + size > usable_space
          list_of_sizes[filling] += size
          list_of_new_counts[filling] += 1
          unless leaf_data
            size = list_of_new_counts[filling] < total ? 2 + run.list_of_cells[list_of_new_counts[filling]].size : 0
          end
          list_of_sizes[filling + 1] -= size
        end
        if list_of_new_counts[filling] >= total
          new_count = filling + 1
        elsif list_of_new_counts[filling] <= (filling > 0 ? list_of_new_counts[filling - 1] : 0)
          raise CorruptDatabase.new("a balanced page would hold no cells", parent.number)
        end
        filling += 1
      end
      (new_count - 1).downto(1) do |right|
        size_right = list_of_sizes[right]
        size_left = list_of_sizes[right - 1]
        last_left = list_of_new_counts[right - 1] - 1
        first_right = last_left + 1 - (leaf_data ? 1 : 0)
        loop do
          size_last = run.list_of_cells[last_left].size
          size_first = run.list_of_cells[first_right].size
          # A bulk cursor leaves the left page packed as soon as the
          # right sibling has a cell of its own.
          break if size_right != 0 && (bulk || size_right + size_first + 2 > size_left - (size_last + (right == new_count - 1 ? 0 : 2)))
          size_right += size_first + 2
          size_left -= size_last + 2
          list_of_new_counts[right - 1] = last_left
          last_left -= 1
          first_right -= 1
          break if last_left < 0
        end
        list_of_sizes[right] = size_right
        list_of_sizes[right - 1] = size_left
        if list_of_new_counts[right - 1] <= (right > 1 ? list_of_new_counts[right - 2] : 0)
          raise CorruptDatabase.new("a balanced page would hold no cells", parent.number)
        end
      end

      # The old pages are reused in order and new pages allocated near the
      # previous one; each is worked on in a copy and written back under
      # its final page number.
      list_of_buffers = StaticArray(Bytes, 5).new(Bytes.empty)
      list_of_numbers = StaticArray(UInt32, 5).new(0_u32)
      nearby = list_of_pages[0].number
      new_count.times do |slot|
        if slot < old_count
          number = list_of_pages[slot].number
          @pager.page_for_write(number)
          list_of_buffers[slot] = scratch_copy(list_of_snapshots[slot])
        else
          number = @pager.allocate_page(bulk ? 1_u32 : nearby)
          nearby = number
          buffer = scratch_copy(@pager.page_for_write(number))
          PageEditor.new(buffer, number, usable, @pager.fast_secure?).zero_page(type)
          list_of_buffers[slot] = buffer
          list_of_old_counts[slot] = total
        end
        list_of_numbers[slot] = number
      end
      (new_count - 1).times do |slot|
        best = slot
        (slot + 1).upto(new_count - 1) { |other| best = other if list_of_numbers[other] < list_of_numbers[best] }
        next if best == slot
        list_of_numbers[slot], list_of_numbers[best] = list_of_numbers[best], list_of_numbers[slot]
      end
      last_number = list_of_numbers[new_count - 1]
      if offset = right_offset
        put_u32(parent_editor.data, offset, last_number)
      else
        parent_editor.right_child = last_number
      end
      if type.interior? && old_count != new_count
        source = new_count > old_count ? list_of_buffers[old_count - 1] : list_of_snapshots[old_count - 1]
        (list_of_buffers[new_count - 1] + 8).copy_from((source + 8).to_unsafe, 4)
      end

      # The dividers between the new pages go into the parent.
      (new_count - 1).times do |slot|
        index = list_of_new_counts[slot]
        cell = run.list_of_cells[index]
        number = list_of_numbers[slot]
        divider = if type.interior?
                    (list_of_buffers[slot] + 8).copy_from(cell.to_unsafe, 4)
                    with_child(number, cell[4, cell.size - 4])
                  elsif leaf_data
                    interior_table_cell(number, cell_rowid(run.list_of_cells[index - 1]))
                  else
                    size = cell.size
                    size = PageEditor.cell_content_size(cell, 0, PageType::LeafIndex, usable, number) if size == PageEditor::MIN_CELL_SPACE
                    with_child(number, cell[0, size])
                  end
        insert_into(parent, (first_divider + slot).to_u16, divider)
      end

      # Each page is changed once, in an order that reads every cell before
      # its old page gives up its space: pages losing cells to the right
      # first, from the right, then the rest from the left.
      list_of_done = StaticArray(Bool, 5).new(false)
      (1 - new_count).upto(new_count - 1) do |step|
        slot = step.abs
        next if list_of_done[slot]
        next unless step >= 0 || list_of_old_counts[slot - 1] >= list_of_new_counts[slot - 1]
        if slot == 0
          old_first = new_first = 0
          cell_count = list_of_new_counts[0]
        else
          old_first = slot < old_count ? list_of_old_counts[slot - 1] + (leaf_data ? 0 : 1) : total
          new_first = list_of_new_counts[slot - 1] + (leaf_data ? 0 : 1)
          cell_count = list_of_new_counts[slot] - new_first
        end
        list_of_waiting_cells = slot < old_count ? list_of_pages[slot].list_of_waiting_cells : NO_WAITING_CELLS
        editor = PageEditor.new(list_of_buffers[slot], list_of_numbers[slot], usable, @pager.fast_secure?)
        editor.edit(run, slot.to_i8, old_first.to_u16, new_first.to_u16, cell_count.to_u16, list_of_waiting_cells)
        list_of_done[slot] = true
      end

      shallower = root && parent_editor.cell_count == 0 && parent_editor.header_offset <= usable_space - list_of_sizes[0]
      if shallower
        first = PageEditor.new(list_of_buffers[0], list_of_numbers[0], usable, @pager.fast_secure?)
        first.defragment
        first.copy_node_content_to(parent_editor)
      end
      new_count.times do |slot|
        @pager.page_for_write(list_of_numbers[slot]).copy_from(list_of_buffers[slot].to_unsafe, list_of_buffers[slot].size)
      end
      @pager.free_page(list_of_numbers[0]) if shallower
      new_count.upto(old_count - 1) { |slot| @pager.free_page(list_of_pages[slot].number) }
    end

    # The waiting cells of a new page: none. Only read.
    NO_WAITING_CELLS = [] of {UInt16, Bytes}

    # Adds cell *index* of *editor* to *run*, read from *snapshot* (a copy
    # of the page at position *slot*, 0 to 2, among the old pages).
    private def add_page_cell(run : CellRun, snapshot : Bytes, editor : PageEditor, index : UInt16, type : PageType, slot : UInt8) : Nil
      offset = editor.cell_offset(index.to_i32)
      run.add(snapshot[offset, cell_space(snapshot, editor, offset.to_u32, type)], slot.to_i8, offset.to_u16)
    end

    # The rowid of a table leaf cell.
    private def cell_rowid(cell : Bytes) : Int64
      _size, length = Varint.decode(cell, 0)
      rowid, _rowid_length = Varint.decode(cell, length)
      rowid
    end

    private def get_u32(bytes : Bytes, offset : Int32) : UInt32
      (bytes[offset].to_u32 << 24) | (bytes[offset + 1].to_u32 << 16) | (bytes[offset + 2].to_u32 << 8) | bytes[offset + 3]
    end

    private def put_u32(bytes : Bytes, offset : Int32, value : UInt32) : Nil
      bytes[offset] = (value >> 24).to_u8!
      bytes[offset + 1] = (value >> 16).to_u8!
      bytes[offset + 2] = (value >> 8).to_u8!
      bytes[offset + 3] = value.to_u8!
    end
  end
end
