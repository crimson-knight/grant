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
      @list_of_source_positions = @statement.source ? positions : [] of Int32
      if source = @statement.source
        query = source
        if with_clause = @statement.with_clause
          query = SQL::SelectStatement.new(with_clause, source.cores, source.operators, source.order_by, source.limit)
        end
        compiled = Compiler.new(@session).compile(query)
        width = compiled.list_of_column_names.size
        if @statement.columns.nil? && width != positions.size
          raise SQLError.new("table #{info.name} has #{positions.size} columns but #{width} values were supplied")
        end
        if @statement.columns && width != positions.size
          raise SQLError.new("#{width} values for #{positions.size} columns")
        end
        @source = compiled
        # One VALUES row is copied into the table row before anything is
        # written, so its values can be evaluated into one reused array.
        compiled.producer.lend_rows unless StatementJournal.several_rows?(@statement)
      end
      UpsertPlan.check_targets(@session, @table, @statement.upserts, @target_name)
      @upsert = UpsertPlan.compile(@table, @statement.upserts, @target_name)
      if (upsert = @upsert) && (scope = @session.trigger_scope)
        upsert.list_of_clauses.each(&.trigger_scope=(scope))
      end
      if with_clause = @statement.with_clause
        @upsert.try &.list_of_clauses.each(&.with_clause=(with_clause))
      end
      # A loop among the generated columns fails the statement when it is
      # prepared, whatever rows it would write.
      @table.list_of_generated_in_order(@session)
      # C locates the parent keys before it codes the AFTER triggers, and
      # an error of its own is the one it reports.
      prepare_foreign_keys(@session)
      # Then in the order C codes them, so the first error is the one it
      # reports: the DEFAULTs, the BEFORE triggers, each DO UPDATE a constraint check can
      # reach, what those checks fire, RETURNING and the AFTER triggers.
      prepare_defaults
      prepare_triggers(before: true)
      each_conflict_check { |_, clause| clause.try(&.prepare(@session, @table)) }
      refuse_late_programs(@session) { insert_choices }
      if returning = @statement.returning
        # RETURNING names the table, never its alias (C resolves it
        # against the table itself).
        pseudo = PseudoTable.new(info.name, info, outermost_only: true)
        program = RowProgram.new(@session, returning, [pseudo], returning: true)
        @returning = program
        @list_of_column_names = program.list_of_column_names
      end
      prepare_triggers(before: false)
    end

    # What a DEFAULT's call of a function it cannot call is refused with.
    UNCALLABLE = /\A(?:no such function: |wrong number of arguments to function |misuse of aggregate(?: function|:) )(.+?)(?:\(\))?\z/

    # Compiles the DEFAULT of each column the INSERT may need it for: one it
    # gives no value, or one whose NULL a REPLACE turns into the DEFAULT.
    # C codes a DEFAULT without resolving its names, so a call it cannot make
    # has a message of its own, and the last one is reported.
    # collar: none, only the constructor calls it; late_programs_differential_spec.cr covers it through SQL
    private def prepare_defaults : Nil
      message = nil.as(String?)
      @table.list_of_columns.each do |column|
        next if column.generated? || column.position == @table.rowid_alias
        replaces_null = column.not_null.try { |own| StatementJournal.resolved(@override, own).replace? }
        next if !replaces_null && @list_of_source_positions.includes?(column.position)
        WriteRun.default_program(@session, @table, column)
      rescue error : SQLError
        message = error.message
        message = "unknown function: #{$1}()" if message =~ UNCALLABLE
      rescue UnsupportedSQL
        # Refused when a row needs it.
      end
      return if message.nil? || TableCopy.new(@session, @table, @statement, @override).only_copies?
      raise SQLError.new(message)
    end

    # collar: none, only the constructor calls it; late_programs_differential_spec.cr covers it through SQL
    private def prepare_triggers(before : Bool) : Nil
      @trigger_programs = TriggerProgramCache.for_plan(@session, @table.list_of_triggers(@session), @table.trigger_target,
        SQL::TriggerEvent::Insert, nil, @override, before, @trigger_programs || @session.trigger_compilation)
    end

    def prepare_foreign_keys_with(preparation : ForeignKeyPreparation) : Nil
      # A trigger's statement never counts as the single row C checks at once.
      multi_write = !@session.trigger_compilation.nil? || insert_choices[0]
      preparation.insert(@table, multi_write, list_of_conflict_programs)
    end

    # The programs sqlite3GenerateConstraintChecks codes for the
    # constraints, in its order (`WriteRun#code_insert_order`).
    private def list_of_conflict_programs : Array(ConflictProgram)
      list = [] of ConflictProgram
      each_conflict_check { |conflict, clause| add_conflict_program(list, conflict, clause) }
      list
    end

    # Yields the conflict action of each uniqueness check C codes and the
    # upsert clause that takes it. A clause for a key that is not checked,
    # such as a rowid the INSERT does not give, is never coded.
    # collar: none, only this plan calls it; late_programs_differential_spec.cr covers it through SQL
    private def each_conflict_check(& : ConflictAction, UpsertClause? ->) : Nil
      upsert = @upsert
      if gives_rowid? && !@table.without_rowid?
        yield @table.rowid_conflict, upsert.try(&.clause_for_rowid)
      end
      ordered = upsert ? upsert.list_of_rules_in_check_order(@table) : @table.list_of_rules_in_check_order
      ordered.each do |rule|
        if rule
          next unless rule.unique?
          yield rule.conflict, upsert.try(&.clause_for(rule))
        else
          yield @table.primary_key_conflict, upsert.try(&.clause_for_rowid)
        end
      end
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
      refuse_late_programs(@session) { insert_choices }
      returned = @returning ? [] of Array(Value) : NO_ROWS
      @session.run_write(list_of_parameters, returning: !@returning.nil?) do |run|
        # A single-row INSERT (no SELECT, one VALUES row, no RETURNING
        # trigger, no REPLACE that deletes rows) raises an immediate foreign
        # key at once (fkLookupParent's !isMultiWrite case).
        multi, journal, _ = insert_choices
        run.single_row = !multi
        run.statement_journal = journal
        run.trigger_programs = @trigger_programs
        run.top_plan = self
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
          StatementJournal.several_rows?(@statement), @coding = JournalCoding.new(@session))
        {multi, journal, false}
      end
    end

    def write_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      write_returning_rows(run, list_of_parameters)
    end

    def code_set_null_order(run : WriteRun, site : CheckSite) : Nil
      run.code_insert_order(site, @table, @override, gives_rowid?, @upsert)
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
      unchecked = run.unchecked_new_parent(@table)
      each_source_row(list_of_parameters) do |values|
        row = take_row_buffer
        begin
          # Refilled for each row: it is read only before the row is written.
          assigned = @assigned
          assigned.clear
          row.size.times { assigned << false }
          explicit_rowid = nil.as(Value)
          @list_of_source_positions.each_with_index do |position, index|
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
            run.insert_row(@table, row, explicit_rowid, @override, @upsert, unchecked)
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

    # The source rows, read in full before the first write so a SELECT
    # from the table itself does not see its own inserts.
    private def each_source_row(list_of_parameters : Array(Value), & : Array(Value) ->) : Nil
      compiled = @source
      unless compiled
        yield [] of Value
        return
      end
      first, second, rows = Frame.reuse(@frame_keeper, compiled.slot_count, compiled.aggregate_count, list_of_parameters, @session) do |frame|
        read_source_rows(compiled.producer, frame)
      end
      return unless first
      unless second && rows
        # One row (a VALUES row): read in full already, no list needed.
        yield first
        return
      end
      rows.each { |each_row| yield each_row }
    end

    # The frame the source rows are read in, kept for the next run.
    @frame_keeper = FrameKeeper.new

    # Every source row: the first, the second and, when there is a second,
    # the list of them all.
    private def read_source_rows(producer : Producer, frame : Frame) : {Array(Value)?, Array(Value)?, Array(Array(Value))?}
      producer.open(frame)
      first = producer.next_row(frame)
      return {nil, nil, nil} unless first
      second = producer.next_row(frame)
      return {first, nil, nil} unless second
      rows = [first, second]
      while row = producer.next_row(frame)
        rows << row
      end
      {first, second, rows}
    end
  end
end
