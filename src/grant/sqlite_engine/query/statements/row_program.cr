module Grant::SQLiteEngine::Query
  # A row a write statement hands to expressions under a table's name: the
  # row being inserted for CHECK, DEFAULT and RETURNING, the existing row
  # and `excluded` for an upsert. Compiled once, filled before each use.
  class PseudoTable
    getter name : String
    getter table : TableInfo
    property rowid : Int64? = nil
    property row : Array(Value) = [] of Value
    # The row an upsert refused, which only `excluded.x` names.
    property? excluded_row = false
    # Reached only from the FROM of the outermost query, so a subquery that
    # names the same table reads the table itself.
    property? outermost_only : Bool

    def initialize(@name : String, @table : TableInfo, @outermost_only : Bool = false)
    end
  end

  # Reads the one row its PseudoTable holds.
  class PseudoRowSource < RowSource
    @done = false

    def initialize(@slot : UInt32, @pseudo : PseudoTable)
    end

    def open(frame : Frame) : Nil
      @done = false
    end

    def advance(frame : Frame) : Bool
      return false if @done
      @done = true
      frame.list_of_rows[@slot] = @pseudo.row
      frame.list_of_rowids[@slot] = @pseudo.rowid
      true
    end
  end

  class Compiler
    # Tables a write statement substitutes by name (lower case).
    getter(pseudo_tables : Hash(String, PseudoTable)) { {} of String => PseudoTable }
    # The table whose top-level FROM entry a write statement reads rows
    # from (UPDATE, DELETE): its slot is captured while compiling.
    property capture_name : String? = nil
    getter captured_slot : UInt32? = nil
    # Whether an aggregate of the outermost query is misuse, as where C
    # resolves expressions without NC_AllowAgg.
    property? refuses_aggregates = false
    # The slot of the row an upsert refused.
    @excluded_slot : UInt32? = nil

    # collar: none, only the compiler's FROM calls it; excluded_row_spec.cr covers it through UpsertClause#program
    private def compile_table_reference(reference : SQL::TableReference, context : QueryContext) : {FromEntry, RowSource?}
      if reference.schema.nil? && (tables = @pseudo_tables) && (pseudo = tables[reference.name.value.downcase]?) &&
         (!pseudo.outermost_only? || @query_depth == 1)
        slot = allocate_slot
        table = pseudo.table
        @returning_slot = slot.to_u32 if @query_depth == 1 && table.same?(@returning_table)
        @excluded_slot = slot.to_u32 if pseudo.excluded_row?
        columns = (0...table.list_of_column_names.size).map do |index|
          affinity = table.list_of_affinities[index]
          affinity = ExpressionAffinity::Real if pseudo.excluded_row? && table.excluded_reads_as_real?(index)
          SourceColumn.new(table.list_of_column_names[index], affinity, table.list_of_collations[index])
        end
        match_name = pseudo.excluded_row? ? "excluded" : reference.alias_name.try(&.value) || pseudo.name
        entry = FromEntry.new(match_name, slot, columns, table)
        entry.not_indexed = true
        entry.excluded_row = pseudo.excluded_row?
        source : RowSource = PseudoRowSource.new(slot.to_u32, pseudo)
        return {entry, source}
      end
      result = previous_def
      note_written_table(result[0].table)
      if (name = @capture_name) && @captured_slot.nil? && context.parent.nil? &&
         reference.name.value.compare(name, case_insensitive: true) == 0
        @captured_slot = result[0].slot.to_u32
        # The write finds a WITHOUT ROWID row again by its primary key,
        # so the snapshot must hold those columns.
        if (table = result[0].table) && table.without_rowid?
          table.definition.list_of_primary_key_columns.each do |key_name|
            table.column_index(key_name).try { |position| result[0].column_use.mark(position) }
          end
        end
      end
      result
    end

    # The table a write statement changes, for `reads_written_table?`.
    property written_table : TableInfo? = nil
    # Whether the query opens `written_table`, in its FROM or in a query
    # inside it, a view or a WITH (readsTable).
    getter? reads_written_table = false

    private def note_written_table(table : TableInfo?) : Nil
      written = @written_table
      return unless table && written
      @reads_written_table = true if table.name.compare(written.name, case_insensitive: true) == 0 && table.database.same?(written.database)
    end

    # The table a RETURNING list belongs to, and the slot of its row: a
    # subquery whose own FROM names that table is computed again for each
    # row, as if it read the row (sqlite3ReturningSubqueryCorrelated);
    # any other uncorrelated subquery once per run.
    property returning_table : TableInfo? = nil
    @returning_slot : UInt32? = nil

    # collar: none, only the compiler calls it; exists_result_differential_spec.cr covers it through RETURNING
    private def compile_subquery(query : SQL::SelectStatement, context : QueryContext, use : QueryUse = QueryUse::Rows) : QueryPlan
      plan = super
      slot = @returning_slot
      table = @returning_table
      return plan unless slot && table && names_table_in_from?(query, table)
      plan.copy_with(outer_slots: plan.outer_slots.dup.add(slot.to_i32))
    end

    # Whether the FROM of *query*'s last SELECT (the top Select of a
    # compound) names *table* itself.
    private def names_table_in_from?(query : SQL::SelectStatement, table : TableInfo) : Bool
      core = query.cores.last
      return false unless core.is_a?(SQL::SelectClause)
      from = core.from
      return false unless from
      from.items.any? do |item|
        source = item.source
        next false unless source.is_a?(SQL::TableReference)
        found = @session.table(source.name.value, source.schema.try(&.value))
        !found.nil? && found.name.compare(table.name, case_insensitive: true) == 0 && found.database.same?(table.database)
      end
    end

    # The root page of the index the captured table is read through (nil:
    # the table b-tree, in rowid order).
    getter captured_index_root : UInt32? = nil

    private def choose_access(step : JoinStep, terms : Array(Expr), available : Set(Int32), context : QueryContext) : AccessChoice
      if step.reads_a_pseudo_table?
        return AccessChoice.new(step.base_source, 1.0, 1.0, NO_ORDER, NO_FIXED_COLUMNS)
      end
      choice = previous_def
      source = choice.source
      if source.is_a?(IndexLookupSource) && source.slot == @captured_slot
        @captured_index_root = source.root_page
      end
      choice
    end

    private def simple_count_table(core : SQL::SelectClause, steps : Array(JoinStep), order_by : Array(SQL::OrderingTerm)) : TableInfo?
      return if steps.any?(&.reads_a_pseudo_table?)
      previous_def
    end
  end

  # Expressions compiled as the result columns of a SELECT over pseudo
  # tables, evaluated against whatever rows those tables hold: CHECK
  # constraints, DEFAULT values, generated columns, RETURNING, an upsert's
  # SET and WHERE, a partial index's WHERE.
  class RowProgram
    getter list_of_column_names : Array(String)
    getter list_of_pseudo_tables : Array(PseudoTable)

    @compiled : CompiledSelect

    # *columns* are the result columns; *where*, when given, filters (an
    # evaluation the WHERE rejects returns nil). *deterministic_context*
    # names the place whose expressions must be deterministic ("a CHECK
    # constraint", "a generated column", "an index"), where C runs
    # functions as OP_PureFunc. *with_clause* is the WITH of the statement
    # the expressions belong to. *returning* marks a RETURNING list, whose
    # subqueries over the table written run again for each row.
    # *refuses_aggregates* marks a SET or RETURNING list, where an aggregate
    # belongs in a subquery. *plain_json* marks an expression whose value an
    # index can hold (`Compiler#plain_json?`).
    def initialize(@session : Session, columns : Array(SQL::ResultColumn), @list_of_pseudo_tables : Array(PseudoTable),
                   where : SQL::Expression? = nil, @deterministic_context : String? = nil,
                   with_clause : SQL::WithClause? = nil, returning : Bool = false,
                   refuses_aggregates : Bool = false, plain_json : Bool = false)
      items = @list_of_pseudo_tables.map_with_index do |pseudo, index|
        join = index == 0 ? nil : SQL::JoinOperator.new(true, [] of String)
        SQL::FromItem.new(join, SQL::TableReference.new(nil, SQL::Name.bare(pseudo.name), nil, nil, false), nil, nil)
      end
      from = items.empty? ? nil : SQL::From.new(items)
      core = SQL::SelectClause.new(SQL::DistinctMode::None, columns, from, where, [] of SQL::Expression, nil,
        [] of SQL::WindowDefinition)
      statement = SQL::SelectStatement.new(with_clause, [core] of SQL::SelectCore, [] of SQL::CompoundOperator,
        [] of SQL::OrderingTerm, nil)
      compiler = Compiler.new(@session)
      @list_of_pseudo_tables.each { |pseudo| compiler.pseudo_tables[pseudo.name.downcase] = pseudo }
      compiler.returning_table = @list_of_pseudo_tables.first?.try(&.table) if returning
      compiler.refuses_aggregates = refuses_aggregates || returning
      compiler.plain_json = plain_json
      compiler.looks_keys_up_live = true
      @compiled = compiler.compile(statement)
      @holds_rows_open = compiler.holds_rows_open?
      @list_of_column_names = @compiled.list_of_column_names
    end

    # Whether a subquery can wait half read from one evaluation in a frame to
    # the next, while the statement writes rows in between.
    @holds_rows_open : Bool

    # Expressions as result columns.
    def self.columns(list_of_expressions : Array(SQL::Expression)) : Array(SQL::ResultColumn)
      list_of_expressions.map { |expression| SQL::ExpressionColumn.new(expression, nil).as(SQL::ResultColumn) }
    end

    # The values of the result columns for the rows the pseudo tables hold
    # now, or nil when the WHERE rejects them.
    def evaluate(list_of_parameters : Array(Value)) : Array(Value)?
      evaluate_in(frame_for_run(list_of_parameters))
    end

    # A frame for one run of the statement the expressions belong to:
    # evaluated in it again and again, an uncorrelated subquery computes
    # its result once (OP_Once).
    def frame_for_run(list_of_parameters : Array(Value)) : Frame
      Frame.new(@compiled.slot_count, @compiled.aggregate_count, list_of_parameters, @session)
    end

    # Tells the program that its caller reads each evaluation's values before
    # it asks for the next (`Producer#lend_rows`).
    def lend_rows : Nil
      @compiled.producer.lend_rows
    end

    # Yields a frame for one run of the statement, as `frame_for_run` makes
    # it, and keeps it for the next run.
    def run_in_frame(list_of_parameters : Array(Value), & : Frame -> T) : T forall T
      Frame.reuse(@frame_keeper, @compiled.slot_count, @compiled.aggregate_count, list_of_parameters, @session) { |frame| yield frame }
    end

    @frame_keeper = FrameKeeper.new

    # `evaluate` in *frame*, from `frame_for_run` or `run_in_frame`.
    def evaluate_in(frame : Frame) : Array(Value)?
      return first_row(frame) unless @holds_rows_open
      frame.restore_rows
      values = first_row(frame)
      frame.save_positions
      values
    end

    # collar: none, only #evaluate and #evaluate_in call it; row_program_spec.cr covers it there
    private def first_row(frame : Frame) : Array(Value)?
      producer = @compiled.producer
      context = @deterministic_context
      unless context
        producer.open(frame)
        return producer.next_row(frame)
      end
      outer_context = @session.deterministic_context
      @session.deterministic_context = context
      begin
        producer.open(frame)
        producer.next_row(frame)
      ensure
        @session.deterministic_context = outer_context
      end
    end
  end
end

module Grant::SQLiteEngine::Query
  class IndexLookupSource
    # The frame slot and index b-tree of the rows it reads (for a write
    # statement's row order).
    getter slot : Int32
    getter root_page : UInt32
  end
end

module Grant::SQLiteEngine::Query
  # The rows a RETURNING clause hands out (codeReturningTrigger): each row
  # the statement writes, evaluated as it is written, in one frame for the
  # whole run so an uncorrelated subquery is computed once.
  class ReturningRows
    def initialize(@program : RowProgram, list_of_parameters : Array(Value), @list_of_rows : Array(Array(Value)))
      @frame = @program.frame_for_run(list_of_parameters)
    end

    # Adds the RETURNING row of the row *row* at *rowid*.
    def capture(rowid : Int64?, row : Array(Value)) : Nil
      pseudo = @program.list_of_pseudo_tables[0]
      pseudo.row = row
      pseudo.rowid = rowid
      if returned = @program.evaluate_in(@frame)
        @list_of_rows << returned
      end
    end
  end
end
