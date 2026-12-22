module Grant::SQLiteEngine::Query
  class WriteTable
    # The generated columns in the order their values are computed
    # (sqlite3ComputeGeneratedColumns): pass after pass over the declared
    # order, each pass computing the columns whose expressions read no
    # generated column still waiting.
    def list_of_generated_in_order(session : Session) : Array(ColumnRule)
      if ordered = @list_of_generated_in_order
        return ordered
      end
      waiting = @list_of_columns.select(&.generated?)
      compiler = Compiler.new(session)
      reads = {} of Int32 => Set(Int32)
      waiting.each do |column|
        expression = column.generated_expression || next
        reads[column.position] = compiler.columns_read_by(@table_info, expression)
      end
      ordered = [] of ColumnRule
      until waiting.empty?
        blocked = waiting.map(&.position).to_set
        ready = [] of ColumnRule
        # A column computed earlier in a pass frees the ones after it in
        # the same pass.
        waiting.each do |column|
          next if reads[column.position].any? { |position| blocked.includes?(position) }
          blocked.delete(column.position)
          ready << column
        end
        if ready.empty?
          raise SQLError.new(%(generated column loop on "#{waiting.last.column_name}"))
        end
        ordered.concat(ready)
        waiting -= ready
      end
      @list_of_generated_in_order = ordered
    end

    @list_of_generated_in_order : Array(ColumnRule)? = nil

    # The positions an UPDATE changes as C's foreign key code sees them:
    # the SET list's (-1: the rowid), and every generated column that
    # reads one of them, or reads a generated column added before it
    # (sqlite3Update marks those changed before sqlite3FkRequired).
    def list_of_changed_with_generated(session : Session, list_of_changed : Array(Int32)) : Array(Int32)
      return list_of_changed unless has_generated_columns?
      cache = @changed_with_generated ||= {} of Array(Int32) => Array(Int32)
      if cached = cache[list_of_changed]?
        return cached
      end
      changed = list_of_changed.dup
      compiler = Compiler.new(session)
      alias_index = rowid_alias
      # sqlite3ExprReferencesUpdatedColumn with chngRowid: assigning the
      # rowid or its INTEGER PRIMARY KEY alias changes a read of either.
      rowid_changed = changed.includes?(-1) || (!alias_index.nil? && changed.includes?(alias_index))
      list_of_generated_in_order(session).each do |column|
        next if changed.includes?(column.position)
        expression = column.generated_expression || next
        read = compiler.columns_read_by(@table_info, expression)
        if read.any? { |position| changed.includes?(position) } || (rowid_changed && reads_rowid?(compiler, expression))
          changed << column.position
        end
      end
      cache[list_of_changed.dup] = changed
    end

    # Whether *expression* reads the rowid, by a rowid name or through the
    # INTEGER PRIMARY KEY alias (a read `columns_read_by` reports as no
    # column, since it compiles to the rowid).
    private def reads_rowid?(compiler : Compiler, expression : SQL::Expression) : Bool
      if expression.is_a?(SQL::ColumnReference)
        name = expression.column.value
        position = @table_info.column_index(name)
        return true if position ? position == rowid_alias : RowidName.rowid?(@table_info, name)
      end
      compiler.children_of(expression).any? { |child| reads_rowid?(compiler, child) }
    end

    @changed_with_generated : Hash(Array(Int32), Array(Int32))? = nil

    # sqlite3ExprReferencesUpdatedColumn: whether *expression* reads a column
    # or the rowid an UPDATE of *changes* changes.
    def reads_a_changed_column?(session : Session, expression : SQL::Expression, changes : UpdateChanges) : Bool
      compiler = Compiler.new(session)
      read = compiler.columns_read_by(@table_info, expression)
      changes.list_of_changed.any? { |position| read.includes?(position) } ||
        (changes.changes_rowid? && reads_rowid?(compiler, expression))
    end

    def has_virtual_columns? : Bool
      @table_info.has_virtual_columns?
    end
  end

  class WriteRun
    # The values of the generated columns of a new or changed row, STORED
    # and VIRTUAL (a VIRTUAL value stays out of the record; the row's index
    # entries and CHECK constraints read it). The ordinary columns take
    # their affinity first, as sqlite3ComputeGeneratedColumns applies
    # sqlite3TableAffinity before any expression reads them.
    def compute_generated(table : WriteTable, row : Array(Value), rowid : Int64?) : Nil
      return unless table.has_generated_columns?
      definition = table.definition
      list_of_definitions = definition.list_of_columns
      strict = definition.strict?
      table.list_of_columns.each do |column|
        next if column.generated?
        column_definition = list_of_definitions[column.position]
        value = row[column.position]
        row[column.position] = if strict
                                 StoredValue.for_strict_column(column_definition.declared_type, "#{definition.table_name}.#{column_definition.column_name}", value)
                               else
                                 StoredValue.for_affinity(column_definition.affinity, value)
                               end
      end
      if (alias_index = table.rowid_alias) && rowid
        row[alias_index] = rowid
      end
      table.list_of_generated_in_order(@session).each do |column|
        row[column.position] = generated_value(table, column, row, rowid)
      end
    end

    # Fills the VIRTUAL generated columns of *row*, a row read from its
    # record (which leaves them out).
    def fill_virtual_columns(table : WriteTable, row : Array(Value), rowid : Int64?) : Nil
      return unless table.has_virtual_columns?
      table.list_of_generated_in_order(@session).each do |column|
        next if column.generated_stored?
        row[column.position] = generated_value(table, column, row, rowid)
      end
    end

    private def generated_value(table : WriteTable, column : ColumnRule, row : Array(Value), rowid : Int64?) : Value
      expression = column.generated_expression || return row[column.position]
      program = table.generated_programs[column.position] ||= RowProgram.new(@session, RowProgram.columns([expression] of SQL::Expression),
        [PseudoTable.new(table.name, table.table_info)], deterministic_context: "a generated column")
      pseudo = program.list_of_pseudo_tables[0]
      pseudo.row = row
      pseudo.rowid = rowid
      value = program.evaluate(@list_of_parameters).try(&.[0]?)
      VirtualColumnExpr.converted(value, table.definition.list_of_columns[column.position], table.name, table.definition.strict?)
    end
  end
