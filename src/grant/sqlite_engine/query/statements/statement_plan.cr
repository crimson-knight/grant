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

  # Builds a name scope for write expressions.
  class Compiler
    # Reserves the INSERT row's slot before any subquery allocates its own.
    # collar: none, conflict_target_differential_spec.cr exercises the table and alias scopes
    def conflict_target_context(table : TableInfo, target_name : String) : QueryContext
      entry = FromEntry.new(target_name, allocate_slot, table.list_of_source_columns, table)
      context = QueryContext.new(nil, entry.slot, nil)
      context.list_of_entries << entry
      context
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

    # Resolves the list and then the predicate before choosing each key.
    # Neither the refused row nor the UPDATE assignments are in scope here.
    # collar: none, conflict_target_differential_spec.cr covers the INSERT and trigger paths
    def self.compile(session : Session, table : WriteTable, upserts : Array(SQL::Upsert), target_name : String) : UpsertPlan?
      return if upserts.empty?
      table_info = table.table_info
      compiler = Compiler.new(session)
      context = compiler.conflict_target_context(table_info, target_name)
      # SQLite analyzes every clause before compiling any DO UPDATE.
      rules = upserts.map_with_index do |upsert, position|
        targets = upsert.target
        if targets.nil? && position < upserts.size - 1
          raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
        end
        next unless targets
        terms = targets.map do |term|
          value = compiler.resolve_expression(term.expression, context)
          TargetTerm.new(value, term.expression)
        end
        predicate = upsert.target_where
        compiler.resolve_expression(predicate, context) if predicate
        ordinal = upserts.size > 1 ? position.to_u32 + 1_u32 : nil
        find_conflict_target(table, terms, predicate, ordinal, target_name)
      end
      generated = table.list_of_columns.select(&.generated?).map(&.position).to_set
      clauses = upserts.map_with_index do |upsert, position|
        rule = rules[position]
        untargeted = upsert.target.nil?
        assignments = upsert.assignments.try { |list| AssignmentList.compile(table_info, list, generated) }
        UpsertClause.new(untargeted, !untargeted && rule.nil?, rule, assignments, upsert.where, target_name)
      end
      new(clauses)
    end

    # A column matches by its resolved position. An expression key also
    # needs the original operators and literal tokens, before compilation.
    private record TargetTerm, value : Expr, syntax : SQL::Expression

    # Nil denotes the rowid or the primary tree of a WITHOUT ROWID table.
    private def self.find_conflict_target(table : WriteTable, terms : Array(TargetTerm), predicate : SQL::Expression?,
                                          ordinal : UInt32?, target_name : String) : IndexRule?
      return if terms.size == 1 && terms.first.value.is_a?(RowidExpr)
      table.list_of_rules_in_check_order.each do |candidate|
        if candidate
          next unless eligible_key?(candidate, terms, predicate, target_name)
          layout = candidate.layout
          return candidate if target_terms_match?(terms, layout.list_of_key_positions, layout.comparator, target_name, candidate.list_of_key_expressions)
        elsif comparator = table.layout.comparator
          return if target_terms_match?(terms, table.layout.list_of_primary_key_positions, comparator, target_name, [] of SQL::Expression)
        end
      end
      prefix = ordinal ? "#{Compiler.ordinal(ordinal.to_i32)} " : ""
      raise SQLError.new("#{prefix}ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
    end

    private def self.eligible_key?(rule : IndexRule, terms : Array(TargetTerm), predicate : SQL::Expression?, target_name : String) : Bool
      return false unless rule.unique? && rule.layout.key_count == terms.size
      condition = rule.where
      return true unless condition
      !predicate.nil? && same_key_expression?(predicate, condition, target_name)
    end

    # The resolver has already checked every qualifier. A trigger's NEW
    # and OLD columns still belong to a different row from the indexed one.
    private def self.same_key_column?(target : SQL::ColumnReference, key : SQL::Expression, target_name : String) : Bool
      return false unless key.is_a?(SQL::ColumnReference)
      return false if (qualifier = target.table) && !qualifier.same?(target_name)
      target.column.same?(key.column.value)
    end

    private def self.same_key_expression?(target : SQL::Expression, key : SQL::Expression, target_name : String) : Bool
      case target
      when SQL::ColumnReference
        same_key_column?(target, key, target_name)
      when SQL::BinaryOperation
        key.is_a?(SQL::BinaryOperation) && target.operator == key.operator &&
          same_key_expression?(target.left, key.left, target_name) && same_key_expression?(target.right, key.right, target_name)
      when SQL::FunctionCall
        key.is_a?(SQL::FunctionCall) && same_key_function?(target, key, target_name)
      else
        same_key_operand?(target, key, target_name)
      end
    end

    private def self.same_key_operand?(target : SQL::Expression, key : SQL::Expression, target_name : String) : Bool
      case target
      when SQL::UnaryOperation
        return false unless key.is_a?(SQL::UnaryOperation) && target.operator == key.operator
        same_key_expression?(target.operand, key.operand, target_name)
      when SQL::Collate
        return false unless key.is_a?(SQL::Collate) && target.collation.same?(key.collation.value)
        same_key_expression?(target.operand, key.operand, target_name)
      when SQL::NullTest
        return false unless key.is_a?(SQL::NullTest) && target.form == key.form
        same_key_expression?(target.operand, key.operand, target_name)
      else
        target == key
      end
    end

    private def self.same_key_function?(target : SQL::FunctionCall, key : SQL::FunctionCall, target_name : String) : Bool
      return false unless target.name.same?(key.name.value)
      return false unless target.distinct == key.distinct && target.star == key.star && target.order_by == key.order_by &&
                          target.filter == key.filter && target.over == key.over && target.over_name == key.over_name
      target.arguments.size == key.arguments.size && target.arguments.each_with_index.all? do |argument, index|
        same_key_expression?(argument, key.arguments[index], target_name)
      end
    end

    private def self.matches_term?(term : TargetTerm, position : Int32, collation : Collation, key : SQL::Expression?, target_name : String) : Bool
      value = term.value
      syntax = term.syntax
      if value.is_a?(CollateExpr) && syntax.is_a?(SQL::Collate)
        return false if value.unknown_collation || value.collation_sequence != collation
        value = value.operand
        syntax = syntax.operand
      end
      return same_key_expression?(syntax, key, target_name) if key
      value.is_a?(ColumnExpr) && value.column == position
    end

    # An explicit COLLATE matches exactly one layer. Every position and
    # each target needs a match, including repeated columns.
    private def self.target_terms_match?(terms : Array(TargetTerm), positions : Array(Int32), comparator : KeyComparator,
                                         target_name : String, expressions : Array(SQL::Expression)) : Bool
      return false unless positions.size == terms.size
      covered = Set(UInt16).new
      expression_index = 0_u32
      positions.each_with_index do |position, offset|
        key = position == IndexLayout::EXPRESSION ? expressions[expression_index] : nil
        expression_index += 1_u32 if key
        matched = false
        terms.each_with_index do |term, target|
          next unless matches_term?(term, position, comparator.list_of_key_columns[offset].collation, key, target_name)
          covered << target.to_u16
          matched = true
        end
        return false unless matched
      end
      covered.size == terms.size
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
