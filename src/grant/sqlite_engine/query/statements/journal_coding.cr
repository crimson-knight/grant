module Grant::SQLiteEngine::Query
  # Which action of a foreign key a program was coded for.
  enum ActionProgramKind : UInt8
    OnDelete
    OnUpdate
  end

  # What one write statement and every program C codes for it add to the two
  # flags of C's toplevel Parse that decide its statement journal
  # (`usesStmtJournal = isMultiWrite && mayAbort`, sqlite3FinishCoding).
  #
  # C sets the flags while it generates code, so a flag set by a program
  # counts for the statement: a foreign key action, a trigger, a trigger of
  # an action's child table, a REPLACE delete or an upsert's DO UPDATE. This
  # class walks those programs in the order C codes them (sqlite3Insert,
  # sqlite3Update, sqlite3DeleteFrom, sqlite3GenerateConstraintChecks,
  # sqlite3GenerateRowDelete, sqlite3FkCheck, sqlite3FkActions,
  # codeRowTrigger) and records a `JournalReason` where C sets a flag.
  # journal_queries.cr walks the expressions and queries.
  #
  # What C's planner finds while it generates code stays out of it: a
  # function in a term that an index answers in full (LIKE), one an index
  # already holds, and a LEFT JOIN nobody reads are counted here.
  class JournalCoding
    # The most key columns of a unique index whereShortCut looks one row up by.
    SHORT_CUT_KEY_LIMIT = 3_u8

    # C's isMultiWrite.
    getter? multi_write : Bool = false
    # C's mayAbort.
    getter? may_abort : Bool = false

    # The reasons recorded, a bit for each.
    @reasons : UInt32 = 0_u32

    # A mask of every column (0xffffffff).
    EVERY_COLUMN = UInt32::MAX

    # The action programs coded: {kind, foreign key, conflict policy}. C
    # codes each once (getRowTrigger), which ends a cycle.
    @coded = Set({ActionProgramKind, UInt64, ConflictAction}).new
    # The action and trigger programs being coded, the innermost last
    # (Parse.pTrigCoded of each pOuterParse).
    @list_of_open_actions = [] of {ActionProgramKind, UInt64, ConflictAction}
    @list_of_open_triggers = [] of UInt64
    # The trigger programs coded, each with the mask of the OLD columns it
    # reads (TriggerPrg.aColmask[0]): every column while it is being coded.
    @old_masks = {} of {UInt64, ConflictAction} => UInt32
    # The OLD columns the program being coded has read so far (Parse.oldmask).
    @old_mask : UInt32 = 0_u32
    # The table or view whose trigger is being coded: what NEW and OLD name.
    # Nil outside a trigger.
    @trigger_target : WriteTable | ViewInfo | Nil = nil
    # Whether that trigger is for INSERT, which has no OLD, or for DELETE,
    # which has no NEW. Nil outside a trigger.
    @trigger_event : SQL::TriggerEvent? = nil
    # Whether a trigger's program is being coded, so NEW and OLD are rows.
    @in_trigger : Bool = false
    # The foreign key whose SET NULL action is the program being coded, or
    # nil in any other program (isSetNullAction).
    @set_null_coded : ForeignKeyRule? = nil
    # Where the names of the expression being read are looked up; nil where
    # only NEW and OLD are in reach.
    @scope : Scope? = nil
    # How much of the expression being read C computes.
    @computing : Computing = Computing::Everything
    # The tables of each WITH clause in reach, the innermost clause last.
    @list_of_with_clauses = NO_WITH_CLAUSES
    NO_WITH_CLAUSES = [] of Array(SQL::CommonTableExpression)
    # The WITH tables being walked, and those found to read themselves.
    @list_of_open_common_tables = [] of SQL::CommonTableExpression
    @recursive_common_tables = Set(UInt64).new
    # The WITH tables of the program being coded and the views that were
    # walked. One walk serves every place with the same names in reach, so a
    # WITH table read in many places costs few walks.
    @common_tables = {} of {UInt64, Scope?, Bool, Bool} => Source
    @views = {} of {String, Bool, Bool} => Source
    # The generated columns walked. One reads nothing of the statement around
    # it, so one walk serves the whole analysis.
    @walked_generated_columns = Set(ColumnRule).new

    # Whether the programs being coded are ones the statement's plan does
    # not compile before it runs: those a foreign key action, a REPLACE
    # delete or an upsert's UPDATE fires.
    @fires_late : Bool = false
    # Those programs, compiled to learn whether they can be.
    @late_programs : TriggerProgramCache? = nil

    # With *lists_every_reason* the walk goes on once the statement is known
    # to be able to fail, so `reasons` is complete.
    def initialize(@session : Session, @lists_every_reason : Bool = false)
    end

    # usesStmtJournal.
    def journal? : Bool
      @multi_write && @may_abort
    end

    # The reasons found, in the order `JournalReason` declares them.
    def reasons : Array(JournalReason)
      JournalReason.values.select { |reason| @reasons.bit(reason.value) == 1 }
    end

    # Adds *reason* to the statement's (sqlite3MultiWrite, sqlite3MayAbort).
    protected def record(reason : JournalReason) : Nil
      @reasons |= 1_u32 << reason.value
      @multi_write ||= reason.writes_more?
      @may_abort ||= reason.may_fail?
    end

    # Whether no expression can change the answer any more: they only add
    # reasons to fail.
    private def settled? : Bool
      @may_abort && !@lists_every_reason
    end

    # sqlite3Insert. *list_of_positions* holds the position each source
    # column fills (-1: the rowid); *several_rows* tells a SELECT or more
    # than one VALUES row.
    def insert(table : WriteTable, statement : SQL::Insert, override : ConflictAction, list_of_positions : Array(Int32),
               several_rows : Bool) : Nil
      record(:several_rows) if several_rows
      record(:returning) if statement.returning
      record(:own_trigger) if fires?(table, SQL::TriggerEvent::Insert, nil)
      copies_rows = !statement.returning && !foreign_keys_required?(table) && !fires?(table, SQL::TriggerEvent::Insert, nil) &&
                    RowTransfer.copies?(@session, table, statement, override)
      if copies_rows
        # C copies the entries of the other table as they are, and codes one
        # check, of the rowid.
        record(:key_taken) if table.rowid_alias && StatementJournal.resolved(override, table.rowid_conflict).abort?
        return
      end
      gives_rowid = !table.without_rowid? && (list_of_positions.includes?(-1) ||
                                              table.rowid_alias.try { |position| list_of_positions.includes?(position) } || false)
      # OP_MustBeInt of the rowid given. A NULL written there takes a new
      # rowid without it, unless a BEFORE trigger reads the row first.
      record(:rowid_given) if gives_rowid && (several_rows || !null_rowid?(table, statement, list_of_positions) || fires_before_insert?(table))
      record(:strict_table) if table.definition.strict?
      with_readable(table, statement.with_clause) do
        statement.source.try { |source| query(source, :rows) }
        result_columns(statement.returning)
        table.list_of_columns.each do |column|
          next if list_of_positions.includes?(column.position) || column.position == table.rowid_alias
          column.default_expression.try { |default| expression(default) }
        end
        generated_columns(table)
      end
      upsert = UpsertPlan.compile(table, statement.upserts, statement.table.alias_name.try(&.value) || table.name)
      triggers(table, SQL::TriggerEvent::Insert, nil, override, before: true)
      constraint_checks(table, override, nil, gives_rowid, upsert)
      new_parent_checks(table, nil)
      triggers(table, SQL::TriggerEvent::Insert, nil, override, before: false)
    end

    # What UPDATE ... FROM reads beside the table it changes.
    private def read_from(from : SQL::From?) : Nil
      scope = @scope
      return unless from && scope
      saved, @scope = @scope, nil
      sources(from, scope, sorts_itself: true)
      @scope = saved
      join_terms(from, scope)
    end

    # The name the columns of *reference* go by.
    private def name_of(reference : SQL::QualifiedTable) : String
      (reference.alias_name || reference.name).value
    end

    # Whether the one VALUES row of *statement* writes NULL for the rowid.
    private def null_rowid?(table : WriteTable, statement : SQL::Insert, list_of_positions : Array(Int32)) : Bool
      core = statement.source.try(&.cores.first?)
      return false unless core.is_a?(SQL::ValuesClause)
      # The last name of the rowid counts (ipkColumn).
      offset = list_of_positions.rindex { |position| position < 0 || position == table.rowid_alias }
      value = core.rows.first?.try(&.[offset]?) if offset
      value.is_a?(SQL::Literal) && value.kind.null?
    end

    # sqlite3Update. *list_of_positions* holds the positions the SET list
    # assigns (-1: the rowid).
    def update(table : WriteTable, statement : SQL::Update, override : ConflictAction, list_of_positions : Array(Int32)) : Nil
      record(:returning) if statement.returning
      with_readable(table, statement.with_clause, name_of(statement.table)) do
        read_from(statement.from)
        statement.assignments.each { |assignment| expression(assignment.value) }
        statement.where.try { |where| terms(where) }
        result_columns(statement.returning)
      end
      one_row = statement.from.nil? && one_row?(table, statement.table, statement.where, statement.indexed_by, statement.not_indexed, statement.with_clause)
      list_of_names = statement.assignments.flat_map(&.columns).map(&.value)
      update_rows(table, override, list_of_positions, list_of_names, one_row)
    end

    # sqlite3DeleteFrom.
    def delete(table : WriteTable, statement : SQL::Delete) : Nil
      where = statement.where
      fires, requires_foreign_keys = fires?(table, SQL::TriggerEvent::Delete, nil), foreign_keys_required?(table)
      record(:returning) if statement.returning
      record(:own_trigger) if fires
      record(:foreign_key_work) if requires_foreign_keys
      with_readable(table, statement.with_clause, name_of(statement.table)) do
        where.try { |condition| terms(condition) }
        result_columns(statement.returning)
      end
      # The truncate optimization: OP_Clear, no row deleted on its own.
      return unless where || statement.returning || fires || requires_foreign_keys
      record(:several_rows) unless one_row?(table, statement.table, where, statement.indexed_by, statement.not_indexed, statement.with_clause)
      delete_rows(table, ConflictAction::Default, with_triggers: true, returning: !statement.returning.nil?)
    end

    # A write of *view*: its rows are read, and each runs the INSTEAD OF
    # triggers, coded as BEFORE triggers.
    def view_write(view : ViewInfo, statement : SQL::Statement, override : ConflictAction) : Nil
      record(:view_write)
      case statement
      when SQL::Insert
        with_clause_tables(statement.with_clause) do
          statement.source.try { |source| query(source, :rows) }
          result_columns(statement.returning)
        end
        view_triggers(view, SQL::TriggerEvent::Insert, nil, override)
      when SQL::Update
        with_readable(view, statement.with_clause, name_of(statement.table)) do
          read_from(statement.from)
          statement.assignments.each { |assignment| expression(assignment.value) }
          statement.where.try { |where| terms(where) }
          result_columns(statement.returning)
        end
        view_triggers(view, SQL::TriggerEvent::Update, statement.assignments.flat_map(&.columns).map(&.value), override)
      when SQL::Delete
        with_readable(view, statement.with_clause, name_of(statement.table)) do
          statement.where.try { |where| terms(where) }
          result_columns(statement.returning)
        end
        view_triggers(view, SQL::TriggerEvent::Delete, nil, override)
      end
    end

    private def view_triggers(view : ViewInfo, event : SQL::TriggerEvent, list_of_names : Array(String)?, override : ConflictAction) : Nil
      @session.list_of_triggers_on(view.name, @session.database).each do |trigger|
        trigger_program(trigger, view, override) if trigger.event == event && trigger.fires_for?(list_of_names)
      end
    end

    # ------------------------------------------------------------ rows

    # What sqlite3Update codes for the rows it changes: *list_of_names* are
    # the SET list's names (nil: the positions' own), *one_row* is
    # ONEPASS_SINGLE.
    private def update_rows(table : WriteTable, override : ConflictAction, list_of_positions : Array(Int32),
                            list_of_names : Array(String)?, one_row : Bool) : Nil
      changes = UpdateChanges.new(@session, table, list_of_positions)
      names = list_of_names || list_of_positions.map do |position|
        position < 0 ? "rowid" : table.list_of_columns[position].column_name
      end
      requires_foreign_keys = !changes.foreign_key_requirement(@session).none?
      record(:several_rows) unless one_row
      record(:foreign_key_work) if requires_foreign_keys
      record(:own_trigger) if fires?(table, SQL::TriggerEvent::Update, names)
      # OP_MustBeInt of a rowid the SET list names, and OP_TypeCheck.
      record(:rowid_given) if changes.changes_rowid?
      record(:strict_table) if table.definition.strict?
      with_readable(table, nil) { generated_columns(table) }
      # sqlite3TriggerColmask codes the triggers of both times first.
      trigger_mask(table, SQL::TriggerEvent::Update, names, override)
      constraint_checks(table, override, changes, changes.changes_key?, nil)
      return unless requires_foreign_keys
      old_parent_checks(table, changes.list_of_changed)
      new_parent_checks(table, changes.list_of_changed)
      actions(table, changes.list_of_changed)
    end

    # sqlite3GenerateRowDelete. A REPLACE delete codes the DELETE triggers
    # only with recursive_triggers on. RETURNING is a trigger that reads
    # every column.
    private def delete_rows(table : WriteTable, override : ConflictAction, with_triggers : Bool, returning : Bool = false) : Nil
      mask = returning ? EVERY_COLUMN : 0_u32
      mask |= trigger_mask(table, SQL::TriggerEvent::Delete, nil, override) if with_triggers
      old_columns(table, mask | foreign_key_mask(table))
      old_parent_checks(table, nil)
      index_deletes(table)
      actions(table, nil)
    end

    # sqlite3GenerateConstraintChecks for an INSERT (*changes* nil) or an
    # UPDATE. *changes_key* is pkChng: an INSERT gives the rowid, an UPDATE
    # assigns the row's key.
    private def constraint_checks(table : WriteTable, override : ConflictAction, changes : UpdateChanges?, changes_key : Bool,
                                  upsert : UpsertPlan?) : Nil
      not_null_checks(table, override, changes)
      check_constraints(table, override, changes)
      # regTrigCnt: a REPLACE fires triggers or does foreign key work, and
      # every unique key visited is then checked again with ABORT.
      fires_programs = replace_possible?(table, override, changes_key) && replace_fires_programs?(table)
      # seenReplace.
      replaces = false
      if changes_key && !table.without_rowid?
        action = StatementJournal.resolved(override, table.rowid_conflict)
        clause = upsert.try(&.clause_for_rowid)
        conflict(table, action, clause, nil, fires_programs)
        replaces = action.replace? && clause.nil?
      end
      ordered = upsert ? upsert.list_of_rules_in_check_order(table) : table.list_of_rules_in_check_order
      ordered.each do |rule|
        if rule
          next if changes && !visits_index?(table, rule, changes)
          # The WHERE or an expression can fail after the REPLACE's delete.
          record(:index_computed_after_replace) if replaces && (rule.where || !rule.list_of_key_expressions.empty?)
          index_expressions(table, rule)
          next unless rule.unique?
          action = StatementJournal.resolved(override, rule.conflict)
          clause = upsert.try(&.clause_for(rule))
        else
          next if changes && !changes_key
          action = StatementJournal.resolved(override, table.primary_key_conflict)
          clause = upsert.try(&.clause_for_rowid)
        end
        conflict(table, action, clause, rule, fires_programs)
        replaces ||= action.replace? && clause.nil?
        record(:key_recheck) if fires_programs
      end
    end

    # Whether some conflict of the statement is resolved by REPLACE: by its
    # OR clause, or without one by the rowid it changes or any key.
    private def replace_possible?(table : WriteTable, override : ConflictAction, changes_key : Bool) : Bool
      return override.replace? unless override.default?
      (changes_key && !table.without_rowid? && table.rowid_conflict.replace?) ||
        (table.without_rowid? && table.primary_key_conflict.replace?) ||
        table.list_of_indexes.any?(&.conflict.replace?)
    end

    # What one uniqueness check codes for a conflict: the upsert *clause*
    # that takes it, the REPLACE delete, or a halt. *rule* is nil for the
    # rowid and for a WITHOUT ROWID table's PRIMARY KEY.
    private def conflict(table : WriteTable, action : ConflictAction, clause : UpsertClause?, rule : IndexRule?,
                         fires_programs : Bool) : Nil
      if clause
        upsert_update(table, clause, rule) if clause.do_update?
      elsif action.abort?
        record(:key_taken)
      elsif action.replace?
        replace_delete(table, rule, fires_programs)
      end
    end

    # The REPLACE delete of the row a new one conflicts with.
    private def replace_delete(table : WriteTable, rule : IndexRule?, fires_programs : Bool) : Nil
      if fires_programs
        record(:replace_runs_programs)
        with_late_programs { delete_rows(table, ConflictAction::Replace, with_triggers: @session.recursive_triggers?) }
        # sqlite3UniqueConstraint or sqlite3RowidConstraint with OE_Abort.
        record(:key_recheck)
      elsif rule || table.without_rowid?
        # sqlite3GenerateRowDelete, without sqlite3MultiWrite.
        index_deletes(table)
      elsif !table.list_of_indexes.empty?
        # The new row takes the place of the old one; its index entries go.
        record(:replace_removes_entries)
        index_deletes(table)
      end
    end

    # sqlite3UpsertDoUpdate: an UPDATE of the conflicting row with OE_Abort.
    private def upsert_update(table : WriteTable, clause : UpsertClause, rule : IndexRule?) : Nil
      # A WITHOUT ROWID row found through another index halts as corrupt
      # when the table does not hold it.
      record(:upsert_through_other_key) if rule && table.without_rowid?
      with_readable(table, nil) do
        clause.assignments.try(&.list_of_expressions.each { |value| expression(value) })
        clause.where.try { |where| expression(where) }
      end
      with_late_programs { update_rows(table, ConflictAction::Abort, clause.list_of_positions, nil, one_row: true) }
    end

    private def not_null_checks(table : WriteTable, override : ConflictAction, changes : UpdateChanges?) : Nil
      table.list_of_columns.each do |column|
        own = column.not_null
        next if own.nil? || column.position == table.rowid_alias
        # A generated column is checked whatever the UPDATE assigns.
        next if changes && !column.generated? && !changes.list_of_changed.includes?(column.position)
        action = StatementJournal.resolved(override, own)
        # REPLACE stores the DEFAULT and checks the column again as ABORT.
        record(:not_null) if action.abort? || action.replace?
      end
    end

    private def check_constraints(table : WriteTable, override : ConflictAction, changes : UpdateChanges?) : Nil
      action = StatementJournal.resolved(override, nil)
      table.list_of_checks.each do |check|
        next if changes && !reads_changed?(table, check.expression, changes)
        with_readable(table, nil) { expression(check.expression) }
        # REPLACE is ABORT for a CHECK.
        record(:check) if action.abort? || action.replace?
      end
    end

    # ------------------------------------------------------------ foreign keys

    # sqlite3FkCheck with regOld, the keys naming *table*: removing a parent
    # key leaves a violation for the statement's end unless the key is
    # deferred or its action, CASCADE or SET NULL, writes the child rows. A
    # trigger of the child table can stop that action (fkTriggersExist).
    private def old_parent_checks(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      return unless @session.foreign_keys?
      ForeignKeyPreparation.referencing(@session, table).each do |child, rule|
        next if rule.deferred? || !ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        action = list_of_changed ? rule.on_update : rule.on_delete
        event = list_of_changed.nil? && action == "CASCADE" ? SQL::TriggerEvent::Delete : SQL::TriggerEvent::Update
        record(:parent_removed) unless (action == "CASCADE" || action == "SET NULL") && !fires?(child, event, nil)
      end
    end

    # sqlite3FkCheck with regNew, *table*'s own keys: an immediate key looks
    # its new parent up (fkLookupParent), except in its own SET NULL action.
    private def new_parent_checks(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      return unless @session.foreign_keys?
      set_null = @set_null_coded
      table.list_of_foreign_keys.each do |rule|
        next if rule.deferred? || (set_null && WriteRun.same_rule?(rule, set_null))
        next if list_of_changed && !ForeignKeyPreparation.same_name?(rule.parent_table, table.name) &&
                !ForeignKeyPreparation.child_modified?(rule, table, list_of_changed)
        record(:new_reference)
      end
    end

    # sqlite3FkActions: the program of each key naming *table*, coded with
    # OE_Abort (fkActionTrigger).
    private def actions(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      return unless @session.foreign_keys?
      on_update = !list_of_changed.nil?
      ForeignKeyPreparation.referencing(@session, table).each do |child, rule|
        next unless ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        action = on_update ? rule.on_update : rule.on_delete
        next if action == "NO ACTION" || (action == "RESTRICT" && @session.defer_foreign_keys?)
        kind = on_update ? ActionProgramKind::OnUpdate : ActionProgramKind::OnDelete
        key = {kind, rule.object_id, ConflictAction::Abort}
        unless @coded.add?(key)
          record(:program_fires_itself) if @list_of_open_actions.includes?(key)
          next
        end
        saved_set_null, @set_null_coded = @set_null_coded, action == "SET NULL" ? rule : nil
        @list_of_open_actions << key
        with_late_programs { action_program(table, child, rule, action, on_update) }
        @list_of_open_actions.pop
        @set_null_coded = saved_set_null
      end
    end

    # The body fkActionTrigger builds: a DELETE or UPDATE of the child rows,
    # or for RESTRICT a SELECT RAISE(ABORT, ...).
    private def action_program(table : WriteTable, child : WriteTable, rule : ForeignKeyRule, action : String, on_update : Bool) : Nil
      if action == "RESTRICT"
        record(:restrict_action)
      elsif action == "CASCADE" && !on_update
        delete_rows(child, ConflictAction::Default, with_triggers: true)
      else
        run = @lookup_run ||= WriteRun.new(@session, [] of Value)
        list_of_positions = ParentLookup.locate(run, rule, table).list_of_child_positions
        if action == "SET DEFAULT"
          list_of_positions.each { |position| child.list_of_columns[position].default_expression.try { |default| expression(default) } }
        end
        update_rows(child, ConflictAction::Abort, list_of_positions, nil, one_row: false)
      end
    rescue ForeignKeyMismatch
      # The statement's foreign key preparation reports a key without a
      # parent key before a row is written.
      record(:step_does_not_compile)
    end

    # Locates the parent keys of SET NULL, SET DEFAULT and CASCADE updates.
    @lookup_run : WriteRun? = nil

    # sqlite3FkRequired(pTab, 0, 0): *table* is the child or the parent of a
    # foreign key.
    private def foreign_keys_required?(table : WriteTable) : Bool
      @session.foreign_keys? && (!table.list_of_foreign_keys.empty? || !@session.list_of_child_tables(table).empty?)
    end

    # regTrigCnt of sqlite3GenerateConstraintChecks: a REPLACE delete fires
    # DELETE triggers (with recursive_triggers on) or does foreign key work.
    private def replace_fires_programs?(table : WriteTable) : Bool
      foreign_keys_required?(table) || (@session.recursive_triggers? && fires?(table, SQL::TriggerEvent::Delete, nil))
    end

    # ------------------------------------------------------------ triggers

    # sqlite3TriggersExist: a trigger of *table* fires for *event*.
    private def fires?(table : WriteTable, event : SQL::TriggerEvent, list_of_names : Array(String)?) : Bool
      table.list_of_triggers(@session).any? { |trigger| trigger.event == event && trigger.fires_for?(list_of_names) }
    end

    # Whether a BEFORE INSERT trigger of *table* fires.
    private def fires_before_insert?(table : WriteTable) : Bool
      table.list_of_triggers(@session).any? { |trigger| trigger.event.insert? && trigger.before? }
    end

    # COLUMN_MASK: the bit of the column at *position*. A mask has 32 bits,
    # so a column past them stands for every column.
    private def column_mask(position : Int32) : UInt32
      position > 31 ? EVERY_COLUMN : 1_u32 << position
    end

    # sqlite3TriggerColmask: codes the triggers of *table* for *event* and
    # returns the OLD columns they read.
    private def trigger_mask(table : WriteTable, event : SQL::TriggerEvent, list_of_names : Array(String)?, override : ConflictAction) : UInt32
      table.list_of_triggers(@session).reduce(0_u32) do |mask, trigger|
        next mask unless trigger.event == event && trigger.fires_for?(list_of_names)
        mask | trigger_program(trigger, table, override)
      end
    end

    # sqlite3FkOldmask: the columns of *table* its own foreign keys hold,
    # and those of the unique indexes that keys naming it look up.
    private def foreign_key_mask(table : WriteTable) : UInt32
      return 0_u32 unless @session.foreign_keys?
      mask = 0_u32
      table.list_of_foreign_keys.each { |rule| rule.list_of_child_positions.each { |position| mask |= column_mask(position) } }
      run = @lookup_run ||= WriteRun.new(@session, [] of Value)
      ForeignKeyPreparation.referencing(@session, table).each do |_, rule|
        lookup = ParentLookup.locate(run, rule, table)
        lookup.list_of_parent_positions.each { |position| mask |= column_mask(position) } unless lookup.key.rowid?
      rescue SQLError
        # The statement's foreign key preparation reports a key without a
        # parent key before a row is written.
      end
      mask
    end

    # The OLD row a DELETE loads for its triggers and foreign keys: reading
    # a virtual column of *mask* computes it.
    private def old_columns(table : WriteTable, mask : UInt32) : Nil
      return if mask == 0 || !table.has_virtual_columns?
      with_readable(table, nil) do
        table.list_of_columns.each do |column|
          virtual_column(table, column) if mask == EVERY_COLUMN || (column.position < 32 && mask.bit(column.position) == 1)
        end
      end
    end

    # sqlite3CodeRowTrigger: the triggers of *table* for *event* at the time
    # *before* names.
    private def triggers(table : WriteTable, event : SQL::TriggerEvent, list_of_names : Array(String)?, override : ConflictAction,
                         before : Bool) : Nil
      table.list_of_triggers(@session).each do |trigger|
        next unless trigger.event == event && trigger.before? == before && trigger.fires_for?(list_of_names)
        trigger_program(trigger, table, override)
      end
    end

    private def with_late_programs(& : ->) : Nil
      saved, @fires_late = @fires_late, true
      yield
      @fires_late = saved
    end

    # C compiles every program before the statement starts and refuses the
    # statement when one names a table that is gone. Grant finds that out when
    # a late program fires, and undoes the rows written until then.
    private def check_late_program(trigger : TriggerDefinition, table : WriteTable, override : ConflictAction) : Nil
      programs = @late_programs ||= @session.trigger_compilation || TriggerProgramCache.new(remembers_failures: true)
      return if programs.compiles?(@session, trigger, table.trigger_target, override)
      record(:late_program_fails)
    end

    # codeRowTrigger: the WHEN and the steps of *trigger*, coded once for
    # each conflict policy. Returns the OLD columns the program reads, which
    # is every column when it is reached again before it ends. A trigger that
    # reaches itself can nest too deep (getRowTrigger).
    private def trigger_program(trigger : TriggerDefinition, target : WriteTable | ViewInfo, override : ConflictAction) : UInt32
      key = {trigger.object_id, override}
      if mask = @old_masks[key]?
        record(:program_fires_itself) if @list_of_open_triggers.includes?(trigger.object_id)
        return mask
      end
      @old_masks[key] = EVERY_COLUMN
      check_late_program(trigger, target, override) if target.is_a?(WriteTable) && @fires_late
      schema = trigger.database.same?(@session.temp_database) ? nil : @session.schema_name_of(trigger.database)
      saved_scope, saved_with_clauses = @scope, @list_of_with_clauses
      @scope, @list_of_with_clauses = nil, NO_WITH_CLAUSES
      saved_common_tables, @common_tables = @common_tables, {} of {UInt64, Scope?, Bool, Bool} => Source
      saved_mask, saved_trigger_target, saved_in_trigger = @old_mask, @trigger_target, @in_trigger
      @old_mask, @trigger_target, @in_trigger = 0_u32, target, true
      saved_event, @trigger_event = @trigger_event, trigger.event
      saved_set_null, @set_null_coded = @set_null_coded, nil
      @list_of_open_triggers << trigger.object_id
      begin
        trigger.statement.when_condition.try { |condition| expression(condition) }
        trigger.statement.body.each { |statement| trigger_step(TriggerProgram.in_schema(statement, schema), override) }
        @old_masks[key] = @old_mask
      ensure
        @scope, @list_of_with_clauses, @common_tables = saved_scope, saved_with_clauses, saved_common_tables
        @old_mask, @trigger_target, @in_trigger = saved_mask, saved_trigger_target, saved_in_trigger
        @set_null_coded, @trigger_event = saved_set_null, saved_event
        @list_of_open_triggers.pop
      end
    end

    # codeTriggerProgram: one step, with the program's conflict policy when
    # it has one.
    private def trigger_step(statement : SQL::Statement, override : ConflictAction) : Nil
      case statement
      when SQL::SelectStatement then query(statement, :discarded)
      when SQL::Insert
        own = statement.verb.replace? ? ConflictAction::Replace : ConflictAction.from(statement.conflict)
        policy = override.default? ? own : override
        write_target(statement.table, statement, policy) do |table|
          insert(table, statement, policy, StatementJournal.source_positions(table, statement), StatementJournal.several_rows?(statement))
        end
      when SQL::Update
        policy = override.default? ? ConflictAction.from(statement.conflict) : override
        write_target(statement.table, statement, policy) do |table|
          list_of_positions = statement.assignments.flat_map(&.columns).map { |name| table.table_info.column_index(name.value) || table.rowid_alias || -1 }
          update(table, statement, policy, list_of_positions)
        end
      when SQL::Delete
        write_target(statement.table, statement, ConflictAction::Default) { |table| delete(table, statement) }
      end
    rescue SQLError
      # A step that does not compile fails when its program is compiled.
      record(:step_does_not_compile)
    end

    # Yields the table a trigger step writes, or codes the step's write of a
    # view.
    private def write_target(reference : SQL::QualifiedTable, statement : SQL::Statement,
                             override : ConflictAction, & : WriteTable ->) : Nil
      if table = @session.write_table(reference.name.value, reference.schema.try(&.value))
        yield table
      elsif view = @session.view(reference.name.value)
        view_write(view, statement, override)
      end
    end

    # ------------------------------------------------------------ indexes

    # aRegIdx: whether update.c makes a new entry for *rule*'s index.
    private def visits_index?(table : WriteTable, rule : IndexRule, changes : UpdateChanges) : Bool
      return true if changes.deletes_old_row_first?(changes.foreign_key_requirement(@session))
      list_of_changed = changes.list_of_changed
      return true if rule.layout.list_of_key_positions.any? { |position| position >= 0 && list_of_changed.includes?(position) }
      return true if rule.list_of_key_expressions.any? { |key| reads_changed?(table, key, changes) }
      rule.where.try { |where| reads_changed?(table, where, changes) } || false
    end

    # sqlite3GenerateRowIndexDelete: the key of every index entry.
    private def index_deletes(table : WriteTable) : Nil
      table.list_of_indexes.each { |rule| index_expressions(table, rule) }
    end

    # The expressions an entry of *rule*'s index is computed from.
    private def index_expressions(table : WriteTable, rule : IndexRule) : Nil
      with_readable(table, nil) do
        rule.where.try { |where| expression(where) }
        rule.list_of_key_expressions.each { |key| expression(key) }
        rule.layout.list_of_key_positions.each { |position| virtual_column(table, table.list_of_columns[position]) if position >= 0 }
      end
    end

    # ONEPASS_SINGLE: the WHERE names at most one row (WHERE_ONEROW), by the
    # rowid or by every column of a unique key. Past three columns C's cost
    # estimates choose between the key, another index and a scan of the
    # table, so a longer key counts as one row only where nothing competes.
    private def one_row?(table : WriteTable, reference : SQL::QualifiedTable, where : SQL::Expression?, indexed_by : SQL::Name?,
                         not_indexed : Bool, with_clause : SQL::WithClause?) : Bool
      return false unless where
      list_of_terms = UniqueKeyTerm.list(@session, table, reference, where, @trigger_target.as?(WriteTable), with_clause)
      return false if list_of_terms.empty?
      names_rowid = list_of_terms.any? { |term| term.position < 0 }
      if indexed_by
        rule = table.list_of_indexes.find { |candidate| indexed_by.same?(candidate.layout.entry.object_name) }
        return false unless rule
        layout = rule.layout
        # The rowid ends every index entry, so with it the index need not be unique.
        return names_rowid && key_named?(table, layout.list_of_key_positions, layout.comparator, list_of_terms, takes_is: true) unless rule.unique?
        return one_row_key?(table, layout.list_of_key_positions, layout.comparator, list_of_terms, short_cut: false) ||
          (names_rowid && key_named?(table, layout.list_of_key_positions, layout.comparator, list_of_terms, takes_is: true))
      end
      return true if names_rowid
      if table.without_rowid?
        comparator = table.layout.comparator
        list_of_key_positions = table.layout.list_of_primary_key_positions
        return true if comparator && (not_indexed || table.list_of_indexes.empty? || list_of_key_positions.size <= SHORT_CUT_KEY_LIMIT) &&
                       key_named?(table, list_of_key_positions, comparator, list_of_terms, takes_is: true)
      elsif not_indexed
        return false
      end
      table.list_of_indexes.any? do |rule|
        rule.unique? && rule.where.nil? &&
          rule.layout.list_of_key_positions.size <= SHORT_CUT_KEY_LIMIT &&
          one_row_key?(table, rule.layout.list_of_key_positions, rule.layout.comparator, list_of_terms, short_cut: !not_indexed)
      end
    end

    # Whether *list_of_terms* limits a unique index to one entry. NULLs repeat
    # in a unique index, so a key that can hold one takes `=` only, and past
    # one column only where whereShortCut looks (*short_cut*).
    private def one_row_key?(table : WriteTable, list_of_key_positions : Array(Int32), comparator : KeyComparator,
                             list_of_terms : Array(UniqueKeyTerm), short_cut : Bool) : Bool
      # Index.uniqNotNull.
      not_null = list_of_key_positions.all? do |position|
        position >= 0 && (position == table.rowid_alias || !table.list_of_columns[position].not_null.nil?)
      end
      return false unless not_null || list_of_key_positions.size == 1 || (short_cut && list_of_key_positions.size <= SHORT_CUT_KEY_LIMIT)
      key_named?(table, list_of_key_positions, comparator, list_of_terms, takes_is: not_null)
    end

    # Whether *list_of_terms* sets every column of the key equal to a value,
    # each with the key's own collation and an affinity its order serves.
    private def key_named?(table : WriteTable, list_of_key_positions : Array(Int32), comparator : KeyComparator,
                           list_of_terms : Array(UniqueKeyTerm), takes_is : Bool) : Bool
      list_of_key_positions.each_with_index.all? do |position, offset|
        next false if position < 0
        named = position == table.rowid_alias ? -1 : position
        collation = comparator.list_of_key_columns[offset].collation
        list_of_terms.any? { |term| term.position == named && term.serves?(collation) && (takes_is || !term.is?) }
      end
    end

    # sqlite3ExprReferencesUpdatedColumn.
    private def reads_changed?(table : WriteTable, value : SQL::Expression, changes : UpdateChanges) : Bool
      if value.is_a?(SQL::ColumnReference)
        name = value.column.value
        position = table.table_info.column_index(name)
        return changes.changes_rowid? if position.nil? || position == table.rowid_alias
        return changes.list_of_changed.includes?(position)
      end
      ParameterScan::Walker.children(value).any? { |child| reads_changed?(table, child, changes) }
    end
  end
end
