module Grant::SQLiteEngine::Query
  # What sqlite3FkRequired returns for an UPDATE: whether its foreign keys
  # need no work, the checks of the old and new row, or the checks with the
  # old row deleted before the new row is checked.
  enum ForeignKeyRequirement : UInt8
    # No key's child or parent columns are assigned (0): no check, no
    # action, not even of a key naming the table itself.
    None
    # A key's columns are assigned (1): the old and new rows are checked,
    # with the old row still in the table.
    Check
    # A self-referencing key's child columns, or the parent columns of a
    # key with an ON UPDATE action, are assigned (2): update.c deletes the
    # old row before it checks the new one.
    DeleteFirst
  end

  # The columns one UPDATE of *table* changes, as update.c's foreign key
  # code sees them: the SET list's positions (`aXRef`) with every generated
  # column that reads one of them, whether the rowid or the primary key
  # changes (`chngRowid`, `chngPk`, `chngKey`), and the requirement
  # `sqlite3FkRequired` gives.
  struct UpdateChanges
    # The positions changed (-1: the rowid), with the generated columns
    # that read them.
    getter list_of_changed : Array(Int32)
    # chngRowid: a rowid table's SET list names the rowid or its alias.
    getter? changes_rowid : Bool
    # chngPk: a WITHOUT ROWID table's SET list names a primary key column.
    getter? changes_primary_key : Bool

    # *list_of_assigned* holds the positions the SET list names (-1: the
    # rowid).
    def initialize(session : Session, @table : WriteTable, list_of_assigned : Array(Int32))
      @list_of_changed = @table.list_of_changed_with_generated(session, list_of_assigned)
      alias_index = @table.rowid_alias
      @changes_rowid = !@table.without_rowid? &&
                       (list_of_assigned.includes?(-1) || (!alias_index.nil? && list_of_assigned.includes?(alias_index)))
      @changes_primary_key = @table.without_rowid? && WithoutRowidScan.primary_key_changed?(@table, list_of_assigned)
    end

    # chngKey: the row moves to another key.
    def changes_key? : Bool
      @changes_rowid || @changes_primary_key
    end

    # fkChildIsModified for one of the table's own keys.
    def child_modified?(rule : ForeignKeyRule) : Bool
      ForeignKeyPreparation.child_modified?(rule, @table, @list_of_changed)
    end

    # fkParentIsModified for a key naming the table.
    def parent_modified?(rule : ForeignKeyRule) : Bool
      ForeignKeyPreparation.parent_modified?(rule, @table, @list_of_changed)
    end

    # sqlite3FkRequired: None unless PRAGMA foreign_keys is on. An assigned
    # child key gives Check, or DeleteFirst when the key names the table
    # itself; an assigned parent key gives DeleteFirst when its ON UPDATE
    # is anything but NO ACTION (RESTRICT too, whatever
    # defer_foreign_keys), otherwise Check. Only keys of tables in the
    # table's own schema name it (sqlite3FkReferences).
    def foreign_key_requirement(session : Session) : ForeignKeyRequirement
      return ForeignKeyRequirement::None unless session.foreign_keys?
      requirement = ForeignKeyRequirement::None
      @table.list_of_foreign_keys.each do |rule|
        next unless child_modified?(rule)
        return ForeignKeyRequirement::DeleteFirst if same_table?(rule.parent_table)
        requirement = ForeignKeyRequirement::Check
      end
      session.list_of_child_tables(@table).each do |child|
        child.list_of_foreign_keys.each do |rule|
          next unless same_table?(rule.parent_table) && parent_modified?(rule)
          return ForeignKeyRequirement::DeleteFirst unless rule.on_update == "NO ACTION"
          requirement = ForeignKeyRequirement::Check
        end
      end
      requirement
    end

    # Whether a foreign key of the table, or one naming it, has one of
    # *list_of_positions* among its child or parent columns.
    def foreign_key_reads?(session : Session, list_of_positions : Array(Int32)) : Bool
      return false if list_of_positions.empty?
      return true if @table.list_of_foreign_keys.any? { |rule| ForeignKeyPreparation.child_modified?(rule, @table, list_of_positions) }
      session.list_of_child_tables(@table).any? do |child|
        child.list_of_foreign_keys.any? do |rule|
          same_table?(rule.parent_table) && ForeignKeyPreparation.parent_modified?(rule, @table, list_of_positions)
        end
      end
    end

    # `hasFK > 1 || chngKey`: update.c deletes the old row before it checks
    # the new one.
    def deletes_old_row_first?(requirement : ForeignKeyRequirement) : Bool
      requirement.delete_first? || changes_key?
    end

    # aRegIdx: whether update.c makes a new entry for *rule*'s index.
    def visits_index?(session : Session, rule : IndexRule) : Bool
      return true if deletes_old_row_first?(foreign_key_requirement(session)) || changes_key_of?(rule)
      rule.where.try { |where| reads_changed?(where) } || false
    end

    # indexColumnIsBeingUpdated for some key term of *rule*'s index: a column
    # changed, or an expression that reads one.
    def changes_key_of?(rule : IndexRule) : Bool
      rule.layout.list_of_key_positions.any? { |position| position >= 0 && @list_of_changed.includes?(position) } ||
        rule.list_of_key_expressions.any? { |key| reads_changed?(key) }
    end

    # sqlite3ExprReferencesUpdatedColumn.
    def reads_changed?(value : SQL::Expression) : Bool
      if value.is_a?(SQL::ColumnReference)
        position = @table.table_info.column_index(value.column.value)
        return changes_rowid? if position.nil? || position == @table.rowid_alias
        return @list_of_changed.includes?(position)
      end
      ParameterScan::Walker.children(value).any? { |child| reads_changed?(child) }
    end

    private def same_table?(name : String) : Bool
      name.compare(@table.name, case_insensitive: true) == 0
    end
  end
end
