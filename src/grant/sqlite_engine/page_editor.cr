module Grant::SQLiteEngine
  # Changes the cells of one b-tree page in place (fileformat2.html §1.6):
  # the cell pointer array, the cell content area growing down from the end
  # of the page, freeblocks (a chain of free spans of 4 bytes or more) and
  # fragmented bytes (free spans of 1 to 3 bytes). Ported from btree.c's
  # allocateSpace, pageFindSlot, freeSpace and defragmentPage.
  struct PageEditor
    # btree.c refuses to add fragments past this count and defragments.
    MAX_FRAGMENTED_BYTES = 60

    # The smallest space a cell takes (btree.c pads shorter cells to 4).
    MIN_CELL_SPACE = 4

    getter data : Bytes
    getter number : UInt32
    getter usable_size : Int32
    getter header_offset : Int32

    # *fast_secure* is BTS_FAST_SECURE (PRAGMA secure_delete 1 or FAST):
    # the bytes of a removed cell, and the body of a page emptied by
    # `#zero_page`, are zeroed.
    def initialize(@data : Bytes, @number : UInt32, @usable_size : Int32, @fast_secure : Bool = false)
      @header_offset = @number == 1 ? DatabaseHeader::SIZE : 0
    end

    # Bytes the header of a page of *page_type* takes.
    def self.header_size(page_type : PageType) : Int32
      page_type.interior? ? 12 : 8
    end

    # Content bytes and pointers a page can hold.
    def self.capacity(page_number : UInt32, page_type : PageType, usable_size : Int32) : Int32
      usable_size - (page_number == 1 ? DatabaseHeader::SIZE : 0) - header_size(page_type)
    end

    # Bytes a cell of *content_size* bytes takes on a page, with its pointer.
    def self.cost(content_size : Int32) : Int32
      Math.max(MIN_CELL_SPACE, content_size) + 2
    end

    # fileformat2.html §1.6: bytes of a payload of *size* kept on the page.
    def self.local_payload_size(usable_size : Int32, size : Int64, table_leaf : Bool) : Int32
      usable = usable_size.to_i64
      max_local = table_leaf ? usable - 35 : ((usable - 12) * 64 // 255) - 23
      return size.to_i32 if size <= max_local
      min_local = ((usable - 12) * 32 // 255) - 23
      spill_local = min_local + ((size - min_local) % (usable - 4))
      (spill_local <= max_local ? spill_local : min_local).to_i32
    end

    # Content bytes of a cell starting at *offset* of *bytes*: its header
    # varints, local payload and overflow pointer, without padding.
    def self.cell_content_size(bytes : Bytes, offset : Int32, page_type : PageType, usable_size : Int32, page_number : UInt32) : Int32
      limit = Math.min(bytes.size, usable_size)
      if page_type.interior_table?
        _key, length = Varint.decode(bytes, offset + 4, limit)
        raise CorruptDatabase.new("cell varint runs past the usable size", page_number) if length == 0
        return 4 + length
      end
      start = page_type.interior_index? ? offset + 4 : offset
      size, size_length = Varint.decode(bytes, start, limit)
      raise CorruptDatabase.new("cell varint runs past the usable size", page_number) if size_length == 0
      raise CorruptDatabase.new("cell payload size #{size} is out of range", page_number) if size < 0 || size > Int32::MAX
      header = start - offset + size_length
      if page_type.leaf_table?
        _rowid, rowid_length = Varint.decode(bytes, offset + header, limit)
        raise CorruptDatabase.new("cell varint runs past the usable size", page_number) if rowid_length == 0
        header += rowid_length
      end
      local = local_payload_size(usable_size, size, page_type.leaf_table?)
      header + local + (local < size ? 4 : 0)
    end

    def page_type : PageType
      type = PageType.from_value?(@data[@header_offset])
      raise CorruptDatabase.new("page type #{@data[@header_offset]} is not 2, 5, 10 or 13", @number) unless type
      type
    end

    # Writes an empty page header of *page_type*.
    def initialize_page(page_type : PageType) : Nil
      header_size = PageEditor.header_size(page_type)
      (@data + @header_offset).to_unsafe.clear(header_size)
      @data[@header_offset] = page_type.value
      set_content_start(@usable_size)
    end

    def cell_count : Int32
      u16(@header_offset + 3)
    end

    def right_child : UInt32
      u32(@header_offset + 8)
    end

    def right_child=(page_number : UInt32) : UInt32
      put_u32(@header_offset + 8, page_number)
      page_number
    end

    def cell_offset(index : Int32) : Int32
      offset = u16(pointer_array_offset + index * 2)
      raise CorruptDatabase.new("cell #{index} pointer #{offset} is outside the page", @number) if offset < pointer_array_end || offset >= @usable_size
      offset
    end

    # The content bytes of cell *index* (a view into the page).
    def cell(index : Int32) : Bytes
      offset = cell_offset(index)
      size = PageEditor.cell_content_size(@data, offset, page_type, @usable_size, @number)
      raise CorruptDatabase.new("cell #{index} runs past the usable size", @number) if offset + size > @usable_size
      @data[offset, size]
    end

    # Copies of every cell, in order: slices of one copy of the page, so a
    # page of many small cells costs one allocation (as balance_nonroot
    # copies cells into one scratch buffer).
    def list_of_cells : Array(Bytes)
      list_of_cells(@data.dup, [] of Bytes)
    end

    # Every cell, in order, as slices of *copy* (which receives the page)
    # appended to *list*: a caller that keeps scratch buffers copies a page
    # without allocating.
    def list_of_cells(copy : Bytes, list : Array(Bytes)) : Array(Bytes)
      type = page_type
      count = cell_count
      pointers = @header_offset + PageEditor.header_size(type)
      pointers_end = pointers + count * 2
      raise CorruptDatabase.new("cell pointer array runs past the usable size", @number) if pointers_end > Math.min(@usable_size, @data.size)
      copy.copy_from(@data.to_unsafe, @data.size)
      data = @data
      # The copy holds the whole page (copy_from checked its size), and each
      # cell below is checked to end inside the usable size, so its view is
      # made without a second bounds check.
      limit = Math.min(@usable_size, @data.size)
      copy_start = copy.to_unsafe
      # A leaf index cell whose payload size fits one varint byte and stays
      # on the page is that byte and the payload (the common case).
      index_leaf = type.leaf_index?
      max_local = ((@usable_size - 12) * 64 // 255) - 23
      count.times do |index|
        at = pointers + index * 2
        offset = (data.unsafe_fetch(at).to_i32 << 8) | data.unsafe_fetch(at + 1)
        if offset < pointers_end || offset >= @usable_size
          raise CorruptDatabase.new("cell #{index} pointer #{offset} is outside the page", @number)
        end
        first = data.unsafe_fetch(offset)
        size = if index_leaf && first < 0x80 && first <= max_local
                 1 + first.to_i32
               else
                 PageEditor.cell_content_size(data, offset, type, @usable_size, @number)
               end
        raise CorruptDatabase.new("cell #{index} runs past the usable size", @number) if offset + size > limit
        list << Slice.new(copy_start + offset, size)
      end
      list
    end

    # Free bytes: the gap between the pointer array and the content area,
    # the freeblocks and the fragments (btreeComputeFreeSpace, C's nFree).
    # Raises unless the freeblocks lie in the content area in ascending
    # order, each of 4 bytes or more and at least 4 bytes past the one
    # before, and the total fits the page.
    def free_space : Int32
      first_free = pointer_array_end
      top = content_start
      total = top + @data[@header_offset + 7]
      block = freeblock_at(first_freeblock_pointer)
      if block != 0
        raise CorruptDatabase.new("freeblock #{block} lies above the content area", @number) if block < top
        loop do
          size = u16(block.to_u32 + 2)
          raise CorruptDatabase.new("freeblock #{block} of #{size} bytes is shorter than 4", @number) if size < 4
          total += size
          following = freeblock_at(block)
          if following == 0
            raise CorruptDatabase.new("freeblock #{block} runs past the usable size", @number) if block.to_u32 + size > @usable_size
            break
          end
          raise CorruptDatabase.new("freeblocks are out of order", @number) if following < block.to_u32 + size + 4
          block = following
        end
      end
      unless first_free <= total <= @usable_size
        raise CorruptDatabase.new("the free space does not fit the page", @number)
      end
      total - first_free
    end

    # Inserts *content* as cell *index*. Returns false, changing nothing,
    # when the page lacks the room.
    def insert_cell(index : Int32, content : Bytes) : Bool
      space = Math.max(MIN_CELL_SPACE, content.size)
      return false if free_space < space + 2
      offset = allocate_space(space)
      (@data + offset).copy_from(content.to_unsafe, content.size)
      (@data + offset + content.size).to_unsafe.clear(space - content.size) if space > content.size
      count = cell_count
      pointers = pointer_array_offset
      (@data + pointers + index * 2 + 2).move_from((@data + pointers + index * 2).to_unsafe, (count - index) * 2) if index < count
      put_u16(pointers + index * 2, offset)
      put_u16(@header_offset + 3, count + 1)
      true
    end

    # Removes cell *index*, returning its space to the page.
    def remove_cell(index : Int32) : Nil
      offset = cell_offset(index)
      space = Math.max(MIN_CELL_SPACE, PageEditor.cell_content_size(@data, offset, page_type, @usable_size, @number))
      count = cell_count
      pointers = pointer_array_offset
      # dropCell: the cell's space goes back to the page first (and is
      # zeroed under secure_delete), even when it is the last cell.
      free_space_at(offset, space)
      (@data + pointers + index * 2).move_from((@data + pointers + index * 2 + 2).to_unsafe, (count - index - 1) * 2) if index < count - 1
      put_u16(@header_offset + 3, count - 1)
      if count == 1
        # An emptied page starts over with one free gap.
        put_u16(@header_offset + 1, 0)
        @data[@header_offset + 7] = 0_u8
        set_content_start(@usable_size)
      end
    end

    # defragmentPage: packs every cell at the end of the page in cell
    # order, zeroing the gap. When the page holds at most *max_fragments*
    # fragmented bytes and one or two freeblocks (the second the last),
    # only the cells above those freeblocks move up over them, as C does
    # when allocateSpace runs out of gap. The cells are read from a copy of
    # the page on the stack, so packing allocates nothing.
    def defragment(max_fragments : Int32 = -1) : Nil
      type = page_type
      count = cell_count
      pointers = pointer_array_offset
      floor = pointers + count * 2
      limit = Math.min(@usable_size, @data.size)
      raise CorruptDatabase.new("cell pointer array runs past the usable size", @number) if floor > limit
      return if defragment_two_freeblocks?(max_fragments, pointers.to_u16, count.to_u16)
      scratch = uninitialized UInt8[65536]
      raise Error.new("page #{@number} is larger than any SQLite page") if @data.size > scratch.size
      original = scratch.to_slice[0, @data.size]
      original.copy_from(@data.to_unsafe, @data.size)
      index_leaf = type.leaf_index?
      max_local = ((@usable_size - 12) * 64 // 255) - 23
      page = @data.to_unsafe
      top = @usable_size
      count.times do |index|
        at = pointers + index * 2
        offset = (original.unsafe_fetch(at).to_i32 << 8) | original.unsafe_fetch(at + 1)
        if offset < floor || offset >= @usable_size
          raise CorruptDatabase.new("cell #{index} pointer #{offset} is outside the page", @number)
        end
        first = original.unsafe_fetch(offset)
        size = if index_leaf && first < 0x80 && first <= max_local
                 1 + first.to_i32
               else
                 PageEditor.cell_content_size(original, offset, type, @usable_size, @number)
               end
        raise CorruptDatabase.new("cell #{index} runs past the usable size", @number) if offset + size > @usable_size
        space = size < MIN_CELL_SPACE ? MIN_CELL_SPACE : size
        top -= space
        raise Error.new("cells do not fit page #{@number}") if top < floor
        (page + top).copy_from(original.to_unsafe + offset, space)
        page[at] = (top >> 8).to_u8!
        page[at + 1] = top.to_u8!
      end
      @data[@header_offset + 7] = 0_u8
      finish_defragment(top.to_u32, floor.to_u32)
    end

    # defragmentPage's first branch: with one freeblock, or two where the
    # second is the last on the page (its next pointer zero), the content
    # between the top of the content area and each freeblock slides up by
    # the freeblock sizes, and the pointers to the cells it held follow.
    private def defragment_two_freeblocks?(max_fragments : Int32, pointers : UInt16, count : UInt16) : Bool
      pointers = pointers.to_i32
      count = count.to_i32
      return false unless @data[@header_offset + 7].to_i32 <= max_fragments
      first = freeblock_at(first_freeblock_pointer)
      return false if first == 0
      second = freeblock_at(first)
      return false unless second == 0 || u16(second.to_u32) == 0
      size = u16(first.to_u32 + 2)
      second_size = 0_u16
      top = u16(@header_offset + 5)
      raise CorruptDatabase.new("freeblock #{first} lies above the content area", @number) if top >= first
      if second != 0
        raise CorruptDatabase.new("freeblocks overlap", @number) if first.to_u32 + size > second
        second_size = u16(second.to_u32 + 2)
        raise CorruptDatabase.new("freeblock #{second} runs past the usable size", @number) if second.to_u32 + second_size > @usable_size
        (@data + first.to_u32 + size + second_size).move_from((@data + first.to_u32 + size).to_unsafe, second.to_u32 - (first.to_u32 + size))
        size += second_size
      elsif first.to_u32 + size > @usable_size
        raise CorruptDatabase.new("freeblock #{first} runs past the usable size", @number)
      end
      content = top + size
      (@data + content).move_from((@data + top).to_unsafe, first.to_u32 - top)
      count.times do |index|
        at = pointers + index * 2
        offset = u16(at)
        if offset < first
          put_u16(at, offset + size)
        elsif offset < second
          put_u16(at, offset + second_size)
        end
      end
      finish_defragment(content.to_u32, (pointers + count * 2).to_u32)
      true
    end

    # defragment_out: the content area starts at *top* (up to 65,536), no
    # freeblocks are left, and the gap from *floor* is zeroed.
    private def finish_defragment(top : UInt32, floor : UInt32) : Nil
      set_content_start(top.to_i32)
      @data[@header_offset + 1] = 0_u8
      @data[@header_offset + 2] = 0_u8
      (@data + floor).to_unsafe.clear(top - floor)
    end

    # zeroPage: an empty page of *page_type*. Only the header fields
    # change; the rest of the page keeps its bytes, as C leaves them when
    # secure_delete is off, and is zeroed from the header on when it is on.
    def zero_page(page_type : PageType) : Nil
      (@data + @header_offset).to_unsafe.clear(@usable_size - @header_offset) if @fast_secure
      @data[@header_offset] = page_type.value
      (@data + @header_offset + 1).to_unsafe.clear(4)
      @data[@header_offset + 7] = 0_u8
      set_content_start(@usable_size)
    end

    # rebuildPage: the page holds *list_of_cells* in order, the first at
    # the end of the page, each as many bytes as its slice. Bytes between
    # the pointer array and the content area are cleared in ON and FAST.
    def rebuild_cells(list_of_cells : Indexable(Bytes)) : Nil
      pointers = pointer_array_offset
      top = @usable_size
      list_of_cells.each_with_index do |cell, index|
        top -= cell.size
        pointer = pointers + index * 2
        raise CorruptDatabase.new("cells do not fit the page", @number) if top < pointer + 2
        put_u16(pointer, top)
        (@data + top).copy_from(cell.to_unsafe, cell.size)
      end
      put_u16(@header_offset + 1, 0)
      put_u16(@header_offset + 3, list_of_cells.size)
      if @fast_secure
        floor = pointer_array_end
        (@data + floor).to_unsafe.clear(top - floor)
      end
      set_content_start(top)
      @data[@header_offset + 7] = 0_u8
    end

    # editPage: the page, whose cells and *list_of_waiting_cells* (each with
    # the cell index it takes) are cells *old_first* onward of *run*, is
    # changed to hold the *new_count* cells from *new_first*: cells leaving
    # it are freed (only those stored on it, pageFreeArray), cells joining
    # it are placed in freeblocks or the gap (pageInsertArray). When they
    # do not fit, the page is rebuilt. *page_index* is the page's position
    # among the old pages, which `CellRun#list_of_sources` names.
    def edit(run : CellRun, page_index : Int8, old_first : UInt16, new_first : UInt16, new_count : UInt16,
             list_of_waiting_cells : Array({UInt16, Bytes})) : Nil
      # editPage's arithmetic is C's int: differences below go negative.
      old_first = old_first.to_i32
      new_first = new_first.to_i32
      new_count = new_count.to_i32
      pointers = pointer_array_offset
      count = cell_count
      old_end = old_first + count + list_of_waiting_cells.size
      new_end = new_first + new_count
      if old_first < new_first
        shifted = free_cells(run, page_index, old_first.to_u16, (new_first - old_first).to_u16).to_i32
        raise CorruptDatabase.new("more cells shifted off the page than it holds", @number) if shifted > count
        count -= shifted
        (@data + pointers).move_from((@data + pointers + shifted * 2).to_unsafe, count * 2)
      end
      if new_end < old_end
        count -= free_cells(run, page_index, new_end.to_u16, (old_end - new_end).to_u16).to_i32
      end
      floor = pointers + new_count * 2
      top = content_start
      return rebuild_run(run, new_first.to_u16, new_count.to_u16) if top < floor || top > @usable_size
      if new_first < old_first
        added = Math.min(new_count, old_first - new_first)
        (@data + pointers + added * 2).move_from((@data + pointers).to_unsafe, count * 2)
        top = insert_cells(run, floor.to_u32, top.to_u32, pointers.to_u32, new_first.to_u16, added.to_u16).try(&.to_i32)
        return rebuild_run(run, new_first.to_u16, new_count.to_u16) unless top
        count += added
      end
      list_of_waiting_cells.each do |waiting_index, _cell|
        cell_index = old_first + waiting_index.to_i32 - new_first
        next unless 0 <= cell_index < new_count
        at = pointers + cell_index * 2
        (@data + at + 2).move_from((@data + at).to_unsafe, (count - cell_index) * 2) if count > cell_index
        count += 1
        top = insert_cells(run, floor.to_u32, top.to_u32, at.to_u32, (cell_index + new_first).to_u16, 1_u16).try(&.to_i32)
        return rebuild_run(run, new_first.to_u16, new_count.to_u16) unless top
      end
      top = insert_cells(run, floor.to_u32, top.to_u32, (pointers + count * 2).to_u32, (new_first + count).to_u16, (new_count - count).to_u16).try(&.to_i32)
      return rebuild_run(run, new_first.to_u16, new_count.to_u16) unless top
      put_u16(@header_offset + 3, new_count)
      set_content_start(top)
    end

    private def rebuild_run(run : CellRun, first : UInt16, count : UInt16) : Nil
      raise CorruptDatabase.new("a balanced page would hold no cells", @number) if count == 0
      rebuild_cells(Slice.new(run.list_of_cells.to_unsafe + first, count.to_i32, read_only: true))
    end

    # pageFreeArray: returns to the page the space of the cells
    # *first*...*first + count* of *run* that are stored on it (cells of
    # page *page_index* before balancing), merging neighbors before each
    # freeSpace as C does, and returns how many there were.
    private def free_cells(run : CellRun, page_index : Int8, first : UInt16, count : UInt16) : UInt16
      # Freeblock bounds reach 65,536, the end of the largest page.
      list_of_starts = StaticArray(UInt32, 10).new(0_u32)
      list_of_ends = StaticArray(UInt32, 10).new(0_u32)
      pending = 0_u8
      freed = 0_u16
      first.to_i32.upto(first.to_i32 + count.to_i32 - 1) do |index|
        next unless run.list_of_sources[index] == page_index
        start = run.list_of_offsets[index].to_u32
        finish = start + run.list_of_cells[index].size.to_u32
        merged = false
        pending.times do |slot|
          if list_of_starts[slot] == finish
            list_of_starts[slot] = start
            merged = true
            break
          elsif list_of_ends[slot] == start
            list_of_ends[slot] = finish
            merged = true
            break
          end
        end
        unless merged
          if pending >= 10
            pending.times { |slot| free_space_at(list_of_starts[slot].to_i32, (list_of_ends[slot] - list_of_starts[slot]).to_i32) }
            pending = 0_u8
          end
          list_of_starts[pending] = start
          list_of_ends[pending] = finish
          raise CorruptDatabase.new("cell runs past the usable size", @number) if finish > @usable_size
          pending += 1
        end
        freed += 1
      end
      pending.times { |slot| free_space_at(list_of_starts[slot].to_i32, (list_of_ends[slot] - list_of_starts[slot]).to_i32) }
      freed
    end

    # pageInsertArray: places cells *first*...*first + count* of *run* in a
    # freeblock that fits or at the top of the gap above *floor*, writing
    # their pointers from *pointer*. Returns the new top of the content
    # area, or nil when a cell does not fit.
    # Offsets reach 65,536, the end of the largest page.
    private def insert_cells(run : CellRun, floor : UInt32, top : UInt32, pointer : UInt32, first : UInt16, count : UInt16) : UInt32?
      first.to_i32.upto(first.to_i32 + count.to_i32 - 1) do |index|
        cell = run.list_of_cells[index]
        size = cell.size.to_u32
        slot = (@data[1] == 0 && @data[2] == 0) ? nil : find_slot(size.to_i32)
        unless slot
          return if top < floor || top - floor < size
          top -= size
          slot = top.to_i32
        end
        (@data + slot).move_from(cell.to_unsafe, size)
        put_u16(pointer.to_i32, slot)
        pointer += 2
      end
      top
    end

    # copyNodeContent: *target* (an empty page or the root) receives this
    # page's content area at the same offsets and its header and pointer
    # array at the target's header offset. Bytes between them keep what
    # the target held.
    def copy_node_content_to(target : PageEditor) : Nil
      top = content_start
      (target.data + top).copy_from((@data + top).to_unsafe, @usable_size - top)
      (target.data + target.header_offset).copy_from((@data + @header_offset).to_unsafe, pointer_array_end)
    end

    private def pointer_array_offset : Int32
      @header_offset + PageEditor.header_size(page_type)
    end

    private def pointer_array_end : Int32
      pointer_array_offset + cell_count * 2
    end

    private def content_start : Int32
      start = u16(@header_offset + 5)
      start == 0 ? 65_536 : start
    end

    private def set_content_start(offset : Int32) : Nil
      put_u16(@header_offset + 5, offset == 65_536 ? 0 : offset)
    end

    # allocateSpace: a freeblock that fits when the gap still has room for
    # the new pointer, otherwise the top of the gap, defragmenting first
    # when the gap is too small.
    private def allocate_space(space : Int32) : Int32
      gap = pointer_array_end
      top = content_start
      if u16(@header_offset + 1) != 0 && gap + 2 <= top
        if slot = find_slot(space)
          return slot
        end
      end
      if gap + 2 + space > top
        defragment(Math.min(4, free_space - (2 + space)))
        top = content_start
      end
      top -= space
      set_content_start(top)
      top
    end

    # pageFindSlot: the first freeblock of at least *space* bytes. A
    # leftover under 4 bytes becomes fragments; a larger one stays a
    # freeblock and the cell takes its end.
    private def find_slot(space : Int32) : Int32?
      previous = @header_offset + 1
      block = u16(previous)
      while block != 0
        size = u16(block + 2)
        leftover = size - space
        if leftover >= 0
          if leftover < 4
            return if @data[@header_offset + 7] > MAX_FRAGMENTED_BYTES - 3
            put_u16(previous, u16(block))
            @data[@header_offset + 7] += leftover.to_u8
            return block
          end
          put_u16(block + 2, leftover)
          return block + leftover
        end
        previous = block
        block = u16(block)
      end
      nil
    end

    # Returns the link to update and the first block after the released cell.
    private def freeblock_neighbors(start : UInt32) : {UInt16, UInt16}
      pointer = first_freeblock_pointer
      following = freeblock_at(pointer)
      while following != 0 && following < start
        raise CorruptDatabase.new("freeblocks are out of order", @number) if following <= pointer
        pointer = following
        following = freeblock_at(following)
      end
      {pointer, following}
    end

    # freeSpace: returns *space* bytes at *start* to the freeblock chain,
    # merging with neighbors and with fragments between them, or to the gap
    # when the span begins the content area. Raises when the span overlaps
    # a freeblock or lies outside the content area.
    private def free_space_at(start : Int32, space : Int32) : Nil
      start = start.to_u32
      finish = start + space
      pointer, following = freeblock_neighbors(start)
      fragments = 0_u32
      if following != 0 && finish + 3 >= following
        raise CorruptDatabase.new("the cell at #{start} overlaps freeblock #{following}", @number) if finish > following
        fragments = following.to_u32 - finish
        finish = following.to_u32 + u16(following.to_u32 + 2)
        raise CorruptDatabase.new("freeblock #{following} runs past the usable size", @number) if finish > @usable_size
        following = u16(following.to_u32)
      end
      if pointer > first_freeblock_pointer
        previous_end = pointer.to_u32 + u16(pointer.to_u32 + 2)
        if previous_end + 3 >= start
          raise CorruptDatabase.new("the cell at #{start} overlaps freeblock #{pointer}", @number) if previous_end > start
          fragments += start - previous_end
          start = pointer.to_u32
        end
      end
      subtract_fragments(fragments)
      store_free_span(start, finish, pointer, following)
    end

    private def subtract_fragments(fragments : UInt32) : Nil
      if fragments > @data[@header_offset + 7]
        raise CorruptDatabase.new("the page counts fewer fragmented bytes than it holds", @number)
      end
      @data[@header_offset + 7] -= fragments.to_u8
    end

    private def store_free_span(start : UInt32, finish : UInt32, pointer : UInt16, following : UInt16) : Nil
      # secure_delete: the whole merged span is zeroed before its freeblock
      # header is written.
      (@data + start).to_unsafe.clear(finish - start) if @fast_secure
      # Compared with the raw field, as freeSpace does (0 on a 65,536-byte
      # page, where the span always becomes a freeblock).
      top = u16(@header_offset + 5)
      if start <= top
        if start < top || pointer != first_freeblock_pointer
          raise CorruptDatabase.new("the cell at #{start} lies above the content area", @number)
        end
        put_u16(first_freeblock_pointer.to_u32, following.to_u32)
        set_content_start(finish.to_i32)
      else
        put_u16(pointer.to_u32, start)
        put_u16(start, following.to_u32)
        put_u16(start + 2, finish - start)
      end
    end

    # The freeblock the pointer at *offset* names, 0 for none. Raises when
    # its 4-byte header would run past the page: the one place the engine
    # checks this, for every walk along the chain. The field holds 16 bits.
    # Widen before adding a size, since the end can reach 65,536.
    private def freeblock_at(offset : UInt16) : UInt16
      block = u16(offset.to_u32)
      raise CorruptDatabase.new("freeblock #{block} is outside the page", @number) if block > @usable_size - 4
      block
    end

    # Where the page's header holds the first freeblock.
    private def first_freeblock_pointer : UInt16
      (@header_offset + 1).to_u16
    end

    private def u16(offset : Int32) : Int32
      (@data[offset].to_i32 << 8) | @data[offset + 1]
    end

    private def u16(offset : UInt32) : UInt16
      (@data[offset].to_u16 << 8) | @data[offset + 1]
    end

    private def put_u16(offset : Int32, value : Int32) : Nil
      @data[offset] = (value >> 8).to_u8!
      @data[offset + 1] = value.to_u8!
    end

    private def put_u16(offset : UInt32, value : UInt32) : Nil
      @data[offset] = (value >> 8).to_u8!
      @data[offset + 1] = value.to_u8!
    end

    private def u32(offset : Int32) : UInt32
      (@data[offset].to_u32 << 24) | (@data[offset + 1].to_u32 << 16) | (@data[offset + 2].to_u32 << 8) | @data[offset + 3]
    end

    private def put_u32(offset : Int32, value : UInt32) : Nil
      @data[offset] = (value >> 24).to_u8!
      @data[offset + 1] = (value >> 16).to_u8!
      @data[offset + 2] = (value >> 8).to_u8!
      @data[offset + 3] = value.to_u8!
    end
  end
end
