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

    # collar: none, the INSERT compiler uses it in automatic_index_differential_spec.cr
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
        rule = nil
        if targets
          names = targets.map do |term|
            expression = term.expression
            collation = nil
            if expression.is_a?(SQL::Collate)
              collation = expression.collation.value
              expression = expression.operand
            end
            unless expression.is_a?(SQL::ColumnReference)
              raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
            end
            check_target_name(info, expression)
            {expression.column.value, collation}
          end
          rule = find_conflict_target(table, names, upsert.target_where)
          rowid_target = rule.nil?
        end
        assignments = upsert.assignments.try { |list| AssignmentList.compile(info, list, generated) }
        UpsertClause.new(targets.nil?, rowid_target, rule, assignments, upsert.where, target_name)
      end
      new(clauses)
    end

    # SQLite resolves each name of a target before it looks for a key. A name
    # in double quotes that names no column is a text there.
    # collar: none, UpsertPlan.compile uses it in automatic_index_differential_spec.cr
    private def self.check_target_name(table_info : TableInfo, reference : SQL::ColumnReference) : Nil
      name = reference.column.value
      return if reference.table || reference.column.text.starts_with?('"') || table_info.column_index(name)
      return if !table_info.without_rowid? && RowidName.rowid?(table_info, name)
      return if SQL::Name.same?(name, "true") || SQL::Name.same?(name, "false")
      raise SQLError.new("no such column: #{name}")
    end

    # sqlite3UpsertAnalyzeTarget: the rowid by a bare name, else the first
    # unique key whose terms match. Nil denotes the rowid or the primary tree
    # of a WITHOUT ROWID table. The target's WHERE counts for a partial index
    # and is left aside for every other key.
    # collar: none, UpsertPlan.compile uses it in automatic_index_differential_spec.cr
    private def self.find_conflict_target(table : WriteTable, names : Array({String, String?}), predicate : SQL::Expression?) : IndexRule?
      table_info = table.table_info
      return if names.size == 1 && names[0][1].nil? && names_rowid?(table_info, names[0][0])
      table.list_of_rules_in_check_order.each do |candidate|
        if candidate
          return candidate if UpsertPlan.matches?(candidate, table_info, names, predicate)
        elsif comparator = table.layout.comparator
          return if target_terms_match?(table_info, names, table.layout.list_of_primary_key_positions, comparator)
        end
      end
      raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
    end

    # collar: none, find_conflict_target uses it in automatic_index_differential_spec.cr
    private def self.names_rowid?(table_info : TableInfo, name : String) : Bool
      if position = table_info.rowid_alias
        return true if SQL::Name.same?(table_info.list_of_column_names[position], name)
      end
      !table_info.without_rowid? && RowidName.rowid?(table_info, name)
    end

    # collar: none, find_conflict_target uses it in automatic_index_differential_spec.cr
    def self.matches?(rule : IndexRule, info : TableInfo, names : Array({String, String?}), where : SQL::Expression?) : Bool
      return false unless rule.unique?
      layout = rule.layout
      return false unless layout.key_count == names.size
      index_where = rule.where
      return false if index_where && index_where.to_sql != where.try(&.to_sql)
      target_terms_match?(info, names, layout.list_of_key_positions, layout.comparator)
    end

    # sqlite3UpsertAnalyzeTarget checks both directions, including repeated
    # columns. SQLite reads the column that aliases the rowid as the rowid, so
    # a key that holds it matches no target.
    # collar: none, find_conflict_target and matches? use it in automatic_index_differential_spec.cr
    private def self.target_terms_match?(table_info : TableInfo, names : Array({String, String?}), positions : Array(Int32),
                                         comparator : KeyComparator) : Bool
      return false unless positions.size == names.size
      return false if (rowid_alias = table_info.rowid_alias) && positions.includes?(rowid_alias)
      covered = Set(UInt16).new
      positions.each_with_index do |position, offset|
        matched = false
        names.each_with_index do |(name, collation), target|
          next unless table_info.column_index(name) == position
          next if collation && comparator.list_of_key_columns[offset].collation != Collation.named?(collation)
          covered << target.to_u16
          matched = true
        end
        return false unless matched
      end
      covered.size == names.size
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

    # The expressions of SET and the WHERE after it, compiled once over the row
    # in the table and the refused one.
    def program(session : Session, table : WriteTable) : RowProgram
      @program ||= begin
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
end
