module Grant::SQLiteEngine::Query
  # INSERT and REPLACE (lang_insert.html): rows from VALUES, a SELECT or
  # DEFAULT VALUES, mapped to the table's columns, written with C's
  # constraint order, conflict resolution, upsert and RETURNING.
  class InsertPlan < StatementPlan
    # Which columns the statement gives a value, for the row being built.
    @assigned = [] of Bool
    @table : WriteTable
    @target_name : String
    # For each source column, the table position it fills (-1: the rowid).
    @list_of_source_positions : Array(Int32)
    @source : CompiledSelect?
    @override : ConflictAction
    @upsert : UpsertPlan?
    @returning : RowProgram?

    @trigger_programs : TriggerProgramCache?
    # Whether the source reads the table written (readsTable).
    @source_reads_target = false
    # When the source is read, for one setting of PRAGMA foreign_keys.
    @timing : InsertTiming? = nil
    @timing_foreign_keys = false

    # *override* is the conflict policy of the statement whose trigger runs
    # this one: when it gave one, it replaces this statement's own.
    def initialize(@session : Session, @statement : SQL::Insert, override : ConflictAction = ConflictAction::Default)
      table_name = @statement.table.name.value
      schema = @statement.table.schema
      if schema && !@session.schema?(schema.value)
        raise SQLError.new("no such table: #{schema.value}.#{table_name}")
      end
      schema_text = schema.try(&.value)
      if @session.view(table_name)
        raise SQLError.new("cannot modify #{table_name} because it is a view")
      end
      if Session::MASTER_NAMES.includes?(table_name.downcase) || Session::TEMP_MASTER_NAMES.includes?(table_name.downcase)
        raise UnsupportedSQL.new("writing #{table_name} under PRAGMA writable_schema") if @session.writable_schema?
        raise SQLError.new("table #{table_name} may not be modified")
      end
      @table = @session.write_table(table_name, schema_text) || raise SQLError.new("no such table: #{schema_text ? "#{schema_text}." : ""}#{table_name}")
      info = @table.table_info
      @target_name = @statement.table.alias_name.try(&.value) || info.name
      @override = @statement.verb.replace? ? ConflictAction::Replace : ConflictAction.from(@statement.conflict)
      @override = override unless override.default?
      generated = @table.list_of_columns.select(&.generated?).map(&.position).to_set
      positions = if columns = @statement.columns
                    columns.map do |column|
                      position = info.column_index(column.value)
                      if position.nil?
                        if !RowidName.rowid?(info, column.value) || info.without_rowid?
                          raise SQLError.new("table #{info.name} has no column named #{column.value}")
                        end
                        position = info.rowid_alias || -1
                      end
                      if generated.includes?(position)
                        raise SQLError.new(%(cannot INSERT into generated column "#{column.value}"))
                      end
                      position
                    end
                  else
                    (0...info.list_of_column_names.size).reject { |position| generated.includes?(position) }
                  end
      positions = StatementJournal.leave_out_repeats(positions, info.rowid_alias || -1, @statement) if @statement.columns
      @list_of_source_positions = @statement.source ? positions : [] of Int32
      if source = @statement.source
        query = source
        if with_clause = @statement.with_clause
          query = SQL::SelectStatement.new(with_clause, source.cores, source.operators, source.order_by, source.limit)
        end
        compiler = Compiler.new(@session)
        compiler.written_table = info
        # A foreign key action or a trigger of the insert can change a table
        # the source still reads.
        compiler.looks_keys_up_live = true
        compiled = compiler.compile_insert_source(query, positions)
        @source_reads_target = compiler.reads_written_table?
        width = compiled.list_of_column_names.size
        if @statement.columns.nil? && width != positions.size
          raise SQLError.new("table #{info.name} has #{positions.size} columns but #{width} values were supplied")
        end
        if @statement.columns && width != positions.size
          raise SQLError.new("#{width} values for #{positions.size} columns")
        end
        @source = compiled
        # A row that is inserted before the next is read can be evaluated
        # into one reused array.
        compiled.producer.lend_rows unless timing_of_source.stores_source_first?
      end
      @upsert = UpsertPlan.compile(@table, @statement.upserts, @target_name)
      if (upsert = @upsert) && (scope = @session.trigger_scope)
        upsert.list_of_clauses.each(&.trigger_scope=(scope))
      end
      if upsert && @session.column_rename
        # A row that conflicts compiles these; a rename has to see their names.
        upsert.list_of_clauses.each { |clause| clause.program(@session, @table) if clause.do_update? }
      end
      if returning = @statement.returning
        # RETURNING names the table, never its alias (C resolves it
        # against the table itself).
        pseudo = PseudoTable.new(info.name, info, outermost_only: true)
        program = RowProgram.new(@session, returning, [pseudo], returning: true)
        @returning = program
        @list_of_column_names = program.list_of_column_names
      end
      # A loop among the generated columns fails the statement when it is
      # prepared, whatever rows it would write.
      @table.list_of_generated_in_order(@session)
      # C locates the parent keys before it codes the AFTER triggers, and
      # an error of its own is the one it reports.
      prepare_foreign_keys(@session)
      @trigger_programs = TriggerProgramCache.for_plan(@session, @table.list_of_triggers(@session), @table.trigger_target,
        SQL::TriggerEvent::Insert, nil, @override)
    end

    def prepare_foreign_keys_with(preparation : ForeignKeyPreparation) : Nil
      # A trigger's statement never counts as the single row C checks at once.
      multi_write = !@session.trigger_compilation.nil? || insert_choices[0]
      preparation.insert(@table, multi_write, list_of_conflict_programs)
    end

    # The programs sqlite3GenerateConstraintChecks codes for the
    # constraints, in its order.
    private def list_of_conflict_programs : Array(ConflictProgram)
      list = [] of ConflictProgram
      upsert = @upsert
      if gives_rowid? && !@table.without_rowid?
        add_conflict_program(list, @table.rowid_conflict, upsert.try(&.clause_for_rowid))
      end
      ordered = upsert ? upsert.list_of_rules_in_check_order(@table) : @table.list_of_rules_in_check_order
      ordered.each do |rule|
        if rule
          next unless rule.unique?
          add_conflict_program(list, rule.conflict, upsert.try(&.clause_for(rule)))
        else
          add_conflict_program(list, @table.primary_key_conflict, upsert.try(&.clause_for_rowid))
        end
      end
      list
    end

    private def add_conflict_program(list : Array(ConflictProgram), conflict : ConflictAction, clause : UpsertClause?) : Nil
      if clause
        list << ConflictProgram.upsert_update(clause.list_of_positions) if clause.do_update?
      elsif (@override.default? ? conflict : @override).replace?
        list << ConflictProgram.replace_delete
      end
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      prepare_foreign_keys(@session)
      returned = @returning ? [] of Array(Value) : NO_ROWS
      @session.run_write(list_of_parameters, returning: !@returning.nil?) do |run|
        # A single-row INSERT (no SELECT, one VALUES row, no RETURNING
        # trigger, no REPLACE that deletes rows) raises an immediate foreign
        # key at once (fkLookupParent's !isMultiWrite case).
        multi, journal, _ = insert_choices
        run.single_row = !multi
        run.statement_journal = journal
        run.trigger_programs = @trigger_programs
        if program = @returning
          run.returning = ReturningRows.new(program, list_of_parameters, returned)
        end
        write_returning_rows(run, list_of_parameters)
      end
      returned
    end

    # Whether the INSERT is a multi-write, and its statement journal.
    private def insert_choices : Tuple(Bool, Bool, Bool)
      journal_choices(@session) do
        multi, journal = StatementJournal.for_insert(@session, @table, @statement, @override, @list_of_source_positions,
          StatementJournal.several_rows?(@statement))
        {multi, journal, false}
      end
    end

    def write_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      write_returning_rows(run, list_of_parameters)
    end

    # Whether the INSERT gives the rowid (C's pkChng), so C codes the rowid
    # uniqueness check.
    private def gives_rowid? : Bool
      positions = @list_of_source_positions
      positions.includes?(-1) || (@table.rowid_alias.try { |position| positions.includes?(position) } || false)
    end

    private def write_returning_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      run.open_autoincrement(@table)
      @upsert.try(&.start_run)
      each_source_row(list_of_parameters) do |values|
        row = take_row_buffer
        begin
          # Refilled for each row: it is read only before the row is written.
          assigned = @assigned
          assigned.clear
          row.size.times { assigned << false }
          explicit_rowid = nil.as(Value)
          @list_of_source_positions.each_with_index do |position, index|
            next if position < -1
            if position < 0
              explicit_rowid = values[index]
            else
              row[position] = values[index]
              assigned[position] = true
            end
          end
          @table.list_of_columns.each do |column|
            next if assigned[column.position] || column.generated?
            next if column.position == @table.rowid_alias
            row[column.position] = run.default_value(@table, column)
          end
          begin
            run.insert_row(@table, row, explicit_rowid, @override, @upsert)
          rescue TriggerIgnore
          end
        ensure
          give_back_row_buffer(row)
        end
      end
    end

    # The table row each source row is built in. One array is kept for the
    # next row, since nothing holds the row once it is written; a nested
    # run of this plan (a trigger that comes back to it) builds its own.
    @row_buffer : Array(Value)? = nil

    private def take_row_buffer : Array(Value)
      width = @table.list_of_columns.size
      row = @row_buffer
      return Array(Value).new(width, nil) unless row
      @row_buffer = nil
      row.clear
      width.times { row << nil }
      row
    end

    private def give_back_row_buffer(row : Array(Value)) : Nil
      @row_buffer = row
    end

    # Yields the source rows, each valid until the block returns, while the
    # source is read or after it was read to its end (`InsertTiming`).
    private def each_source_row(list_of_parameters : Array(Value), & : Array(Value) ->) : Nil
      compiled = @source
      unless compiled
        yield [] of Value
        return
      end
      timing = timing_of_source
      producer = compiled.producer
      stored = Frame.reuse(@frame_keeper, compiled.slot_count, compiled.aggregate_count, list_of_parameters, @session) do |frame|
        producer.open(frame)
        next stored_rows(producer, frame) if timing.stores_source_first?
        while row = producer.next_row(frame)
          if timing.keeps_place?
            frame.save_positions
            yield row
            frame.restore_rows
          else
            yield row
          end
        end
        nil
      end
      stored.try &.each { |row| yield row }
    end

    private def timing_of_source : InsertTiming
      timing = @timing
      foreign_keys = @session.foreign_keys?
      return timing if timing && @timing_foreign_keys == foreign_keys
      @timing_foreign_keys = foreign_keys
      @timing = InsertTiming.for(RowTimingFacts.of_insert(@session, @table, @statement, @source_reads_target))
    end

    # The frame the source rows are read in, kept for the next run.
    @frame_keeper = FrameKeeper.new

    private def stored_rows(producer : Producer, frame : Frame) : Array(Array(Value))
      rows = [] of Array(Value)
      while row = producer.next_row(frame)
        rows << row
      end
      rows
    end
  end
end
