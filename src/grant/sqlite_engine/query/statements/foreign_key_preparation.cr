module Grant::SQLiteEngine::Query
  # The foreign key work C SQLite does while it prepares a write statement
  # (sqlite3FkCheck and sqlite3FkActions during code generation): it finds
  # the parent key of every foreign key the statement's program looks up
  # (sqlite3FkLocateIndex), so a foreign key with no parent key, or with
  # no parent table, fails the statement before it runs (#255).
  #
  # Each failed lookup records C's message. As in sqlite3ErrorMsg, the
  # last one recorded is the one reported. A failure inside a program C
  # codes for an ON DELETE or ON UPDATE action counts only when nothing
  # failed before it (transferParseError).
  # One program sqlite3GenerateConstraintChecks codes for an INSERT's
  # constraint: an upsert DO UPDATE assigning *list_of_changed*, or the
  # REPLACE delete of the conflicting row.
  record ConflictProgram, kind : ConflictProgram::Kind, list_of_changed : Array(Int32) do
    enum Kind : UInt8
      UpsertUpdate
      ReplaceDelete
    end

    # The REPLACE delete, which assigns no column.
    def self.replace_delete : ConflictProgram
      new(Kind::ReplaceDelete, [] of Int32)
    end

    def self.upsert_update(list_of_changed : Array(Int32)) : ConflictProgram
      new(Kind::UpsertUpdate, list_of_changed)
    end
  end

  class ForeignKeyPreparation
    # A statement's own foreign key work, as `check` gives it to its block.
    getter list_of_messages = [] of String

    # The action programs already coded for this statement: C codes each
    # once (getRowTrigger), so a cycle of CASCADE keys ends.
    @coded : Set({String, String, Array(Int32), Bool})

    # Raises C's error for the foreign key work the block records, when
    # PRAGMA foreign_keys is on. The preparation is a trigger body's when
    # the session is compiling a trigger program (`Session#trigger_compilation`).
    def self.check(session : Session, & : ForeignKeyPreparation ->) : Nil
      return unless session.foreign_keys?
      preparation = new(session, !session.trigger_compilation.nil?)
      yield preparation
      message = preparation.list_of_messages.last?
      raise SQLError.new(message) if message
    end

    # *in_trigger* tells a statement of a trigger body, where no single-row
    # INSERT skips its parent side; *coded* is shared with the programs an
    # action codes.
    def initialize(@session : Session, @in_trigger : Bool,
                   @coded = Set({String, String, Array(Int32), Bool}).new)
      @run = WriteRun.new(@session, [] of Value)
    end

    # sqlite3Insert: the programs of the constraint checks, in their order
    # (*list_of_conflict_programs*), then the row's own check. A single-row
    # INSERT (not isMultiWrite) at the top level skips the parent side of
    # an immediate key.
    def insert(table : WriteTable, multi_write : Bool, list_of_conflict_programs : Array(ConflictProgram)) : Nil
      list_of_conflict_programs.each do |program|
        case program.kind
        in .upsert_update?  then update(table, program.list_of_changed, codes_replace: false)
        in .replace_delete? then delete(table)
        end
      end
      record(check_row(table, nil, single_row_insert: !multi_write && !@in_trigger))
    end

    # sqlite3Update: when a foreign key needs the statement
    # (sqlite3FkRequired), the old-row column mask and the check of the old
    # row; the REPLACE delete; the check of the new row (again only when
    # required); then the ON UPDATE actions.
    # *list_of_changed* holds the positions the SET list assigns (-1: the
    # rowid).
    def update(table : WriteTable, list_of_changed : Array(Int32), codes_replace : Bool) : Nil
      # update.c counts a generated column that reads an assigned column
      # as assigned before sqlite3FkRequired.
      list_of_changed = table.list_of_changed_with_generated(@session, list_of_changed)
      # sqlite3FkRequired 0: no old-row mask and no check, not even of a
      # key naming the table itself.
      required = update_needs_foreign_keys?(table, list_of_changed)
      old_row_mask(table) if required
      record(check_row(table, list_of_changed)) if required
      delete(table) if codes_replace
      record(check_row(table, list_of_changed)) if required
      actions(table, list_of_changed)
    end

    # sqlite3GenerateRowDelete: the old-row column mask, the check of the
    # old row, then the ON DELETE actions.
    def delete(table : WriteTable) : Nil
      old_row_mask(table) unless table.list_of_foreign_keys.empty? && referencing(table).empty?
      record(check_row(table, nil))
      actions(table, nil)
    end

    # fkParentIsModified: whether *list_of_changed* assigns a column the
    # foreign key names in its parent, or with no columns named, a column
    # of the parent's PRIMARY KEY. Every key counts as changed when
    # *list_of_changed* is nil (an INSERT or a DELETE).
    def self.parent_modified?(rule : ForeignKeyRule, parent : WriteTable, list_of_changed : Array(Int32)?) : Bool
      return true unless list_of_changed
      parent_info = parent.table_info
      names = rule.list_of_parent_columns || parent_info.definition.list_of_primary_key_columns
      names.any? do |name|
        position = parent_info.column_index(name)
        next false unless position
        list_of_changed.includes?(position) || (position == parent.rowid_alias && list_of_changed.includes?(-1))
      end
    end

    # fkChildIsModified: whether *list_of_changed* assigns one of the
    # foreign key's child columns (the rowid counts for its alias).
    def self.child_modified?(rule : ForeignKeyRule, child : WriteTable, list_of_changed : Array(Int32)?) : Bool
      return true unless list_of_changed
      rule.list_of_child_positions.any? do |position|
        list_of_changed.includes?(position) || (position == child.rowid_alias && list_of_changed.includes?(-1))
      end
    end

    # sqlite3FkOldmask: the old row's columns every key naming *table*
    # reads, found by locating each one; each failure records its message.
    private def old_row_mask(table : WriteTable) : Nil
      referencing(table).each { |_, rule| record(locate(rule, table)) }
    end

    # sqlite3FkRequired for an UPDATE: a child column of the table's own
    # keys, or a parent column of a key naming it, is assigned.
    private def update_needs_foreign_keys?(table : WriteTable, list_of_changed : Array(Int32)) : Bool
      table.list_of_foreign_keys.any? { |rule| ForeignKeyPreparation.child_modified?(rule, table, list_of_changed) } ||
        referencing(table).any? { |_, rule| ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed) }
    end

    private def record(message : String?) : Nil
      @list_of_messages << message if message
    end

    # One sqlite3FkCheck call: the child side (the table's own keys, the
    # newest first), then the parent side (the keys naming the table).
    # Returns the first failure's message, where C returns.
    private def check_row(table : WriteTable, list_of_changed : Array(Int32)?, single_row_insert : Bool = false) : String?
      table.list_of_foreign_keys.reverse_each do |rule|
        next if list_of_changed && !same_name?(table.name, rule.parent_table) &&
                !ForeignKeyPreparation.child_modified?(rule, table, list_of_changed)
        unless @session.table(rule.parent_table)
          return "no such table: main.#{rule.parent_table}"
        end
        parent = @session.write_table(rule.parent_table)
        return mismatch(rule, rule.parent_table) unless parent
        message = locate(rule, parent)
        return message if message
      end
      referencing(table).each do |_, rule|
        next unless ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        next if single_row_insert && !rule.deferred? && !@session.defer_foreign_keys?
        message = locate(rule, table)
        return message if message
      end
      nil
    end

    # sqlite3FkActions: every key naming *table* whose action codes a
    # program (fkActionTrigger) locates its parent key; the program's own
    # UPDATE or DELETE of the child is then prepared like a trigger step.
    private def actions(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      referencing(table).each do |child, rule|
        next unless ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        action = list_of_changed ? rule.on_update : rule.on_delete
        next if action == "NO ACTION" || (action == "RESTRICT" && @session.defer_foreign_keys?)
        if message = locate(rule, table)
          record(message)
          next
        end
        next if action == "RESTRICT"
        key = {rule.child_table.downcase, rule.parent_table.downcase, rule.list_of_child_positions, !list_of_changed.nil?}
        next if @coded.includes?(key)
        @coded << key
        program = ForeignKeyPreparation.new(@session, true, @coded)
        if list_of_changed.nil? && action == "CASCADE"
          program.delete(child)
        else
          program.update(child, rule.list_of_child_positions, codes_replace: false)
        end
        nested = program.list_of_messages.last?
        record(nested) if @list_of_messages.empty?
      end
    end

    # The foreign keys naming *table*, with their child tables, in C's
    # order (sqlite3FkReferences: the newest first).
    private def referencing(table : WriteTable) : Array({WriteTable, ForeignKeyRule})
      list = [] of {WriteTable, ForeignKeyRule}
      @session.list_of_child_tables(table.name).each do |child_name|
        child = @session.write_table(child_name)
        next unless child
        child.list_of_foreign_keys.each do |rule|
          list << {child, rule} if same_name?(rule.parent_table, table.name)
        end
      end
      list.reverse!
    end

    # sqlite3FkLocateIndex's message for *rule*, or nil when its parent key
    # is found.
    private def locate(rule : ForeignKeyRule, parent : WriteTable) : String?
      ParentLookup.locate(@run, rule, parent)
      nil
    rescue error : SQLError
      error.message
    end

    private def mismatch(rule : ForeignKeyRule, parent_name : String) : String
      %(foreign key mismatch - "#{rule.child_table}" referencing "#{parent_name}")
    end

    private def same_name?(left : String, right : String) : Bool
      left.compare(right, case_insensitive: true) == 0
    end
  end
end
