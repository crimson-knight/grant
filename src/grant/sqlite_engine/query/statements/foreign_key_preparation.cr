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
  class ForeignKeyPreparation
    # A statement's own foreign key work, as `check` gives it to its block.
    getter list_of_messages = [] of String

    # The action programs already coded for this statement: C codes each
    # once (getRowTrigger), so a cycle of CASCADE keys ends.
    @coded : Set({ForeignKeyRule, Bool})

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
                   @coded : Set({ForeignKeyRule, Bool}) = Set({ForeignKeyRule, Bool}).new)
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
      changes = UpdateChanges.new(@session, table, list_of_changed)
      list_of_changed = changes.list_of_changed
      # sqlite3FkRequired 0: no old-row mask and no check, not even of a
      # key naming the table itself.
      required = !changes.foreign_key_requirement(@session).none?
      old_row_mask(table) if required
      record(check_row(table, list_of_changed)) if required
      delete(table) if codes_replace
      record(check_row(table, list_of_changed)) if required
      actions(table, list_of_changed)
    end

    # sqlite3GenerateRowDelete: the old-row column mask, the check of the
    # old row, then the ON DELETE actions.
    # The implicit DELETE of a DROP still prepares actions for usable keys.
    def delete(table : WriteTable, dropping : Bool = false) : Nil
      unless dropping
        old_row_mask(table) unless table.list_of_foreign_keys.empty? && ForeignKeyPreparation.referencing(@session, table).empty?
        record(check_row(table, nil))
      end
      actions(table, nil, dropping)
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
      ForeignKeyPreparation.referencing(@session, table).each { |_, rule| record(locate(rule, table)) }
    end

    private def record(message : String?) : Nil
      @list_of_messages << message if message
    end

    # One sqlite3FkCheck call: the child side (the table's own keys, the
    # immediate ones before the deferred ones and each kind the newest
    # first), then the parent side (the keys naming the table).
    # Returns the first failure's message, where C returns.
    private def check_row(table : WriteTable, list_of_changed : Array(Int32)?, single_row_insert : Bool = false) : String?
      deferred, immediate = table.list_of_foreign_keys.reverse.partition(&.deferred?)
      (immediate + deferred).each do |rule|
        next if list_of_changed && !ForeignKeyPreparation.same_name?(table.name, rule.parent_table) &&
                !ForeignKeyPreparation.child_modified?(rule, table, list_of_changed)
        message = locate_parent(rule, table)
        return message if message
      end
      ForeignKeyPreparation.referencing(@session, table).each do |_, rule|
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
    private def actions(table : WriteTable, list_of_changed : Array(Int32)?, dropping : Bool = false) : Nil
      ForeignKeyPreparation.referencing(@session, table).each do |child, rule|
        next unless ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        action = list_of_changed ? rule.on_update : rule.on_delete
        next if action == "NO ACTION" || (action == "RESTRICT" && @session.defer_foreign_keys?)
        lookup = begin
          ParentLookup.locate(@run, rule, table)
        rescue error : ForeignKeyMismatch
          record(error.message) unless dropping
          next
        end
        next if action == "RESTRICT"
        prepare_action(child, rule, lookup, action, !list_of_changed.nil?)
      end
    end

    # fkActionTrigger codes a child DELETE for ON DELETE CASCADE. The
    # other writing actions build a SET list, checked by sqlite3Update
    # before any rows or further foreign keys are examined.
    private def prepare_action(child : WriteTable, rule : ForeignKeyRule, lookup : ParentLookup,
                               action : String, on_update : Bool) : Nil
      # Two keys on the same columns can have different actions.
      key = {rule, on_update}
      return if @coded.includes?(key)
      @coded << key
      program = ForeignKeyPreparation.new(@session, true, @coded)
      if !on_update && action == "CASCADE"
        program.delete(child)
      elsif column = lookup.generated_target(child)
        program.list_of_messages << %(cannot UPDATE generated column "#{column}")
      else
        # The SET list names the child column paired with each parent key
        # term, which leaves out a column only a repeated term matched.
        program.update(child, lookup.list_of_child_positions, codes_replace: false)
      end
      record(program.list_of_messages.last?) if @list_of_messages.empty?
    end

    # The foreign keys naming *table*, with their child tables, in C's
    # order (sqlite3FkReferences: the newest first). Like C, which reads
    # the parent's own schema, only children in *table*'s schema count: a
    # temp or attached child does not reference main's table.
    def self.referencing(session : Session, table : WriteTable) : Array({WriteTable, ForeignKeyRule})
      list = [] of {WriteTable, ForeignKeyRule}
      session.list_of_child_tables(table).each do |child|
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

    private def locate_parent(rule : ForeignKeyRule, child : WriteTable) : String?
      @run.parent_lookup(rule, child)
      nil
    rescue error : SQLError
      error.message
    end

    # Whether two table names are one, ignoring ASCII case.
    def self.same_name?(left : String, right : String) : Bool
      left.compare(right, case_insensitive: true) == 0
    end
  end
end
