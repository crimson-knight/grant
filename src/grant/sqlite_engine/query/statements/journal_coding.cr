module Grant::SQLiteEngine::Query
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
  # codeRowTrigger) and sets each flag where C does:
  #
  # * mayAbort: a function call, RAISE(ABORT), a NOT NULL, CHECK, rowid or
  #   unique check that resolves to ABORT, the recheck after a REPLACE that
  #   fires programs, a child key's lookup of its new parent, a parent key
  #   whose action leaves the violation standing, and ON DELETE or ON UPDATE
  #   RESTRICT.
  # * isMultiWrite: several source rows, a trigger, foreign key work, a
  #   REPLACE that deletes entries besides the row's own, and an UPDATE or
  #   DELETE that is not limited to one row.
  #
  # The query planner's choices stay out of it: a function in a term the
  # planner drops (a LIKE an index range answers in full) counts here, and
  # so do the constraints of an INSERT ... SELECT that C copies page by page.
  class JournalCoding
    # The functions C codes inline, without OP_Function (INLINE_FUNC).
    INLINE_FUNCTIONS = {"coalesce", "ifnull", "iif", "if", "likely", "unlikely", "likelihood"}
    # The most key columns of a unique index whereShortCut looks one row up by.
    SHORT_CUT_KEY_LIMIT = 3_u8

    # C's isMultiWrite.
    getter? multi_write : Bool = false
    # C's mayAbort.
    getter? may_abort : Bool = false

    # The programs coded: {kind, trigger or foreign key, conflict policy}. C
    # codes each once (getRowTrigger), which ends a cycle.
    @coded = Set({CheckSiteKind, UInt64, ConflictAction}).new
    # The foreign key whose SET NULL action is the newest program coded, or
    # nil when the newest is another program (isSetNullAction).
    @newest_set_null : ForeignKeyRule? = nil
    # The tables with virtual columns that a name can read here.
    @list_of_readable_tables = [] of WriteTable
    # The WITH clauses' queries in reach, the innermost last.
    @list_of_common_tables = [] of SQL::CommonTableExpression
    # The views being walked, so a view that reads itself ends.
    @list_of_open_views = [] of String

    def initialize(@session : Session)
    end

    # usesStmtJournal.
    def journal? : Bool
      @multi_write && @may_abort
    end

    # sqlite3Insert. *list_of_positions* holds the position each source
    # column fills (-1: the rowid); *several_rows* tells a SELECT or more
    # than one VALUES row.
    def insert(table : WriteTable, statement : SQL::Insert, override : ConflictAction, list_of_positions : Array(Int32),
               several_rows : Bool) : Nil
      @multi_write = true if several_rows || statement.returning || fires?(table, SQL::TriggerEvent::Insert, nil)
      with_readable(table, statement.with_clause) do
        statement.source.try { |source| query(source) }
        result_columns(statement.returning)
        table.list_of_columns.each do |column|
          next if list_of_positions.includes?(column.position) || column.position == table.rowid_alias
          column.default_expression.try { |default| expression(default) }
        end
        generated_columns(table)
      end
      gives_rowid = list_of_positions.includes?(-1) ||
                    table.rowid_alias.try { |position| list_of_positions.includes?(position) } || false
      upsert = UpsertPlan.compile(table, statement.upserts, statement.table.alias_name.try(&.value) || table.name)
      triggers(table, SQL::TriggerEvent::Insert, nil, override, before: true)
      constraint_checks(table, override, nil, gives_rowid, upsert)
      new_parent_checks(table, nil)
      triggers(table, SQL::TriggerEvent::Insert, nil, override, before: false)
    end

    # sqlite3Update. *list_of_positions* holds the positions the SET list
    # assigns (-1: the rowid).
    def update(table : WriteTable, statement : SQL::Update, override : ConflictAction, list_of_positions : Array(Int32)) : Nil
      @multi_write = true if statement.returning
      with_readable(table, statement.with_clause) do
        statement.from.try { |from| sources(from) }
        statement.assignments.each { |assignment| expression(assignment.value) }
        statement.where.try { |where| expression(where) }
        result_columns(statement.returning)
      end
      one_row = statement.from.nil? && one_row?(table, statement.table, statement.where, statement.indexed_by, statement.not_indexed)
      list_of_names = statement.assignments.flat_map(&.columns).map(&.value)
      update_rows(table, override, list_of_positions, list_of_names, one_row)
    end

    # sqlite3DeleteFrom.
    def delete(table : WriteTable, statement : SQL::Delete) : Nil
      where = statement.where
      complex = statement.returning || foreign_keys_required?(table) || fires?(table, SQL::TriggerEvent::Delete, nil)
      @multi_write = true if complex
      with_readable(table, statement.with_clause) do
        where.try { |condition| expression(condition) }
        result_columns(statement.returning)
      end
      # The truncate optimization: OP_Clear, no row deleted on its own.
      return if where.nil? && !complex
      @multi_write = true unless one_row?(table, statement.table, where, statement.indexed_by, statement.not_indexed)
      delete_rows(table, ConflictAction::Default, with_triggers: true)
    end

    # A write of *view*: its rows are read, and each runs the INSTEAD OF
    # triggers, coded as BEFORE triggers.
    def view_write(view : ViewInfo, statement : SQL::Statement, override : ConflictAction) : Nil
      @multi_write = true
      case statement
      when SQL::Insert
        with_clause_tables(statement.with_clause) { statement.source.try { |source| query(source) } }
        view_triggers(view, SQL::TriggerEvent::Insert, nil, override)
      when SQL::Update
        with_clause_tables(statement.with_clause) do
          view_query(view)
          statement.assignments.each { |assignment| expression(assignment.value) }
          statement.where.try { |where| expression(where) }
        end
        view_triggers(view, SQL::TriggerEvent::Update, statement.assignments.flat_map(&.columns).map(&.value), override)
      when SQL::Delete
        with_clause_tables(statement.with_clause) do
          view_query(view)
          statement.where.try { |where| expression(where) }
        end
        view_triggers(view, SQL::TriggerEvent::Delete, nil, override)
      end
    end

    private def view_triggers(view : ViewInfo, event : SQL::TriggerEvent, list_of_names : Array(String)?, override : ConflictAction) : Nil
      @session.list_of_triggers_on(view.name, @session.database).each do |trigger|
        trigger_program(trigger, nil, override) if trigger.event == event && trigger.fires_for?(list_of_names)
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
      @multi_write = true if !one_row || requires_foreign_keys || fires?(table, SQL::TriggerEvent::Update, names)
      with_readable(table, nil) { generated_columns(table) }
      # sqlite3TriggerColmask codes the triggers of both times first.
      triggers(table, SQL::TriggerEvent::Update, names, override, before: nil)
      constraint_checks(table, override, changes, changes.changes_key?, nil)
      return unless requires_foreign_keys
      old_parent_checks(table, changes.list_of_changed)
      new_parent_checks(table, changes.list_of_changed)
      actions(table, changes.list_of_changed)
    end

    # sqlite3GenerateRowDelete. A REPLACE delete codes the DELETE triggers
    # only with recursive_triggers on.
    private def delete_rows(table : WriteTable, override : ConflictAction, with_triggers : Bool) : Nil
      triggers(table, SQL::TriggerEvent::Delete, nil, override, before: nil) if with_triggers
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
      # every uniqueness check is then repeated with ABORT.
      fires_programs = replace_fires_programs?(table)
      if changes_key && !table.without_rowid?
        conflict(table, StatementJournal.resolved(override, table.rowid_conflict), upsert.try(&.clause_for_rowid), nil, fires_programs)
      end
      ordered = upsert ? upsert.list_of_rules_in_check_order(table) : table.list_of_rules_in_check_order
      ordered.each do |rule|
        if rule
          next if changes && !visits_index?(table, rule, changes)
          index_expressions(table, rule)
          next unless rule.unique?
          conflict(table, StatementJournal.resolved(override, rule.conflict), upsert.try(&.clause_for(rule)), rule, fires_programs)
        else
          next if changes && !changes_key
          conflict(table, StatementJournal.resolved(override, table.primary_key_conflict), upsert.try(&.clause_for_rowid), nil, fires_programs)
        end
      end
    end

    # What one uniqueness check codes for a conflict: the upsert *clause*
    # that takes it, the REPLACE delete, or a halt. *rule* is nil for the
    # rowid and for a WITHOUT ROWID table's PRIMARY KEY.
    private def conflict(table : WriteTable, action : ConflictAction, clause : UpsertClause?, rule : IndexRule?,
                         fires_programs : Bool) : Nil
      if clause
        upsert_update(table, clause, rule) if clause.do_update?
      elsif action.abort?
        @may_abort = true
      elsif action.replace?
        replace_delete(table, rule, fires_programs)
      end
    end

    # The REPLACE delete of the row a new one conflicts with.
    private def replace_delete(table : WriteTable, rule : IndexRule?, fires_programs : Bool) : Nil
      if fires_programs
        @multi_write = true
        delete_rows(table, ConflictAction::Replace, with_triggers: @session.recursive_triggers?)
        # The recheck, sqlite3UniqueConstraint or sqlite3RowidConstraint with OE_Abort.
        @may_abort = true
      elsif rule || table.without_rowid?
        # sqlite3GenerateRowDelete, without sqlite3MultiWrite.
        index_deletes(table)
      elsif !table.list_of_indexes.empty?
        # The new row takes the place of the old one; its index entries go.
        @multi_write = true
        index_deletes(table)
      end
    end

    # sqlite3UpsertDoUpdate: an UPDATE of the conflicting row with OE_Abort.
    private def upsert_update(table : WriteTable, clause : UpsertClause, rule : IndexRule?) : Nil
      # A WITHOUT ROWID row found through another index halts as corrupt
      # when the table does not hold it.
      @may_abort = true if rule && table.without_rowid?
      with_readable(table, nil) do
        clause.assignments.try(&.list_of_expressions.each { |value| expression(value) })
        clause.where.try { |where| expression(where) }
      end
      update_rows(table, ConflictAction::Abort, clause.list_of_positions, nil, one_row: true)
    end

    private def not_null_checks(table : WriteTable, override : ConflictAction, changes : UpdateChanges?) : Nil
      table.list_of_columns.each do |column|
        own = column.not_null
        next if own.nil? || column.position == table.rowid_alias
        # A generated column is checked whatever the UPDATE assigns.
        next if changes && !column.generated? && !changes.list_of_changed.includes?(column.position)
        action = StatementJournal.resolved(override, own)
        # REPLACE stores the DEFAULT and checks the column again as ABORT.
        @may_abort = true if action.abort? || action.replace?
      end
    end

    private def check_constraints(table : WriteTable, override : ConflictAction, changes : UpdateChanges?) : Nil
      action = StatementJournal.resolved(override, nil)
      table.list_of_checks.each do |check|
        next if changes && !reads_changed?(table, check.expression, changes)
        with_readable(table, nil) { expression(check.expression) }
        # REPLACE is ABORT for a CHECK.
        @may_abort = true if action.abort? || action.replace?
      end
    end

    # ------------------------------------------------------------ foreign keys

    # sqlite3FkCheck with regOld, the keys naming *table*: removing a parent
    # key leaves a violation for the statement's end unless the key is
    # deferred or its action, CASCADE or SET NULL, writes the child rows.
    # What that action's own program can abort on is `actions`' part.
    private def old_parent_checks(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      return unless @session.foreign_keys?
      ForeignKeyPreparation.referencing(@session, table).each do |_, rule|
        next if rule.deferred? || !ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
        action = list_of_changed ? rule.on_update : rule.on_delete
        @may_abort = true unless action == "CASCADE" || action == "SET NULL"
      end
    end

    # sqlite3FkCheck with regNew, *table*'s own keys: an immediate key looks
    # its new parent up (fkLookupParent), except in its own SET NULL action.
    private def new_parent_checks(table : WriteTable, list_of_changed : Array(Int32)?) : Nil
      return unless @session.foreign_keys?
      newest = @newest_set_null
      table.list_of_foreign_keys.each do |rule|
        next if rule.deferred? || (newest && WriteRun.same_rule?(rule, newest))
        next if list_of_changed && !ForeignKeyPreparation.same_name?(rule.parent_table, table.name) &&
                !ForeignKeyPreparation.child_modified?(rule, table, list_of_changed)
        @may_abort = true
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
        kind = on_update ? CheckSiteKind::OnUpdateAction : CheckSiteKind::OnDeleteAction
        next unless @coded.add?({kind, rule.object_id, ConflictAction::Abort})
        @newest_set_null = action == "SET NULL" ? rule : nil
        action_program(table, child, rule, action, on_update)
      end
    end

    # The body fkActionTrigger builds: a DELETE or UPDATE of the child rows,
    # or for RESTRICT a SELECT RAISE(ABORT, ...).
    private def action_program(table : WriteTable, child : WriteTable, rule : ForeignKeyRule, action : String, on_update : Bool) : Nil
      if action == "RESTRICT"
        @may_abort = true
      elsif action == "CASCADE" && !on_update
        @multi_write = true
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
      @may_abort = true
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

    # sqlite3CodeRowTrigger: the triggers of *table* for *event* at the time
    # *before* names (nil: both, in list order).
    private def triggers(table : WriteTable, event : SQL::TriggerEvent, list_of_names : Array(String)?, override : ConflictAction,
                         before : Bool?) : Nil
      table.list_of_triggers(@session).each do |trigger|
        next unless trigger.event == event && (before.nil? || trigger.before? == before) && trigger.fires_for?(list_of_names)
        trigger_program(trigger, table, override)
      end
    end

    # codeRowTrigger: the WHEN and the steps of *trigger*, coded once for
    # each conflict policy.
    private def trigger_program(trigger : TriggerDefinition, table : WriteTable?, override : ConflictAction) : Nil
      return unless @coded.add?({CheckSiteKind::TriggerStep, trigger.object_id, override})
      @newest_set_null = nil
      schema = trigger.database.same?(@session.temp_database) ? nil : @session.schema_name_of(trigger.database)
      saved_tables, saved_common_tables = @list_of_readable_tables, @list_of_common_tables
      @list_of_readable_tables = [] of WriteTable
      @list_of_common_tables = [] of SQL::CommonTableExpression
      begin
        # OLD and NEW read the trigger's table.
        @list_of_readable_tables << table if table && table.has_virtual_columns?
        trigger.statement.when_condition.try { |condition| expression(condition) }
        trigger.statement.body.each { |statement| trigger_step(TriggerProgram.in_schema(statement, schema), override) }
      ensure
        @list_of_readable_tables, @list_of_common_tables = saved_tables, saved_common_tables
      end
    end

    # codeTriggerProgram: one step, with the program's conflict policy when
    # it has one.
    private def trigger_step(statement : SQL::Statement, override : ConflictAction) : Nil
      case statement
      when SQL::SelectStatement then query(statement)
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
      @may_abort = true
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
      return if @may_abort
      with_readable(table, nil) do
        rule.where.try { |where| expression(where) }
        rule.list_of_key_expressions.each { |key| expression(key) }
        rule.layout.list_of_key_positions.each { |position| virtual_column(table.list_of_columns[position]) if position >= 0 }
      end
    end

    # ONEPASS_SINGLE: the WHERE names at most one row, by the rowid or by
    # every column of a unique key (whereShortCut).
    private def one_row?(table : WriteTable, reference : SQL::QualifiedTable, where : SQL::Expression?, indexed_by : SQL::Name?,
                         not_indexed : Bool) : Bool
      return false unless where
      list_of_equal = [] of Int32
      equal_columns(table, reference, where, list_of_equal)
      return false if list_of_equal.empty?
      alias_index = table.rowid_alias
      return true if list_of_equal.includes?(-1) || (alias_index && list_of_equal.includes?(alias_index))
      return false if indexed_by || not_indexed
      if table.without_rowid? && (comparator = table.layout.comparator)
        return true if one_row_key?(table, table.layout.list_of_primary_key_positions, comparator, list_of_equal)
      end
      table.list_of_indexes.any? do |rule|
        rule.unique? && rule.where.nil? && one_row_key?(table, rule.layout.list_of_key_positions, rule.layout.comparator, list_of_equal)
      end
    end

    private def one_row_key?(table : WriteTable, list_of_key_positions : Array(Int32), comparator : KeyComparator,
                             list_of_equal : Array(Int32)) : Bool
      return false if list_of_key_positions.size > SHORT_CUT_KEY_LIMIT
      list_of_key_positions.each_with_index.all? do |position, offset|
        position >= 0 && list_of_equal.includes?(position) &&
          comparator.list_of_key_columns[offset].collation == table.table_info.list_of_collations[position]
      end
    end

    # Adds the columns (-1: the rowid) the terms of *where* set equal to a
    # value that no row of the table decides.
    private def equal_columns(table : WriteTable, reference : SQL::QualifiedTable, where : SQL::Expression, into : Array(Int32)) : Nil
      return unless where.is_a?(SQL::BinaryOperation)
      if where.operator.and?
        equal_columns(table, reference, where.left, into)
        equal_columns(table, reference, where.right, into)
        return
      end
      return unless where.operator.equal? || where.operator.double_equal?
      {({where.left, where.right}), ({where.right, where.left})}.each do |column, value|
        next unless column.is_a?(SQL::ColumnReference) && (value.is_a?(SQL::Literal) || value.is_a?(SQL::Parameter) || trigger_row?(value))
        qualifier = column.table
        next if qualifier && !qualifier.same?(reference.alias_name.try(&.value) || table.name)
        name = column.column.value
        if position = table.table_info.column_index(name)
          into << position
        elsif !table.without_rowid? && RowidName.rowid?(table.table_info, name)
          into << -1
        end
      end
    end

    # A column of NEW or OLD.
    private def trigger_row?(value : SQL::Expression) : Bool
      return false unless value.is_a?(SQL::ColumnReference)
      qualifier = value.table
      return false unless qualifier
      qualifier.same?("new") || qualifier.same?("old")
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

    # ------------------------------------------------------------ expressions

    # sqlite3VdbeAddFunctionCall sets mayAbort for every function call: one
    # by name that is no aggregate, window or inline function, LIKE, GLOB,
    # REGEXP, MATCH, -> and ->>, and CURRENT_TIME and its kin. So does
    # RAISE(ABORT).
    private def expression(value : SQL::Expression) : Nil
      return if @may_abort
      case value
      when SQL::FunctionCall    then @may_abort = true if calls_function?(value)
      when SQL::LikeOperation   then @may_abort = true
      when SQL::BinaryOperation then @may_abort = true if value.operator.extract? || value.operator.extract_text?
      when SQL::Literal
        @may_abort = true if value.kind.current_time? || value.kind.current_date? || value.kind.current_timestamp?
      when SQL::Raise           then @may_abort = true if value.action.abort?
      when SQL::ColumnReference then column_read(value)
      when SQL::Exists          then query(value.query)
      when SQL::ScalarSubquery  then query(value.query)
      when SQL::InSelect        then query(value.query)
      when SQL::InTable
        value.arguments.try(&.each { |argument| expression(argument) })
        source(SQL::TableReference.new(value.schema, value.table, nil, nil, false)) unless value.arguments
      end
      ParameterScan::Walker.each_child(value) { |child| expression(child) }
    end

    private def calls_function?(call : SQL::FunctionCall) : Bool
      return false if call.over || call.over_name
      name = call.name.value.downcase
      return false if INLINE_FUNCTIONS.includes?(name)
      return true unless ExpressionCompiler::AGGREGATE_NAMES.includes?(name)
      # min and max of several values are scalar.
      name.in?("min", "max") && call.arguments.size != 1
    end

    # Reading a virtual column computes it, wherever the row comes from.
    private def column_read(reference : SQL::ColumnReference) : Nil
      name = reference.column.value
      @list_of_readable_tables.each do |table|
        position = table.table_info.column_index(name)
        virtual_column(table.list_of_columns[position]) if position
      end
    end

    private def virtual_column(column : ColumnRule) : Nil
      return if column.generated_stored?
      column.generated_expression.try { |generated| expression(generated) }
    end

    # sqlite3ComputeGeneratedColumns: a row that is written computes them all.
    private def generated_columns(table : WriteTable) : Nil
      table.list_of_columns.each { |column| column.generated_expression.try { |generated| expression(generated) } }
    end

    private def result_columns(list : Array(SQL::ResultColumn)?) : Nil
      list.try &.each do |column|
        if column.is_a?(SQL::ExpressionColumn)
          expression(column.expression)
        else
          @list_of_readable_tables.each { |table| table.list_of_columns.each { |rule| virtual_column(rule) } }
        end
      end
    end

    # sqlite3Select, as far as its expressions go.
    private def query(statement : SQL::SelectStatement) : Nil
      return if @may_abort
      readable = @list_of_readable_tables.size
      with_clause_tables(statement.with_clause) do
        statement.cores.each do |core|
          case core
          when SQL::SelectClause
            core.from.try { |from| sources(from) }
            result_columns(core.columns)
            core.where.try { |where| expression(where) }
            core.group_by.each { |term| expression(term) }
            core.having.try { |having| expression(having) }
          when SQL::ValuesClause
            core.rows.each(&.each { |value| expression(value) })
          end
        end
        statement.order_by.each { |term| expression(term.expression) }
        statement.limit.try do |limit|
          expression(limit.count)
          limit.offset.try { |offset| expression(offset) }
        end
      end
      @list_of_readable_tables.truncate(0, readable)
    end

    private def sources(from : SQL::From) : Nil
      from.items.each do |from_item|
        source(from_item.source)
        from_item.on.try { |condition| expression(condition) }
      end
    end

    private def source(source : SQL::TableSource) : Nil
      case source
      when SQL::TableFunction  then source.arguments.each { |argument| expression(argument) }
      when SQL::SubquerySource then query(source.query)
      when SQL::NestedJoin     then sources(source.from)
      when SQL::TableReference
        name = source.name.value
        schema = source.schema.try(&.value)
        if schema.nil? && (index = @list_of_common_tables.rindex(&.name.same?(name)))
          common_table(index)
        elsif table_info = @session.table(name, schema)
          return unless table_info.has_virtual_columns?
          @session.write_table(name, schema).try { |table| @list_of_readable_tables << table }
        elsif view = @session.view(name)
          view_query(view)
        end
      end
    end

    # The query of a WITH table where a FROM names it: with only the WITH
    # tables around it in reach, which ends a recursive one.
    private def common_table(index : Int32) : Nil
      saved = @list_of_common_tables
      @list_of_common_tables = saved[0, index]
      begin
        query(saved[index].query)
      ensure
        @list_of_common_tables = saved
      end
    end

    private def view_query(view : ViewInfo) : Nil
      name = view.name.downcase
      return if @list_of_open_views.includes?(name)
      @list_of_open_views << name
      begin
        query(view.query)
      ensure
        @list_of_open_views.pop
      end
    end

    # Runs the block with *table*'s columns and *with_clause*'s tables in
    # reach.
    private def with_readable(table : WriteTable, with_clause : SQL::WithClause?, & : ->) : Nil
      return if @may_abort
      count = @list_of_readable_tables.size
      @list_of_readable_tables << table if table.has_virtual_columns?
      with_clause_tables(with_clause) { yield }
      @list_of_readable_tables.truncate(0, count)
    end

    private def with_clause_tables(with_clause : SQL::WithClause?, & : ->) : Nil
      count = @list_of_common_tables.size
      with_clause.try { |clause| @list_of_common_tables.concat(clause.tables) }
      yield
      @list_of_common_tables.truncate(0, count)
    end
  end
end
