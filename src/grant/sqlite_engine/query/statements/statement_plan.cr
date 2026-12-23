module Grant::SQLiteEngine::Query
  # A compiled statement other than SELECT. `run` executes it once with the
  # bound parameters and returns the rows it reports (RETURNING, or a
  # PRAGMA's result); `PreparedQuery` hands them out a row at a time.
  abstract class StatementPlan
    # A plan that reports no rows has no column names; plans share this
    # empty list, which nothing adds to.
    NO_COLUMN_NAMES = [] of String

    getter list_of_column_names : Array(String) = NO_COLUMN_NAMES

    # What a run that reports no rows returns, shared by every plan:
    # PlanProducer only reads it.
    NO_ROWS = [] of Array(Value)

    abstract def run(list_of_parameters : Array(Value)) : Array(Array(Value))

    # Whether a run of the statement writes.
    # collar: none, only PreparedQuery calls it; attached_schema_change_differential_spec.cr covers it through SQL
    def writes_files? : Bool
      false
    end

    # Whether the plan has chosen the one file it changes, which it keeps until
    # the schema of that file changes.
    # collar: none, only PreparedQuery calls it; used_files_recompile_differential_spec.cr covers it through SQL
    def found_its_file? : Bool
      false
    end

    # Whether C's program starts a read of main for the plan, beside the files
    # noted as it was compiled.
    # collar: none, only PreparedQuery calls it; open_read_locks_differential_spec.cr covers it through SQL
    def keeps_main? : Bool
      false
    end

    # Whether the plan, no write, uses only the files noted as it was compiled.
    # Any other plan counts as a read of main.
    # collar: none, only PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    def reads_only_noted_files? : Bool
      false
    end

    # A table as C's errors name it (printf's %S): the alias, or the name and
    # its schema as they are written. In a trigger, where the schema is added to
    # the statement and nobody wrote it, the name alone.
    # collar: none, only the plans of INSERT call it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def written_name_of(table : SQL::QualifiedTable, session : Session) : String
      return table.name.value if session.trigger_compilation
      if alias_name = table.alias_name
        return alias_name.value
      end
      [table.schema.try(&.value), table.name.value].compact.join('.')
    end

    # The databases a run changes, on which C starts a write before the
    # first row (sqlite3BeginWriteOperation), rows to change or not.
    # collar: none, only Session#run_write's callers and PreparedQuery call it; write_locks_differential_spec.cr covers it through SQL
    def list_of_files_written : Array(Database)
      PreparedQuery::NO_FILES
    end

    # The files of a write of *database*. Another setting of PRAGMA
    # foreign_keys or recursive_triggers, which decide what the statement
    # fires, compiles it again.
    @list_of_files_with_programs : Array(Database)? = nil

    # *database* and the files that the statement's triggers and actions
    # change, which the block walks. Only a TEMP trigger leaves the database
    # of its table, so without one they are walked only for the views that
    # they read.
    # collar: none, only the plans of INSERT, UPDATE, DELETE and DROP call it; write_locks_differential_spec.cr covers it through SQL
    protected def files_written_with(session : Session, database : Database, & : JournalCoding ->) : Array(Database)
      temp_triggers = session.has_temp_triggers?
      return session.only_file(database) unless temp_triggers || session.actions_can_read_a_view?
      @list_of_files_with_programs ||= begin
        coding = JournalCoding.new(session)
        if temp_triggers
          yield coding
          session.in_schema_order(coding.list_of_files_written)
        else
          session.noting_files_of_views { yield coding }
          session.only_file(database)
        end
      end
    end

    # Writes the statement's rows inside *run*, as one step of a trigger
    # body: no statement journal, savepoint or RETURNING of its own.
    def write_rows(run : WriteRun, list_of_parameters : Array(Value)) : Nil
      raise Error.new("#{self.class.name} cannot run in a trigger")
    end

    # The schema generation the plan was compiled against; a plan older
    # than the session's schema is compiled again before it runs.
    property schema_generation = 0

    # What the plan learned about its statement journal and row order for
    # one setting of the pragmas foreign_keys, defer_foreign_keys and
    # recursive_triggers, the inputs to those choices that change without
    # the schema (whose change compiles the plan again): worked out on the
    # first run, not on every run.
    @journal_choices : Tuple(Bool, Bool, Bool)? = nil
    @journal_settings = {false, false, false}

    # The PRAGMA foreign_keys and defer_foreign_keys settings the plan's
    # foreign key preparation last passed for. C expires a statement when
    # either changes and prepares it again before it runs, so `run`
    # repeats the preparation for new settings.
    @foreign_key_settings : Tuple(Bool, Bool)? = nil

    # Runs the plan's foreign key preparation (`ForeignKeyPreparation`)
    # unless it passed already for the session's settings; raises C's
    # "foreign key mismatch" or "no such table" error.
    def prepare_foreign_keys(session : Session) : Nil
      settings = {session.foreign_keys?, session.defer_foreign_keys?}
      return if settings == @foreign_key_settings
      ForeignKeyPreparation.check(session) { |preparation| prepare_foreign_keys_with(preparation) }
      @foreign_key_settings = settings
    end

    # The plan's foreign key work, as C codes it; a plan that writes no
    # table records none.
    def prepare_foreign_keys_with(preparation : ForeignKeyPreparation) : Nil
    end

    # Whether the plan's rows go in rowid order, by the same settings. A
    # trigger's step asks for this alone: the journal is the choice of the
    # statement that fired it.
    @row_order : Bool? = nil
    @row_order_settings = {false, false, false}

    # collar: none, the plans' #run and #write_rows call it. .delete_in_rowid_order? in statement_journal_spec.cr covers the rule.
    protected def row_order(session : Session, & : -> Bool) : Bool
      settings = {session.foreign_keys?, session.defer_foreign_keys?, session.recursive_triggers?}
      order = @row_order
      return order unless order.nil? || @row_order_settings != settings
      @row_order_settings = settings
      @row_order = yield
    end

    # collar: none, the plans' #run call it. InsertPlan#run in statement_journal_spec.cr changes a pragma between two runs.
    protected def journal_choices(session : Session, & : -> Tuple(Bool, Bool, Bool)) : Tuple(Bool, Bool, Bool)
      choices = @journal_choices
      settings = {session.foreign_keys?, session.defer_foreign_keys?, session.recursive_triggers?}
      return choices if choices && @journal_settings == settings
      @journal_settings = settings
      @journal_choices = yield
    end
  end

  # Names a write statement may use for the rowid of a table that has no
  # column with that name.
  module RowidName
    def self.rowid?(table : TableInfo, name : String) : Bool
      ExpressionCompiler::ROWID_NAMES.includes?(name.downcase) && table.column_index(name).nil?
    end
  end

  # One UPDATE-style SET list compiled against a table: the positions
  # assigned (-1 for the rowid) and the value expressions in the same
  # order. A later assignment to a column replaces an earlier one.
  struct AssignmentList
    getter list_of_positions : Array(Int32)
    getter list_of_expressions : Array(SQL::Expression)

    def initialize(@list_of_positions : Array(Int32), @list_of_expressions : Array(SQL::Expression))
    end

    def self.compile(table : TableInfo, assignments : Array(SQL::Assignment), generated : Set(Int32)) : AssignmentList
      positions = [] of Int32
      expressions = [] of SQL::Expression
      assignments.each do |assignment|
        values = if assignment.columns.size > 1 || assignment.parenthesized
                   value = assignment.value
                   if value.is_a?(SQL::RowValue)
                     if value.elements.size != assignment.columns.size
                       raise SQLError.new("#{assignment.columns.size} columns assigned #{value.elements.size} values")
                     end
                     value.elements
                   elsif assignment.columns.size == 1
                     [value]
                   else
                     raise UnsupportedSQL.new("row-value subquery in a SET clause")
                   end
                 else
                   [assignment.value]
                 end
        assignment.columns.each_with_index do |column, offset|
          position = table.column_index(column.value)
          if position.nil?
            raise SQLError.new("no such column: #{column.value}") if !RowidName.rowid?(table, column.value) || table.without_rowid?
            position = table.rowid_alias || -1
          end
          if generated.includes?(position)
            raise SQLError.new(%(cannot UPDATE generated column "#{table.list_of_column_names[position]}"))
          end
          if existing = positions.index(position)
            positions.delete_at(existing)
            expressions.delete_at(existing)
          end
          positions << position
          expressions << values[offset]
        end
      end
      new(positions, expressions)
    end
  end

  # The ON CONFLICT clauses of an INSERT, matched to the table's
  # constraints (sqlite3UpsertAnalyzeTarget).
  class UpsertPlan
    getter list_of_clauses : Array(UpsertClause)

    def initialize(@list_of_clauses : Array(UpsertClause))
    end

    # sqlite3UpsertOfIndex for the rowid.
    # Starts a run of the INSERT: each clause's expressions are evaluated in
    # a frame of the run's own (an uncorrelated subquery once per run).
    def start_run : Nil
      @list_of_clauses.each(&.start_run)
    end

    def clause_for_rowid : UpsertClause?
      @list_of_clauses.find(&.targets_rowid?) || @list_of_clauses.find(&.untargeted?)
    end

    # The order sqlite3GenerateConstraintChecks checks *table*'s unique
    # keys in with this upsert (its IndexListTerm iterator): each key a
    # clause targets, in clause order, once, up to the first clause without
    # a target, then the rest in the table's order. nil stands for a WITHOUT
    # ROWID table's PRIMARY KEY, an index like any other there; a rowid
    # table's INTEGER PRIMARY KEY is checked before every index instead.
    def list_of_rules_in_check_order(table : WriteTable) : Array(IndexRule?)
      targeted = [] of IndexRule?
      @list_of_clauses.each do |clause|
        break if clause.untargeted?
        if clause.targets_rowid?
          next unless table.without_rowid?
          targeted << nil unless targeted.includes?(nil)
        elsif rule = clause.index_rule
          targeted << rule unless targeted.includes?(rule)
        end
      end
      targeted + table.list_of_rules_in_check_order.reject { |rule| targeted.includes?(rule) }
    end

    # sqlite3UpsertNextIsIPK: whether the rowid, waiting for an index a
    # clause targets, is checked after the index of *clause*: no clause
    # follows it, or the next one that is no repeat has no target or takes
    # the rowid.
    def rowid_follows?(clause : UpsertClause) : Bool
      position = @list_of_clauses.index(&.same?(clause)) || return true
      seen = @list_of_clauses[0..position].compact_map(&.index_rule)
      @list_of_clauses[position + 1..].each do |following|
        rule = following.index_rule
        return true unless rule
        return false unless seen.any?(&.same?(rule))
      end
      true
    end

    # sqlite3UpsertOfIndex for an index.
    def clause_for(rule : IndexRule) : UpsertClause?
      @list_of_clauses.find(&.index_rule.same?(rule)) || @list_of_clauses.find(&.untargeted?)
    end

    def self.compile(table : WriteTable, upserts : Array(SQL::Upsert), target_name : String) : UpsertPlan?
      return if upserts.empty?
      info = table.table_info
      generated = table.list_of_columns.select(&.generated?).map(&.position).to_set
      clauses = upserts.map_with_index do |upsert, position|
        targets = upsert.target
        if targets.nil? && position < upserts.size - 1
          raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
        end
        rowid_target = false
        rule = nil.as(IndexRule?)
        if targets
          names = targets.map do |term|
            expression = term.expression
            collation = nil.as(String?)
            while expression.is_a?(SQL::Collate)
              collation ||= expression.collation.value
              expression = expression.operand
            end
            unless expression.is_a?(SQL::ColumnReference)
              raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
            end
            {expression.column.value, collation}
          end
          if names.size == 1 && (alias_index = info.rowid_alias) && upsert.target_where.nil? &&
             info.list_of_column_names[alias_index].compare(names[0][0], case_insensitive: true) == 0
            rowid_target = true
          elsif table.without_rowid? && upsert.target_where.nil? && names.all? { |name| name[1].nil? } &&
                names.map(&.[0].downcase).sort! == table.definition.list_of_primary_key_columns.map(&.downcase).sort!
            # A WITHOUT ROWID table's PRIMARY KEY is its own key, checked as
            # the rowid is.
            rowid_target = true
          else
            rule = table.list_of_indexes.find { |candidate| UpsertPlan.matches?(candidate, info, names, upsert.target_where) }
            raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint") unless rule
          end
        end
        assignments = upsert.assignments.try { |list| AssignmentList.compile(info, list, generated) }
        UpsertClause.new(targets.nil?, rowid_target, rule, assignments, upsert.where, target_name)
      end
      new(clauses)
    end

    def self.matches?(rule : IndexRule, info : TableInfo, names : Array({String, String?}), where : SQL::Expression?) : Bool
      return false unless rule.unique?
      layout = rule.layout
      return false unless layout.key_count == names.size
      return false unless (rule.where.nil? && where.nil?) || (where && rule.where.try(&.to_sql) == where.to_sql)
      names.all? do |name, collation|
        position = info.column_index(name)
        next false unless position
        offset = layout.list_of_key_positions.index(position)
        next false unless offset
        collation.nil? || layout.comparator.list_of_key_columns[offset].collation == Collation.named(collation)
      end
    end
  end

  # One ON CONFLICT clause: its target, and for DO UPDATE the assignments
  # and WHERE, compiled over the existing row and `excluded`.
  class UpsertClause
    getter? untargeted : Bool
    getter? targets_rowid : Bool
    getter index_rule : IndexRule?
    getter assignments : AssignmentList?
    getter where : SQL::Expression?

    @program : RowProgram? = nil
    # NEW and OLD when the INSERT is a trigger step: the program compiles
    # on first use, after the trigger statements did.
    property trigger_scope : TriggerScope? = nil

    def initialize(@untargeted : Bool, @targets_rowid : Bool, @index_rule : IndexRule?, @assignments : AssignmentList?,
                   @where : SQL::Expression?, @target_name : String)
    end

    def do_update? : Bool
      !@assignments.nil?
    end

    def list_of_positions : Array(Int32)
      @assignments.try(&.list_of_positions) || [] of Int32
    end

    # The frame of the current run of the INSERT, made on first use.
    @run_frame : Frame? = nil

    def start_run : Nil
      @run_frame = nil
    end

    def run_frame(program : RowProgram, list_of_parameters : Array(Value)) : Frame
      @run_frame ||= program.frame_for_run(list_of_parameters)
    end

    # collar: none, only WriteRun calls it; write_locks_differential_spec.cr covers it through SQL
    def program(session : Session, table : WriteTable) : RowProgram
      @program ||= compile(session, table)
    end

    # collar: none, only #program and InsertPlan call it; write_locks_differential_spec.cr covers it through SQL
    protected def compile(session : Session, table : WriteTable) : RowProgram
      assignments = @assignments || raise Error.new("DO NOTHING has no assignments")
      existing = PseudoTable.new(@target_name, table.table_info, outermost_only: true)
      # Its own name here, since the target can be named `excluded` too.
      excluded = PseudoTable.new("excluded row", table.table_info, outermost_only: true)
      excluded.excluded_row = true
      session.with_trigger_scope(@trigger_scope) do
        RowProgram.new(session, RowProgram.columns(assignments.list_of_expressions), [existing, excluded], @where, refuses_aggregates: true)
      end
    end
  end
end
