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

    # The walk that made the journal choices, until its `late_error` is taken:
    # why a program the plan fires late does not compile.
    @coding : JournalCoding? = nil
    @late_error : SQLError? = nil

    # Refuses the statement when a program that a foreign key action, a
    # REPLACE delete or an upsert's UPDATE would fire does not compile: C
    # compiles each while it prepares the statement. A trigger's step leaves
    # them to the statement that fires it, whose walk reaches them.
    # collar: none, only the write plans call it; late_programs_differential_spec.cr covers it through SQL
    protected def refuse_late_programs(session : Session, & : -> Tuple(Bool, Bool, Bool)) : Nil
      return if session.trigger_compilation
      yield
      if coding = @coding
        @coding = nil
        @late_error = coding.late_error
      end
      @late_error.try { |error| raise error }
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

  # A SET list names a column it cannot assign. sqlite3Update resolves each
  # value before it looks its column up, so a wrong name in
  # *list_of_values*, the values up to that column, is reported first. It
  # says nothing about where they would go, so none of them can be stored.
  class AssignmentError < SQLError
    getter list_of_values : Array(SQL::Expression)

    def initialize(message : String, @list_of_values : Array(SQL::Expression))
      super(message)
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

    # collar: none, only the write plans call it; late_programs_differential_spec.cr covers it through SQL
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
            if !RowidName.rowid?(table, column.value) || table.without_rowid?
              raise AssignmentError.new("no such column: #{column.value}", expressions + [values[offset]])
            end
            position = table.rowid_alias || -1
          end
          if generated.includes?(position)
            raise AssignmentError.new(%(cannot UPDATE generated column "#{table.list_of_column_names[position]}"), expressions + [values[offset]])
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

    # collar: none, only InsertPlan and the journal walk call it; late_programs_differential_spec.cr covers it through SQL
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
          terms = targets.map { |term| ConflictTerm.of(term.expression, table, target_name) }
          if terms.size == 1 && terms[0].names_rowid?(info)
            rowid_target = true
          elsif table.without_rowid? && terms.all?(&.names_key_column?(table)) &&
                terms.compact_map(&.column_name.try(&.downcase)).sort! == table.definition.list_of_primary_key_columns.map(&.downcase).sort!
            # A WITHOUT ROWID table's PRIMARY KEY is its own key, checked as
            # the rowid is.
            rowid_target = true
          else
            rule = table.list_of_indexes.find { |candidate| UpsertPlan.matches?(candidate, info, terms, upsert.target_where) }
            raise SQLError.new("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint") unless rule
          end
        end
        list_of_names = upsert.assignments.try(&.flat_map(&.columns).map(&.value)) || [] of String
        update = upsert.assignments.try do |list|
          AssignmentList.compile(info, list, generated)
        rescue error : AssignmentError
          # C looks at the SET list only of a clause it codes.
          error
        end
        UpsertClause.new(targets.nil?, rowid_target, rule, update, upsert.where, target_name, list_of_names)
      end
      new(clauses)
    end

    # Refuses a name or function that the target of an ON CONFLICT clause or
    # its WHERE gets wrong, before the target is looked for.
    # collar: none, only InsertPlan calls it; late_programs_differential_spec.cr covers it through SQL
    protected def self.check_targets(session : Session, table : WriteTable, upserts : Array(SQL::Upsert), target_name : String) : Nil
      upserts.each do |upsert|
        targets = upsert.target || next
        where = upsert.target_where
        list_of_expressions = targets.map(&.expression)
        next if where.nil? && list_of_expressions.all? { |expression| column_of?(table, expression) }
        begin
          RowProgram.new(session, RowProgram.columns(list_of_expressions), [PseudoTable.new(target_name, table.table_info)], where, refuses_aggregates: true)
        rescue UnsupportedSQL
          # What only Grant cannot run names no wrong column.
        end
      end
    end

    # collar: none, only .check_targets calls it; late_programs_differential_spec.cr covers it through SQL
    private def self.column_of?(table : WriteTable, expression : SQL::Expression) : Bool
      expression.is_a?(SQL::ColumnReference) && expression.table.nil? && !table.table_info.column_index(expression.column.value).nil?
    end

    # sqlite3UpsertAnalyzeTarget: whether the target *terms* name each key of
    # the unique index *rule*, in any order. A WHERE counts only for a partial
    # index; a full one covers its rows too.
    # collar: none, only #compile calls it; late_programs_differential_spec.cr covers it through SQL
    protected def self.matches?(rule : IndexRule, info : TableInfo, terms : Array(ConflictTerm), where : SQL::Expression?) : Bool
      return false unless rule.unique?
      layout = rule.layout
      return false unless layout.key_count == terms.size
      return false unless rule.where.nil? || (where && rule.where.try(&.to_sql) == where.to_sql)
      list_of_expressions = rule.list_of_key_expressions.each
      layout.list_of_key_positions.each_with_index.all? do |position, offset|
        expression = position == IndexLayout::EXPRESSION ? list_of_expressions.next.as?(SQL::Expression) : nil
        collation = layout.comparator.list_of_key_columns[offset].collation
        terms.any?(&.names_key?(info, position, expression, collation))
      end
    end
  end

  # One term of an ON CONFLICT target: a column or an expression of the
  # table, and the collation written after it.
  record ConflictTerm, column_name : String?, tokens : Array(String), collation : String? do
    # collar: none, only UpsertPlan.compile calls it; late_programs_differential_spec.cr covers it through SQL
    protected def self.of(expression : SQL::Expression, table : WriteTable, target_name : String) : ConflictTerm
      collation = nil.as(String?)
      while expression.is_a?(SQL::Collate)
        collation ||= expression.collation.value
        expression = expression.operand
      end
      name = nil.as(String?)
      if expression.is_a?(SQL::ColumnReference)
        qualifier = expression.table
        name = expression.column.value if qualifier.nil? || qualifier.same?(target_name)
      end
      new(name, tokens_of(expression, target_name), collation)
    end

    # The tokens of *expression*, names without quotes, case and the table's
    # name before them, so that two spellings of one expression are equal.
    # collar: none, only this record calls it; late_programs_differential_spec.cr covers it through SQL
    protected def self.tokens_of(expression : SQL::Expression, table_name : String) : Array(String)
      tokens = SchemaAlteration.tokens(expression.to_sql)
      while tokens.size > 2 && wrapped?(tokens)
        tokens = tokens[1...-1]
      end
      list = [] of String
      tokens.each_with_index do |token, index|
        next if token.kind.dot? && tokens[index - 1].same_name?(table_name)
        next if token.same_name?(table_name) && tokens[index + 1]?.try(&.kind.dot?)
        # A text literal keeps its quotes and its case.
        list << (token.kind.string? && token.text.starts_with?('\'') ? token.text : SQL::Parser.dequote(token.text).downcase)
      end
      list
    end

    # Whether one pair of parentheses holds all of *tokens*.
    # collar: none, only .tokens_of calls it; late_programs_differential_spec.cr covers it through SQL
    private def self.wrapped?(tokens : Array(SchemaAlteration::SourceToken)) : Bool
      return false unless tokens.first.kind.left_paren? && tokens.last.kind.right_paren?
      depth = 0
      tokens.each_with_index do |token, index|
        depth += 1 if token.kind.left_paren?
        depth -= 1 if token.kind.right_paren?
        return index == tokens.size - 1 if depth == 0
      end
      false
    end

    # Whether it is the rowid, by any of its names, without a collation.
    # collar: none, only UpsertPlan.compile calls it; late_programs_differential_spec.cr covers it through SQL
    protected def names_rowid?(info : TableInfo) : Bool
      return false unless @collation.nil? && (name = @column_name) && !info.without_rowid?
      RowidName.rowid?(info, name) || (!info.rowid_alias.nil? && info.column_index(name) == info.rowid_alias)
    end

    # Whether it is a column with the collation a PRIMARY KEY gives it.
    # collar: none, only UpsertPlan.compile calls it; late_programs_differential_spec.cr covers it through SQL
    protected def names_key_column?(table : WriteTable) : Bool
      return false unless (name = @column_name) && (position = table.table_info.column_index(name))
      written = @collation
      return true if written.nil?
      offset = table.definition.list_of_primary_key_columns.index { |key| key.compare(name, case_insensitive: true) == 0 }
      return false unless offset
      own = table.definition.list_of_primary_key_collations[offset]?
      Collation.named(written) == (own ? Collation.named(own) : table.table_info.list_of_collations[position])
    end

    # Whether it is the index key at the table's *position*, or the key
    # *expression*, sorted by *collation*.
    # collar: none, only UpsertPlan.matches? calls it; late_programs_differential_spec.cr covers it through SQL
    protected def names_key?(info : TableInfo, position : Int32, expression : SQL::Expression?, collation : Collation) : Bool
      if written = @collation
        return false unless Collation.named(written) == collation
      end
      if expression
        while expression.is_a?(SQL::Collate)
          expression = expression.operand
        end
        return @tokens == ConflictTerm.tokens_of(expression, info.name)
      end
      name = @column_name
      !name.nil? && info.column_index(name) == position
    end
  end

  # One ON CONFLICT clause: its target, and for DO UPDATE the assignments
  # and WHERE, compiled over the existing row and `excluded`.
  class UpsertClause
    getter? untargeted : Bool
    getter? targets_rowid : Bool
    getter index_rule : IndexRule?
    getter where : SQL::Expression?
    # The SET list's names as written, which UPDATE OF triggers match.
    getter list_of_changed_names : Array(String)

    @program : RowProgram? = nil
    # NEW and OLD when the INSERT is a trigger step, for a program that
    # `prepare` leaves to its first use.
    property trigger_scope : TriggerScope? = nil
    # The WITH of the INSERT, whose tables the SET list and WHERE can read.
    property with_clause : SQL::WithClause? = nil

    # *update* is the DO UPDATE's SET list, or why it cannot run; nil for
    # DO NOTHING.
    # collar: none, only UpsertPlan.compile calls it; late_programs_differential_spec.cr covers it through SQL
    def initialize(@untargeted : Bool, @targets_rowid : Bool, @index_rule : IndexRule?, @update : AssignmentList | AssignmentError | Nil,
                   @where : SQL::Expression?, @target_name : String, @list_of_changed_names : Array(String))
    end

    # collar: none, only the write plans call it; late_programs_differential_spec.cr covers it through SQL
    def do_update? : Bool
      !@update.nil?
    end

    # The SET list, or nil for DO NOTHING and for one that cannot run.
    # collar: none, only the write plans call it; late_programs_differential_spec.cr covers it through SQL
    def assignments? : AssignmentList?
      @update.as?(AssignmentList)
    end

    # The SET list; raises C's error for one that cannot run.
    # collar: none, only the write plans call it; late_programs_differential_spec.cr covers it through SQL
    def assignments : AssignmentList
      case update = @update
      in AssignmentList  then update
      in AssignmentError then raise update
      in Nil             then raise Error.new("DO NOTHING has no assignments")
      end
    end

    # The positions the SET list assigns; none for one that cannot run.
    # collar: none, only the write plans call it; late_programs_differential_spec.cr covers it through SQL
    def list_of_positions : Array(Int32)
      assignments?.try(&.list_of_positions) || [] of Int32
    end

    # The frame of the current run of the INSERT, made on first use.
    @run_frame : Frame? = nil

    def start_run : Nil
      @run_frame = nil
    end

    def run_frame(program : RowProgram, list_of_parameters : Array(Value)) : Frame
      @run_frame ||= program.frame_for_run(list_of_parameters)
    end

    # Compiles the DO UPDATE's SET list and WHERE (sqlite3UpsertDoUpdate
    # codes them with the constraint check), raising C's error for them.
    # What only Grant cannot run is left to the first conflict, but not the
    # errors C finds beside it.
    # collar: none, only InsertPlan calls it; late_programs_differential_spec.cr covers it through SQL
    def prepare(session : Session, table : WriteTable) : Nil
      case update = @update
      when AssignmentError
        begin
          compile(session, table, update.list_of_values, nil)
        rescue UnsupportedSQL
          compile_apart(session, table, update.list_of_values, nil)
        end
        raise update
      when AssignmentList
        begin
          program(session, table)
        rescue UnsupportedSQL
          compile_apart(session, table, update.list_of_expressions, @where)
        end
      end
    end

    # Compiles each expression by itself, for the errors of those beside one
    # that Grant cannot run.
    # collar: none, only #prepare calls it; late_programs_differential_spec.cr covers it through SQL
    private def compile_apart(session : Session, table : WriteTable, list_of_expressions : Array(SQL::Expression), where : SQL::Expression?) : Nil
      (list_of_expressions + [where].compact).each do |expression|
        compile(session, table, [expression], nil)
      rescue UnsupportedSQL
      end
    end

    # collar: none, only the upsert of a write calls it; upsert_excluded_differential_spec.cr covers it through SQL
    def program(session : Session, table : WriteTable) : RowProgram
      @program ||= compile(session, table, assignments.list_of_expressions, @where)
    end

    # collar: none, only #prepare and #program call it; late_programs_differential_spec.cr covers it through SQL
    private def compile(session : Session, table : WriteTable, list_of_expressions : Array(SQL::Expression), where : SQL::Expression?) : RowProgram
      existing = PseudoTable.new(@target_name, table.table_info, outermost_only: true)
      # Its own name here, since the target can be named `excluded` too.
      excluded = PseudoTable.new("excluded row", table.table_info, outermost_only: true)
      excluded.excluded_row = true
      session.with_trigger_scope(@trigger_scope) do
        RowProgram.new(session, RowProgram.columns(list_of_expressions), [existing, excluded], where, with_clause: @with_clause, refuses_aggregates: true)
      end
    end
  end
end
