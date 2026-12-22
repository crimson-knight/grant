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

    # The remembered rows of one child table, one set for each of its foreign
    # keys, at the key's ordinal.
    private class ChildRows
      getter database : Database
      getter table_name : String
      getter list_of_sets : Array(Set(RowName))

      def initialize(@database : Database, @table_name : String, @list_of_sets = [] of Set(RowName))
      end

      def of?(database : Database, table_name : String) : Bool
        @database.same?(database) && @table_name.compare(table_name, case_insensitive: true) == 0
      end

      def rows_of(ordinal : UInt32) : Set(RowName)
        while @list_of_sets.size <= ordinal
          @list_of_sets << Set(RowName).new
        end
        @list_of_sets[ordinal]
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
      enter(children.rows_of(ordinal), row_name)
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
      leave(children.rows_of(rule.ordinal), row_name) if children
    end

    # The row is deleted.
    def remove_row(table : WriteTable, row_name : RowName) : Nil
      return if empty?
      children_of(table.database, table.name).try(&.list_of_sets.each { |rows| leave(rows, row_name) })
    end

    # The row has another rowid or PRIMARY KEY.
    def rename_row(table : WriteTable, old_name : RowName, new_name : RowName) : Nil
      return if empty?
      children_of(table.database, table.name).try(&.list_of_sets.each do |rows|
        enter(rows, new_name) if leave(rows, old_name)
      end)
    end

    def rename_table(database : Database, old_name : String, new_name : String) : Nil
      replace_children(database, old_name) { |children| ChildRows.new(database, new_name, children.list_of_sets) }
    end

    def drop_table(database : Database, table_name : String) : Nil
      replace_children(database, table_name) { nil }
    end

    # The table's foreign keys have other ordinals: *list_of_ordinals* holds the
    # new one at each old one, or nil for a key that is gone.
    def renumber(database : Database, table_name : String, list_of_ordinals : Array(UInt32?)) : Nil
      replace_children(database, table_name) do |children|
        renumbered = [] of Set(RowName)
        children.list_of_sets.each_with_index do |rows, old_ordinal|
          next unless ordinal = list_of_ordinals[old_ordinal]?
          while renumbered.size <= ordinal
            renumbered << Set(RowName).new
          end
          renumbered[ordinal] = rows
        end
        ChildRows.new(database, table_name, renumbered)
      end
    end

    # Yields the child table's database and name, the foreign key's ordinal and
    # its rows, for each key with a remembered row.
    def each_key(& : Database, String, UInt32, Set(RowName) ->) : Nil
      return if empty?
      @list_of_children.each do |children|
        children.list_of_sets.each_with_index do |rows, ordinal|
          yield children.database, children.table_name, ordinal.to_u32, rows unless rows.empty?
        end
      end
    end

    # Takes in the rows of *other*.
    def add_all(other : LostParents) : Nil
      other.each_key do |database, table_name, ordinal, rows|
        rows.each { |row_name| add(database, table_name, ordinal, row_name) }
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
      @count = @list_of_children.sum(0_u32) { |children| children.list_of_sets.sum(0_u32, &.size.to_u32) }
      @list_of_children
    end

    private def enter(rows : Set(RowName), row_name : RowName) : Nil
      return unless rows.add?(row_name)
      @count += 1
      @list_of_changes << RowChange.new(rows, row_name, entered: true) if @keeps_changes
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

    # Whether the statement leaves a row that is new without a parent.
    def leaves_an_orphan? : Bool
      lost = @lost_parents
      !lost.nil? && holds_an_orphan?(lost)
    end

    # Whether a row of *lost* has no parent now. With *compares_rows*, a parent
    # table that lost its key is read row by row; otherwise it holds no parent.
    def holds_an_orphan?(lost : LostParents, compares_rows : Bool = false) : Bool
      lost.each_key do |database, table_name, ordinal, rows|
        table = @session.write_table(table_name, @session.schema_name_of(database))
        next unless table
        rule = table.list_of_foreign_keys[ordinal]?
        next unless rule
        parent = parent_at_the_end(rule, table, compares_rows)
        rows.each do |row_name|
          row = row_named(table, row_name)
          next unless row
          if parent
            next if parent.child_key_has_a_null?(row) || parent.parent_exists?(child_key_values(table, rule, row))
          elsif rule.list_of_child_positions.any? { |position| row[position].nil? }
            next
          end
          return true
        end
      end
      false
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
