module Grant::SQLiteEngine::Query
  # A constraint failure with C's message and the conflict action that
  # decides what the failed statement keeps: ABORT undoes the statement,
  # FAIL keeps what it already changed, ROLLBACK ends the transaction.
  class ConstraintError < SQLError
    getter action : ConflictAction

    def initialize(message : String, @action : ConflictAction = ConflictAction::Abort)
      super(message, CONSTRAINT)
    end
  end

  # How an INSERT of one row ended.
  enum InsertResult
    Inserted
    Ignored
    Upserted
  end

  # The state of one write statement while it runs: the tables it writes
  # with their rules, the foreign key counter of its immediate constraints,
  # the rows it changed, and the AUTOINCREMENT values to record at its end.
  class WriteRun
    getter session : Session
    getter list_of_parameters : Array(Value)
    property changes = 0_i64
    # A single-row INSERT (not isMultiWrite): a missing parent of an
    # immediate foreign key fails the row before it is written.
    property? single_row = false
    # C would give the statement a statement journal (`StatementJournal`);
    # without one a runtime error keeps the rows already written.
    getter? statement_journal = true

    # Whether the statement is its own transaction (no BEGIN or SAVEPOINT
    # around it).
    property? autocommit = false

    # An autocommit statement without a statement journal images no pages
    # in its savepoint level: a failure rolls the whole transaction back
    # from the WAL or the rollback journal. Inside a transaction the level
    # keeps its images, so a failed statement is undone alone.
    def statement_journal=(value : Bool) : Bool
      pager = @session.database.pager
      pager.skip_savepoint_images if autocommit? && !value
      pager.uncount_statement unless value
      @statement_journal = value
    end

    # Rows CREATE TABLE ... AS SELECT copies count nowhere.
    property? silent = false
    # FOREIGN KEY violations of immediate constraints still open in this
    # statement (Vdbe.nFkConstraint).
    property immediate_violations = 0_i64
    # True while an action (CASCADE, SET NULL) or REPLACE runs a nested
    # write: it changes no counters the statement reports.
    property nested = 0

    # AUTOINCREMENT: the largest rowid per table (memMax), written to
    # sqlite_sequence when the statement ends.
    # Made on first use: most statements touch no AUTOINCREMENT table.
    @autoincrement_maximum : Hash(String, Int64)?
    @list_of_autoincrement_tables : Array(WriteTable)?

    def initialize(@session : Session, @list_of_parameters : Array(Value))
    end

    # Makes this finished run the run of a new statement of the same
    # session, as `new` would make it: every instance variable (those the
    # other files of the class declare too) goes back to its declared
    # default, so no counter or cache of the last statement remains. The
    # session keeps one finished run for the next write
    # (`Session#run_write`), since every write statement makes one.
    def restart(list_of_parameters : Array(Value)) : self
      {% for ivar in @type.instance_vars %}
        {% unless ivar.name == "session".id || ivar.name == "list_of_parameters".id %}
          @{{ ivar.name }} = {{ ivar.default_value }}
        {% end %}
      {% end %}
      @list_of_parameters = list_of_parameters
      self
    end

    # The main database; a table's own is `WriteTable#database`.
    def database : Database
      @session.database
    end

    def foreign_keys? : Bool
      @session.foreign_keys?
    end

    # The rules of *name*, raising "no such table" for a missing table.
    def table(name : String, schema : String? = nil) : WriteTable
      @session.write_table(name, schema) || raise SQLError.new("no such table: #{name}")
    end

    # --- INSERT -------------------------------------------------------------

    # Inserts *row* (declared column order; the rowid alias may hold the
    # rowid or NULL) into *table*. *explicit_rowid* is a rowid given by name
    # (`INSERT INTO t(rowid, ...)`) for a table without an alias. Returns the
    # outcome, the rowid and the row as stored.
    def insert_row(table : WriteTable, row : Array(Value), explicit_rowid : Value, override : ConflictAction,
                   upsert : UpsertPlan? = nil) : {InsertResult, Int64?, Array(Value)}
      if triggers_fire?(table, SQL::TriggerEvent::Insert, before: true)
        new_rowid, new = new_row_before_insert(table, row, explicit_rowid)
        fire_table_triggers(table, SQL::TriggerEvent::Insert, true, nil, nil, new_rowid, new, override)
      end
      rowid = nil.as(Int64?)
      # A rowid new_rowid chose is one no row has (the largest plus one, or
      # a random one checked to be unused), so no check looks it up again.
      rowid_is_new = false
      unless table.without_rowid?
        alias_index = table.rowid_alias
        candidate = alias_index ? row[alias_index] : explicit_rowid
        if candidate.nil?
          rowid = new_rowid(table)
          rowid_is_new = true
        else
          rowid = WriteRun.must_be_int(candidate)
        end
        row[alias_index] = rowid if alias_index
        # autoIncStep: the new rowid counts toward sqlite_sequence before
        # any constraint is checked, so an ignored row still moves it.
        note_autoincrement(table, rowid)
      end
      compute_generated(table, row, rowid)
      result = check_constraints(table, rowid, row, nil, override, upsert, rowid_is_new)
      return {result[0], result[1], result[2]} unless result[0].inserted?
      if foreign_keys?
        child_added(table, row)
        parent_added(table, rowid, row)
      end
      refuse_write_under_lock(table)
      entry_list = @session.take_index_entry_list
      begin
        entries = index_entries_into(entry_list, table, row, rowid)
        table.database.write_row(table.layout, rowid, row, entries, primary_slot: primary_slot(table, entries))
      ensure
        @session.give_back_index_entry_list(entry_list)
      end
      if rowid && @nested == 0 && !@silent
        @session.last_insert_rowid = rowid
      end
      count_change
      capture_returning(rowid, row)
      unless @silent
        fire_table_triggers(table, SQL::TriggerEvent::Insert, false, nil, nil, rowid, row, override)
      end
      {InsertResult::Inserted, rowid, row}
    end

    # The RETURNING rows of the statement this run writes; nil without
    # RETURNING.
    property returning : ReturningRows? = nil

    # codeReturningTrigger: a row the statement itself writes (not a
    # trigger step's, a foreign key action's or a REPLACE's) is returned as
    # it is written, before its AFTER triggers fire.
    private def capture_returning(rowid : Int64?, row : Array(Value)) : Nil
      returning = @returning
      return unless returning && @nested == 0 && @trigger_depth == 0
      returning.capture(rowid, row)
    end

    # A row the statement changed counts in changes(); a row a trigger step
    # changed counts in total_changes() when the step ends (OP_ResetCount);
    # a row a foreign key action changed counts there at once, as the rows
    # of C's action programs do, even when the statement then fails.
    private def count_change : Nil
      return if @silent
      if @nested > 0
        @session.total_changes += 1
      elsif @trigger_depth > 0
        @step_changes += 1
      else
        @changes += 1
      end
    end

    # OP_MustBeInt for a rowid: integers stay, reals and text that hold an
    # integer exactly convert, anything else is "datatype mismatch".
    def self.must_be_int(value : Value) : Int64
      converted = ValueSemantics.apply_affinity(value, ExpressionAffinity::Integer)
      return converted if converted.is_a?(Int64)
      raise SQLError.new("datatype mismatch", SQLError::MISMATCH)
    end

    private def new_rowid(table : WriteTable) : Int64
      if table.definition.autoincrement?
        floor = autoincrement_maximum(table)
        rowid = table.database.next_rowid(table.layout, floor)
        return rowid
      end
      table.database.next_rowid(table.layout)
    end

    private def autoincrement_maximum(table : WriteTable) : Int64
      key = autoincrement_key(table)
      maximum = @autoincrement_maximum ||= {} of String => Int64
      if value = maximum[key]?
        return value
      end
      (@list_of_autoincrement_tables ||= [] of WriteTable) << table
      maximum[key] = table.database.sequence_of(table.name) || 0_i64
    end

    private def note_autoincrement(table : WriteTable, rowid : Int64) : Nil
      return unless table.definition.autoincrement?
      key = autoincrement_key(table)
      current = autoincrement_maximum(table)
      @autoincrement_maximum.try { |maximum| maximum[key] = rowid } if rowid > current
    end

    private def autoincrement_key(table : WriteTable) : String
      "#{@session.schema_name_of(table.database)}.#{table.name.downcase}"
    end

    # sqlite3AutoincrementBegin's tables, opened by any INSERT into them
    # (even one that inserts no row).
    def open_autoincrement(table : WriteTable) : Nil
      autoincrement_maximum(table) if table.definition.autoincrement?
    end

    # sqlite3AutoincrementEnd: each AUTOINCREMENT table's largest rowid goes
    # to sqlite_sequence when it passed the value stored there.
    def finish_autoincrement : Nil
      maximum = @autoincrement_maximum
      list_of_tables = @list_of_autoincrement_tables
      return unless maximum && list_of_tables
      list_of_tables.each do |table|
        value = maximum[autoincrement_key(table)]
        stored = table.database.sequence_of(table.name)
        next if stored && stored >= value
        table.database.write_sequence(table.name, value)
      end
    end

    # --- Constraint checks ----------------------------------------------

    # What the constraint checks decide: Inserted means "write the row", and
    # the last value says whether a REPLACE deleted a row on the way (C's
    # bReplace, after which an UPDATE finds its own row again).
    alias CheckResult = {InsertResult, Int64?, Array(Value), Bool}

    # What the checks of an UPDATE read of its SET list: the columns it
    # changes (aXRef), and whether update.c visits every index because the
    # old row is deleted before the new one is checked (`hasFK > 1 ||
    # chngKey`).
    record UpdatedKeys, changes : UpdateChanges, visits_every_index : Bool

    # sqlite3GenerateConstraintChecks for a new row (*old* nil) or an updated
    # one, in C's order:
    # 1. NOT NULL, in two passes, and CHECK;
    # 2. the rowid, unless its REPLACE waits for the indexes (ipkTop) or an
    #    upsert's first clause targets an index (upsertIpkDelay);
    # 3. each index, those declared ON CONFLICT REPLACE last: its WHERE and
    #    key expressions are computed, which can fail, then a unique key is
    #    checked. A REPLACE deletes the conflicting row at once, with its
    #    triggers and foreign key actions;
    # 4. the rowid, when it waited; for an upsert it comes in the loop, after
    #    the last index a clause takes (`UpsertPlan#rowid_follows?`), and its
    #    REPLACE is taken back when a later key skips or fails the row;
    # 5. when a REPLACE could run DELETE triggers or foreign key actions
    #    (regTrigCnt), the keys that resolved to REPLACE once more, now as
    #    ABORT (`recheck_replaced_keys`).
    #
    # Applies the column affinities to *row* in place. *updated* is given for
    # an UPDATE.
    def check_constraints(table : WriteTable, rowid : Int64?, row : Array(Value), old : {Int64?, Array(Value)}?,
                          override : ConflictAction, upsert : UpsertPlan?,
                          rowid_is_new : Bool = false, updated : UpdatedKeys? = nil) : CheckResult
      return {InsertResult::Ignored, rowid, row, false} unless not_null_holds?(table, rowid, row, override, updated)
      # sqlite3TableAffinity runs before the first CHECK or index, so without
      # a CHECK a rowid conflict comes first: a STRICT table reports it before
      # a value of the wrong type, and the `excluded` of a DO UPDATE for the
      # rowid holds the values as given.
      types_checked_after_rowid = table.list_of_checks.empty? &&
                                  (table.definition.strict? || (upsert.try(&.clause_for_rowid).try(&.do_update?) || false))
      apply_column_types(table, rowid, row) unless types_checked_after_rowid
      return {InsertResult::Ignored, rowid, row, false} unless checks_hold?(table, rowid, row, override, updated)
      unique_override = override
      clause_for_all = nil.as(UpsertClause?)
      if upsert && (first = upsert.list_of_clauses.first?) && first.untargeted? && upsert.list_of_clauses.size == 1
        if first.do_update?
          unique_override = ConflictAction::Update
          clause_for_all = first
        else
          unique_override = ConflictAction::Ignore
          upsert = nil
        end
      end
      # A REPLACE deleted a row (seenReplace), and one that could run a
      # trigger or an action (regTrigCnt counts them).
      replaced = false
      fired = false
      # Where the rowid's REPLACE goes back to when a key checked after it
      # skips or fails the row.
      undo_point = nil.as(UndoPoint?)
      rowid_action = ConflictAction::Default
      rowid_clause = nil.as(UpsertClause?)
      if rowid && !table.without_rowid?
        rowid_action = resolved(unique_override, table.rowid_conflict)
        if upsert && (clause = upsert.clause_for_rowid)
          rowid_clause = clause
          rowid_action = clause.do_update? ? ConflictAction::Update : ConflictAction::Ignore
        elsif clause_for_all
          rowid_clause = clause_for_all
        end
      end
      # upsertIpkDelay: the first clause targets an index, so the rowid waits
      # for the index of the last clause before one that takes the rowid.
      rowid_waits_for_clause = false
      if upsert && (first_clause = upsert.list_of_clauses.first?)
        rowid_waits_for_clause = !first_clause.untargeted? && !first_clause.targets_rowid?
      end
      rowid_waits = rowid_waits_for_clause ||
                    (rowid_action.replace? && rowid_action != unique_override && !table.list_of_indexes.empty?)
      unless rowid_waits
        conflict = check_rowid(table, rowid, row, old, rowid_action, rowid_clause, upsert, rowid_is_new, updated)
        return conflict if conflict.is_a?(CheckResult)
        replaced = conflict
        fired = conflict && replace_fires?(table)
      end
      apply_column_types(table, rowid, row) if types_checked_after_rowid
      # nil stands for a WITHOUT ROWID table's PRIMARY KEY.
      ordered = upsert ? upsert.list_of_rules_in_check_order(table) : table.list_of_rules_in_check_order
      ordered.each do |rule|
        clause = clause_for(rule, upsert) || clause_for_all
        if checks_key?(table, rule, updated) && (victim_key = conflicting_key(table, rule, row, rowid))
          unless old && same_row?(table, victim_key, old)
            case action = key_action(table, rule, unique_override, clause)
            when .ignore?
              undo_replace(undo_point) if undo_point
              return {InsertResult::Ignored, rowid, row, false}
            when .update?
              return update_conflicting_row(table, rule, victim_key, rowid, row, clause)
            when .replace?
              if victim = existing_row(table, victim_key)
                compute_keys_before_replace(table, rowid, row, updated)
                replace_row(table, victim, locks_table: !old.nil?)
              end
              replaced = true
              fired ||= replace_fires?(table)
            else
              undo_replace(undo_point) if undo_point && action.fail?
              raise ConstraintError.new(key_message(table, rule), action)
            end
          end
        elsif rule && !rule.unique?
          compute_key(table, rule, rowid, row, updated)
        end
        if rowid_waits_for_clause && clause && upsert && upsert.rowid_follows?(clause)
          rowid_waits_for_clause = rowid_waits = false
          undo_point = open_undo_point if rowid_action.replace? && a_later_key_can_stop?(table, ordered, upsert)
          conflict = check_rowid(table, rowid, row, old, rowid_action, rowid_clause, upsert, rowid_is_new, updated)
          return conflict if conflict.is_a?(CheckResult)
          replaced ||= conflict
          fired ||= conflict && replace_fires?(table)
        end
      end
      if rowid_waits
        conflict = check_rowid(table, rowid, row, old, rowid_action, rowid_clause, upsert, rowid_is_new, updated)
        return conflict if conflict.is_a?(CheckResult)
        replaced ||= conflict
        fired ||= conflict && replace_fires?(table)
      end
      @session.close_undo_point(undo_point.depth) if undo_point
      if fired
        recheck_replaced_keys(table, rowid, row, old, unique_override, upsert, updated, ordered)
        refuse_duplicate(table, rowid, row, old, ordered)
      end
      {InsertResult::Inserted, rowid, row, replaced}
    end

    # What a REPLACE's delete, with its triggers and foreign key actions, can
    # change before a later key stops the row.
    record UndoPoint, depth : Int32, immediate_violations : Int64, deferred_violations : DeferredViolations, total_changes : Int64

    # Whether a key checked after the rowid's REPLACE can skip or fail the
    # row: the one order in which a REPLACE deletes first. Without an upsert
    # every REPLACE comes last. With one whose clauses take indexes alone, C
    # checks the rowid after the last of those and before the other keys, so
    # their IGNORE or FAIL leaves C with a damaged file, or without the row
    # when its delete ran a trigger or an action (#382). ABORT and ROLLBACK
    # undo the statement in both.
    private def a_later_key_can_stop?(table : WriteTable, ordered : Array(IndexRule?), upsert : UpsertPlan) : Bool
      ordered.any? { |rule| rule && rule.unique? && (rule.conflict.ignore? || rule.conflict.fail?) && upsert.clause_for(rule).nil? }
    end

    private def open_undo_point : UndoPoint
      UndoPoint.new(@session.open_undo_point, @immediate_violations, @session.deferred_violations, @session.total_changes)
    end

    private def undo_replace(point : UndoPoint) : Nil
      @session.undo_to(point.depth)
      @immediate_violations = point.immediate_violations
      @session.deferred_violations = point.deferred_violations
      @session.total_changes = point.total_changes
    end

    # The action a constraint resolves to: the statement's OR clause, else
    # the constraint's own, else ABORT.
    private def resolved(override : ConflictAction, own : ConflictAction) : ConflictAction
      StatementJournal.resolved(override, own)
    end

    # sqlite3UpsertOfIndex: the clause of *upsert* that covers the key of
    # *rule* (nil: a WITHOUT ROWID table's PRIMARY KEY).
    private def clause_for(rule : IndexRule?, upsert : UpsertPlan?) : UpsertClause?
      return unless upsert
      rule ? upsert.clause_for(rule) : upsert.clause_for_rowid
    end

    # The NOT NULL constraints; false when an IGNORE skips the row. The first
    # pass leaves out generated columns, and a REPLACE puts the DEFAULT in.
    # The second pass computes the generated columns again from those
    # DEFAULTs, then checks, in column order, the generated columns and the
    # columns REPLACE resolved, where REPLACE means ABORT.
    private def not_null_holds?(table : WriteTable, rowid : Int64?, row : Array(Value), override : ConflictAction,
                                updated : UpdatedKeys?) : Bool
      used_a_default = false
      table.list_of_columns.each do |column|
        next if column.generated? || !null_refused?(table, column, row, updated)
        action = resolved(override, column.not_null || ConflictAction::Default)
        if action.replace? && column.default_expression
          row[column.position] = default_value(table, column)
          used_a_default = true
          next
        end
        return false if action.ignore?
        raise ConstraintError.new(not_null_message(table, column), action.replace? ? ConflictAction::Abort : action)
      end
      return true unless used_a_default || table.has_generated_columns?
      compute_generated(table, row, rowid) if used_a_default
      table.list_of_columns.each do |column|
        next unless null_refused?(table, column, row, updated)
        action = resolved(override, column.not_null || ConflictAction::Default)
        return false if action.ignore?
        raise ConstraintError.new(not_null_message(table, column), action.replace? ? ConflictAction::Abort : action)
      end
      true
    end

    # Whether *column* is NOT NULL and holds a NULL C checks for: the rowid
    # alias is never NULL, and an UPDATE leaves out an ordinary column it does
    # not set (aiChng).
    private def null_refused?(table : WriteTable, column : ColumnRule, row : Array(Value), updated : UpdatedKeys?) : Bool
      return false if column.not_null.nil? || !row[column.position].nil? || column.position == table.rowid_alias
      updated.nil? || column.generated? || updated.changes.list_of_changed.includes?(column.position)
    end

    private def not_null_message(table : WriteTable, column : ColumnRule) : String
      "NOT NULL constraint failed: #{table.name}.#{column.column_name}"
    end

    # sqlite3TableAffinity: each column's affinity, or a STRICT table's type
    # checks.
    private def apply_column_types(table : WriteTable, rowid : Int64?, row : Array(Value)) : Nil
      database.store_values!(table.definition, row)
      if (alias_index = table.rowid_alias) && rowid
        row[alias_index] = rowid
      end
    end

    # The CHECK constraints, in declaration order; false when an IGNORE skips
    # the row. An UPDATE passes one that reads no column it changes, whatever
    # the row holds (sqlite3ExprReferencesUpdatedColumn).
    private def checks_hold?(table : WriteTable, rowid : Int64?, row : Array(Value), override : ConflictAction,
                             updated : UpdatedKeys?) : Bool
      return true if table.list_of_checks.empty?
      checks = check_programs(table)
      table.list_of_checks.each_with_index do |check, index|
        program = checks[index]
        program.list_of_pseudo_tables[0].row = row
        program.list_of_pseudo_tables[0].rowid = rowid
        value = program.evaluate(@list_of_parameters).try(&.[0]?)
        next if value.nil? || ValueSemantics.truth(value) != false
        next if updated && !table.reads_a_changed_column?(@session, check.expression, updated.changes)
        action = resolved(override, ConflictAction::Default)
        return false if action.ignore?
        action = ConflictAction::Abort if action.replace?
        raise ConstraintError.new("CHECK constraint failed: #{check.constraint_name}", action)
      end
      true
    end

    # The rowid uniqueness check: false when no row has the rowid, true when
    # REPLACE deleted the row that had it, else the outcome that ends the
    # checks.
    private def check_rowid(table : WriteTable, rowid : Int64?, row : Array(Value), old : {Int64?, Array(Value)}?,
                            action : ConflictAction, clause : UpsertClause?,
                            upsert : UpsertPlan?, rowid_is_new : Bool, updated : UpdatedKeys?) : CheckResult | Bool
      return false if rowid.nil? || rowid_is_new || table.without_rowid?
      return false if old && old[0] == rowid
      return false unless table.database.row_exists?(table.layout, rowid)
      case action
      when .ignore?
        {InsertResult::Ignored, rowid, row, false}
      when .update?
        target = table.database.row_at(table.layout, rowid) || return false
        upsert_update(table, {rowid.as(Int64?), target}, rowid, row, clause || raise(Error.new("upsert without a clause")))
      when .replace?
        victim = table.database.row_at(table.layout, rowid) || return false
        compute_keys_before_replace(table, rowid, row, updated)
        replace_row(table, {rowid.as(Int64?), victim}, locks_table: false)
        true
      else
        raise ConstraintError.new(rowid_message(table), action)
      end
    end

    # Computes the WHERE and the key expressions of the index of *rule* for
    # the new row where C does, among the checks of the other indexes, for the
    # error they can raise. An index without expressions costs nothing here.
    private def compute_key(table : WriteTable, rule : IndexRule, rowid : Int64?, row : Array(Value), updated : UpdatedKeys?) : Nil
      index = rule.layout
      return unless index.needs_evaluation? && writes_index?(table, rule, updated)
      index_entry(table, index, row, rowid) if index_includes?(table, index, row, rowid) && index.has_expressions?
    end

    # Before a REPLACE deletes a row, computes every index expression of the
    # new row when an error would leave that delete standing: in a transaction,
    # for a statement without a statement journal. C computes the keys of the
    # later indexes after the delete, and so loses the row in some of these
    # statements (#382).
    private def compute_keys_before_replace(table : WriteTable, rowid : Int64?, row : Array(Value), updated : UpdatedKeys?) : Nil
      return if autocommit? || statement_journal?
      table.list_of_indexes.each { |rule| compute_key(table, rule, rowid, row, updated) }
    end

    # "Recheck all uniqueness constraints after replace triggers have run":
    # the rowid, then each key that resolved to REPLACE, in the order of the
    # first checks. A row a trigger or an action put in the way is ABORT now.
    #
    # An UPDATE's own key always passes, and any other row's key is always
    # refused. C means the same but compares other values (#382): for a rowid
    # table the register the first checks left (regR, without OP_IdxRowid),
    # and for a WITHOUT ROWID table with a key of several columns only until
    # the first column that differs.
    private def recheck_replaced_keys(table : WriteTable, rowid : Int64?, row : Array(Value), old : {Int64?, Array(Value)}?,
                                      unique_override : ConflictAction, upsert : UpsertPlan?, updated : UpdatedKeys?,
                                      ordered : Array(IndexRule?)) : Nil
      if rowid && !table.without_rowid? && !(old && old[0] == rowid) && table.database.row_exists?(table.layout, rowid)
        raise ConstraintError.new(rowid_message(table), ConflictAction::Abort)
      end
      ordered.each do |rule|
        next unless checks_key?(table, rule, updated)
        next unless key_action(table, rule, unique_override, clause_for(rule, upsert)).replace?
        refuse_another_row(table, rule, rowid, row, old)
      end
    end

    # Refuses the duplicates C's recheck does not look for and stores (#382): a
    # key whose action is not REPLACE, and a key the SET list does not name,
    # whose value a trigger changed in the row and gave to another. It comes
    # after C's own recheck, and lets an UPDATE pass whose row a trigger or an
    # action deleted: C skips that row, so nothing is written.
    private def refuse_duplicate(table : WriteTable, rowid : Int64?, row : Array(Value), old : {Int64?, Array(Value)}?,
                                 ordered : Array(IndexRule?)) : Nil
      return if old && refreshed(table, old[0], old[1]).nil?
      ordered.each do |rule|
        next if rule && (!rule.unique? || leaves_alone?(table, rule.layout, old, row, rowid))
        refuse_another_row(table, rule, rowid, row, old)
      end
    end

    # Raises when a row other than the UPDATE's own (*old*) holds the key of
    # *rule* the new row takes.
    private def refuse_another_row(table : WriteTable, rule : IndexRule?, rowid : Int64?, row : Array(Value),
                                   old : {Int64?, Array(Value)}?) : Nil
      existing_key = conflicting_key(table, rule, row, rowid)
      return if existing_key.nil? || (old && same_row?(table, existing_key, old))
      raise ConstraintError.new(key_message(table, rule), ConflictAction::Abort)
    end

    # regTrigCnt: whether deleting a row of *table* for a REPLACE can run a
    # program that writes: a DELETE trigger, with recursive_triggers on, or
    # foreign key work.
    private def replace_fires?(table : WriteTable) : Bool
      return true if @session.recursive_triggers? && triggers_for?(table, SQL::TriggerEvent::Delete)
      has_foreign_key_work?(table)
    end

    # sqlite3FkRequired for a delete: whether *table* is the child or the
    # parent of any foreign key while they are enforced.
    private def has_foreign_key_work?(table : WriteTable) : Bool
      foreign_keys? && (!table.list_of_foreign_keys.empty? || !@session.list_of_child_tables(table).empty?)
    end

    # The tables OP_CursorLock holds, one entry for each lock, the newest last.
    @list_of_locked_tables : Array(WriteTable)? = nil

    # Deletes *victim*, the row a REPLACE conflicts with (sqlite3GenerateRowDelete).
    # A trigger's RAISE(IGNORE) ends the delete where it is, and the checks go
    # on.
    #
    # With *locks_table* (an UPDATE's unique index) and DELETE triggers that
    # fire, C locks the table's cursor meanwhile (OP_CursorLock), so a trigger
    # or an action that writes the table fails.
    private def replace_row(table : WriteTable, victim : {Int64?, Array(Value)}, locks_table : Bool) : Nil
      locks_table &&= @session.recursive_triggers? && triggers_for?(table, SQL::TriggerEvent::Delete)
      locked = locks_table ? (@list_of_locked_tables ||= [] of WriteTable) : nil
      lock_count = locked.try(&.size) || 0
      locked.try(&.push(table))
      begin
        delete_row(table, victim[0], victim[1], replace: true, override: ConflictAction::Replace, holds_lock: locks_table)
      rescue TriggerIgnore
      ensure
        locked.try(&.truncate(0, lock_count))
      end
    end

    # saveAllCursors: a write of a table whose cursor OP_CursorLock holds is
    # SQLITE_CONSTRAINT_PINNED. The delete that took the lock writes with that
    # cursor itself, so it passes *holds_lock*.
    private def refuse_write_under_lock(table : WriteTable, holds_lock : Bool = false) : Nil
      locked = @list_of_locked_tables
      return if locked.nil? || locked.empty?
      held = locked.count { |other| other.database.same?(table.database) && same_table?(other.name, table.name) }
      raise ConstraintError.new("constraint failed") if held > (holds_lock ? 1 : 0)
    end

    # Gives up the newest lock when its delete left *table* without a row: C's
    # cursor then stands on none, and saveCursorsOnList refuses a write only
    # for a cursor that does, whatever the triggers insert from here on.
    private def give_up_lock_of_empty_table(table : WriteTable) : Nil
      cursor_rows(table) { return }
      @list_of_locked_tables.try(&.pop)
    end

    # Whether the statement checks the key of *rule* (nil: a WITHOUT ROWID
    # table's PRIMARY KEY): every unique key for an INSERT; for an UPDATE the
    # PRIMARY KEY when it changes, and the indexes update.c visits (aRegIdx).
    private def checks_key?(table : WriteTable, rule : IndexRule?, updated : UpdatedKeys?) : Bool
      return updated.nil? || updated.changes.changes_key? unless rule
      rule.unique? && writes_index?(table, rule, updated)
    end

    # Whether the statement writes the index of *rule* (aRegIdx is not 0).
    private def writes_index?(table : WriteTable, rule : IndexRule, updated : UpdatedKeys?) : Bool
      updated.nil? || updated.visits_every_index || names_a_set_column?(table, rule.layout, updated.changes.list_of_changed)
    end

    # The rowid, or WITHOUT ROWID key, of the row that holds the key of *rule*
    # (nil: the PRIMARY KEY) *row* would take; nil when no row does, or when a
    # partial index leaves *row* out.
    private def conflicting_key(table : WriteTable, rule : IndexRule?, row : Array(Value), rowid : Int64?) : Int64 | Array(Value) | Nil
      unless rule
        existing = table.database.row_with_key_of(table.layout, row)
        return unless existing
        positions = table.layout.list_of_primary_key_positions
        return Array(Value).new(positions.size) { |offset| existing[positions[offset]] }
      end
      index = rule.layout
      return unless index_includes?(table, index, row, rowid)
      entry = table.database.index_entry_matching(index, index_entry(table, index, row, rowid))
      entry ? existing_key_of(table, index, entry) : nil
    end

    # The action a conflict on the key of *rule* (nil: the PRIMARY KEY) takes:
    # that of the upsert *clause* that covers it, or the resolved one.
    private def key_action(table : WriteTable, rule : IndexRule?, unique_override : ConflictAction, clause : UpsertClause?) : ConflictAction
      if clause
        return clause.do_update? ? ConflictAction::Update : ConflictAction::Ignore
      end
      resolved(unique_override, rule ? rule.conflict : table.primary_key_conflict)
    end

    # The DO UPDATE of *clause* for the row that holds the key of *rule*.
    private def update_conflicting_row(table : WriteTable, rule : IndexRule?, key : Int64 | Array(Value),
                                       rowid : Int64?, row : Array(Value), clause : UpsertClause?) : CheckResult
      target = existing_row(table, key) || raise CorruptDatabase.new("a unique key of #{table.name} names a missing row")
      upsert_update(table, target, rowid, row, clause || raise(Error.new("upsert without a clause")))
    end

    # sqlite3RowidConstraint's message.
    private def rowid_message(table : WriteTable) : String
      column = table.rowid_alias.try { |index| table.list_of_columns[index].column_name } || "rowid"
      "UNIQUE constraint failed: #{table.name}.#{column}"
    end

    # sqlite3UniqueConstraint's message for the key of *rule* (nil: the
    # PRIMARY KEY).
    private def key_message(table : WriteTable, rule : IndexRule?) : String
      return unique_message(rule) if rule
      columns = table.layout.list_of_primary_key_positions.map { |position| "#{table.name}.#{table.list_of_columns[position].column_name}" }
      "UNIQUE constraint failed: #{columns.join(", ")}"
    end

    # C names the columns, or for an index with an expression term the
    # index (sqlite3UniqueConstraint).
    def unique_message(rule : IndexRule) : String
      if rule.layout.has_expressions?
        return "UNIQUE constraint failed: index '#{rule.layout.entry.object_name}'"
      end
      "UNIQUE constraint failed: #{rule.columns_text}"
    end

    # The rowid (or WITHOUT ROWID key) an index entry points at.
    private def existing_key_of(table : WriteTable, index : IndexLayout, existing : Array(Value)) : Int64 | Array(Value)
      if table.without_rowid?
        positions = table.layout.list_of_primary_key_positions
        row = Array(Value).new(table.list_of_columns.size, nil)
        index.list_of_key_positions.each_with_index { |position, offset| row[position] = existing[offset] }
        index.list_of_tail_positions.each_with_index { |position, offset| row[position] = existing[index.key_count + offset] }
        positions.map { |position| row[position].as(Value) }
      else
        value = existing.last
        value.is_a?(Int64) ? value : raise CorruptDatabase.new("index #{index.entry.object_name} entry without a rowid")
      end
    end

    private def same_row?(table : WriteTable, key : Int64 | Array(Value), old : {Int64?, Array(Value)}) : Bool
      if key.is_a?(Int64)
        old[0] == key
      else
        comparator = table.layout.comparator || raise Error.new("WITHOUT ROWID table #{table.name} has no key order")
        table.layout.list_of_primary_key_positions.each_with_index.all? do |position, offset|
          ValueSemantics.compare(key[offset], old[1][position], comparator.list_of_key_columns[offset].collation) == 0
        end
      end
    end

    private def existing_row(table : WriteTable, key : Int64 | Array(Value)) : {Int64?, Array(Value)}?
      if key.is_a?(Int64)
        found = table.database.row_at(table.layout, key)
        found ? {key.as(Int64?), found} : nil
      else
        probe = Array(Value).new(table.list_of_columns.size, nil)
        table.layout.list_of_primary_key_positions.each_with_index { |position, offset| probe[position] = key[offset] }
        found = table.database.row_with_key_of(table.layout, probe)
        found ? {nil.as(Int64?), found} : nil
      end
    end

    # The entry of *index* for the row: the key terms (expression terms
    # evaluated over the row, sqlite3ExprCodeLoadIndexColumn) and the rowid
    # or primary key.
    #
    # With *key*, the entry is written into that array instead of a new one.
    def index_entry(table : WriteTable, index : IndexLayout, row : Array(Value), rowid : Int64?, key : Array(Value)? = nil) : Array(Value)
      unless index.has_expressions?
        return key ? index.fill_entry(key, row, rowid) : index.entry_for(row, rowid)
      end
      rule = table.list_of_indexes.find(&.layout.same?(index)) ||
             table.list_of_indexes.find { |candidate| candidate.layout.entry.object_name == index.entry.object_name } ||
             raise Error.new("index #{index.entry.object_name} is not an index of #{table.name}")
      program = key_expression_program(table, rule)
      pseudo = program.list_of_pseudo_tables[0]
      pseudo.row = row
      pseudo.rowid = rowid
      values = program.evaluate(@list_of_parameters) || raise Error.new("index #{index.entry.object_name} expressions gave no row")
      key ? index.fill_entry(key, row, rowid, values) : index.entry_for(row, rowid, values)
    end

    # Compiles the expression terms of *rule*, raising what C's
    # sqlite3ResolveSelfReference reports for them and for a partial
    # index's WHERE.
    def check_index_expressions(table : WriteTable, rule : IndexRule) : Nil
      rule.list_of_key_expressions.each { |expression| refuse_in_index(expression, "index expressions") }
      rule.where.try { |where| refuse_in_index(where, "partial index WHERE clauses") }
      return if rule.list_of_key_expressions.empty?
      key_expression_program(table, rule)
    end

    # Functions without SQLITE_FUNC_CONSTANT, which an index may not call.
    INDEX_PROHIBITED_FUNCTIONS = ExpressionWalk::NONDETERMINISTIC +
                                 %w[sqlite_version sqlite_source_id sqlite_compileoption_get sqlite_compileoption_used]

    # resolve.c notValidImpl under NC_IdxExpr and NC_PartIdx: a subquery, a
    # bound parameter or a non-deterministic function fails CREATE INDEX
    # (the first met, walking the expression before its operands).
    private def refuse_in_index(expression : SQL::Expression, context : String) : Nil
      if expression.is_a?(SQL::ScalarSubquery) || expression.is_a?(SQL::Exists) || expression.is_a?(SQL::InSelect)
        raise SQLError.new("subqueries prohibited in #{context}")
      end
      raise SQLError.new("parameters prohibited in #{context}") if expression.is_a?(SQL::Parameter)
      if (expression.is_a?(SQL::FunctionCall) && INDEX_PROHIBITED_FUNCTIONS.includes?(expression.name.value.downcase)) ||
         @session.nondeterministic_like?(expression)
        raise SQLError.new("non-deterministic functions prohibited in #{context}")
      end
      index_compiler.children_of(expression).each { |child| refuse_in_index(child, context) }
    end

    private getter index_compiler : Compiler { Compiler.new(@session) }

    private def key_expression_program(table : WriteTable, rule : IndexRule) : RowProgram
      table.key_expression_programs[rule.layout.entry.object_name] ||= begin
        pseudo = PseudoTable.new(table.name, table.table_info)
        RowProgram.new(@session, RowProgram.columns(rule.list_of_key_expressions), [pseudo], deterministic_context: "an index")
      end
    end

    # What `moved_index_entries` returns when no entry moves (the common
    # UPDATE of columns no index holds); its callers only read it.
    NO_INDEX_ENTRIES = [] of {IndexLayout, Array(Value)}

    # The index entries an UPDATE that keeps *rowid* removes and adds. When
    # every index lacks a WHERE and expression terms and its columns hold
    # the same values in both rows, every entry stays and no key is built;
    # otherwise the entries of both rows are built and compared.
    private def moved_index_entries(table : WriteTable, old_row : Array(Value), new_row : Array(Value),
                                    rowid : Int64?, list_of_changed : Array(Int32)) : {Array({IndexLayout, Array(Value)}), Array({IndexLayout, Array(Value)})}
      if table.list_of_index_layouts.all? { |index| !index.needs_evaluation? && !names_a_set_column?(table, index, list_of_changed) && same_columns?(index, old_row, new_row) }
        return {NO_INDEX_ENTRIES, NO_INDEX_ENTRIES}
      end
      old_entries = index_entries(table, old_row, rowid, list_of_changed)
      new_entries = index_entries(table, new_row, rowid, list_of_changed)
      # C deletes and inserts again the entry of every index that holds a
      # column the SET list names, even when its value is the same
      # (indexColumnIsBeingUpdated), and leaves the other indexes alone.
      removed = old_entries.select do |(index, key)|
        names_a_set_column?(table, index, list_of_changed) || !new_entries.any? { |(other, other_key)| other.same?(index) && WriteRun.same_key?(key, other_key) }
      end
      added = new_entries.select do |(index, key)|
        names_a_set_column?(table, index, list_of_changed) || !old_entries.any? { |(other, other_key)| other.same?(index) && WriteRun.same_key?(key, other_key) }
      end
      {removed, added}
    end

    # Cache the resolved column positions for this statement, including
    # the WHERE of a partial index. An unchanged key can still be rewritten
    # when the SET list names one of these columns (indexWhereClauseMightChange).
    private getter index_dependencies : Hash(IndexLayout, Set(Int32)) { {} of IndexLayout => Set(Int32) }

    private def names_a_set_column?(table : WriteTable, index : IndexLayout, list_of_changed : Array(Int32)) : Bool
      return true if index.list_of_key_positions.any? { |position| list_of_changed.includes?(position) }
      return true if index.list_of_tail_positions.any? { |position| list_of_changed.includes?(position) }
      return false unless index.needs_evaluation?
      positions = index_dependencies[index] ||= begin
        rule = table.list_of_indexes.find(&.layout.same?(index)) ||
               raise Error.new("index #{index.entry.object_name} is not an index of #{table.name}")
        columns = Set(Int32).new
        rule.list_of_key_expressions.each do |expression|
          columns.concat(index_compiler.columns_read_by(table.table_info, expression))
        end
        if predicate = rule.where
          columns.concat(index_compiler.columns_read_by(table.table_info, predicate))
        end
        columns
      end
      list_of_changed.any? { |position| positions.includes?(position) }
    end

    # Whether *old_row* and *new_row* hold the same values (as same_key?
    # compares them) in every column the entries of *index* hold.
    private def same_columns?(index : IndexLayout, old_row : Array(Value), new_row : Array(Value)) : Bool
      index.list_of_key_positions.all? { |position| WriteRun.same_value?(old_row[position], new_row[position]) } &&
        index.list_of_tail_positions.all? { |position| WriteRun.same_value?(old_row[position], new_row[position]) }
    end

    # The entries of *list* that *other* does not hold with the same key
    # (each value the same storage class and value).
    def self.entries_not_in(list : Array({IndexLayout, Array(Value)}), other : Array({IndexLayout, Array(Value)})) : Array({IndexLayout, Array(Value)})
      list.reject do |(index, key)|
        other.any? { |(other_index, other_key)| other_index.same?(index) && WriteRun.same_key?(key, other_key) }
      end
    end

    def self.same_key?(left : Array(Value), right : Array(Value)) : Bool
      return false unless left.size == right.size
      left.each_with_index do |value, position|
        return false unless same_value?(value, right[position])
      end
      true
    end

    def self.same_value?(value : Value, other : Value) : Bool
      return false unless value.class == other.class && value == other
      # -0.0 equals 0.0 but is stored with its own bits.
      !(value.is_a?(Float64) && other.is_a?(Float64) && value.unsafe_as(UInt64) != other.unsafe_as(UInt64))
    end

    # The primary key occupies its own slot in pIndex. A partial index
    # that skips this row consumes no slot in the actual write sequence.
    private def primary_slot(table : WriteTable, list_of_entries : Array({IndexLayout, Array(Value)})) : UInt32
      return 0_u32 unless table.without_rowid?
      position = table.primary_key_position
      return position.to_u32 if table.list_of_indexes.size == list_of_entries.size
      slot = 0_u32
      table.list_of_indexes.each_with_index do |rule, ordinal|
        break if ordinal == position || slot == list_of_entries.size
        slot += 1 if list_of_entries[slot][0].same?(rule.layout)
      end
      slot
    end

    # `index_entries`, built in *entry_list*: its arrays from the row before
    # are refilled, so a row written at once allocates no entries.
    def index_entries_into(entry_list : IndexEntryList, table : WriteTable, row : Array(Value), rowid : Int64?) : Array({IndexLayout, Array(Value)})
      entry_list.start
      table.list_of_indexes.each do |rule|
        index = rule.layout
        next unless index_includes?(table, index, row, rowid)
        entry_list.add(index, index_entry(table, index, row, rowid, entry_list.spare_key))
      end
      entry_list.list_of_entries
    end

    # Whether *index* is one whose order is not known (`IndexReading::Mixed`)
    # and an UPDATE of the columns *list_of_changed* leaves it as it is.
    # collar: none, a yes or no without bounds; index_readings_spec.cr covers both
    private def leaves_alone?(table : WriteTable, index : IndexLayout, list_of_changed : Array(Int32)) : Bool
      index.reading.mixed? && !index.depends_on_any?(list_of_changed) && !names_a_set_column?(table, index, list_of_changed)
    end

    # Whether the UPDATE of the row *old* to *row* leaves *index* alone.
    # collar: none, a yes or no without bounds; index_readings_spec.cr covers both
    private def leaves_alone?(table : WriteTable, index : IndexLayout, old : {Int64?, Array(Value)}?, row : Array(Value), rowid : Int64?) : Bool
      return false unless old && index.reading.mixed? && old[0] == rowid
      leaves_alone?(table, index, list_of_differing(old[1], row))
    end

    # Each index of *table* that holds the row, with the row's entry. An
    # UPDATE gives the columns it changes (*list_of_changed*).
    # collar: none, it goes through a list; the UPDATE specs cover it there
    def index_entries(table : WriteTable, row : Array(Value), rowid : Int64?, list_of_changed : Array(Int32)? = nil) : Array({IndexLayout, Array(Value)})
      table.list_of_indexes.compact_map do |rule|
        index = rule.layout
        next if list_of_changed && leaves_alone?(table, index, list_of_changed)
        next unless index_includes?(table, index, row, rowid)
        {index, index_entry(table, index, row, rowid)}
      end
    end

    # Whether a partial index holds the row (its WHERE is true).
    def index_includes?(table : WriteTable, index : IndexLayout, row : Array(Value), rowid : Int64?) : Bool
      rule = table.list_of_indexes.find(&.layout.same?(index))
      where = rule.try(&.where)
      return true unless where
      program = table.partial_programs[index.entry.object_name] ||= begin
        pseudo = PseudoTable.new(table.name, table.table_info)
        RowProgram.new(@session, RowProgram.columns([where] of SQL::Expression), [pseudo], deterministic_context: "an index")
      end
      pseudo = program.list_of_pseudo_tables[0]
      pseudo.row = row
      pseudo.rowid = rowid
      ValueSemantics.truth(program.evaluate(@list_of_parameters).try(&.[0]?)) == true
    end

    private def check_programs(table : WriteTable) : Array(RowProgram)
      table.check_programs ||= table.list_of_checks.map do |check|
        pseudo = PseudoTable.new(table.name, table.table_info)
        RowProgram.new(@session, RowProgram.columns([check.expression] of SQL::Expression), [pseudo],
          deterministic_context: "a CHECK constraint")
      end
    end

    # The DEFAULT of *column*, evaluated (NULL without one).
    def default_value(table : WriteTable, column : ColumnRule) : Value
      expression = column.default_expression
      return unless expression
      program = table.default_programs[column.position] ||= RowProgram.new(@session, RowProgram.columns([expression] of SQL::Expression),
        [] of PseudoTable)
      program.evaluate([] of Value).try(&.[0]?)
    end

    # --- Upsert -------------------------------------------------------------

    # sqlite3UpsertDoUpdate: the conflicting row *target* takes the DO
    # UPDATE assignments, with `excluded` holding the row that was refused,
    # *proposed* at *proposed_rowid* (nil in a WITHOUT ROWID table).
    private def upsert_update(table : WriteTable, target : {Int64?, Array(Value)}, proposed_rowid : Int64?, proposed : Array(Value),
                              clause : UpsertClause) : CheckResult
      program = clause.program(self, table)
      existing_pseudo, excluded_pseudo = program.list_of_pseudo_tables
      existing_pseudo.row = target[1]
      existing_pseudo.rowid = target[0]
      excluded_pseudo.row = proposed
      excluded_pseudo.rowid = proposed_rowid
      values = program.evaluate_in(clause.run_frame(program, @list_of_parameters))
      return {InsertResult::Ignored, target[0], target[1], false} unless values
      new_row = target[1].dup
      explicit_rowid = nil.as(Value)
      clause.list_of_positions.each_with_index do |position, index|
        if position < 0
          explicit_rowid = values[index]
        else
          new_row[position] = values[index]
        end
      end
      updated = update_row(table, target[0], target[1], new_row, explicit_rowid, ConflictAction::Abort, clause.list_of_positions)
      return {InsertResult::Ignored, target[0], target[1], false} unless updated
      {InsertResult::Upserted, updated[0], updated[1], false}
    end

    # --- UPDATE -------------------------------------------------------------

    # Replaces the row *old_row* at *old_rowid* by *new_row* (declared order,
    # before affinity). *explicit_rowid* is a new rowid set by name.
    # *list_of_changed* holds the positions the statement assigned (-1 for
    # the rowid). Returns the rowid and the row as stored, or nil for a row
    # an IGNORE conflict skipped.
    #
    # *list_of_changed_names* are the SET list's names as written, which
    # UPDATE OF triggers match; by default the names of *list_of_changed*.
    def update_row(table : WriteTable, old_rowid : Int64?, old_row : Array(Value), new_row : Array(Value),
                   explicit_rowid : Value, override : ConflictAction, list_of_changed : Array(Int32),
                   list_of_changed_names : Array(String)? = nil) : {Int64?, Array(Value)}?
      rowid = old_rowid
      unless table.without_rowid?
        if alias_index = table.rowid_alias
          if list_of_changed.includes?(alias_index)
            # OP_MustBeInt: an UPDATE that sets the INTEGER PRIMARY KEY to
            # NULL is "datatype mismatch".
            rowid = WriteRun.must_be_int(new_row[alias_index])
          end
          new_row[alias_index] = rowid
        elsif list_of_changed.includes?(-1)
          rowid = WriteRun.must_be_int(explicit_rowid)
        end
      end
      fill_virtual_columns(table, old_row, old_rowid)
      compute_generated(table, new_row, rowid)
      original_old_row = old_row
      names = nil.as(Array(String)?)
      if triggers_for?(table, SQL::TriggerEvent::Update)
        names = list_of_changed_names || WriteRun.changed_names(table, list_of_changed)
        if triggers_fire?(table, SQL::TriggerEvent::Update, before: true)
          fire_table_triggers(table, SQL::TriggerEvent::Update, true, old_rowid, old_row, rowid,
            new_row_before_update(table, new_row, rowid), override, names)
          current = reloaded_after_before_triggers(table, old_rowid, old_row, new_row, rowid, list_of_changed)
          return unless current
          old_row = current
        end
      end
      changes = UpdateChanges.new(@session, table, list_of_changed)
      requirement = changes.foreign_key_requirement(@session)
      result = check_constraints(table, rowid, new_row, {old_rowid, old_row}, override, nil,
        updated: UpdatedKeys.new(changes, changes.deletes_old_row_first?(requirement)))
      return if result[0].ignored?
      # The row as stored now, which the old cell and index entries come from.
      stored_row = old_row
      if result[3]
        # The DELETE triggers and foreign key actions of a REPLACE can change
        # or delete this row: C finds it again (`bReplace || chngKey`) and
        # skips it when it is gone.
        current = refreshed(table, old_rowid, old_row)
        return unless current
        fill_virtual_columns(table, current, old_rowid)
        stored_row = current
      end
      refuse_write_under_lock(table)
      write_updated_row(table, old_rowid, stored_row, rowid, new_row, changes, requirement, replaced: result[3])
      count_change
      capture_returning(rowid, new_row)
      if names
        fire_table_triggers(table, SQL::TriggerEvent::Update, false, old_rowid, original_old_row, rowid, new_row, override, names)
      end
      {rowid, new_row}
    end

    # sqlite3Update from the old-row check to the ON UPDATE actions, in
    # C's order:
    # 1. when sqlite3FkRequired is not 0, the old row's check
    #    (sqlite3FkCheck with regOld). C checks the row as it was before the
    #    BEFORE UPDATE triggers and a REPLACE; the engine checks *stored_row*,
    #    so the count stays that of the rows without a parent (#422, #382);
    # 2. the index entries the UPDATE moves come out, or, with `hasFK > 1`,
    #    a changed key, the whole old row
    #    (*stored_row*, the row the b-trees hold now);
    # 3. when required, the new row's check, against the b-trees as step 2
    #    left them, so the old row is found only where it is still stored;
    # 4. the new row is written (sqlite3CompleteInsertion);
    # 5. when required, the ON UPDATE actions, from *stored_row* too.
    private def write_updated_row(table : WriteTable, old_rowid : Int64?, stored_row : Array(Value), rowid : Int64?, new_row : Array(Value),
                                  changes : UpdateChanges, requirement : ForeignKeyRequirement,
                                  replaced : Bool) : Nil
      acts = !requirement.none?
      checked = acts
      list_of_checked = changes.list_of_changed
      # An action or a trigger of the REPLACE (*replaced*) may have changed any
      # column of the stored row, and the UPDATE writes back the value it read
      # before. A key whose columns keep their values counts as before, so an
      # orphan from a time with foreign_keys off stays as it is.
      if replaced && foreign_keys?
        list_of_written_back = list_of_differing(stored_row, new_row) - list_of_checked
        if changes.foreign_key_reads?(@session, list_of_written_back)
          checked = true
          list_of_checked |= list_of_written_back
        end
      end
      if checked
        child_removed(table, stored_row, list_of_checked)
        parent_removed(table, old_rowid, stored_row, list_of_checked)
      end
      if changes.deletes_old_row_first?(requirement)
        new_entries = index_entries(table, new_row, rowid)
        table.database.remove_row(table.layout, old_rowid, stored_row, index_entries(table, stored_row, old_rowid))
      else
        removed, added = moved_index_entries(table, stored_row, new_row, rowid, changes.list_of_changed)
        table.database.remove_index_entries(table.layout, removed)
      end
      if checked
        child_added(table, new_row, list_of_checked, updating: true)
        parent_added(table, rowid, new_row, list_of_checked, updating: true)
      end
      if new_entries
        table.database.write_row(table.layout, rowid, new_row, new_entries, primary_slot: primary_slot(table, new_entries))
      else
        entries = added || NO_INDEX_ENTRIES
        table.database.overwrite_row(table.layout, rowid, new_row, entries, primary_slot: primary_slot(table, entries))
      end
      parent_actions(table, stored_row, new_row, changes.list_of_changed) if acts
    end

    # The positions at which two rows of one table hold different values.
    private def list_of_differing(row : Array(Value), other : Array(Value)) : Array(Int32)
      (0...row.size).reject { |position| WriteRun.same_value?(row[position], other[position]) }
    end

    # The column names of the positions an UPDATE changes (-1: the rowid).
    def self.changed_names(table : WriteTable, list_of_changed : Array(Int32)) : Array(String)
      list_of_changed.map { |position| position < 0 ? "rowid" : table.list_of_columns[position].column_name }
    end

    # After BEFORE UPDATE triggers C finds the row again: gone, the row is
    # skipped (nil); otherwise the columns the statement does not set take
    # the values the triggers left. Returns the row as it now is.
    private def reloaded_after_before_triggers(table : WriteTable, old_rowid : Int64?, old_row : Array(Value),
                                               new_row : Array(Value), rowid : Int64?,
                                               list_of_changed : Array(Int32)) : Array(Value)?
      current = refreshed(table, old_rowid, old_row)
      return unless current
      fill_virtual_columns(table, current, old_rowid)
      table.list_of_columns.each do |column|
        position = column.position
        next if position == table.rowid_alias || list_of_changed.includes?(position)
        new_row[position] = current[position]
      end
      compute_generated(table, new_row, rowid)
      current
    end

    # --- DELETE -------------------------------------------------------------

    # Deletes the row with its index entries, with foreign key processing.
    # *replace* marks a delete REPLACE makes (not counted in changes()).
    # DELETE triggers fire, except for a REPLACE with recursive_triggers
    # off; *override* is the conflict policy their programs take.
    # *holds_lock* marks the delete for which `replace_row` locked the table.
    def delete_row(table : WriteTable, rowid : Int64?, row : Array(Value), replace : Bool = false,
                   override : ConflictAction = ConflictAction::Default, holds_lock : Bool = false) : Nil
      fill_virtual_columns(table, row, rowid)
      original_row = row
      fires = (!replace || @session.recursive_triggers?) && triggers_for?(table, SQL::TriggerEvent::Delete)
      if fires && triggers_fire?(table, SQL::TriggerEvent::Delete, before: true)
        fire_table_triggers(table, SQL::TriggerEvent::Delete, true, rowid, row, nil, nil, override)
        # A BEFORE trigger that deleted the row leaves nothing to delete.
        current = refreshed(table, rowid, row)
        return unless current
        fill_virtual_columns(table, current, rowid)
        row = current
      end
      # C's foreign key checks and actions read the row as it was before its
      # BEFORE triggers (iOld), whatever they stored in its place. The engine's
      # read the stored row, so the count stays that of the rows without a
      # parent and the actions reach the children it has now (#382).
      if foreign_keys?
        child_removed(table, row)
        parent_removed(table, rowid, row)
      end
      refuse_write_under_lock(table, holds_lock)
      # The entries are built in the session's reused list, as an insert's
      # are; remove_row reads them only while it runs.
      entry_list = @session.take_index_entry_list
      begin
        table.database.remove_row(table.layout, rowid, row, index_entries_into(entry_list, table, row, rowid))
      ensure
        @session.give_back_index_entry_list(entry_list)
      end
      give_up_lock_of_empty_table(table) if holds_lock
      parent_actions(table, row, nil) if foreign_keys?
      unless replace
        count_change
        capture_returning(rowid, original_row)
      end
      fire_table_triggers(table, SQL::TriggerEvent::Delete, false, rowid, original_row, nil, nil, override) if fires
    end

    # --- Foreign keys -------------------------------------------------------

    private def count_violation(rule : ForeignKeyRule, amount : Int64) : Nil
      counted = @session.deferred_violations
      if rule.deferred?
        @session.deferred_violations = counted.copy_with(of_deferred_keys: counted.of_deferred_keys + amount)
      elsif @session.defer_foreign_keys?
        @session.deferred_violations = counted.copy_with(of_immediate_keys: counted.of_immediate_keys + amount)
      else
        @immediate_violations += amount
      end
    end

    # OP_FkIfZero: fkLookupParent and fkScanChildren skip a decrement while
    # the counter it would lower is zero. A deferred key looks at both of the
    # transaction's counts, an immediate one at the statement's and its own.
    private def no_violations_counted?(rule : ForeignKeyRule) : Bool
      return @session.deferred_violations.nothing_counted? if rule.deferred?
      @immediate_violations == 0 && @session.deferred_violations.of_immediate_keys == 0
    end

    # fkChildIsModified / fkParentIsModified for an UPDATE.
    private def touches?(positions : Array(Int32), list_of_changed : Array(Int32)?, table : WriteTable) : Bool
      return true unless list_of_changed
      positions.any? { |position| list_of_changed.includes?(position) || (position == table.rowid_alias && list_of_changed.includes?(-1)) }
    end

    # A child row was added: a missing parent is a violation.
    # On an UPDATE (*updating*), *list_of_changed* holds the changed
    # positions and the caller checks only when sqlite3FkRequired is not 0.
    private def child_added(table : WriteTable, row : Array(Value), list_of_changed : Array(Int32)? = nil,
                            updating : Bool = false) : Nil
      table.list_of_foreign_keys.each do |rule|
        next unless touches?(rule.list_of_child_positions, list_of_changed, table) || same_table?(rule.parent_table, table.name)
        lookup = parent_lookup(rule, table)
        next unless lookup
        next if lookup.child_key_has_a_null?(row)
        values = child_key_values(table, rule, row)
        next if lookup.self_reference?(row, values)
        next if lookup.parent_exists?(values)
        if @single_row && @nested == 0 && !rule.deferred? && !@session.defer_foreign_keys? && !updating
          raise ConstraintError.new("FOREIGN KEY constraint failed")
        end
        count_violation(rule, 1)
      end
    end

    # The values of *rule* in *row*, in the rule's order. A new row holds a whole
    # number of a REAL column as the integer its record stores. SQLite reads it as
    # a real (OP_RealAffinity), so under a TEXT parent column it is '5.0', not '5'.
    private def child_key_values(table : WriteTable, rule : ForeignKeyRule, row : Array(Value)) : Array(Value)
      affinities = table.table_info.list_of_affinities
      positions = rule.list_of_child_positions
      Array(Value).new(positions.size) do |offset|
        value = row[positions[offset]]
        value.is_a?(Int64) && affinities[positions[offset]].real? ? value.to_f64 : value
      end
    end

    # A child row was removed: if it had no parent, a violation ends.
    private def child_removed(table : WriteTable, row : Array(Value), list_of_changed : Array(Int32)? = nil) : Nil
      table.list_of_foreign_keys.each do |rule|
        next unless touches?(rule.list_of_child_positions, list_of_changed, table) || same_table?(rule.parent_table, table.name)
        lookup = parent_lookup(rule, table)
        next unless lookup
        next if lookup.child_key_has_a_null?(row)
        values = child_key_values(table, rule, row)
        next if no_violations_counted?(rule)
        count_violation(rule, -1) unless lookup.parent_exists?(values)
      end
    end

    # A parent row was added: children waiting for it are no longer
    # violations. The row itself never waited: `child_added` judges its own
    # reference by its new values, and `parent_removed` left it out. An UPDATE
    # that keeps the old row stored finds it among the children here, so it is
    # left out here too.
    #
    # C does not leave it out (fkScanChildren with nIncr < 0), unless it reads
    # the children through an index whose entry of the row the UPDATE moved. The
    # row then hides a child another row lost, and C stores that orphan. This is
    # a named difference (#382).
    private def parent_added(table : WriteTable, rowid : Int64?, row : Array(Value), list_of_changed : Array(Int32)? = nil,
                             updating : Bool = false) : Nil
      # sqlite3FkCheck: a single-row INSERT at the top level looks up no
      # immediate key naming the table, not even its parent key.
      single_row_insert = @single_row && @nested == 0 && !updating
      referencing(table, list_of_changed, single_row_insert).each do |child_table, rule, lookup|
        parent_positions = lookup.list_of_parent_positions
        next if no_violations_counted?(rule)
        key = parent_positions.map { |position| (position == table.rowid_alias ? rowid : row[position]).as(Value) }
        next if key.any?(Nil)
        children = matching_children(child_table, lookup, table, key)
        count = children.size
        if count > 0 && same_table?(child_table.name, table.name) && child_table.database.same?(table.database)
          count = children.count { |child_rowid, child_row| !stored_as?(table, rowid, row, child_rowid, child_row) }
        end
        count_violation(rule, -count.to_i64) if count > 0
      end
    end

    # A parent row was removed: its children become violations until an
    # action resolves them.
    private def parent_removed(table : WriteTable, rowid : Int64?, row : Array(Value), list_of_changed : Array(Int32)? = nil) : Nil
      referencing(table, list_of_changed).each do |child_table, rule, lookup|
        parent_positions = lookup.list_of_parent_positions
        key = parent_positions.map { |position| (position == table.rowid_alias ? rowid : row[position]).as(Value) }
        next if key.any?(Nil)
        children = matching_children(child_table, lookup, table, key)
        count = children.size
        if count > 0 && same_table?(child_table.name, table.name) && child_table.database.same?(table.database)
          # fkScanChildren leaves out the row being changed itself when the
          # child table is the parent table.
          count = children.count { |child_rowid, child_row| !same_parent_row?(table, rowid, key, parent_positions, child_rowid, child_row) }
        end
        count_violation(rule, count.to_i64) if count > 0
      end
    end

    # Whether the child row *child_row* at *child_rowid* is the parent row
    # at *rowid* whose key is *key*: by rowid, or for a WITHOUT ROWID table
    # by the parent key columns (`NOT($current_a==a AND ...)`). They compare as
    # numbers: *child_row* holds a whole number of a REAL column as a real, and a
    # row being written holds it as the integer its record stores.
    private def same_parent_row?(table : WriteTable, rowid : Int64?, key : Array(Value), parent_positions : Array(Int32),
                                 child_rowid : Int64?, child_row : Array(Value)) : Bool
      return child_rowid == rowid if rowid
      parent_positions.each_with_index.all? { |position, offset| ValueSemantics.compare(child_row[position], key[offset]) == 0 }
    end

    # Whether the stored row *stored* of *table* at *stored_rowid* is the one
    # *row* at *rowid* takes the place of: the same rowid, or the same PRIMARY
    # KEY in a WITHOUT ROWID table, compared as `same_parent_row?` does. An UPDATE
    # that changes either has deleted the old row by now.
    private def stored_as?(table : WriteTable, rowid : Int64?, row : Array(Value), stored_rowid : Int64?, stored : Array(Value)) : Bool
      return stored_rowid == rowid if rowid
      table.layout.list_of_primary_key_positions.all? { |position| ValueSemantics.compare(stored[position], row[position]) == 0 }
    end

    # fkActionTrigger makes a program for every action but NO ACTION, and
    # for RESTRICT only while foreign keys are not deferred.
    private def action_program?(action : String) : Bool
      action != "NO ACTION" && !(action == "RESTRICT" && @session.defer_foreign_keys?)
    end

    # The same foreign key, read from two copies of its table's rules. Two
    # keys on the same columns are told apart by their place in the table.
    def self.same_rule?(rule : ForeignKeyRule, other : ForeignKeyRule) : Bool
      rule.ordinal == other.ordinal &&
        rule.child_table.compare(other.child_table, case_insensitive: true) == 0 &&
        rule.parent_table.compare(other.parent_table, case_insensitive: true) == 0 &&
        rule.list_of_child_positions == other.list_of_child_positions
    end

    # The ON DELETE / ON UPDATE actions (sqlite3FkActions), after the
    # parent row changed.
    private def parent_actions(table : WriteTable, old_row : Array(Value), new_row : Array(Value)?,
                               list_of_changed : Array(Int32)? = nil) : Nil
      referencing(table, list_of_changed).each do |child_table, rule, lookup|
        parent_positions = lookup.list_of_parent_positions
        # fkActionTrigger's SET list and WHERE clause name the child column
        # paired with each parent key term, not every child key column.
        child_positions = lookup.list_of_child_positions
        action = new_row ? rule.on_update : rule.on_delete
        next unless action_program?(action)
        key = parent_positions.map { |position| old_row[position].as(Value) }
        next if key.any?(Nil)
        # fkActionTrigger's `WHEN NOT(old.k IS new.k)`: an ON UPDATE action
        # runs only when the key changes under each parent column's
        # collation.
        next if new_row && same_parent_key?(table, parent_positions, key, new_row)
        children = matching_children(child_table, lookup, table, key)
        next if children.empty?
        if action == "RESTRICT"
          raise ConstraintError.new("FOREIGN KEY constraint failed")
        end
        @nested += 1
        begin
          children.each do |child_rowid, child_row|
            current = refreshed(child_table, child_rowid, child_row)
            next unless current
            case action
            when "CASCADE"
              if changed_row = new_row
                updated = current.dup
                child_positions.each_with_index do |position, offset|
                  updated[position] = changed_row[parent_positions[offset]]
                end
                update_row(child_table, child_rowid, current, updated, nil, ConflictAction::Abort, child_positions)
              else
                # The action's DELETE codes the child's triggers with
                # OE_Default (sqlite3DeleteFrom), as any DELETE does.
                delete_row(child_table, child_rowid, current)
              end
            when "SET NULL", "SET DEFAULT"
              updated = current.dup
              child_positions.each do |position|
                updated[position] = action == "SET NULL" ? nil : default_value(child_table, child_table.list_of_columns[position])
              end
              update_row(child_table, child_rowid, current, updated, nil, ConflictAction::Abort, child_positions)
            end
          rescue TriggerIgnore
            # A RAISE(IGNORE) ends the row the action's own program is at
            # (codeRowTrigger's ignoreJump): the action goes on with the next
            # child, and the outer row with its own triggers.
          end
        ensure
          @nested -= 1
        end
      end
    end

    # Whether *new_row* holds the parent key *key* (the old row's values at
    # *parent_positions*): each value IS the old one under its column's
    # collation.
    private def same_parent_key?(table : WriteTable, parent_positions : Array(Int32), key : Array(Value),
                                 new_row : Array(Value)) : Bool
      collations = table.table_info.list_of_collations
      parent_positions.each_with_index.all? do |position, offset|
        ValueSemantics.compare(key[offset], new_row[position], collations[position]) == 0
      end
    end

    private def refreshed(table : WriteTable, rowid : Int64?, row : Array(Value)) : Array(Value)?
      return table.database.row_at(table.layout, rowid) if rowid
      table.database.row_with_key_of(table.layout, row)
    end

    private def same_table?(left : String, right : String) : Bool
      left.compare(right, case_insensitive: true) == 0
    end

    # What `referencing` returns for a table no foreign key names; nothing
    # adds to it.
    NO_REFERENCES = [] of {WriteTable, ForeignKeyRule, ParentLookup}

    # The foreign keys of every table that name *table* as parent, with the
    # parent key each refers to, newest first: C links each new
    # foreign key at the head of its parent's list (sqlite3CreateForeignKey,
    # fkeyHash), so sqlite3FkActions runs a later table's CASCADE before an
    # earlier table's RESTRICT stops the statement.
    #
    # As in C, a key whose parent columns *list_of_changed* leaves alone
    # (fkParentIsModified) is not looked up, and with *single_row_insert*
    # neither is an immediate one; so a key without a parent key fails
    # only the statements whose preparation refused it already (#255).
    # The names in the declaration decide that, as in C: a name the parent
    # key has no term for counts too.
    private def referencing(table : WriteTable, list_of_changed : Array(Int32)? = nil,
                            single_row_insert : Bool = false) : Array({WriteTable, ForeignKeyRule, ParentLookup})
      list_of_children = @session.list_of_child_tables(table)
      # Callers only read the list, so a table no foreign key names shares
      # one empty list instead of a new one for every row written.
      return NO_REFERENCES if list_of_children.empty?
      list = [] of {WriteTable, ForeignKeyRule, ParentLookup}
      list_of_children.each do |child|
        child.list_of_foreign_keys.each do |rule|
          next unless same_table?(rule.parent_table, table.name)
          next unless ForeignKeyPreparation.parent_modified?(rule, table, list_of_changed)
          next if single_row_insert && !rule.deferred? && !@session.defer_foreign_keys?
          lookup = parent_lookup(rule, child)
          next unless lookup
          list << {child, rule, lookup}
        end
      end
      list.reverse!
    end

    # The child rows whose key equals *key*, compared as fkScanChildren
    # does: the parent column's affinity and collation.
    private def matching_children(child : WriteTable, lookup : ParentLookup, parent : WriteTable,
                                  key : Array(Value)) : Array({Int64?, Array(Value)})
      found = [] of {Int64?, Array(Value)}
      parent_positions = lookup.list_of_parent_positions
      child_positions = lookup.list_of_child_positions
      parent_info = parent.table_info
      affinities = parent_positions.map { |position| parent_info.list_of_affinities[position] }
      collations = parent_positions.map { |position| parent_info.list_of_collations[position] }
      child_info = child.table_info
      cursor_rows(child) do |rowid, row|
        matched = child_positions.each_with_index.all? do |position, offset|
          value = row[position]
          next false if value.nil?
          child_affinity = child_info.list_of_affinities[position]
          affinity = ValueSemantics.comparison_affinity(affinities[offset], child_affinity)
          either_text = value.is_a?(String) || key[offset].is_a?(String)
          left = ValueSemantics.prepare_for_comparison(key[offset], affinity, either_text)
          right = ValueSemantics.prepare_for_comparison(value, affinity, either_text)
          ValueSemantics.compare(left, right, collations[offset]) == 0
        end
        found << {rowid, row} if matched
      end
      found
    end

    # Every row of a table (rowid, declared-order values).
    def cursor_rows(table : WriteTable, & : Int64?, Array(Value) ->) : Nil
      info = table.table_info
      if info.without_rowid?
        cursor = IndexCursor.new(info.database, info.root_page, IndexOrder.new([] of Collation, [] of Bool))
        moved = cursor.first
        while moved
          row = info.row_from(nil, cursor.record)
          fill_virtual_columns(table, row, nil)
          yield nil, row
          moved = cursor.advance
        end
      else
        cursor = TableCursor.new(info.database, info.root_page)
        moved = cursor.first
        while moved
          rowid = cursor.rowid
          row = info.row_from(rowid, cursor.record)
          fill_virtual_columns(table, row, rowid)
          yield rowid, row
          moved = cursor.advance
        end
      end
    end

    # Made on first use: most statements check no foreign key.
    @parent_lookups : Hash(ForeignKeyRule, ParentLookup?)?

    # How to find a foreign key's parent row; raises C's errors for a
    # missing parent table and for parent columns without a UNIQUE index.
    def parent_lookup(rule : ForeignKeyRule, child : WriteTable) : ParentLookup?
      lookups = @parent_lookups ||= {} of ForeignKeyRule => ParentLookup?
      return lookups[rule] if lookups.has_key?(rule)
      lookup = begin
        ParentLookup.for_child(self, rule, child)
      rescue error : ForeignKeyMismatch
        # sqlite3FkDropTable disables triggers for its implicit DELETE.
        # sqlite3FkCheck skips this key and still enforces its siblings.
        raise error unless triggers_disabled?
        return lookups[rule] = nil
      end
      raise SQLError.new("no such table: #{@session.schema_name_of(child.database)}.#{rule.parent_table}") unless lookup
      lookups[rule] = lookup
    end
  end

  # sqlite3FkLocateIndex reports the spelling from REFERENCES (zTo).
  class ForeignKeyMismatch < SQLError
    # Quotes the declared names in *rule* as SQLite's %w does.
    def initialize(rule : ForeignKeyRule)
      super(%(foreign key mismatch - "#{rule.child_table.gsub('"', %(""))}" referencing "#{rule.parent_table.gsub('"', %(""))}"))
    end
  end

  # sqlite3FkLocateIndex and fkLookupParent: the parent key of a foreign
  # key (the parent's INTEGER PRIMARY KEY or one of its unique indexes, a
  # WITHOUT ROWID table's PRIMARY KEY among them), how its terms pair with
  # the foreign key's columns, and the search for a parent row.
  #
  # `locate` decides the key and the pairs once. Everything that reads the
  # foreign key reads those pairs by offset, as C's callers read pIdx and
  # aiCol.
  class ParentLookup
    # The parent column of each key term, in the key's own order. An index
    # can name a column in more than one term.
    getter list_of_parent_positions : Array(Int32)
    # The child column each key term pairs with, at the same offset (aiCol).
    # A child column no term pairs with is missing here.
    getter list_of_child_positions : Array(Int32)

    # How the parent row is found: by rowid, by a WITHOUT ROWID table's
    # primary key (the table b-tree's own key), or through a UNIQUE index.
    enum Key : UInt8
      Rowid
      PrimaryKey
      Index
    end

    getter key : Key

    # *list_of_rule_offsets* holds, for each parent key term, the offset in
    # *rule* of the column it pairs with.
    def initialize(@run : WriteRun, @rule : ForeignKeyRule, @parent : WriteTable, @list_of_parent_positions : Array(Int32),
                   @list_of_rule_offsets : Array(UInt16), @key : Key, @index : IndexLayout? = nil)
      @list_of_child_positions = @list_of_rule_offsets.map { |offset| @rule.list_of_child_positions[offset] }
    end

    # Resolves *rule* in the child's schema. A missing table is an orphan
    # for foreign_key_check, but a view exists and lacks a parent key.
    def self.for_child(run : WriteRun, rule : ForeignKeyRule, child : WriteTable) : ParentLookup?
      schema = run.session.schema_name_of(child.database)
      if parent = run.session.write_table(rule.parent_table, schema)
        return locate(run, rule, parent)
      end
      raise ForeignKeyMismatch.new(rule) if run.session.view_in_schema?(rule.parent_table, child.database)
      nil
    end

    # sqlite3FkLocateIndex: a one-column key can name the INTEGER PRIMARY
    # KEY; any other key takes the first usable index of the parent's list
    # (pParent->pIndex, which `WriteTable#list_of_rules_in_check_order`
    # holds), or raises C's mismatch.
    def self.locate(run : WriteRun, rule : ForeignKeyRule, parent : WriteTable) : ParentLookup
      names = rule.list_of_parent_columns
      column_count = rule.list_of_child_positions.size
      raise ForeignKeyMismatch.new(rule) if names && names.size != column_count
      if column_count == 1 && (alias_position = parent.rowid_alias) &&
         (names.nil? || parent.table_info.column_index(names[0]) == alias_position)
        return new(run, rule, parent, [alias_position], [0_u16], Key::Rowid)
      end
      parent.list_of_rules_in_check_order.each do |candidate|
        index = candidate ? candidate.layout : nil
        next if index && (!index.unique? || index.partial?)
        positions = index ? index.list_of_key_positions : parent.layout.list_of_primary_key_positions
        next unless positions.size == column_count
        comparator = index ? index.comparator : parent.layout.comparator
        next unless comparator
        offsets = if names
                    named_offsets(names, positions, comparator, parent.table_info)
                  elsif index.nil? || (index.primary_key? && !parent.without_rowid?)
                    # No columns named (zKey 0): the primary key as it is,
                    # whatever its collations, paired by position.
                    Array(UInt16).new(column_count, &.to_u16)
                  end
        next unless offsets
        return new(run, rule, parent, positions, offsets, index ? Key::Index : Key::PrimaryKey, index)
      end
      raise ForeignKeyMismatch.new(rule)
    end

    # The offset in *names* each key term pairs with: the first name equal
    # to the term's column. Nil when the key is unusable, because a term is
    # an expression, has another collation than its column, or names a column
    # *names* lacks. A name no term uses is never looked at.
    private def self.named_offsets(names : Array(String), positions : Array(Int32), comparator : KeyComparator,
                                   parent_info : TableInfo) : Array(UInt16)?
      offsets = Array(UInt16).new(positions.size)
      positions.each_with_index do |position, term|
        return if position == IndexLayout::EXPRESSION
        return unless comparator.list_of_key_columns[term].collation == parent_info.list_of_collations[position]
        column_name = parent_info.list_of_column_names[position]
        offset = names.index { |name| name.compare(column_name, case_insensitive: true) == 0 }
        return unless offset
        offsets << offset.to_u16
      end
      offsets
    end

    # Returns the first generated child column in fkActionTrigger's SET
    # order, which is the order of the parent key's terms.
    def generated_target(child : WriteTable) : String?
      return unless child.has_generated_columns?
      @list_of_child_positions.each do |position|
        column = child.list_of_columns[position]
        return column.column_name if column.generated?
      end
      nil
    end

    # The parent key a child's *values* (in the rule's order) look for: one
    # value for each key term, with its parent column's affinity.
    private def key_values(values : Array(Value)) : Array(Value)
      affinities = @parent.table_info.list_of_affinities
      @list_of_rule_offsets.map_with_index do |offset, term|
        ValueSemantics.apply_record_affinity(values[offset], affinities[@list_of_parent_positions[term]])
      end
    end

    # Whether a child row holds a NULL in its key, which then needs no
    # parent row. Like fkLookupParent, it reads only the paired columns: a
    # NULL in a column no index term pairs with leaves the key enforced
    # (#350), so the child's side counts the rows `matching_children` finds.
    def child_key_has_a_null?(row : Array(Value)) : Bool
      @list_of_child_positions.any? { |position| row[position].nil? }
    end

    # Whether a parent row holds the key *values* (in the rule's order) name.
    # Every term keeps its own value (OP_Found with one register per term):
    # a row holds two different values for two terms on one column only when
    # the terms' collations make them equal.
    def parent_exists?(values : Array(Value)) : Bool
      database = @parent.database
      if index = @index
        !database.index_entry_matching(index, key_values(values)).nil?
      elsif @key.primary_key?
        database.primary_key_exists?(@parent.layout, key_values(values))
      else
        value = ValueSemantics.apply_affinity(values[0], ExpressionAffinity::Integer)
        return false unless value.is_a?(Int64)
        database.row_exists?(@parent.layout, value)
      end
    end

    # fkLookupParent's self-reference rule: a row that is its own parent.
    def self_reference?(row : Array(Value), values : Array(Value)) : Bool
      return false unless @rule.parent_table.compare(@rule.child_table, case_insensitive: true) == 0
      if @key.rowid?
        return ValueSemantics.compare(row[@list_of_parent_positions[0]], key_values(values)[0]) == 0
      end
      # Through an index (a WITHOUT ROWID table's PRIMARY KEY or a UNIQUE
      # index), C compares the stored values as they are (OP_Ne) and refuses a
      # row that is its own parent only by the key's type or collation. The
      # engine compares as `parent_exists?` does for any other row (#382).
      collations = @parent.table_info.list_of_collations
      keys = key_values(values)
      @list_of_parent_positions.each_with_index.all? do |position, term|
        child = keys[term]
        parent = row[position]
        !child.nil? && !parent.nil? && ValueSemantics.compare(child, parent, collations[position]) == 0
      end
    end
  end

  # The parent of a foreign key whose parent columns are no key, so that
  # `ParentLookup` finds no index for them (C's mismatch): every row of the parent
  # table is read. Only the check at a COMMIT needs it, in a transaction that
  # made the parent table again without its key.
  class ParentRows
    # The parent of *rule*, or nil when a view or a table without the named
    # columns stands in its place, which holds no parent row.
    def self.for_child(run : WriteRun, rule : ForeignKeyRule, child : WriteTable) : ParentRows?
      parent = run.session.write_table(rule.parent_table, run.session.schema_name_of(child.database))
      return unless parent
      parent_info = parent.table_info
      names = rule.list_of_parent_columns || parent_info.definition.list_of_primary_key_columns
      positions = names.compact_map { |name| parent_info.column_index(name) }
      return unless positions.size == rule.list_of_child_positions.size
      new(run, rule, parent, positions)
    end

    # *list_of_parent_positions* holds the parent column of each child column.
    def initialize(@run : WriteRun, @rule : ForeignKeyRule, @parent : WriteTable, @list_of_parent_positions : Array(Int32))
    end

    def child_key_has_a_null?(row : Array(Value)) : Bool
      @rule.list_of_child_positions.any? { |position| row[position].nil? }
    end

    # Whether a parent row holds *values*, compared with the parent columns'
    # affinity and collation.
    def parent_exists?(values : Array(Value)) : Bool
      parent_info = @parent.table_info
      keys = values.map_with_index { |value, offset| ValueSemantics.apply_record_affinity(value, parent_info.list_of_affinities[@list_of_parent_positions[offset]]) }
      @run.cursor_rows(@parent) do |_, row|
        return true if @list_of_parent_positions.each_with_index.all? do |position, offset|
                         !row[position].nil? && ValueSemantics.compare(keys[offset], row[position], parent_info.list_of_collations[position]) == 0
                       end
      end
      false
    end
  end

  # The index entries of the row being written, kept from row to row: each
  # entry array is refilled for the next row once the last one is written.
  class IndexEntryList
    getter list_of_entries = [] of {IndexLayout, Array(Value)}
    @list_of_spare_keys = [] of Array(Value)

    # Empties the list for the next row, keeping its arrays.
    def start : Nil
      @list_of_entries.each { |(_, key)| @list_of_spare_keys << key }
      @list_of_entries.clear
    end

    # An array to write the next entry into.
    def spare_key : Array(Value)
      @list_of_spare_keys.pop? || [] of Value
    end

    def add(index : IndexLayout, key : Array(Value)) : Nil
      @list_of_entries << {index, key}
    end
  end

  class Session
    @spare_index_entry_list : IndexEntryList? = nil

    # The list a row's index entries are built in. A row written while
    # another is (a trigger, a foreign key action) gets a list of its own.
    def take_index_entry_list : IndexEntryList
      list = @spare_index_entry_list
      return IndexEntryList.new unless list
      @spare_index_entry_list = nil
      list
    end

    def give_back_index_entry_list(list : IndexEntryList) : Nil
      @spare_index_entry_list = list
    end
  end
end
