module Grant::SQLiteEngine::Query
  # The rows an UPDATE or DELETE changes: a SELECT over the target table
  # (and an UPDATE's FROM) whose result columns are the values to compute,
  # run to the end before the first write, with the target row's rowid and
  # values read from its frame slot.
  class TargetRows
    getter list_of_column_names : Array(String)

    @compiled : CompiledSelect
    @slot : UInt32

    # The snapshot of a target found by rowid, and the values of a target
    # without columns to compute, which nothing reads or changes.
    NO_SNAPSHOT = [] of Value
    # The index the rows are read through (nil: the table, in rowid order).
    getter scan_index_root : UInt32?
    # Whether an UPDATE ... FROM can match a row more than once.
    @joins : Bool
    # Whether there are columns to compute.
    @computes_values : Bool

    # collar: none, only UpdatePlan and DeletePlan build it; write_list_aggregates_differential_spec.cr covers it through UPDATE and DELETE
    def initialize(@session : Session, table : TableInfo, reference : SQL::QualifiedTable, indexed_by : SQL::Name?,
                   not_indexed : Bool, columns : Array(SQL::ResultColumn), from : SQL::From?, where : SQL::Expression?,
                   with_clause : SQL::WithClause?)
      @joins = !from.nil?
      @computes_values = !columns.empty?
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
      # C computes the SET list of an UPDATE ... FROM as the result columns of
      # a SELECT (updateFromSelect), which may aggregate.
      compiler.refuses_aggregates = from.nil?
      @compiled = compiler.compile(statement)
      @slot = compiler.captured_slot || raise Error.new("the target table of a write was not compiled")
      @scan_index_root = compiler.captured_index_root
      @list_of_column_names = @compiled.list_of_column_names
      # collect_in copies each row's values out before it asks for the next.
      @compiled.producer.lend_rows
    end

    # Yields the target rows: each one's rowid (nil for WITHOUT ROWID), its
    # values and the computed columns. A rowid comes once, with the columns
    # of its last match in an UPDATE ... FROM. The list is kept for the next
    # run once the block returns, so the block must not keep it; a run inside
    # the block (a trigger that comes back to this statement) collects into
    # a list of its own.
    #
    # With *yields_before_failure*, a WHERE that fails for a row fails here
    # only after the block had the rows found before it.
    # collar: none, only UpdatePlan and DeletePlan call it; update_current_row_differential_spec.cr covers it against C
    def collect(list_of_parameters : Array(Value), yields_before_failure : Bool = false,
                & : Array({Int64?, Array(Value), Array(Value)}) ->) : Nil
      rows = @spare_rows || [] of {Int64?, Array(Value), Array(Value)}
      @spare_rows = nil
      failure = Frame.reuse(@frame_keeper, @compiled.slot_count, @compiled.aggregate_count, list_of_parameters, @session) do |frame|
        collect_in(frame, rows, yields_before_failure)
      end
      begin
        yield rows
        raise failure if failure
      ensure
        keep_values_of(rows) if @computes_values
        rows.clear
        @spare_rows = rows
      end
    end

    @spare_rows : Array({Int64?, Array(Value), Array(Value)})? = nil

    # The value arrays of the last run's rows, refilled by the next run; at
    # most SPARE_VALUE_LIMIT are kept, so a run over many rows does not keep
    # them all.
    @list_of_spare_values = [] of Array(Value)
    SPARE_VALUE_LIMIT = 8_u8

    private def keep_values_of(rows : Array({Int64?, Array(Value), Array(Value)})) : Nil
      rows.each do |(_, _, values)|
        break if @list_of_spare_values.size >= SPARE_VALUE_LIMIT
        @list_of_spare_values << values
      end
    end

    # A copy of the lent *values*, in an array kept from an earlier run when
    # there is one.
    private def copy_of(values : Array(Value)) : Array(Value)
      return NO_SNAPSHOT unless @computes_values
      copy = @list_of_spare_values.pop? || Array(Value).new(values.size)
      copy.clear.concat(values)
    end

    # The frame collect runs in, kept for the next run.
    @frame_keeper = FrameKeeper.new

    # Collects every target into *rows*. Returns the failure that ended the
    # scan early when *keeps_failure* leaves it to the caller; an interrupt
    # always ends the statement at once.
    # collar: none, only #collect calls it; update_current_row_differential_spec.cr covers it against C
    private def collect_in(frame : Frame, rows : Array({Int64?, Array(Value), Array(Value)}), keeps_failure : Bool) : SQLError?
      producer = @compiled.producer
      producer.open(frame)
      # Where each rowid of a join stands in *rows*, built once a second row
      # arrives (most writes change one row).
      list_of_places : Hash(Int64, UInt32)? = nil
      while values = producer.next_row(frame)
        rowid = frame.list_of_rowids[@slot]
        unless rowid
          # Only a WITHOUT ROWID row is found again by the values read here,
          # its primary key.
          frame.complete_row(@slot.to_i32)
          rows << {rowid, frame.list_of_rows[@slot].dup, copy_of(values)}
          next
        end
        if @joins && !rows.empty?
          places = list_of_places ||= places_of(rows)
          if place = places[rowid]?
            rows[place] = {rowid, NO_SNAPSHOT, copy_of(values)}
            next
          end
          places[rowid] = rows.size.to_u32
        end
        rows << {rowid, NO_SNAPSHOT, copy_of(values)}
      end
      nil
    rescue error : SQLError
      raise error unless keeps_failure && error.result_code != SQLError::INTERRUPT
      error
    end

    private def places_of(rows : Array({Int64?, Array(Value), Array(Value)})) : Hash(Int64, UInt32)
      places = {} of Int64 => UInt32
      rows.each_with_index { |row, place| row[0].try { |rowid| places[rowid] = place.to_u32 } }
      places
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

  # The SET list of an UPDATE without a FROM, computed for one target from the
  # row the table holds at that moment, in the order sqlite3Update computes
  # it (`AssignmentList#in_computing_order`): a new rowid first, which must
  # be an integer before anything else is computed.
  class CurrentValues
    # The positions and expressions in their shared evaluation order.
    getter ordered : AssignmentList
    @current : PseudoTable
    @new_rowid : RowProgram?
    @columns : RowProgram?

    # collar: none, only UpdatePlan builds it; update_current_row_differential_spec.cr covers it against C
    def initialize(session : Session, statement : SQL::Update, info : TableInfo, assignments : AssignmentList)
      name = statement.table.alias_name.try(&.value) || info.name
      @current = PseudoTable.new(name, info, outermost_only: true)
      @ordered = ordered = assignments.in_computing_order(info)
      expressions = ordered.list_of_expressions
      sets_rowid = !info.without_rowid? && (ordered.list_of_positions.first == -1 || ordered.list_of_positions.first == info.rowid_alias)
      begin
        @new_rowid = program(session, statement, expressions[0, 1]) if sets_rowid
        columns = sets_rowid ? expressions[1..] : expressions
        @columns = program(session, statement, columns) unless columns.empty?
      rescue error : SQLError
        # C resolves the names in the order the SET list gives them, so the
        # first of several failures is that order's.
        program(session, statement, assignments.list_of_expressions)
        raise error
      end
    end

    private def program(session : Session, statement : SQL::Update, list_of_expressions : Array(SQL::Expression)) : RowProgram
      program = RowProgram.new(session, RowProgram.columns(list_of_expressions), [@current],
        with_clause: statement.with_clause, refuses_aggregates: true)
      program.lend_rows
      program
    end

    # Yields the values for one run of the statement, which has one frame, so
    # an uncorrelated subquery is computed once (OP_Once).
    def start_run(list_of_parameters : Array(Value), & : Run ->) : Nil
      run_in_frame(@new_rowid, list_of_parameters) do |rowid_frame|
        run_in_frame(@columns, list_of_parameters) do |column_frame|
          yield Run.new(@current, @new_rowid, rowid_frame, @columns, column_frame)
        end
      end
    end

    private def run_in_frame(program : RowProgram?, list_of_parameters : Array(Value), & : Frame? ->) : Nil
      if program
        program.run_in_frame(list_of_parameters) { |frame| yield frame }
      else
        yield nil
      end
    end

    # The values of one run of the statement.
    class Run
      # The new rowid and the columns' values, refilled for each row.
      @list_of_values = [] of Value

      def initialize(@current : PseudoTable, @new_rowid : RowProgram?, @rowid_frame : Frame?,
                     @columns : RowProgram?, @column_frame : Frame?)
      end

      # The values for the row *old* at *rowid*, lent until the next call.
      def for_row(rowid : Int64?, old : Array(Value)) : Array(Value)
        @current.row = old
        @current.rowid = rowid
        new_rowid = @new_rowid
        frame = @rowid_frame
        return columns unless new_rowid && frame
        values = @list_of_values.clear
        values << WriteRun.must_be_int(values_of(new_rowid, frame)[0])
        values.concat(columns)
      end

      private def columns : Array(Value)
        program = @columns
        frame = @column_frame
        program && frame ? values_of(program, frame) : UpdatePlan::NO_VALUES
      end

      private def values_of(program : RowProgram, frame : Frame) : Array(Value)
        program.evaluate_in(frame) || raise Error.new("the SET list of an UPDATE returned no row")
      end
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
    # The SET list, computed for each target when it is written; nil when the
    # first pass computes it (`ValueMoment::InTheFirstPass`).
    @current_values : CurrentValues? = nil
    # What the rows of a WITHOUT ROWID table are scanned through when it is
    # not the table's own b-tree.
    @scan_layout : IndexLayout? = nil
    # What a SET list without columns gives.
    NO_VALUES = [] of Value
    # When the values are computed and the rows are written, for one setting
    # of PRAGMA foreign_keys.
    @timing : UpdateTiming? = nil
    @timing_foreign_keys = false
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
      if timing_without_scan(statement).values.when_the_row_is_written?
        # C resolves the SET list before the WHERE.
        @current_values = current = CurrentValues.new(@session, statement, info, @assignments)
        @assignments = current.ordered
        columns = [] of SQL::ResultColumn
      end
      @targets = TargetRows.new(@session, info, statement.table, statement.indexed_by, statement.not_indexed,
        columns, statement.from, statement.where, statement.with_clause)
      @scan_layout = WithoutRowidScan.scan_layout(@table, statement.where, statement.assignments.map(&.value))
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
        run.statement_journal = needs_statement_journal?
        run.trigger_programs = @trigger_programs
        if program = @returning
          run.returning = ReturningRows.new(program, list_of_parameters, returned)
        end
        write_rows(run, list_of_parameters)
      end
      returned
    end

    # collar: none, #run and a trigger's step call it; update_current_row_differential_spec.cr covers it against C
    def write_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      timing = @timing
      foreign_keys = @session.foreign_keys?
      if timing.nil? || @timing_foreign_keys != foreign_keys
        @timing_foreign_keys = foreign_keys
        @timing = timing = timing_of_scan
      end
      scan_layout = timing.order.is_a?(ScanOrder) ? @scan_layout : nil
      yields_before_failure = timing.writes_rows_before_a_failed_where? && scan_layout.nil?
      @targets.collect(list_of_parameters, yields_before_failure) do |collected|
        targets = in_order(collected, timing.order, scan_layout)
        scratch = @spare_scratch || RowScratch.new
        @spare_scratch = nil
        begin
          write_targets(scratch, run, list_of_parameters, targets)
        ensure
          @spare_scratch = scratch
        end
      end
    end

    private def needs_statement_journal? : Bool
      journal, _, _ = journal_choices(@session) do
        {StatementJournal.for_update(@session, @table, @statement, @override, @assignments.list_of_positions), false, false}
      end
      journal
    end

    # The timing as far as it is known before the scan is compiled, which
    # settles `UpdateTiming#values`.
    private def timing_without_scan(statement : SQL::Update) : UpdateTiming
      changes = UpdateChanges.new(@session, @table, @assignments.list_of_positions)
      UpdateTiming.for(RowTimingFacts.of_update(@session, @table, statement, @override, changes, nil))
    end

    private def timing_of_scan : UpdateTiming
      changes = UpdateChanges.new(@session, @table, @assignments.list_of_positions)
      root = @scan_layout.try(&.entry.root_page) || @targets.scan_index_root
      UpdateTiming.for(RowTimingFacts.of_update(@session, @table, @statement, @override, changes, root), root)
    end

    # The collected targets in the order they are written. The scan already
    # gave them in its own order (`ScanOrder`), except for a WITHOUT ROWID
    # table that C scans through *scan_layout*.
    private def in_order(targets : Array({Int64?, Array(Value), Array(Value)}), order : RowOrder,
                         scan_layout : IndexLayout?) : Array({Int64?, Array(Value), Array(Value)})
      return targets if targets.size < 2
      if order.is_a?(ScanOrder)
        return scan_layout ? WithoutRowidScan.sort(@table, targets, scan_layout) : targets
      end
      return targets.sort_by { |target| target[0] || 0_i64 } unless @table.without_rowid?
      # A scan of the table alone gave its rows in primary key order.
      return targets if @statement.from.nil? && @targets.scan_index_root.nil?
      WithoutRowidScan.last_of_each_key(@table, targets)
    end

    # Writes each target, reading its row into *scratch*.
    private def write_targets(scratch : RowScratch, run : WriteRun, list_of_parameters : Array(Value),
                              targets : Array({Int64?, Array(Value), Array(Value)})) : Nil
      current = @current_values
      unless current
        targets.each do |rowid, snapshot, values|
          stored_row(scratch, rowid, snapshot).try { |old| write_target(scratch, run, rowid, old, values) }
        end
        return
      end
      current.start_run(list_of_parameters) do |values|
        targets.each do |rowid, snapshot, _|
          old = stored_row(scratch, rowid, snapshot)
          next unless old
          write_target(scratch, run, rowid, old, values.for_row(rowid, old))
        end
      end
    end

    # The target's row as the table holds it now, or nil when it is gone.
    private def stored_row(scratch : RowScratch, rowid : Int64?, snapshot : Array(Value)) : Array(Value)?
      return @table.database.row_with_key_of(@table.layout, snapshot) unless rowid
      @table.database.row_at(@table.layout, rowid, scratch.old_row)
    end

    # Writes *values*, the SET list's, over the row *old* at *rowid*.
    private def write_target(scratch : RowScratch, run : WriteRun, rowid : Int64?, old : Array(Value), values : Array(Value)) : Nil
      positions = @assignments.list_of_positions
      new_row = scratch.new_row_from(old)
      explicit_rowid : Value = nil
      positions.each_with_index do |position, index|
        if position < 0
          explicit_rowid = values[index]
        else
          new_row[position] = values[index]
        end
      end
      run.update_row(@table, rowid, old, new_row, explicit_rowid, @override, positions, @list_of_changed_names)
    rescue TriggerIgnore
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
      write_returning_rows(run, list_of_parameters, rows_in_rowid_order?)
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
        {StatementJournal.for_delete(@session, @table, @statement), false, rows_in_rowid_order?}
      end
    end

    private def rows_in_rowid_order? : Bool
      row_order(@session) do
        @table.has_triggers_for?(@session, SQL::TriggerEvent::Delete) ||
          StatementJournal.delete_in_rowid_order?(@session, @table, @statement)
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
      elsif @table.without_rowid? && !in_rowid_order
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
