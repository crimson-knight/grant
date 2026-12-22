module Grant::SQLiteEngine::Query
  # The rows an UPDATE or DELETE changes: a SELECT over the target table
  # (and an UPDATE's FROM) whose result columns are the values to compute,
  # run to the end before the first write, with the target row's rowid and
  # values read from its frame slot.
  class TargetRows
    getter list_of_column_names : Array(String)

    @compiled : CompiledSelect
    @slot : Int32

    # The snapshot of a target found by rowid, which nothing reads or changes.
    NO_SNAPSHOT = [] of Value
    # The index the rows are read through (nil: the table, in rowid order).
    getter scan_index_root : UInt32?

    def initialize(@session : Session, table : TableInfo, reference : SQL::QualifiedTable, indexed_by : SQL::Name?,
                   not_indexed : Bool, columns : Array(SQL::ResultColumn), from : SQL::From?, where : SQL::Expression?,
                   with_clause : SQL::WithClause?)
      source = SQL::TableReference.new(reference.schema, reference.name, reference.alias_name, indexed_by, not_indexed)
      items = [SQL::FromItem.new(nil, source, nil, nil)]
      if from
        from.items.each_with_index do |item, index|
          join = index == 0 ? SQL::JoinOperator.new(true, [] of String) : item.join
          items << SQL::FromItem.new(join, item.source, item.on, item.using)
        end
      end
      columns = [SQL::ExpressionColumn.new(SQL::Literal.new(SQL::LiteralKind::Null, "NULL"), nil).as(SQL::ResultColumn)] if columns.empty?
      core = SQL::SelectClause.new(SQL::DistinctMode::None, columns, SQL::From.new(items), where, [] of SQL::Expression,
        nil, [] of SQL::WindowDefinition)
      statement = SQL::SelectStatement.new(with_clause, [core] of SQL::SelectCore, [] of SQL::CompoundOperator,
        [] of SQL::OrderingTerm, nil)
      compiler = Compiler.new(@session)
      compiler.capture_name = reference.name.value
      @compiled = compiler.compile(statement)
      @slot = compiler.captured_slot || raise Error.new("the target table of a write was not compiled")
      @scan_index_root = compiler.captured_index_root
      @list_of_column_names = @compiled.list_of_column_names
      # collect_in copies each row's values out before it asks for the next.
      @compiled.producer.lend_rows
    end

    # Yields every target row once (the first match of an UPDATE ... FROM):
    # its rowid (nil for WITHOUT ROWID), its values and the computed
    # columns. The list is kept for the next run once the block returns,
    # so the block must not keep it; a run inside the block (a trigger that
    # comes back to this statement) collects into a list of its own.
    def collect(list_of_parameters : Array(Value), & : Array({Int64?, Array(Value), Array(Value)}) ->) : Nil
      rows = @spare_rows || [] of {Int64?, Array(Value), Array(Value)}
      @spare_rows = nil
      Frame.reuse(@frame_keeper, @compiled.slot_count, @compiled.aggregate_count, list_of_parameters, @session) do |frame|
        collect_in(frame, rows)
      end
      begin
        yield rows
      ensure
        rows.each do |(_, _, values)|
          break if @list_of_spare_values.size >= SPARE_VALUE_LIMIT
          @list_of_spare_values << values
        end
        rows.clear
        @spare_rows = rows
      end
    end

    @spare_rows : Array({Int64?, Array(Value), Array(Value)})? = nil

    # The value arrays of the last run's rows, refilled by the next run; at
    # most SPARE_VALUE_LIMIT are kept, so a run over many rows does not keep
    # them all.
    @list_of_spare_values = [] of Array(Value)
    SPARE_VALUE_LIMIT = 8

    # A copy of the lent *values*, in an array kept from an earlier run when
    # there is one.
    private def copy_of(values : Array(Value)) : Array(Value)
      copy = @list_of_spare_values.pop? || Array(Value).new(values.size)
      copy.clear.concat(values)
    end

    # The frame collect runs in, kept for the next run.
    @frame_keeper = FrameKeeper.new

    private def collect_in(frame : Frame, rows : Array({Int64?, Array(Value), Array(Value)})) : Nil
      producer = @compiled.producer
      producer.open(frame)
      # The rowids taken so far, built once a second row arrives (most
      # writes change one row).
      seen = nil.as(Set(Int64)?)
      while values = producer.next_row(frame)
        rowid = frame.list_of_rowids[@slot]
        if rowid && !rows.empty?
          taken = seen ||= rows.compact_map(&.[0]).to_set
          next unless taken.add?(rowid)
        end
        frame.complete_row(@slot)
        # A rowid table finds the row again by its rowid; only a WITHOUT
        # ROWID table reads the snapshot (its primary key).
        rows << {rowid, rowid ? NO_SNAPSHOT : frame.list_of_rows[@slot].dup, copy_of(values)}
      end
    end
  end

  # The arrays an UPDATE or DELETE reads each target row into (and an
  # UPDATE builds the new row in), kept by the plan from run to run. A run
  # takes its plan's scratch and gives it back when it ends, so a run that
  # starts inside it (a trigger that comes back to the same plan) reads
  # into a scratch of its own.
  class RowScratch
    getter old_row = [] of Value
    @new_row = [] of Value

    # The new row, starting as a copy of *old*.
    def new_row_from(old : Array(Value)) : Array(Value)
      @new_row.clear.concat(old)
    end
  end

  # Checks shared by UPDATE and DELETE: the target must be a writable table.
  module WritableTarget
    def self.check(session : Session, reference : SQL::QualifiedTable) : WriteTable
      table_name = reference.name.value
      schema = reference.schema
      if schema && !session.schema?(schema.value)
        raise SQLError.new("no such table: #{schema.value}.#{table_name}")
      end
      schema_text = schema.try(&.value)
      if session.view(table_name)
        raise SQLError.new("cannot modify #{table_name} because it is a view")
      end
      if Session::MASTER_NAMES.includes?(table_name.downcase) || Session::TEMP_MASTER_NAMES.includes?(table_name.downcase)
        raise UnsupportedSQL.new("writing #{table_name} under PRAGMA writable_schema") if session.writable_schema?
        raise SQLError.new("table #{table_name} may not be modified")
      end
      session.write_table(table_name, schema_text) || raise SQLError.new("no such table: #{schema_text ? "#{schema_text}." : ""}#{table_name}")
    end
  end

  # UPDATE (lang_update.html), with FROM, conflict clauses and RETURNING.
  class UpdatePlan < StatementPlan
    @table : WriteTable
    @assignments : AssignmentList
    @targets : TargetRows
    @override : ConflictAction
    @returning : RowProgram?
    @statement : SQL::Update
    @trigger_programs : TriggerProgramCache?
    # The SET list's column names as written (UPDATE OF triggers match them).
    @list_of_changed_names : Array(String)
    # The row arrays each target is read and rebuilt in, kept for the next run.
    @spare_scratch : RowScratch? = nil
    # The SET list, evaluated against each target as the second pass reads
    # it again, when `computes_values_when_written?` (nil: the scan computes
    # the values).
    @current_values : RowProgram? = nil
    # Whether C codes a REPLACE delete for this UPDATE.
    @codes_replace = false

    # *override* is the conflict policy of the statement whose trigger runs
    # this one: when it gave one, it replaces this statement's own.
    def initialize(@session : Session, statement : SQL::Update, override : ConflictAction = ConflictAction::Default)
      @statement = statement
      @table = WritableTarget.check(@session, statement.table)
      info = @table.table_info
      generated = @table.list_of_columns.select(&.generated?).map(&.position).to_set
      @assignments = AssignmentList.compile(info, statement.assignments, generated)
      @override = override.default? ? ConflictAction.from(statement.conflict) : override
      @list_of_changed_names = statement.assignments.flat_map(&.columns).map(&.value)
      columns = RowProgram.columns(@assignments.list_of_expressions)
      if computes_values_when_written?
        current = PseudoTable.new(statement.table.alias_name.try(&.value) || info.name, info, outermost_only: true)
        @current_values = RowProgram.new(@session, columns, [current], with_clause: statement.with_clause, probes_live_in: true)
        columns = [] of SQL::ResultColumn
      end
      @targets = TargetRows.new(@session, info, statement.table, statement.indexed_by, statement.not_indexed,
        columns, statement.from, statement.where, statement.with_clause)
      if returning = statement.returning
        # RETURNING names the table, never its alias.
        pseudo = PseudoTable.new(info.name, info, outermost_only: true)
        program = RowProgram.new(@session, returning, [pseudo], returning: true)
        @returning = program
        @list_of_column_names = program.list_of_column_names
      end
      # A loop among the generated columns fails the statement when it is
      # prepared, whatever rows it would write.
      @table.list_of_generated_in_order(@session)
      @codes_replace = StatementJournal.update_codes_replace?(@session, @table, statement, @override, @assignments.list_of_positions)
      prepare_foreign_keys(@session)
      @trigger_programs = TriggerProgramCache.for_plan(@session, @table.list_of_triggers(@session), @table.trigger_target,
        SQL::TriggerEvent::Update, @list_of_changed_names, @override)
    end

    def prepare_foreign_keys_with(preparation : ForeignKeyPreparation) : Nil
      preparation.update(@table, @assignments.list_of_positions, @codes_replace)
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      prepare_foreign_keys(@session)
      returned = @returning ? [] of Array(Value) : NO_ROWS
      @session.run_write(list_of_parameters, returning: !@returning.nil?) do |run|
        journal, _, in_rowid_order = update_choices
        run.statement_journal = journal
        run.trigger_programs = @trigger_programs
        run.top_plan = self
        if program = @returning
          run.returning = ReturningRows.new(program, list_of_parameters, returned)
        end
        write_returning_rows(run, list_of_parameters, in_rowid_order)
      end
      returned
    end

    def write_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      write_returning_rows(run, list_of_parameters, update_choices[2])
    end

    def code_set_null_order(run : WriteRun, site : CheckSite) : Nil
      run.code_update_order(site, @table, @override, @assignments.list_of_positions, @list_of_changed_names, @codes_replace)
    end

    # The statement journal and whether the rows go in the order of their
    # rowids, or of a WITHOUT ROWID table's primary keys.
    private def update_choices : Tuple(Bool, Bool, Bool)
      positions = @assignments.list_of_positions
      journal_choices(@session) do
        # A trigger makes the UPDATE two-pass.
        in_rowid_order = @table.has_triggers_for?(@session, SQL::TriggerEvent::Update) ||
                         StatementJournal.update_in_rowid_order?(@session, @table, @statement, @override, positions, @targets.scan_index_root)
        {StatementJournal.for_update(@session, @table, @statement, @override, positions), false, in_rowid_order}
      end
    end

    private def write_returning_rows(run : WriteRun, list_of_parameters : Array(Value), in_rowid_order : Bool) : Nil
      @targets.collect(list_of_parameters) do |collected|
        write_target_rows(run, list_of_parameters, in_rowid_order, collected)
      end
    end

    # Writes the collected targets; the list is the one TargetRows#collect
    # keeps for its next run, so only this call reads it.
    private def write_target_rows(run : WriteRun, list_of_parameters : Array(Value), in_rowid_order : Bool,
                                  targets : Array({Int64?, Array(Value), Array(Value)})) : Nil
      positions = @assignments.list_of_positions
      if !@table.without_rowid? && in_rowid_order && targets.size > 1
        targets = targets.sort_by { |target| target[0] || 0_i64 }
      elsif @table.without_rowid? && (in_rowid_order || WithoutRowidScan.primary_key_changed?(@table, positions))
        targets = WithoutRowidScan.sort_by_primary_key(@table, targets) if @targets.scan_index_root
      elsif @table.without_rowid?
        read = @statement.assignments.map(&.value)
        layout = WithoutRowidScan.scan_layout(@table, @statement.where, read)
        if layout && !StatementJournal.update_in_rowid_order?(@session, @table, @statement, @override, positions, layout.entry.root_page)
          targets = WithoutRowidScan.sort(@table, targets, layout)
        end
      end
      scratch = @spare_scratch || RowScratch.new
      @spare_scratch = nil
      begin
        write_targets_with(scratch, run, list_of_parameters, targets)
      ensure
        @spare_scratch = scratch
      end
    end

    # Writes each target, reading its row into *scratch*.
    private def write_targets_with(scratch : RowScratch, run : WriteRun, list_of_parameters : Array(Value),
                                   targets : Array({Int64?, Array(Value), Array(Value)})) : Nil
      positions = @assignments.list_of_positions
      program = @current_values
      # One frame for the run: an uncorrelated subquery of the SET list is
      # computed once, as C's OP_Once does.
      frame = program.try(&.frame_for_run(list_of_parameters))
      unchecked = run.unchecked_new_parent(@table)
      targets.each do |rowid, snapshot, values|
        old = rowid ? @table.database.row_at(@table.layout, rowid, scratch.old_row) : @table.database.row_with_key_of(@table.layout, snapshot)
        next unless old
        if program && frame
          values = values_for_current_row(program, frame, run, rowid, old)
        end
        new_row = scratch.new_row_from(old)
        explicit_rowid = nil.as(Value)
        positions.each_with_index do |position, index|
          if position < 0
            explicit_rowid = values[index]
          else
            new_row[position] = values[index]
          end
        end
        begin
          run.update_row(@table, rowid, old, new_row, explicit_rowid, @override, positions, @list_of_changed_names, unchecked)
        rescue TriggerIgnore
        end
      end
    end

    # sqlite3Update codes the SET list inside the update loop, so it reads
    # the row, and any table a subquery names, as the rows written before
    # left them; only an UPDATE ... FROM keeps values of the first pass (in
    # its ephemeral table). The scan computes the same values, and saves
    # reading them again, unless an earlier row can change what they read:
    # through a trigger or a foreign key action, through a subquery or a
    # failing function of the SET list, or by moving to the key of a row
    # that is still to be written. The scan's values stay where C's order is
    # not certain: of a subquery's reads (`SetListReads`), or of the rows
    # themselves (`UpdateVisitingOrder`).
    private def computes_values_when_written? : Bool
      return false if @statement.from
      return true if !@table.list_of_triggers(@session).empty? || @table.has_writing_foreign_key_actions?(@session)
      reads = SetListReads.of(@session, @table, @statement)
      return false if reads.unproven?
      takes_a_later_key? ||
        (reads.live? && UpdateVisitingOrder.certain?(@session, @table, @statement, @override, @assignments.list_of_positions))
    end

    # Whether a row can take the key of a later one: the key is assigned,
    # and a REPLACE, of the key itself or of a UNIQUE index, deletes the row
    # that holds it.
    private def takes_a_later_key? : Bool
      positions = @assignments.list_of_positions
      if @table.without_rowid?
        return false unless WithoutRowidScan.primary_key_changed?(@table, positions)
        own = @table.primary_key_conflict
      else
        return false unless positions.includes?(-1) || @table.rowid_alias.try { |position| positions.includes?(position) }
        own = @table.rowid_conflict
      end
      return true if StatementJournal.resolved(@override, own).replace?
      @table.list_of_indexes.any? { |rule| rule.unique? && StatementJournal.resolved(@override, rule.conflict).replace? }
    end

    # The SET list's values for the row *old* at *rowid*, as it is now.
    private def values_for_current_row(program : RowProgram, frame : Frame, run : WriteRun, rowid : Int64?,
                                       old : Array(Value)) : Array(Value)
      run.fill_virtual_columns(@table, old, rowid)
      current = program.list_of_pseudo_tables[0]
      current.row = old
      current.rowid = rowid
      program.evaluate_in(frame) || raise Error.new("the SET list of an UPDATE returned no row")
    end
  end

  # DELETE (lang_delete.html), with RETURNING.
  class DeletePlan < StatementPlan
    @table : WriteTable
    @targets : TargetRows
    @returning : RowProgram?
    @statement : SQL::Delete
    @trigger_programs : TriggerProgramCache?
    # The row array each target is read into, kept for the next run.
    @spare_scratch : RowScratch? = nil

    def initialize(@session : Session, statement : SQL::Delete)
      @statement = statement
      @table = WritableTarget.check(@session, statement.table)
      info = @table.table_info
      @targets = TargetRows.new(@session, info, statement.table, statement.indexed_by, statement.not_indexed,
        [] of SQL::ResultColumn, nil, statement.where, statement.with_clause)
      if returning = statement.returning
        # RETURNING names the table, never its alias.
        pseudo = PseudoTable.new(info.name, info, outermost_only: true)
        program = RowProgram.new(@session, returning, [pseudo], returning: true)
        @returning = program
        @list_of_column_names = program.list_of_column_names
      end
      prepare_foreign_keys(@session)
      @trigger_programs = TriggerProgramCache.for_plan(@session, @table.list_of_triggers(@session), @table.trigger_target,
        SQL::TriggerEvent::Delete, nil, ConflictAction::Default)
    end

    def prepare_foreign_keys_with(preparation : ForeignKeyPreparation) : Nil
      preparation.delete(@table)
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      prepare_foreign_keys(@session)
      returned = @returning ? [] of Array(Value) : NO_ROWS
      @session.run_write(list_of_parameters, returning: !@returning.nil?) do |run|
        journal, _, in_rowid_order = delete_choices
        run.statement_journal = journal
        run.trigger_programs = @trigger_programs
        run.top_plan = self
        if program = @returning
          run.returning = ReturningRows.new(program, list_of_parameters, returned)
        end
        if can_clear?
          run.changes = clear_trees.to_i64
        else
          write_returning_rows(run, list_of_parameters, in_rowid_order)
        end
      end
      returned
    end

    def write_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      write_returning_rows(run, list_of_parameters, delete_choices[2])
    end

    def code_set_null_order(run : WriteRun, site : CheckSite) : Nil
      run.code_delete_order(@table)
    end

    # sqlite3DeleteFrom uses OP_Clear only when no row-level work is
    # required. RETURNING, triggers and foreign keys still see each row.
    private def can_clear? : Bool
      return false if @statement.where || @returning
      return false if @table.has_triggers_for?(@session, SQL::TriggerEvent::Delete)
      return true unless @session.foreign_keys?
      @table.list_of_foreign_keys.empty? && @session.list_of_child_tables(@table).empty?
    end

    # A rowid table is cleared first. A WITHOUT ROWID primary key is
    # cleared at its slot in the index list. Only the table contributes
    # to changes(), including its promoted WITHOUT ROWID entries.
    private def clear_trees : UInt64
      database = @table.database
      root = @table.layout.entry.root_page
      rows = @table.without_rowid? ? 0_u64 : database.clear_tree(root, table: true)
      @table.list_of_rules_in_check_order.each do |rule|
        if rule
          database.clear_tree(rule.layout.entry.root_page, table: false)
        else
          rows = database.clear_tree(root, table: false)
        end
      end
      rows
    end

    # The statement journal and whether rows go in rowid order.
    private def delete_choices : Tuple(Bool, Bool, Bool)
      journal_choices(@session) do
        in_rowid_order = @table.has_triggers_for?(@session, SQL::TriggerEvent::Delete) ||
                         StatementJournal.delete_in_rowid_order?(@session, @table, @statement)
        {StatementJournal.for_delete(@session, @table, @statement), false, in_rowid_order}
      end
    end

    private def write_returning_rows(run : WriteRun, list_of_parameters : Array(Value), in_rowid_order : Bool) : Nil
      @targets.collect(list_of_parameters) do |collected|
        write_target_rows(run, list_of_parameters, in_rowid_order, collected)
      end
    end

    # Writes the collected targets; the list is the one TargetRows#collect
    # keeps for its next run, so only this call reads it.
    private def write_target_rows(run : WriteRun, list_of_parameters : Array(Value), in_rowid_order : Bool,
                                  targets : Array({Int64?, Array(Value), Array(Value)})) : Nil
      if !@table.without_rowid? && in_rowid_order && targets.size > 1
        targets = targets.sort_by { |target| target[0] || 0_i64 }
      elsif @table.without_rowid? && in_rowid_order
        targets = WithoutRowidScan.sort_by_primary_key(@table, targets) if @targets.scan_index_root
      elsif @table.without_rowid?
        if layout = WithoutRowidScan.scan_layout(@table, @statement.where, [] of SQL::Expression)
          targets = WithoutRowidScan.sort(@table, targets, layout)
        end
      end
      scratch = @spare_scratch || RowScratch.new
      @spare_scratch = nil
      begin
        write_targets_with(scratch, run, list_of_parameters, targets)
      ensure
        @spare_scratch = scratch
      end
    end

    # Writes each target, reading its row into *scratch*.
    private def write_targets_with(scratch : RowScratch, run : WriteRun, list_of_parameters : Array(Value),
                                   targets : Array({Int64?, Array(Value), Array(Value)})) : Nil
      targets.each do |rowid, snapshot, _values|
        old = rowid ? @table.database.row_at(@table.layout, rowid, scratch.old_row) : @table.database.row_with_key_of(@table.layout, snapshot)
        next unless old
        begin
          run.delete_row(@table, rowid, old)
        rescue TriggerIgnore
        end
      end
    end
  end
end