end

module Grant::SQLiteEngine::Query
  # What C reports for the CHECKs and the generated columns of a table as its
  # CREATE TABLE is read (sqlite3EndTable): an expression that names no
  # column, holds a subquery or, in a generated column, calls a function
  # whose value changes; a table of generated columns only; and VIRTUAL
  # columns that read each other in a loop.
  class CheckTableDefinition
    ROWID_NAMES = %w[rowid oid _rowid_]

    # *after_alter*: the table is read again after ALTER TABLE changed its
    # text (renameTestSchema). C then takes no name in double quotes for a
    # string, and no function for an unknown one.
    def initialize(@session : Session, @table : TableInfo, @after_alter : Bool = false)
      @list_of_expressions = @table.list_of_generated_expressions
    end

    # For the table *sql* (a CREATE TABLE) is about to create in *database*.
    # collar: none, a constructor; table_check_differential_spec.cr covers it through CREATE TABLE
    def self.for_new_table(session : Session, sql : String, database : Database) : CheckTableDefinition
      definition = TableDefinition.parse(sql)
      entry = SchemaEntry.new("table", definition.table_name, definition.table_name, 0_u32, sql)
      new(session, TableInfo.new(entry, definition, [] of IndexLayout, database))
    end

    # The table before ALTER TABLE changed it, whose errors do not stop the
    # change; nil when every error counts.
    @before : CheckTableDefinition? = nil

    # Reports only what the change from *before* to this table causes. An
    # earlier Grant release stored tables that C refuses, such as one with a
    # generated column `AS (t.a + 1)`, and a change to another column still
    # works there. The CHECKs and the generated column that ADD COLUMN brings
    # are always reported. *before* is read in the same mode as this table.
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through ALTER TABLE
    def allow_errors_of(@before : CheckTableDefinition) : self
      self
    end

    # How many columns the table has.
    protected def column_count : Int32
      @list_of_expressions.size
    end

    # Raises the error CREATE TABLE ends with, if any.
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through CREATE TABLE
    def perform : Nil
      message = error || loop_error
      raise SQLError.new(message) if message
    end

    # The error of the CHECKs and the generated columns, or nil.
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through ALTER TABLE
    def error : String?
      generated_error(check_error)
    end

    # The error of the first CHECK, of a column or of the table, that C
    # refuses, or nil.
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through CREATE TABLE
    def check_error : String?
      statement = SQL::Parser.parse_schema(@table.entry.sql || return)
      return unless statement.is_a?(SQL::CreateTable)
      CheckTableDefinition.checks_of(statement).each do |expression|
        if message = caused_error(expression, "CHECK constraints")
          return message
        end
      end
    end

    # The error of a CHECK over the table with *expression*, or nil. It counts
    # also when the table had the same error before: the CHECK may be new.
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through ALTER TABLE
    def error_of_check(expression : SQL::Expression) : String?
      expression_error(expression, "CHECK constraints")
    end

    # The expressions of the CHECKs of *statement*, in the order written.
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through CREATE TABLE
    def self.checks_of(statement : SQL::CreateTable) : Array(SQL::Expression)
      checks = [] of SQL::Expression
      statement.columns.each { |column| checks.concat(checks_of(column)) }
      statement.constraints.each do |constraint|
        checks << constraint.expression if constraint.is_a?(SQL::CheckTableConstraint)
      end
      checks
    end

    # :ditto:
    # collar: none, it has no bounds; table_check_differential_spec.cr covers it through ALTER TABLE
    def self.checks_of(column : SQL::ColumnDefinition) : Array(SQL::Expression)
      column.constraints.compact_map(&.as?(SQL::CheckColumnConstraint)).map(&.expression)
    end

    # Each generated column's expression is resolved against the table after
    # the CHECKs, whose error is *message*. sqlite3ErrorMsg keeps the last
    # message, but once there is one, resolveExprStep stops after the node an
    # expression starts with.
    # collar: none, it has no bounds; generated_columns_spec.cr covers it through CREATE TABLE
    def generated_error(message : String? = nil) : String?
      return message if @list_of_expressions.none?
      count_before = @before.try(&.column_count) || 0
      @list_of_expressions.each_with_index do |expression, position|
        next unless expression
        next if message && !error_at_first_node?(expression)
        # A column past the ones the table had is the one ADD COLUMN brings.
        found = position < count_before ? caused_error(expression, "generated columns") : expression_error(expression, "generated columns")
        message = found || message
      end
      return "must have at least one non-generated column" if @list_of_expressions.all?
      message
    end

    # Whether the first node of *expression* can report an error by itself. C
    # puts a unary plus before a column's name that stands alone.
    # collar: none, a yes or no without bounds; table_check_differential_spec.cr covers both
    private def error_at_first_node?(expression : SQL::Expression) : Bool
      case expression
      when SQL::ColumnReference then !expression.table.nil?
      when SQL::FunctionCall, SQL::Parameter, SQL::ScalarSubquery, SQL::Exists, SQL::InSelect
        true
      else
        false
      end
    end

    # The `SELECT * FROM table` C runs once the table exists: a VIRTUAL
    # column met again while its own expression is being coded is a loop.
    # Coding goes on after the error, and the last message is the one kept.
    def loop_error : String?
      @loop_message = nil
      in_progress = Set(Int32).new
      @list_of_expressions.each_with_index do |expression, position|
        read_virtual_column(position, in_progress) if expression && @table.virtual_column?(position)
      end
      @loop_message
    end

    @loop_message : String? = nil

    private def read_virtual_column(position : Int32, in_progress : Set(Int32)) : Nil
      if in_progress.includes?(position)
        @loop_message = %(generated column loop on "#{@table.list_of_column_names[position]}")
        return
      end
      expression = @list_of_expressions[position] || return
      in_progress << position
      read_columns_of(expression, in_progress)
      in_progress.delete(position)
    end

    private def read_columns_of(expression : SQL::Expression, in_progress : Set(Int32)) : Nil
      if expression.is_a?(SQL::ColumnReference)
        position = @table.column_index(expression.column.value)
        read_virtual_column(position, in_progress) if position && @table.virtual_column?(position)
      end
      compiler.children_of(expression).each { |child| read_columns_of(child, in_progress) }
    end

    private getter compiler : Compiler { Compiler.new(@session) }

    # collar: none, #error_of_check reaches it; table_check_differential_spec.cr covers it there
    private def expression_error(expression : SQL::Expression, context : String) : String?
      refuse_prohibited(expression, context)
      if @after_alter
        resolve_names(expression)
      else
        Compiler.new(@session).columns_read_by(@table, expression)
      end
      nil
    rescue error : SQLError
      message = error.message
      # A loop is found when the table is first read, not when it is parsed.
      return if message.nil? || message.starts_with?("generated column loop")
      message
    end

    # The error of *expression*, which the table held before the change too,
    # unless it had that error then. An old error can hide a new one behind it,
    # so every part of the expression is looked at.
    # collar: none, #check_error and #generated_error reach it; table_check_differential_spec.cr covers it through ALTER TABLE
    private def caused_error(expression : SQL::Expression, context : String) : String?
      message = expression_error(expression, context)
      before = @before
      return message unless message && before
      list_of_known = before.errors_in(expression, context)
      return message if list_of_known.empty?
      errors_in(expression, context).find { |error| !list_of_known.includes?(error) }
    end

    # The error of *expression* as a whole, then that of each part by itself.
    # collar: none, a list without bounds; table_check_differential_spec.cr covers it through ALTER TABLE
    protected def errors_in(expression : SQL::Expression, context : String) : Array(String)
      list_of_errors = [] of String
      expression_error(expression, context).try { |message| list_of_errors << message }
      add_errors_of_parts(expression, context, list_of_errors)
      list_of_errors
    end

    # collar: none, #errors_in reaches it; table_check_differential_spec.cr covers it there
    private def add_errors_of_parts(expression : SQL::Expression, context : String, list_of_errors : Array(String)) : Nil
      begin
        refuse_prohibited_part(expression, context)
        resolve_name(expression) if expression.is_a?(SQL::ColumnReference)
      rescue error : SQLError
        error.message.try { |message| list_of_errors << message }
      end
      compiler.children_of(expression).each { |child| add_errors_of_parts(child, context, list_of_errors) }
    end

    # The column names of *expression* alone, one by one, so a function only
    # another connection has does not stop the check.
    # collar: none, #expression_error reaches it; table_check_differential_spec.cr covers it there
    private def resolve_names(expression : SQL::Expression) : Nil
      resolve_name(expression) if expression.is_a?(SQL::ColumnReference)
      compiler.children_of(expression).each { |child| resolve_names(child) }
    end

    # collar: none, #expression_error reaches it; table_check_differential_spec.cr covers it there
    private def resolve_name(reference : SQL::ColumnReference) : Nil
      resolver = Compiler.new(@session)
      resolver.double_quoted_strings = false if @after_alter
      resolver.columns_read_by(@table, reference)
    end

    # resolveExprStep under NC_IsCheck or NC_GenCol, node before operands. A
    # CHECK may call a function whose value changes, and read the rowid.
    # collar: none, #expression_error reaches it; table_check_differential_spec.cr covers it there
    private def refuse_prohibited(expression : SQL::Expression, context : String) : Nil
      refuse_prohibited_part(expression, context)
      compiler.children_of(expression).each { |child| refuse_prohibited(child, context) }
    end

    # The first node of *expression* alone.
    # collar: none, #expression_error reaches it; table_check_differential_spec.cr covers it there
    private def refuse_prohibited_part(expression : SQL::Expression, context : String) : Nil
      if expression.is_a?(SQL::ScalarSubquery) || expression.is_a?(SQL::Exists) || expression.is_a?(SQL::InSelect)
        raise SQLError.new("subqueries prohibited in #{context}")
      end
      raise SQLError.new("parameters prohibited in #{context}") if expression.is_a?(SQL::Parameter)
      return if context == "CHECK constraints"
      if (expression.is_a?(SQL::FunctionCall) && ExpressionWalk::NONDETERMINISTIC.includes?(expression.name.value.downcase)) ||
         @session.nondeterministic_like?(expression)
        raise SQLError.new("non-deterministic functions prohibited in generated columns")
      end
      if expression.is_a?(SQL::ColumnReference)
        if expression.table
          # A name that is no column is reported after this, in its place.
          Compiler.new(@session).columns_read_by(@table, expression)
          raise SQLError.new(%(the "." operator prohibited in generated columns))
        end
        name = expression.column.value
        if ROWID_NAMES.includes?(name.downcase) && @table.column_index(name).nil?
          raise SQLError.new("no such column: #{name}")
        end
      end
    end
  end
end
