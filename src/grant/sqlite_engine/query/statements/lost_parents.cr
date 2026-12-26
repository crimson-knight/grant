module Grant::SQLiteEngine::Query
  # The rows a statement or a transaction left without a parent, by foreign key.
  #
  # SQLite keeps a sum of violations (Vdbe.nFkConstraint, sqlite3.nDeferredCons)
  # and refuses any sum but 0. A row that had no parent before, from a time with
  # foreign_keys off, takes one off that sum when it is repaired, and hides a row
  # that is new without one (#491). The engine remembers the rows instead, and
  # looks up the parent of each when the statement or the transaction ends.
  #
  # A row stays remembered when its parent comes: the end finds it. It leaves
  # when it is deleted or its reference becomes NULL.
  class LostParents
    # The rowid, or the PRIMARY KEY values in a WITHOUT ROWID table.
    alias RowName = Int64 | Array(Value)

    # The remembered rows of one foreign key, each in one of the two sets.
    class KeyRows
      # The rows a parent can repair.
      getter waiting = Set(RowName).new
      # The rows whose parent table was dropped, once another took its name. C
      # counts no repair for the parents a RENAME brings along, and refuses the
      # COMMIT until a parent row is written after it or the child changes.
      getter unrepaired = Set(RowName).new

      def size : UInt32
        (@waiting.size + @unrepaired.size).to_u32
      end

      def includes?(row_name : RowName) : Bool
        @waiting.includes?(row_name) || @unrepaired.includes?(row_name)
      end

      def each_set(& : Set(RowName) ->) : Nil
        yield @waiting
        yield @unrepaired
      end
    end

    # The remembered rows of one child table, at the ordinal of each of its
    # foreign keys.
    private class ChildRows
      getter database : Database
      getter table_name : String
      getter list_of_keys : Array(KeyRows)

      def initialize(@database : Database, @table_name : String, @list_of_keys = [] of KeyRows)
      end

      def of?(database : Database, table_name : String) : Bool
        @database.same?(database) && @table_name.compare(table_name, case_insensitive: true) == 0
      end

      def rows_of(ordinal : UInt32) : KeyRows
        while @list_of_keys.size <= ordinal
          @list_of_keys << KeyRows.new
        end
        @list_of_keys[ordinal]
      end
    end

    # A row that entered or left *rows*.
    private record RowChange, rows : Set(RowName), row_name : RowName, entered : Bool
    # The child tables before a change of the schema. The sets are shared with
    # the list after it, and the changes to them since are undone first.
    private record TableChange, list_of_children : Array(ChildRows)

    @list_of_children = [] of ChildRows
    @list_of_changes = [] of RowChange | TableChange
    @keeps_changes = false
    @count = 0_u32

    # How many rows are remembered, once for each foreign key.
    def size : UInt32
      @count
    end

    def empty? : Bool
      @count == 0
    end

    def add(table : WriteTable, rule : ForeignKeyRule, row_name : RowName) : Nil
      add(table.database, table.name, rule.ordinal, row_name)
    end

    protected def add(database : Database, table_name : String, ordinal : UInt32, row_name : RowName) : Nil
      children = children_of(database, table_name)
      unless children
        children = ChildRows.new(database, table_name)
        @list_of_children << children
      end
      rows = children.rows_of(ordinal)
      enter(rows.waiting, row_name) unless rows.unrepaired.includes?(row_name)
    end

    def includes?(table : WriteTable, rule : ForeignKeyRule, row_name : RowName) : Bool
      return false if empty?
      children = children_of(table.database, table.name)
      !children.nil? && children.rows_of(rule.ordinal).includes?(row_name)
    end

    # The row has no reference left under *rule*.
    def remove(table : WriteTable, rule : ForeignKeyRule, row_name : RowName) : Nil
      return if empty?
      children = children_of(table.database, table.name)
      children.rows_of(rule.ordinal).each_set { |rows| leave(rows, row_name) } if children
    end

    # Another table takes the name of the dropped parent table of *rule*.
    def leave_unrepaired(table : WriteTable, rule : ForeignKeyRule) : Nil
      children = children_of(table.database, table.name)
      return unless children
      rows = children.rows_of(rule.ordinal)
      rows.waiting.to_a.each { |row_name| move(row_name, rows.waiting, rows.unrepaired) }
    end

    # Whether a row waits that a parent repairs only when it is written.
    def unrepaired? : Bool
      each_key { |_, _, _, rows| return true unless rows.unrepaired.empty? }
      false
    end

    # The row is written with a reference that has a parent, or its parent is.
    def repair(table : WriteTable, rule : ForeignKeyRule, row_name : RowName) : Nil
      children = children_of(table.database, table.name)
      return unless children
      rows = children.rows_of(rule.ordinal)
      move(row_name, rows.unrepaired, rows.waiting)
    end

    # The row is deleted.
    def remove_row(table : WriteTable, row_name : RowName) : Nil
      return if empty?
      children_of(table.database, table.name).try(&.list_of_keys.each(&.each_set { |rows| leave(rows, row_name) }))
    end

    # The row has another rowid or PRIMARY KEY.
    def rename_row(table : WriteTable, old_name : RowName, new_name : RowName) : Nil
      return if empty?
      children_of(table.database, table.name).try(&.list_of_keys.each(&.each_set { |rows| enter(rows, new_name) if leave(rows, old_name) }))
    end

    def rename_table(database : Database, old_name : String, new_name : String) : Nil
      replace_children(database, old_name) { |children| ChildRows.new(database, new_name, children.list_of_keys) }
    end

    def drop_table(database : Database, table_name : String) : Nil
      replace_children(database, table_name) { nil }
    end

    # The table's foreign keys have other ordinals: *list_of_ordinals* holds the
    # new one at each old one, or nil for a key that is gone.
    def renumber(database : Database, table_name : String, list_of_ordinals : Array(UInt32?)) : Nil
      replace_children(database, table_name) do |children|
        renumbered = [] of KeyRows
        children.list_of_keys.each_with_index do |rows, old_ordinal|
          next unless ordinal = list_of_ordinals[old_ordinal]?
          while renumbered.size <= ordinal
            renumbered << KeyRows.new
          end
          renumbered[ordinal] = rows
        end
        ChildRows.new(database, table_name, renumbered)
      end
    end

    # Yields the child table's database and name, the foreign key's ordinal and
    # its rows, for each key with a remembered row.
    def each_key(& : Database, String, UInt32, KeyRows ->) : Nil
      return if empty?
      @list_of_children.each do |children|
        children.list_of_keys.each_with_index do |rows, ordinal|
          yield children.database, children.table_name, ordinal.to_u32, rows unless rows.size == 0
        end
      end
    end

    # Takes in the rows of *other*.
    def add_all(other : LostParents) : Nil
      other.each_key do |database, table_name, ordinal, rows|
        rows.waiting.each { |row_name| add(database, table_name, ordinal, row_name) }
      end
    end

    # A point `undo_to` can go back to. Changes are kept from the first one on.
    def mark : UInt32
      @keeps_changes = true
      @list_of_changes.size.to_u32
    end

    def undo_to(mark : UInt32) : Nil
      while @list_of_changes.size > mark
        case change = @list_of_changes.pop
        in RowChange
          if change.entered
            change.rows.delete(change.row_name)
            @count -= 1
          else
            change.rows << change.row_name
            @count += 1
          end
        in TableChange
          self.list_of_children = change.list_of_children
        end
      end
    end

    # No mark is open any more.
    def forget_changes : Nil
      return unless @keeps_changes
      @keeps_changes = false
      @list_of_changes = [] of RowChange | TableChange unless @list_of_changes.empty?
    end

    def clear : Nil
      forget_changes
      return if @list_of_children.empty?
      @list_of_children = [] of ChildRows
      @count = 0_u32
    end

    private def children_of(database : Database, table_name : String) : ChildRows?
      @list_of_children.find(&.of?(database, table_name))
    end

    private def replace_children(database : Database, table_name : String, & : ChildRows -> ChildRows?) : Nil
      return unless position = @list_of_children.index(&.of?(database, table_name))
      before = @list_of_children
      replacement = yield before[position]
      @list_of_changes << TableChange.new(before) if @keeps_changes
      list = before.dup
      replacement ? (list[position] = replacement) : list.delete_at(position)
      self.list_of_children = list
    end

    private def list_of_children=(@list_of_children : Array(ChildRows)) : Array(ChildRows)
      @count = @list_of_children.sum(0_u32) { |children| children.list_of_keys.sum(0_u32, &.size) }
      @list_of_children
    end

    private def enter(rows : Set(RowName), row_name : RowName) : Nil
      return unless rows.add?(row_name)
      @count += 1
      @list_of_changes << RowChange.new(rows, row_name, entered: true) if @keeps_changes
    end

    private def move(row_name : RowName, from : Set(RowName), to : Set(RowName)) : Nil
      enter(to, row_name) if leave(from, row_name)
    end

    # Whether the row was there.
    private def leave(rows : Set(RowName), row_name : RowName) : Bool
      return false unless rows.includes?(row_name)
      rows.delete(row_name)
      @count -= 1
      @list_of_changes << RowChange.new(rows, row_name, entered: false) if @keeps_changes
      true
    end
  end

  class WriteRun
    # The rows an immediate foreign key lost in this statement, made on first
    # use: most statements lose none. A deferred key's wait in
    # `Session#lost_parents`.
    getter(lost_parents : LostParents) { LostParents.new }

    # The statement is done: a kept run holds no memory for its rows.
    def forget_lost_parents : Nil
      @lost_parents = nil
    end

    # Whether the statement leaves a row that is new without a parent.
    def leaves_an_orphan? : Bool
      lost = @lost_parents
      !lost.nil? && holds_an_orphan?(lost)
    end

    # Whether a row of *lost* has no parent now. With *compares_rows*, the rows
    # alone decide: a table that took the name of a dropped parent holds parents,
    # and one that lost its key is read row by row. Otherwise neither does.
    def holds_an_orphan?(lost : LostParents, compares_rows : Bool = false) : Bool
      lost.each_key do |database, table_name, ordinal, rows|
        table = @session.write_table(table_name, @session.schema_name_of(database))
        next unless table
        rule = table.list_of_foreign_keys[ordinal]?
        next unless rule
        parent = parent_at_the_end(rule, table, compares_rows)
        return true if rows.waiting.any? { |row_name| orphan?(table, rule, parent, row_name) }
        return true if rows.unrepaired.any? { |row_name| orphan?(table, rule, compares_rows ? parent : nil, row_name) }
      end
      false
    end

    # Whether the row is there and *parent* holds no parent for its reference.
    private def orphan?(table : WriteTable, rule : ForeignKeyRule, parent : ParentLookup | ParentRows | Nil, row_name : LostParents::RowName) : Bool
      row = row_named(table, row_name)
      return false unless row
      return rule.list_of_child_positions.none? { |position| row[position].nil? } unless parent
      !parent.child_key_has_a_null?(row) && !parent.parent_exists?(child_key_values(table, rule, row))
    end

    private def parent_at_the_end(rule : ForeignKeyRule, table : WriteTable, compares_rows : Bool) : ParentLookup | ParentRows | Nil
      ParentLookup.for_child(self, rule, table)
    rescue ForeignKeyMismatch
      compares_rows ? ParentRows.for_child(self, rule, table) : nil
    end

    private def row_name(table : WriteTable, rowid : Int64?, row : Array(Value)) : LostParents::RowName
      return rowid if rowid
      positions = table.layout.list_of_primary_key_positions
      Array(Value).new(positions.size) { |offset| row[positions[offset]] }
    end

    private def row_named(table : WriteTable, row_name : LostParents::RowName) : Array(Value)?
      if row_name.is_a?(Int64)
        rowid = row_name
        row = table.database.row_at(table.layout, rowid)
      else
        probe = Array(Value).new(table.list_of_columns.size, nil)
        table.layout.list_of_primary_key_positions.each_with_index { |position, offset| probe[position] = row_name[offset] }
        row = table.database.row_with_key_of(table.layout, probe)
      end
      fill_virtual_columns(table, row, rowid) if row
      row
    end

    private def lose_parent(table : WriteTable, rule : ForeignKeyRule, row_name : LostParents::RowName) : Nil
      waits = rule.deferred? || @session.defer_foreign_keys?
      (waits ? @session.lost_parents : lost_parents).add(table, rule, row_name)
    end

    # Whether the row is remembered under *rule*, for the statement or for COMMIT.
    private def lost_parent?(table : WriteTable, rule : ForeignKeyRule, row_name : LostParents::RowName) : Bool
      @session.lost_parents.includes?(table, rule, row_name) || !!@lost_parents.try(&.includes?(table, rule, row_name))
    end

    # Yields the statement's remembered rows and the transaction's, those that
    # hold any.
    private def each_lost_parents(& : LostParents ->) : Nil
      yield @session.lost_parents unless @session.lost_parents.empty?
      if (lost = @lost_parents) && !lost.empty?
        yield lost
      end
    end
  end
end
