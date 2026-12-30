module Grant::SQLiteEngine::Query
  # The expressions and queries of a write, as sqlite3ExprCode and
  # sqlite3Select generate code for them. A function that C resolves and
  # then leaves out is no reason: the result columns of an EXISTS, a result
  # column of a view, WITH table or subquery that nobody reads, or the side
  # of an AND that a constant decides.
  class JournalCoding
    # The functions C codes inline, without OP_Function (INLINE_FUNC).
    INLINE_FUNCTIONS = {"coalesce", "ifnull", "iif", "if", "likely", "unlikely", "likelihood"}

    # Records *reason* where C computes the expression being read.
    private def record_computed(reason : JournalReason) : Nil
      record(reason) if @computing.everything?
    end

    private def computing(computing : Computing, & : ->) : Nil
      saved, @computing = @computing, computing
      yield
      @computing = saved
    end

    # sqlite3VdbeAddFunctionCall marks the statement for every function
    # call: one by name that is no inline function, LIKE, GLOB, REGEXP,
    # MATCH, -> and ->>, and CURRENT_TIME and its kin.
    private def expression(value : SQL::Expression) : Nil
      return if settled?
      case value
      when SQL::FunctionCall    then return function_call(value)
      when SQL::BinaryOperation then return binary_operation(value)
      when SQL::LikeOperation   then record_computed(:function_call)
      when SQL::Literal
        record_computed(:function_call) if current_time_literal?(value)
      when SQL::Raise           then record_computed(:raise_abort) if value.action.abort?
      when SQL::ColumnReference then column_read(value)
      else
        return if query_operand_skipped?(value)
      end
      ParameterScan::Walker.each_child(value) { |child| expression(child) }
    end

    private def current_time_literal?(value : SQL::Literal) : Bool
      value.kind.current_time? || value.kind.current_date? || value.kind.current_timestamp?
    end

    private def query_operand_skipped?(value : SQL::Expression) : Bool
      case value
      when SQL::Exists         then query(value.query, :exists)
      when SQL::ScalarSubquery then query(value.query, :one_row)
      when SQL::InSelect       then query(value.query, :rows)
      when SQL::InTable
        value.arguments.try(&.each { |argument| expression(argument) })
        table_rows(value) unless value.arguments
      when SQL::InList
        # The parser replaces `x IN ()` with FALSE.
        return value.values.empty?
      end
      false
    end

    private def binary_operation(value : SQL::BinaryOperation) : Nil
      return if ConstantCondition.dropped_by_parser?(value)
      return operands(value) if @computing.names?
      retained = ConstantCondition.simplified(value, immediate: true) { |reference| bound_column?(reference) }
      unless retained.same?(value)
        discarded = retained.same?(value.left) ? value.right : value.left
        computing(:names) { expression(discarded) }
        return expression(retained)
      end
      record_computed(:function_call) if value.operator.extract? || value.operator.extract_text?
      operands(value)
    end

    private def bound_column?(reference : SQL::ColumnReference) : Bool
      scope = @scope
      while scope
        return true if scope.finds?(reference) || aliased(scope, reference)
        scope = scope.outer
      end
      false
    end

    private def operands(value : SQL::BinaryOperation) : Nil
      expression(value.left)
      expression(value.right)
    end

    # The terms of a WHERE or ON, which C splits at each AND and codes one by
    # one (sqlite3WhereSplit), so a constant term leaves the others computed.
    private def terms(where : SQL::Expression) : Nil
      term = UniqueKeyTerm.without_hint(where)
      return expression(where) unless term.is_a?(SQL::BinaryOperation) && term.operator.and?
      return if ConstantCondition.dropped_by_parser?(term)
      terms(term.left)
      terms(term.right)
    end

    private def function_call(call : SQL::FunctionCall) : Nil
      if window = window_of(call)
        computing(@computing.names? ? Computing::Names : Computing::Everything) do
          record_computed(:window_function) if window_may_fail?(call, window)
          operands(call)
          window_terms(window)
        end
      elsif aggregate?(call)
        # An aggregate is computed with the query whose rows it reads, which
        # can be one around the query that names it.
        computing(owner(call).try(&.coded?) ? Computing::Everything : Computing::Names) do
          record_computed(:aggregate_function)
          operands(call)
        end
      else
        record_computed(:function_call) unless INLINE_FUNCTIONS.includes?(call.name.value.downcase)
        operands(call)
      end
    end

    private def operands(call : SQL::FunctionCall) : Nil
      ParameterScan::Walker.each_child(call) { |child| expression(child) }
      call.order_by.each { |term| expression(term.expression) }
    end

    private def aggregate?(call : SQL::FunctionCall) : Bool
      return false if call.over || call.over_name
      !AggregateFunctions.kind_for(call.name.value, call.arguments.size, call.star).nil?
    rescue SQLError
      # Its number of arguments is refused where the statement is compiled.
      true
    end

    # The scope of the query that computes the aggregate *call*: the nearest
    # one that holds a column it reads (sqlite3ReferencesSrcList).
    private def owner(call : SQL::FunctionCall) : Scope?
      list_of_references = [] of SQL::ColumnReference
      collect_references(call, list_of_references)
      scope = @scope
      return scope if list_of_references.empty?
      while scope
        return scope if list_of_references.any? { |reference| scope.finds?(reference) }
        scope = scope.outer
      end
      @scope
    end

    private def collect_references(value : SQL::Expression, list_of_references : Array(SQL::ColumnReference)) : Nil
      list_of_references << value if value.is_a?(SQL::ColumnReference)
      ParameterScan::Walker.each_child(value) { |child| collect_references(child, list_of_references) }
    end

    # ------------------------------------------------------------ windows

    # The window *call* runs over, or nil for a call without one.
    private def window_of(call : SQL::FunctionCall) : SQL::Window?
      call.over || call.over_name.try { |name| window_named(name) }
    end

    private def window_named(name : SQL::Name) : SQL::Window?
      @scope.try(&.list_of_windows.find(&.name.same?(name.value)).try(&.window))
    end

    # Whether computing *call* can fail. C reads the first row of a frame,
    # and the least or greatest value of one that starts at the current row,
    # without calling a function (windowAggStep, windowReturnOneRow), unless
    # rows are excluded. An offset has to be a number (windowCheckValue).
    private def window_may_fail?(call : SQL::FunctionCall, window : SQL::Window) : Bool
      frame = window.frame
      return true if frame && (frame.start.offset || frame.finish.try(&.offset) || !frame.exclude.none?)
      case call.name.value.downcase
      when "first_value" then false
      when "min", "max"  then frame.nil? || !frame.start.kind.current_row?
      else                    true
      end
    end

    # The terms of *window* and of the window it builds on.
    private def window_terms(window : SQL::Window) : Nil
      window.partition_by.each { |term| expression(term) }
      window.order_by.each { |term| expression(term.expression) }
      window.frame.try do |frame|
        frame.start.offset.try { |offset| expression(offset) }
        frame.finish.try(&.offset.try { |offset| expression(offset) })
      end
      window.base.try { |base| window_named(base).try { |named| window_terms(named) } }
    end

    # ------------------------------------------------------------ columns

    # The scope of the row a WHERE looks for, and whether a subquery read it.
    @row_scope : Scope?
    @reads_row = false

    # Whether *statement*, a subquery in a WHERE over *table* under the name
    # *source_name*, reads a column of the row being looked for
    # (sqlite3WhereExprUsage). Its names count, whether or not C computes them.
    def reads_row?(table : WriteTable, source_name : String, statement : SQL::SelectStatement, with_clause : SQL::WithClause?) : Bool
      with_readable(table, with_clause, source_name) do
        @row_scope = @scope
        computing(:names) { query(statement, :rows) }
      end
      @reads_row
    end

    # lookupName: a column of a FROM, then of NEW or OLD, then the name of a
    # result column, first here and then in each query around. A column of
    # OLD joins the mask of what the program's statement loads.
    private def column_read(reference : SQL::ColumnReference) : Nil
      scope = @scope
      return trigger_column(reference) unless scope
      while scope
        found = false
        scope.list_of_sources.each do |source|
          next unless source.named?(reference.table)
          position = source.position(reference.column.value)
          next unless source.names?(reference.column.value, position)
          found = true
          @reads_row = true if scope.same?(@row_scope)
          source_column(source, position) if position
        end
        return if found
        return trigger_column(reference) if scope.in_trigger? && trigger_row?(reference)
        if value = aliased(scope, reference)
          return aliased_value(scope, value)
        end
        scope = scope.outer
      end
    end

    # Whether *reference* names a column of NEW or OLD. A table called `old`
    # around the query gives the columns that the trigger's row lacks.
    private def trigger_row?(reference : SQL::ColumnReference) : Bool
      event, qualifier = @trigger_event, reference.table
      return false unless event && qualifier
      available = (qualifier.same?("new") && !event.delete?) || (qualifier.same?("old") && !event.insert?)
      return false unless available
      name = reference.column.value
      case target = @trigger_target
      in WriteTable then table_source(target.name, target.table_info, nil).names?(name)
      in ViewInfo   then view_names(target).names?(name)
      in Nil        then false
      end
    end

    # The names of *view*'s columns, with nothing computed.
    private def view_names(view : ViewInfo) : Source
      names = Source.new(view.name, [] of String)
      computing(:names) { names = view_source(view, sorts_itself: false) }
      names
    end

    # NEW and OLD are rows already loaded.
    private def trigger_column(reference : SQL::ColumnReference) : Nil
      table = @trigger_target.as?(WriteTable)
      return unless @in_trigger && table && reference.table.try(&.same?("old"))
      position = table.table_info.column_index(reference.column.value)
      @old_mask |= column_mask(position) if position && position != table.rowid_alias
    end

    private def aliased(scope : Scope, reference : SQL::ColumnReference) : SQL::Expression?
      return if reference.table
      scope.list_of_aliases.each do |column|
        return column.expression if column.is_a?(SQL::ExpressionColumn) && column.alias_name.try(&.same?(reference.column.value))
      end
    end

    # A result column read by its name is computed again there. Its own
    # expression names no result column.
    private def aliased_value(scope : Scope, value : SQL::Expression) : Nil
      saved, scope.list_of_aliases = scope.list_of_aliases, [] of SQL::ResultColumn
      expression(value)
      scope.list_of_aliases = saved
    end

    # Reading a VIRTUAL column computes it, and so does reading the result
    # column of a query that C merges into the one around it.
    private def source_column(source : Source, position : UInt32) : Nil
      return if settled?
      return if @computing.names?
      return unless @computing.columns? || source.kept_apart?
      if table = source.table
        virtual_column(table, table.list_of_columns[position])
      elsif source.computes?(position)
        source.list_of_results.each do |scope, list_of_values|
          list_of_values[position]?.try { |value| within(scope) { computing(:everything) { result_value(value) } } }
        end
      end
    end

    private def result_value(value : ResultValue) : Nil
      value.is_a?(SQL::Expression) ? expression(value) : source_column(*value)
    end

    private def virtual_column(table : WriteTable, column : ColumnRule) : Nil
      generated_column(table, column) unless column.generated_stored?
    end

    # The expression of a generated column reads the columns of its own row
    # only: no other table, no row of a trigger and no subquery. A VIRTUAL
    # column of a STRICT table is checked for its type where it is computed.
    private def generated_column(table : WriteTable, column : ColumnRule) : Nil
      generated = column.generated_expression
      return unless generated && @walked_generated_columns.add?(column)
      record(:strict_virtual_column) if table.definition.strict? && !column.generated_stored?
      within(table_scope(table)) { computing(:everything) { expression(generated) } }
    end

    # sqlite3ComputeGeneratedColumns: a row that is written computes them all.
    private def generated_columns(table : WriteTable) : Nil
      table.list_of_columns.each { |column| generated_column(table, column) }
    end

    # ------------------------------------------------------------ scopes

    # A scope of *table* alone.
    private def table_scope(table : WriteTable) : Scope
      scope = Scope.new(nil, Array(SQL::WindowDefinition).new, NO_WITH_CLAUSES, in_trigger: false, coded: true)
      scope.list_of_sources << table_source(table.name, table.table_info, table)
      scope
    end

    # Runs the block where the expressions of *scope* are read.
    private def within(scope : Scope?, & : ->) : Nil
      saved_scope, saved_with_clauses, saved_in_trigger = @scope, @list_of_with_clauses, @in_trigger
      @scope = scope
      if scope
        @list_of_with_clauses, @in_trigger = scope.list_of_with_clauses, scope.in_trigger?
      else
        @list_of_with_clauses, @in_trigger = NO_WITH_CLAUSES, false
      end
      yield
      @scope, @list_of_with_clauses, @in_trigger = saved_scope, saved_with_clauses, saved_in_trigger
    end

    # Runs the block with *table*'s columns, under the name *source_name*,
    # and *with_clause*'s tables in reach.
    private def with_readable(table : WriteTable, with_clause : SQL::WithClause?, source_name : String = table.name, & : ->) : Nil
      return if settled?
      with_clause_tables(with_clause) do
        saved, @scope = @scope, new_scope(nil, [] of SQL::WindowDefinition)
        @scope.try(&.list_of_sources.<<(table_source(source_name, table.table_info, table)))
        yield
        @scope = saved
      end
    end

    # The same for a write of *view*, whose rows an INSTEAD OF trigger gets:
    # every column of them is read.
    private def with_readable(view : ViewInfo, with_clause : SQL::WithClause?, source_name : String, & : ->) : Nil
      return if settled?
      source = view_source(view, sorts_itself: false)
      every_column(source)
      with_clause_tables(with_clause) do
        saved, @scope = @scope, new_scope(nil, [] of SQL::WindowDefinition)
        @scope.try(&.list_of_sources.<<(source.renamed(source_name)))
        yield
        @scope = saved
      end
    end

    private def with_clause_tables(with_clause : SQL::WithClause?, & : ->) : Nil
      saved = @list_of_with_clauses
      @list_of_with_clauses += [with_clause.tables] if with_clause
      yield
      @list_of_with_clauses = saved
    end

    private def new_scope(outer : Scope?, list_of_windows : Array(SQL::WindowDefinition)) : Scope
      Scope.new(outer, list_of_windows, @list_of_with_clauses, @in_trigger, coded: !@computing.names?)
    end

    private def table_source(source_name : String, table_info : TableInfo, table : WriteTable?) : Source
      Source.new(source_name, table_info.list_of_column_names, table, table_info)
    end

    # ------------------------------------------------------------ queries

    # sqlite3Select, as far as its expressions go. Returns the scope of each
    # SELECT it joins.
    private def query(statement : SQL::SelectStatement, use : QueryUse, drops_order : Bool = use.exists?) : Array(Scope)
      list_of_scopes = [] of Scope
      return list_of_scopes if settled?
      # Only a query that is computed itself computes a query inside it.
      computing(@computing.everything? ? Computing::Everything : Computing::Names) do
        with_clause_tables(statement.with_clause) do
          statement.cores.each { |core| list_of_scopes << select_core(core, statement, use) }
          # C drops the ORDER BY of a trigger's SELECT before it resolves it.
          order_by(statement, list_of_scopes, drops_order || counts_entries?(statement)) unless use.discarded?
          statement.limit.try do |limit|
            record_computed(:limit_check) if checks_limit?(limit, use.takes_one_row?)
            expression(limit.count)
            limit.offset.try { |offset| expression(offset) }
          end
        end
      end
      list_of_scopes
    end

    private def select_core(core : SQL::SelectCore, statement : SQL::SelectStatement, use : QueryUse) : Scope
      return select_clause(core, statement, use) if core.is_a?(SQL::SelectClause)
      scope = new_scope(@scope, [] of SQL::WindowDefinition)
      return scope unless core.is_a?(SQL::ValuesClause)
      saved, @scope = @scope, scope
      computing(values_computing(core, statement, use)) { core.rows.each(&.each { |value| expression(value) }) }
      @scope = saved
      scope
    end

    private def select_clause(core : SQL::SelectClause, statement : SQL::SelectStatement, use : QueryUse) : Scope
      saved_scope, saved_computing = @scope, @computing
      @computing = Computing::Names if counts_entries?(core, statement)
      scope = new_scope(@scope, core.windows)
      core.from.try { |from| sources(from, scope, sorts_itself: use.exists? || !statement.order_by.empty?) }
      @scope = scope
      core.from.try { |from| join_terms(from, scope) }
      computing(columns_computing(core, statement, use)) { result_columns(core.columns) }
      # What follows may name the result columns.
      scope.list_of_aliases = core.columns
      core.where.try { |where| terms(where) }
      core.group_by.each { |term| group_term(term, scope, core) }
      core.having.try { |having| expression(having) }
      @scope, @computing = saved_scope, saved_computing
      scope
    end

    # Whether each SELECT of *statement* is a simple count: its one row is
    # not sorted.
    private def counts_entries?(statement : SQL::SelectStatement) : Bool
      statement.cores.all? { |core| core.is_a?(SQL::SelectClause) && counts_entries?(core, statement) }
    end

    # isSimpleCount: `SELECT count(*) FROM table` alone reads the number of
    # entries without an accumulator (OP_Count).
    private def counts_entries?(core : SQL::SelectClause, statement : SQL::SelectStatement) : Bool
      column = core.columns.first
      return false unless core.columns.size == 1 && column.is_a?(SQL::ExpressionColumn) && count_of_rows?(column.expression)
      return false unless core.where.nil? && core.group_by.empty? && core.having.nil?
      return false if statement.order_by.any? { |term| gathers_more?(term.expression) }
      counted_by_entries?(core.from, sorted: !statement.order_by.empty?)
    end

    # Whether *value* is `count(*)` and nothing more.
    private def count_of_rows?(value : SQL::Expression) : Bool
      value.is_a?(SQL::FunctionCall) && value.name.same?("count") && value.arguments.empty? &&
        value.over.nil? && value.over_name.nil? && value.filter.nil? && !value.distinct.distinct?
    end

    # Whether *value* calls an aggregate or window function beside `count(*)`.
    private def gathers_more?(value : SQL::Expression) : Bool
      return !count_of_rows?(value) if value.is_a?(SQL::FunctionCall) && (value.over || value.over_name || aggregate?(value))
      ParameterScan::Walker.children(value).any? { |child| gathers_more?(child) }
    end

    # Whether the rows of *from* are the entries of tables: of one table, or
    # of a view, WITH table or subquery that C replaces with its tables. The
    # query that counts them is *sorted* when it has an ORDER BY.
    private def counted_by_entries?(from : SQL::From?, sorted : Bool) : Bool
      list_of_items = from.try(&.items)
      source = list_of_items.first.source if list_of_items && list_of_items.size == 1
      case source
      when SQL::NestedJoin     then counted_by_entries?(source.from, sorted)
      when SQL::SubquerySource then counted_by_parts?(source.query, sorted)
      when SQL::TableReference
        name = source.name.value
        schema = source.schema
        index = @list_of_with_clauses.rindex(&.any?(&.name.same?(name))) if schema.nil?
        return counted_common_table?(name, index.to_u32, sorted) if index
        view = @session.view(name) if schema.nil? || schema.same?("main")
        return !@session.table(name, schema.try(&.value)).nil? unless view
        counted_by_parts?(view.query, sorted, NO_WITH_CLAUSES)
      else
        false
      end
    end

    # C merges a WITH table of one SELECT into the query that reads it.
    private def counted_common_table?(name : String, index : UInt32, sorted : Bool) : Bool
      common_table = @list_of_with_clauses[index].find(&.name.same?(name))
      return false if common_table.nil? || common_table.materialization.materialized? || common_table.query.cores.size > 1
      counted_by_parts?(common_table.query, sorted, @list_of_with_clauses[0..index.to_i32])
    end

    # The queries being looked through for the tables they count.
    @list_of_counted = [] of SQL::SelectStatement

    # C merges one SELECT into the query around it (flattenSubquery), unless
    # its ORDER BY has to stay, and counts the parts of a UNION ALL one by one
    # (countOfViewOptimization). A view or WITH table that reads itself is
    # refused later.
    private def counted_by_parts?(statement : SQL::SelectStatement, sorted : Bool,
                                  list_of_with_clauses : Array(Array(SQL::CommonTableExpression)) = @list_of_with_clauses) : Bool
      return false if @list_of_counted.any?(&.same?(statement))
      return false unless statement.limit.nil? && computed_where_read?(statement)
      several = statement.cores.size > 1
      return false if several ? sorted : !(sorted || statement.order_by.empty?)
      @list_of_counted << statement
      counted = false
      saved, @list_of_with_clauses = @list_of_with_clauses, list_of_with_clauses
      with_clause_tables(statement.with_clause) do
        counted = statement.cores.all? { |core| core.is_a?(SQL::SelectClause) && core.where.nil? && counted_by_entries?(core.from, sorted) }
      end
      @list_of_with_clauses = saved
      @list_of_counted.pop
      counted
    end

    # What C computes of the result columns of *core*.
    private def columns_computing(core : SQL::SelectClause, statement : SQL::SelectStatement, use : QueryUse) : Computing
      return @computing if @computing.names?
      return computed_where_read?(statement) ? Computing::Names : @computing if use.where_read?
      return @computing if !use.exists? || compares_results?(statement)
      core.group_by.empty? && !gathers_rows?(core.columns) ? Computing::Functions : Computing::FunctionsAndColumns
    end

    # A VALUES of one row is a SELECT without FROM. C writes the rows of a
    # longer one outside a trigger into a table of their own.
    private def values_computing(core : SQL::ValuesClause, statement : SQL::SelectStatement, use : QueryUse) : Computing
      return @computing if @computing.names? || !use.exists? || compares_results?(statement)
      core.rows.size > 1 && !@in_trigger ? @computing : Computing::Functions
    end

    # Whether the SELECTs *statement* joins are compared with each other, so
    # that an EXISTS computes their result columns too. UNION ALL needs none,
    # and nor does a UNION at the end, whose only row is the first.
    private def compares_results?(statement : SQL::SelectStatement) : Bool
      return false if statement.operators.all?(&.union_all?)
      list_of_unions = statement.operators.skip_while(&.union_all?)
      return true unless list_of_unions.all?(&.union?)
      limit = statement.limit
      count = limit.try(&.count)
      !limit.nil? && !(limit.offset.nil? && count.is_a?(SQL::Literal) && count.kind.integer? && count.text.to_i32?(prefix: true) == 1)
    end

    private def gathers_rows?(list_of_columns : Array(SQL::ResultColumn)) : Bool
      list_of_columns.any? { |column| column.is_a?(SQL::ExpressionColumn) && gathers_rows?(column.expression) }
    end

    # Whether *value* calls an aggregate or a window function.
    private def gathers_rows?(value : SQL::Expression) : Bool
      return true if value.is_a?(SQL::FunctionCall) && (value.over || value.over_name || aggregate?(value))
      ParameterScan::Walker.children(value).any? { |child| gathers_rows?(child) }
    end

    # SF_Aggregate: *core* has a GROUP BY or an aggregate among its result
    # columns. C leaves the ORDER BY of such a subquery where it is.
    private def gathers_groups?(core : SQL::SelectCore) : Bool
      return false unless core.is_a?(SQL::SelectClause)
      !core.group_by.empty? || core.columns.any? { |column| column.is_a?(SQL::ExpressionColumn) && calls_aggregate?(column.expression) }
    end

    private def calls_aggregate?(value : SQL::Expression) : Bool
      return true if value.is_a?(SQL::FunctionCall) && aggregate?(value)
      ParameterScan::Walker.children(value).any? { |child| calls_aggregate?(child) }
    end

    # Whether C computes a result column of the subquery *statement* only
    # where it is read: it merges the subquery into the query around it, or
    # drops the columns nobody reads (disableUnusedSubqueryResultColumns).
    private def computed_where_read?(statement : SQL::SelectStatement) : Bool
      return false if statement.order_by.any? { |term| gathers_rows?(term.expression) }
      statement.operators.all?(&.union_all?) && statement.cores.all? do |core|
        case core
        when SQL::SelectClause
          !core.distinct.distinct? && core.group_by.empty? && core.having.nil? &&
            !gathers_rows?(core.columns)
        when SQL::ValuesClause then core.rows.size == 1
        else                        false
        end
      end
    end

    private def result_columns(list : Array(SQL::ResultColumn)?) : Nil
      list.try &.each do |column|
        case column
        when SQL::ExpressionColumn then expression(column.expression)
        when SQL::AllColumns
          @scope.try(&.list_of_sources.each { |source| every_column(source) if source.named?(column.table) })
        end
      end
    end

    private def every_column(source : Source) : Nil
      source.list_of_column_names.each_index { |position| source_column(source, position.to_u32) }
    end

    # The ORDER BY of a query: a term can stand for a result column.
    # Of one that is *dropped* C computes only what an outer query gathers.
    private def order_by(statement : SQL::SelectStatement, list_of_scopes : Array(Scope), dropped : Bool) : Nil
      saved_scope, saved_computing = @scope, @computing
      list_of_coded = list_of_scopes.map(&.coded?)
      if dropped
        @computing = Computing::Names
        list_of_scopes.each(&.coded = false)
      end
      statement.order_by.each do |term|
        place = statement.cores.each.compact_map { |core| result_place(term.expression, core, by_name: true) }.first?
        if place
          statement.cores.zip(list_of_scopes) { |core, scope| result_column(place, scope, core) }
        else
          @scope = list_of_scopes.first
          expression(term.expression)
        end
      end
      list_of_scopes.zip(list_of_coded) { |scope, coded| scope.coded = coded }
      @scope, @computing = saved_scope, saved_computing
    end

    # A column's name comes before a result column's in GROUP BY.
    private def group_term(term : SQL::Expression, scope : Scope, core : SQL::SelectClause) : Nil
      place = result_place(term, core, by_name: false)
      place ? result_column(place, scope, core) : expression(term)
    end

    # The place, from 0, of the result column that *term* of an ORDER BY or
    # GROUP BY stands for: by its number, or by its alias (*by_name*).
    private def result_place(term : SQL::Expression, core : SQL::SelectCore, by_name : Bool) : UInt32?
      while term.is_a?(SQL::Collate)
        term = term.operand
      end
      if term.is_a?(SQL::Literal) && term.kind.integer?
        number = term.text.to_u32?(prefix: true)
        return number && 0 < number <= Int32::MAX ? number - 1 : nil
      end
      return unless by_name && term.is_a?(SQL::ColumnReference) && term.table.nil? && core.is_a?(SQL::SelectClause)
      name = term.column.value
      core.columns.index { |column| column.is_a?(SQL::ExpressionColumn) && column.alias_name.try(&.same?(name)) }.try(&.to_u32)
    end

    # Computes the result column at *place* of *core* once more.
    private def result_column(place : UInt32, scope : Scope, core : SQL::SelectCore) : Nil
      saved_scope, @scope = @scope, scope
      saved_aliases, scope.list_of_aliases = scope.list_of_aliases, [] of SQL::ResultColumn
      list = core.is_a?(SQL::SelectClause) ? result_values(scope, core.columns) : values_row(core)
      list[place]?.try { |(_, value)| result_value(value) }
      @scope, scope.list_of_aliases = saved_scope, saved_aliases
    end

    # computeLimitRegisters: OP_MustBeInt tests a LIMIT that is no plain
    # number, and any OFFSET. sqlite3CodeSubselect makes the LIMIT of a
    # subquery of one row into `limit <> 0` unless it is 0 or 1.
    private def checks_limit?(limit : SQL::Limit, one_row : Bool) : Bool
      return true if limit.offset
      count = limit.count
      if !one_row
        while count.is_a?(SQL::UnaryOperation) && (count.operator.plus? || count.operator.negate?)
          count = count.operand
        end
      end
      return true unless count.is_a?(SQL::Literal) && count.kind.integer?
      number = count.text.delete('_').to_i32?(prefix: true)
      number.nil? || (one_row && !number.in?(0, 1))
    end

    # ------------------------------------------------------------ FROM

    # Adds what *from* reads to *scope*. A subquery sees the queries around
    # this one, and not the tables beside it. Its ORDER BY goes where the
    # query sorts or joins its rows itself (*sorts_itself*).
    private def sources(from : SQL::From, scope : Scope, sorts_itself : Bool) : Nil
      sorts_itself ||= from.items.size > 1
      from.items.each do |from_item|
        case source = from_item.source
        when SQL::NestedJoin
          count = scope.list_of_sources.size
          sources(source.from, scope, sorts_itself)
          source.alias_name.try do |alias_name|
            (count...scope.list_of_sources.size).each { |index| scope.list_of_sources[index] = scope.list_of_sources[index].renamed(alias_name.value) }
          end
        when SQL::SubquerySource then scope.list_of_sources << subquery(source.alias_name.try(&.value) || "", source.query, nil, sorts_itself)
        when SQL::TableReference then scope.list_of_sources << named_source(source.name, source.schema, source.alias_name, sorts_itself)
        when SQL::TableFunction
          scope.list_of_sources << Source.new((source.alias_name || source.name).value, [] of String)
        end
      end
    end

    # A table, view or WITH table under its name or its alias.
    private def named_source(name : SQL::Name, schema : SQL::Name?, alias_name : SQL::Name?, sorts_itself : Bool) : Source
      source_name = (alias_name || name).value
      if schema.nil? && (common_table = common_table(name.value, sorts_itself))
        return common_table.renamed(source_name)
      end
      if (schema.nil? || schema.same?("main")) && (view = @session.view(name.value))
        return view_source(view, sorts_itself).renamed(source_name)
      end
      table_info = @session.table(name.value, schema.try(&.value))
      return Source.new(source_name, [] of String) unless table_info
      table = @session.write_table(name.value, schema.try(&.value)) if table_info.has_virtual_columns?
      table_source(source_name, table_info, table)
    end

    # What the joins of *from* compare, and the arguments of its functions.
    private def join_terms(from : SQL::From, scope : Scope) : Nil
      from.items.each_with_index do |from_item, index|
        case source = from_item.source
        when SQL::TableFunction then source.arguments.each { |argument| expression(argument) }
        when SQL::NestedJoin    then join_terms(source.from, scope)
        end
        from_item.using.try &.each { |name| column_read(SQL::ColumnReference.new(nil, nil, name)) }
        natural_columns(scope) if index > 0 && from_item.join.try(&.keywords.includes?("NATURAL"))
        from_item.on.try { |condition| terms(condition) }
      end
    end

    # The columns that NATURAL compares: every name two sources share
    # (sqlite3ProcessJoin).
    private def natural_columns(scope : Scope) : Nil
      scope.list_of_sources.each do |source|
        source.list_of_column_names.each_with_index do |column_name, position|
          source_column(source, position.to_u32) if scope.list_of_sources.any? { |other| !other.same?(source) && other.position(column_name) }
        end
      end
    end

    # A query that FROM reads, with *list_of_names* for its columns.
    private def subquery(source_name : String, statement : SQL::SelectStatement, list_of_names : Array(String)?, sorts_itself : Bool) : Source
      return Source.new(source_name, [] of String) if settled?
      list_of_scopes = query(statement, :where_read, drops_order: sorts_itself && statement.limit.nil? && !gathers_groups?(statement.cores.last))
      list_of_results = statement.cores.zip(list_of_scopes).map do |core, scope|
        list = core.is_a?(SQL::SelectClause) ? result_values(scope, core.columns) : values_row(core)
        list_of_names ||= list.map(&.first)
        {scope, list.map(&.last)}
      end
      list_of_results.clear if @computing.names? || !computed_where_read?(statement)
      Source.new(source_name, list_of_names || [] of String, list_of_results: list_of_results, kept_apart: !statement.limit.nil?)
    end

    # The columns of a query's result, each with its name.
    private def result_values(scope : Scope, list_of_columns : Array(SQL::ResultColumn)) : Array({String, ResultValue})
      list = [] of {String, ResultValue}
      list_of_columns.each do |column|
        case column
        when SQL::ExpressionColumn
          value = column.expression
          own_name = value.is_a?(SQL::ColumnReference) ? value.column.value : column.span
          list << {column.alias_value || own_name || "", value}
        when SQL::AllColumns
          scope.list_of_sources.select(&.named?(column.table)).each do |source|
            source.list_of_column_names.each_with_index { |column_name, position| list << {column_name, {source, position.to_u32}} }
          end
        end
      end
      list
    end

    private def values_row(core : SQL::SelectCore) : Array({String, ResultValue})
      list = [] of {String, ResultValue}
      core.rows.first.each_with_index(1) { |value, number| list << {"column#{number}", value} } if core.is_a?(SQL::ValuesClause)
      list
    end

    # The query of the WITH table *name*, if one is in reach (searchWith).
    # It sees its whole clause, later tables included, and the clauses
    # around that one. A recursive table ends where it names itself.
    private def common_table(name : String, sorts_itself : Bool) : Source?
      saved = @list_of_with_clauses
      index = saved.rindex(&.any?(&.name.same?(name)))
      common_table = saved[index].find(&.name.same?(name)) if index
      return unless index && common_table
      list_of_names = common_table.columns.try(&.map(&.value))
      if @list_of_open_common_tables.any?(&.same?(common_table))
        @recursive_common_tables << common_table.object_id
        return Source.new(name, list_of_names || simple_names(common_table.query))
      end
      # C leaves a MATERIALIZED table as it is written.
      sorts_itself = false if common_table.materialization.materialized?
      key = {common_table.object_id, @scope, @computing.names?, sorts_itself}
      @common_tables[key]?.try { |source| return source }
      @list_of_with_clauses = saved[0..index]
      @list_of_open_common_tables << common_table
      source = subquery(name, common_table.query, list_of_names, sorts_itself)
      @list_of_open_common_tables.pop
      @list_of_with_clauses = saved
      # C computes a recursive table, and one that is MATERIALIZED, in full.
      every_column(source) if @recursive_common_tables.includes?(common_table.object_id) || common_table.materialization.materialized?
      @common_tables[key] = source
    end

    # The names of a query's first result columns, as far as they are written.
    private def simple_names(statement : SQL::SelectStatement) : Array(String)
      core = statement.cores.first
      return [] of String unless core.is_a?(SQL::SelectClause)
      core.columns.map do |column|
        next "" unless column.is_a?(SQL::ExpressionColumn)
        value = column.expression
        column.alias_value || (value.is_a?(SQL::ColumnReference) ? value.column.value : "")
      end
    end

    # A view's query sees none of the tables and WITH tables around it
    # (With.bView), so one walk serves the whole statement. A view that reads
    # itself finds the empty source it left first.
    private def view_source(view : ViewInfo, sorts_itself : Bool) : Source
      key = {view.name.downcase, @computing.names?, sorts_itself}
      @views[key]?.try { |source| return source }
      @views[key] = source = Source.new(view.name, [] of String)
      within(nil) { source = subquery(view.name, view.query, view.list_of_column_names, sorts_itself) }
      @views[key] = source
    end

    # `x IN table` reads the table's only column.
    private def table_rows(value : SQL::InTable) : Nil
      every_column(named_source(value.table, value.schema, nil, sorts_itself: false))
    end
  end
end
