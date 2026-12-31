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
  #
  # Below a DROP TABLE it also compiles the triggers of every table whose rows
  # an action or a trigger step can change, in C's place among that work
  # (`RowWriter`). One that does not compile is a failure inside a program.
  class ForeignKeyPreparation
    # A statement's own foreign key work, as `check` gives it to its block.
    getter list_of_messages = [] of String

    # The action programs already coded for this statement: C codes each
    # once (getRowTrigger), so a cycle of CASCADE keys ends.
    @coded : Set({ForeignKeyRule, Bool})

    # Raises C's error for the foreign key work the block records, when
    # PRAGMA foreign_keys is on. *writer* changes the rows of the statement
    # that is prepared.
    def self.check(session : Session, writer : RowWriter, & : ForeignKeyPreparation ->) : Nil
      return unless session.foreign_keys?
      preparation = new(session, writer, programs_to_share(session, writer))
      yield preparation
      message = preparation.list_of_messages.last?
      raise SQLError.new(message) if message
    end

    # The programs of a DROP TABLE, which every trigger step below it shares.
    # Any other statement has none: it compiles the triggers of an action's
    # table as they fire. This is the only place that tells the two apart.
    private def self.programs_to_share(session : Session, writer : RowWriter) : TriggerProgramCache?
      return TriggerProgramCache.for_drop if writer.drop_table?
      programs = session.trigger_compilation
      programs if programs && programs.list_of_coded_actions
    end

    # *trigger_programs* are the triggers compiled with this work, or nil when
    # they compile as they fire. *coded* is shared with the programs an action
    # codes, and below a DROP TABLE with every trigger step.
    def initialize(@session : Session, @writer : RowWriter, @trigger_programs : TriggerProgramCache? = nil,
                   coded : Set({ForeignKeyRule, Bool})? = nil)
      @coded = coded || @trigger_programs.try(&.list_of_coded_actions) || Set({ForeignKeyRule, Bool}).new
      @run = WriteRun.new(@session, [] of Value)
    end

    # sqlite3Insert: the programs of the constraint checks, in their order
    # (*list_of_conflict_programs*), then the row's own check. A single-row
    # INSERT (not isMultiWrite) at the top level skips the parent side of
    # an immediate key. *override* is the policy of the BEFORE triggers, which
    # C codes first.
    def insert(table : WriteTable, multi_write : Bool, list_of_conflict_programs : Array(ConflictProgram),
               override : ConflictAction = ConflictAction::Default) : Nil
      compile_triggers(table, SQL::TriggerEvent::Insert, override, before_only: true)
      list_of_conflict_programs.each do |program|
        case program.kind
        in .upsert_update?  then update(table, program.list_of_changed, codes_replace: false, override: ConflictAction::Abort)
        in .replace_delete? then replace_delete(table)
        end
      end
      record(check_row(table, nil, single_row_insert: !multi_write && @writer.statement?))
    end

    # sqlite3Update: when a foreign key needs the statement
    # (sqlite3FkRequired), the old-row column mask and the check of the old
    # row; the REPLACE delete; the check of the new row (again only when
    # required); then the ON UPDATE actions.
    # *list_of_changed* holds the positions the SET list assigns (-1: the
    # rowid), *list_of_changed_names* their names as written, by default the
    # columns' own, and *override* the policy the triggers compile for.
    def update(table : WriteTable, list_of_changed : Array(Int32), codes_replace : Bool,
               override : ConflictAction = ConflictAction::Default, list_of_changed_names : Array(String)? = nil) : Nil
      names = list_of_changed_names || WriteRun.changed_names(table, list_of_changed)
      # update.c counts a generated column that reads an assigned column
      # as assigned before sqlite3FkRequired.
      changes = UpdateChanges.new(@session, table, list_of_changed)
      list_of_changed = changes.list_of_changed
      # sqlite3FkRequired 0: no old-row mask and no check, not even of a
      # key naming the table itself.
      required = !changes.foreign_key_requirement(@session).none?
      old_row_mask(table) if required
      compile_triggers(table, SQL::TriggerEvent::Update, override, names)
      record(check_row(table, list_of_changed)) if required
      replace_delete(table) if codes_replace
      record(check_row(table, list_of_changed)) if required
      actions(table, list_of_changed)
    end

    # sqlite3GenerateRowDelete: the DELETE triggers, the old-row column mask,
    # the check of the old row, then the ON DELETE actions.
    # The implicit DELETE of a DROP still prepares actions for usable keys.
    def delete(table : WriteTable) : Nil
      compile_triggers(table, SQL::TriggerEvent::Delete, ConflictAction::Default)
      delete_row(table)
    end

    # The delete a REPLACE makes, which fires the DELETE triggers with
    # recursive_triggers on (sqlite3GenerateConstraintChecks).
    private def replace_delete(table : WriteTable) : Nil
      compile_triggers(table, SQL::TriggerEvent::Delete, ConflictAction::Replace) if @session.recursive_triggers?
      delete_row(table)
    end

    private def delete_row(table : WriteTable) : Nil
      unless @writer.drop_table?
        old_row_mask(table) unless table.list_of_foreign_keys.empty? && ForeignKeyPreparation.referencing(@session, table).empty?
        record(check_row(table, nil))
      end
      actions(table, nil)
    end

    # sqlite3CodeRowTrigger: compiles the triggers of *table* that a row
    # changed by this writer fires, all of them in the list's order. Grant
    # reports SQL it does not support when the trigger fires.
    private def compile_triggers(table : WriteTable, event : SQL::TriggerEvent, override : ConflictAction,
                                 list_of_names : Array(String)? = nil, before_only : Bool = false) : Nil
      return unless @writer.fires_triggers? && (programs = @trigger_programs)
      table.list_of_triggers(@session).each do |trigger|
        next unless trigger.event == event && trigger.fires_for?(list_of_names)
        next if before_only && !trigger.before?
        begin
          programs.program_for(@session, trigger, table.trigger_target, override)
        rescue error : SQLError
          record_from_program(error.message)
        rescue UnsupportedSQL
        end
      end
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

    # The error of a program below this one (transferParseError).
    private def record_from_program(message : String?) : Nil
      record(message) if @list_of_messages.empty?
    end

    # One sqlite3FkCheck call: the child side (the table's own keys, the
    # newest first), then the parent side (the keys naming the table).
    # Returns the first failure's message, where C returns.
    private def check_row(table : WriteTable, list_of_changed : Array(Int32)?, single_row_insert : Bool = false) : String?
      table.list_of_foreign_keys.reverse_each do |rule|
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
    private def actions(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      ForeignKeyPreparation.referencing(@session, table).each do |child, rule|
        next unless ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        action = list_of_changed ? rule.on_update : rule.on_delete
        next if action == "NO ACTION" || (action == "RESTRICT" && @session.defer_foreign_keys?)
        lookup = begin
          ParentLookup.locate(@run, rule, table)
        rescue error : ForeignKeyMismatch
          record(error.message) unless @writer.drop_table?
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
      program = ForeignKeyPreparation.new(@session, RowWriter::ForeignKeyAction, @trigger_programs, @coded)
      if !on_update && action == "CASCADE"
        program.delete(child)
      elsif column = lookup.generated_target(child)
        program.list_of_messages << %(cannot UPDATE generated column "#{column}")
      else
        # The SET list names the child column paired with each parent key
        # term, which leaves out a column only a repeated term matched.
        program.update(child, lookup.list_of_child_positions, codes_replace: false, override: ConflictAction::Abort)
      end
      record_from_program(program.list_of_messages.last?)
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
