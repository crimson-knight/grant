module Grant::SQLiteEngine::Query
  class Compiler
    # One FROM entry with how it joins to the entries before it.
    class JoinStep
      getter entry : FromEntry
      getter? left_join : Bool
      property on : Expr?
      # The ON clause, compiled after WHERE (sqlite3ProcessJoin ANDs it onto
      # the end of WHERE before names are resolved).
      getter on_syntax : SQL::Expression?

      # *base_source* is nil for a table, whose full scan `base_source`
      # builds when first asked for.
      def initialize(@entry : FromEntry, @base_source : RowSource?, @left_join : Bool, @on : Expr?,
                     @on_syntax : SQL::Expression? = nil)
      end

      # The source used when no index or rowid path applies. A table's
      # full scan is built on first use: a rowid seek or an index path
      # usually replaces it, and then none is built.
      def base_source : RowSource
        if source = @base_source
          return source
        end
        table = @entry.table
        raise UnsupportedSQL.new("FROM entry #{@entry.match_name} has no table to scan") unless table
        @base_source = TableScanSource.new(table.database, table, @entry.slot, @entry.column_use)
      end

      # Whether the entry reads a pseudo table (a write statement's row).
      def reads_a_pseudo_table? : Bool
        @base_source.is_a?(PseudoRowSource)
      end
    end

    # Registers the FROM entries in *context* and returns them in order.
    # collar: none, only the compiler calls it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def compile_from(from : SQL::From?, context : QueryContext) : Array(JoinStep)
      steps = [] of JoinStep
      return steps unless from
      # The FROM subqueries whose result columns C may never code.
      list_of_refused = nil
      from.items.each do |item|
        left_join = false
        natural = false
        if join = item.join
          keywords = join.keywords.map(&.upcase)
          raise UnsupportedSQL.new("RIGHT JOIN") if keywords.includes?("RIGHT")
          raise UnsupportedSQL.new("FULL JOIN") if keywords.includes?("FULL")
          left_join = keywords.includes?("LEFT")
          natural = keywords.includes?("NATURAL")
        end
        if natural && (item.on || item.using)
          raise SQLError.new("a NATURAL join may not have an ON or USING clause")
        end
        entry, source = compile_source(item.source, context)
        if errors = @list_of_column_errors
          @list_of_column_errors = nil
          (list_of_refused ||= [] of {FromEntry, SQL::FromItem, Array(ColumnError)}) << {entry, item, errors}
        end
        entry.right_of_left_join = left_join
        on = nil
        using = item.using
        if natural || using
          names = if using
                    using.map(&.value)
                  else
                    entry.list_of_columns.first(entry.visible_column_count).map(&.name).select do |name|
                      context.list_of_entries.any?(&.column_index(name))
                    end
                  end
          conditions = names.map do |name|
            left = context.list_of_entries.find(&.column_index(name))
            right_index = entry.column_index(name)
            left_index = left.try(&.column_index(name))
            unless left && right_index && left_index
              raise SQLError.new("cannot join using column #{name} - column not present in both tables")
            end
            entry.merged_columns << right_index
            left_expression = left.table.try(&.rowid_alias) == left_index ? rowid_expression(left) : column_expression(left, left_index)
            right_expression = entry.table.try(&.rowid_alias) == right_index ? rowid_expression(entry) : column_expression(entry, right_index)
            ComparisonExpr.new(ComparisonOperator::Equal, left_expression, right_expression).as(Expr)
          end
          on = conditions.reduce { |all, condition| LogicalExpr.new(true, all, condition).as(Expr) } unless conditions.empty?
        end
        context.list_of_entries << entry
        steps << JoinStep.new(entry, source, left_join, on, item.on)
      end
      list_of_refused.try &.each { |(entry, item, errors)| settle_column_errors(entry, item, errors, from, context) }
      steps
    end

    # The entry and source for one FROM item; no source for a table,
    # whose step builds its scan when one is needed.
    private def compile_source(source : SQL::TableSource, context : QueryContext) : {FromEntry, RowSource?}
      case source
      when SQL::TableReference then compile_table_reference(source, context)
      when SQL::SubquerySource
        plan = compile_from_subquery(source.query, context)
        slot = allocate_slot
        name = source.alias_name.try(&.value) || "(subquery-#{slot})"
        entry = FromEntry.new(name, slot, subquery_columns(plan, nil), nil)
        {entry, MaterializedSource.new(slot, plan.producer, !plan.outer_slots.empty?).as(RowSource)}
      when SQL::TableFunction
        compile_table_function(source, context)
      else
        raise UnsupportedSQL.new("parenthesized join in FROM")
      end
    end

    # Compiles each step's ON clause as the tail of WHERE: every FROM entry
    # is visible. True when a LEFT JOIN ON names a table to its right, an
    # error C reports after the whole SELECT resolves.
    # collar: none, only the FROM compiler calls it; false_conditions_differential_spec.cr covers it through SQL
    private def compile_join_conditions(steps : Array(JoinStep), context : QueryContext) : Bool
      reaches_right = false
      steps.each_with_index do |step, index|
        syntax = step.on_syntax
        next unless syntax
        context.in_left_join_condition = step.left_join?
        compiled = begin
          resolve_expression(syntax, context)
        ensure
          context.in_left_join_condition = false
        end
        later = steps[(index + 1)..].map(&.entry.slot).to_set
        if step.left_join? && !(ExpressionWalk.slots(compiled) & later).empty?
          reaches_right = true
        end
        existing = step.on
        step.on = existing ? LogicalExpr.new(true, existing, compiled) : compiled
      end
      reaches_right
    end

    # collar: none, only a FROM item reaches it; folded_aggregate_differential_spec.cr covers it through SELECT and writes
    private def compile_from_subquery(query : SQL::SelectStatement, context : QueryContext) : QueryPlan
      plan = compile_query(query, context.parent, context.ctes, reader: context)
      plan.outer_slots.each do |slot|
        next if context.owns_slot?(slot)
        context.correlated = true
        context.add_outer_slot(slot)
      end
      plan
    end

    # sqlite3ColumnsFromExprList: the columns a subquery, view or CTE
    # offers, named by *names* when given.
    private def subquery_columns(plan : QueryPlan, names : Array(String)?, cte_name : String? = nil,
                                 view_name : String? = nil) : Array(SourceColumn)
      width = plan.list_of_column_names.size
      if names && names.size != width
        # withExpand and sqlite3ViewGetColumnNames word it differently.
        raise SQLError.new("table #{cte_name} has #{width} values for #{names.size} columns") if cte_name
        raise SQLError.new("expected #{names.size} columns for '#{view_name}' but got #{width}") if view_name
        raise SQLError.new("expected #{names.size} columns but got #{width}")
      end
      chosen = names || unique_names(plan)
      (0...width).map do |index|
        SourceColumn.new(chosen[index], plan.list_of_column_affinities[index], plan.list_of_collations[index],
          realify: !plan.flattened)
      end
    end

    private def unique_names(plan : QueryPlan) : Array(String)
      Compiler.unique_names(plan.list_of_subquery_names || plan.list_of_column_names)
    end

    # sqlite3ColumnsFromExprList: "true" and "false" become columnN, and a
    # repeated name gets ":N".
    def self.unique_names(list_of_names : Array(String)) : Array(String)
      used = Set(String).new
      list_of_names.map_with_index do |name, index|
        name = "column#{index + 1}" if name.compare("true", case_insensitive: true) == 0 || name.compare("false", case_insensitive: true) == 0
        candidate = name
        count = 0
        while used.includes?(candidate.downcase)
          base = candidate
          if colon = base.rindex(':')
            base = base[0, colon] if colon > 0 && base[colon + 1..].each_char.all?(&.ascii_number?) && !base[colon + 1..].empty?
          end
          count += 1
          candidate = "#{base}:#{count}"
        end
        used << candidate.downcase
        candidate
      end
    end

    # collar: none, only the compiler calls it; trigger_names_differential_spec.cr covers it through SQL
    private def compile_table_reference(reference : SQL::TableReference, context : QueryContext) : {FromEntry, RowSource?}
      name = reference.name.value
      alias_name = reference.alias_name.try(&.value) || name
      schema = reference.schema.try(&.value)
      if schema.nil?
        if (recursive = @recursive_source) && @recursive_name.try(&.compare(name, case_insensitive: true)) == 0
          queue_source, _slot, columns = recursive
          # withExpand: the recursive step may name the CTE only in its own
          # FROM, not from a subquery inside it.
          raise SQLError.new("multiple recursive references: #{name}") unless @query_depth == @recursive_depth
          slot = allocate_slot
          queue_row = QueueRowSource.new(slot)
          # The recursive step reads the shared queue row through its own slot.
          linked = LinkedQueueSource.new(queue_source, queue_row)
          return {FromEntry.new(alias_name, slot, columns, nil), linked.as(RowSource)}
        end
        if definition = context.ctes.try(&.find(name))
          if error = @list_of_cte_errors.try(&.find { |(expanding, _)| expanding.same?(definition) })
            raise SQLError.new("#{error[1]}: #{definition.name}")
          end
          plan = compile_cte(definition, context)
          slot = allocate_slot
          entry = FromEntry.new(alias_name, slot, subquery_columns(plan, definition.list_of_column_names, cte_name: definition.name), nil)
          return {entry, MaterializedSource.new(slot, plan.producer, !plan.outer_slots.empty?).as(RowSource)}
        end
      end
      if schema && !@session.schema?(schema)
        raise SQLError.new("no such table: #{schema}.#{name}")
      end
      named = @session.named_source(name, schema)
      if view = named.as?(ViewInfo)
        # sqlite3IndexedByLookup finds no index on a view.
        if indexed_by = reference.indexed_by
          raise SQLError.new("no such index: #{indexed_by.value}")
        end
        plan = compile_view(view)
        slot = allocate_slot
        entry = FromEntry.new(alias_name, slot, subquery_columns(plan, view.list_of_column_names, view_name: name), nil,
          database: @session.database)
        return {entry, MaterializedSource.new(slot, plan.producer, false).as(RowSource)}
      end
      table = named.as?(TableInfo)
      # An eponymous table-valued function (pragma_database_list) named
      # without arguments reads as a table.
      if table.nil? && (Catalog.known?(name.downcase) || name.downcase.in?("json_each", "json_tree"))
        return catalog_source(name, alias_name, [] of Expr)
      end
      unless table
        # A view's body names its tables in the view's own schema.
        full = schema ? "#{schema}.#{name}" : (@view_depth > 0 ? "main.#{name}" : name)
        raise SQLError.new("no such table: #{full}")
      end
      slot = allocate_slot
      entry = FromEntry.new(alias_name, slot, table.list_of_source_columns, table)
      if indexed_by = reference.indexed_by
        unless table.list_of_indexes.any? { |index| index.entry.object_name.compare(indexed_by.value, case_insensitive: true) == 0 }
          raise SQLError.new("no such index: #{indexed_by.value}")
        end
        entry.indexed_by = indexed_by.value
      end
      entry.not_indexed = reference.not_indexed
      # The step builds the table scan if no rowid or index path replaces it.
      {entry, nil}
    end

    # A CTE's body, compiled once per reference. A recursive CTE whose body
    # names itself runs through RecursiveProducer.
    # Expand-phase errors stop withExpand before it compares the CTE's
    # column list with the width of its leftmost SELECT.
    EXPAND_ERROR_PREFIXES = {"no such table", "no such index", "circular reference", "multiple references",
                             "multiple recursive references", "too many"}

    # Whether *error*'s message starts like one of `EXPAND_ERROR_PREFIXES`
    # or reads `'<name>' is not a function` (the name on one line).
    def self.expand_error?(error : Exception) : Bool
      message = error.message || ""
      return true if EXPAND_ERROR_PREFIXES.any? { |prefix| message.starts_with?(prefix) }
      return false unless message.starts_with?('\'')
      suffix = message.index("' is not a function", 1)
      !suffix.nil? && !message[1, suffix - 1].includes?('\n')
    end

    # withExpand checks the column list against the leftmost SELECT once
    # its body is expanded, before names resolve: a width mismatch is
    # reported over any resolve-phase error of the body.
    private def compile_cte(definition : CteDefinition, context : QueryContext) : QueryPlan
      names = definition.list_of_column_names
      width = leftmost_width(definition.query)
      return compile_cte_body(definition, context) unless names && width && width != names.size
      begin
        compile_cte_body(definition, context)
      rescue error : SQLError
        raise error if Compiler.expand_error?(error)
        raise SQLError.new("table #{definition.name} has #{width} values for #{names.size} columns")
      end
    end

    # The width of the leftmost SELECT of *query* after `*` expands, when
    # it can be told without the FROM (`*` with no FROM expands to nothing).
    private def leftmost_width(query : SQL::SelectStatement) : Int32?
      core = query.cores.first?
      return core.rows.first?.try(&.size) if core.is_a?(SQL::ValuesClause)
      return unless core.is_a?(SQL::SelectClause)
      stars = core.columns.count(&.is_a?(SQL::AllColumns))
      return core.columns.size if stars == 0
      return if core.from
      # With nothing left after `*` expands, withExpand has no column list
      # to compare.
      width = core.columns.size - stars
      width > 0 ? width : nil
    end

    # collar: none, only compile_cte calls it; correlated_recursive_cte_spec.cr covers it through SELECT, UPDATE, DELETE and an upsert
    private def compile_cte_body(definition : CteDefinition, context : QueryContext) : QueryPlan
      query = definition.query
      # SQLite treats a CTE whose FROM names itself as recursive whether or
      # not the WITH says RECURSIVE (withExpand).
      plan = if recursive_split(query, definition.name)
               compile_recursive(definition, context)
             else
               # Any other reference to itself from its own body is circular.
               with_cte_error(definition, "circular reference") do
                 compile_query(query, context.parent, definition.enclosing, reader: context)
               end
             end
      plan.outer_slots.each do |slot|
        next if context.owns_slot?(slot)
        context.correlated = true
        context.add_outer_slot(slot)
      end
      plan
    end

    # Nil until a CTE body is expanded.
    @list_of_cte_errors : Array({CteDefinition, String})? = nil
    @recursive_depth = 0

    # Compiles with references to *definition* raising *message* (the
    # zCteErr withExpand sets while it expands a CTE's own body).
    private def with_cte_error(definition : CteDefinition, message : String, &)
      list_of_errors = @list_of_cte_errors ||= [] of {CteDefinition, String}
      list_of_errors << {definition, message}
      begin
        yield
      ensure
        list_of_errors.pop
      end
    end

    # True when a FROM item of the core (not a subquery) names *name*.
    private def source_refers_to?(source : SQL::TableSource, name : String) : Bool
      case source
      when SQL::TableReference then source.schema.nil? && source.name.value.compare(name, case_insensitive: true) == 0
      when SQL::NestedJoin     then source.from.items.any? { |item| source_refers_to?(item.source, name) }
      else                          false
      end
    end

    # withExpand: a CTE is recursive when its rightmost SELECT names it in
    # its FROM after a UNION or UNION ALL. The recursive SELECTs are the
    # rightmost run that name it, each after the same operator; the index
    # of the first, or nil when the CTE is not recursive.
    private def recursive_split(query : SQL::SelectStatement, name : String) : Int32?
      last = query.cores.size - 1
      return if last < 1
      operator = query.operators[last - 1]
      return unless operator.union? || operator.union_all?
      split = last
      while split >= 1 && query.operators[split - 1] == operator && core_refers_to?(query.cores[split], name)
        split -= 1
      end
      split == last ? nil : split + 1
    end

    # SF_Aggregate: the SELECT groups or calls an aggregate function.
    private def aggregate_core?(core : SQL::SelectCore) : Bool
      return false unless core.is_a?(SQL::SelectClause)
      return true unless core.group_by.empty?
      core.columns.any? { |column| column.is_a?(SQL::ExpressionColumn) && contains_aggregate?(column.expression) } ||
        core.having.try { |having| contains_aggregate?(having) } || false
    end

    # collar: none, only compile_cte_body calls it; correlated_recursive_cte_spec.cr covers it through SELECT, UPDATE, DELETE and an upsert
    private def compile_recursive(definition : CteDefinition, context : QueryContext) : QueryPlan
      query = definition.query
      name = definition.name
      split = recursive_split(query, name) || raise SQLError.new("circular reference: #{name}")
      operator = query.operators[split - 1]
      # withExpand marks each FROM item of a recursive SELECT that names the
      # CTE (with no schema); a second one in the same SELECT is an error.
      query.cores[split..].each do |core|
        next unless core.is_a?(SQL::SelectClause)
        references = core.from.try(&.items.count { |item| (source = item.source).is_a?(SQL::TableReference) && source_refers_to?(source, name) }) || 0
        raise SQLError.new("multiple references to recursive table: #{name}") if references > 1
      end
      initial = SQL::SelectStatement.new(nil, query.cores[0, split], query.operators[0, split - 1], [] of SQL::OrderingTerm, nil)
      initial_plan = with_cte_error(definition, "circular reference") do
        compile_query(initial, context.parent, definition.enclosing, reader: context)
      end
      columns = subquery_columns(initial_plan, definition.list_of_column_names, cte_name: definition.name)
      queue_row = QueueRowSource.new(-1)
      recursive_cores = query.cores[split..]
      recursive_operators = query.operators[split..]
      recursive_query = SQL::SelectStatement.new(nil, recursive_cores, recursive_operators, [] of SQL::OrderingTerm, nil)
      recursive_context = QueryContext.new(context.parent, @slot_count, definition.enclosing)
      saved_name = @recursive_name
      saved_source = @recursive_source
      saved_depth = @recursive_depth
      @recursive_name = name
      @recursive_source = {queue_row, -1, columns}
      @recursive_depth = @query_depth + 1
      begin
        recursive_plan = with_cte_error(definition, "multiple recursive references") do
          compile_query(recursive_query, context.parent, definition.enclosing, reader: context)
        end
      ensure
        @recursive_name = saved_name
        @recursive_source = saved_source
        @recursive_depth = saved_depth
      end
      # generateWithRecursiveQuery: no recursive SELECT may aggregate.
      if recursive_cores.any? { |core| aggregate_core?(core) }
        raise SQLError.new("recursive aggregate queries not supported")
      end
      if recursive_plan.list_of_column_names.size != columns.size
        raise SQLError.new("SELECTs to the left and right of #{operator_word(operator)} do not have the same number of result columns")
      end
      order_keys = query.order_by.map_with_index do |term, term_index|
        position = integer_term(term.expression, columns.size, "ORDER")
        if position.nil? && (reference = term.expression).is_a?(SQL::ColumnReference)
          # resolveCompoundOrderBy matches a name against each SELECT's
          # result columns, leftmost first, not the CTE's column list.
          wanted = reference.column.value
          position = initial_plan.list_of_column_names.index { |column_name| column_name.compare(wanted, case_insensitive: true) == 0 } ||
                     recursive_plan.list_of_column_names.index { |column_name| column_name.compare(wanted, case_insensitive: true) == 0 }
          unless position
            raise SQLError.new("#{Compiler.ordinal(term_index + 1)} ORDER BY term does not match any column in the result set")
          end
        end
        raise UnsupportedSQL.new("ORDER BY expression in a recursive CTE") unless position
        sort_key(term, position, columns[position].collation)
      end
      limit = query.limit.try { |clause| limit_expressions(clause, recursive_context) }
      producer = RecursiveProducer.new(initial_plan.producer, recursive_plan.producer, queue_row, operator.union_all?,
        columns.map(&.collation), order_keys, limit.try(&.[0]), limit.try(&.[1]), RECURSIVE_ROW_BUDGET)
      outer = initial_plan.outer_slots | recursive_plan.outer_slots
      QueryPlan.new(producer, columns.map(&.name), initial_plan.list_of_first_core_columns, columns.map(&.collation),
        columns.map(&.affinity), outer, columns.map(&.affinity))
    end

    private def core_refers_to?(core : SQL::SelectCore, name : String) : Bool
      return false unless core.is_a?(SQL::SelectClause)
      from = core.from
      return false unless from
      from.items.any? { |item| source_refers_to?(item.source, name) }
    end

    @recursive_name : String? = nil
    @recursive_source : {QueueRowSource, Int32, Array(SourceColumn)}? = nil

    @view_depth = 0

    # collar: none, only the compiler calls it; trigger_names_differential_spec.cr covers it through SQL
    private def compile_view(view : ViewInfo) : QueryPlan
      @view_depth += 1
      begin
        # A view's names are not the trigger's that reads it.
        @session.within_view { compile_query(view.query, nil, nil) }
      ensure
        @view_depth -= 1
      end
    end

    # selectExpander finds the table of `name(arguments)` before any name
    # in the arguments resolves: a table or view takes no arguments, and
    # an unknown name is reported as written, with its schema.
    # collar: none, only the FROM compiler calls it; named_source_differential_spec.cr covers it through SQL
    private def compile_table_function(source : SQL::TableFunction, context : QueryContext) : {FromEntry, RowSource}
      name = source.name.value
      schema = source.schema.try(&.value)
      in_main = schema.nil? || schema.compare("main", case_insensitive: true).zero?
      cte = schema.nil? && context.ctes.try(&.find(name))
      if cte || (in_main && @session.named_source(name, schema))
        raise SQLError.new("'#{name}' is not a function")
      end
      lower = name.downcase
      known = Catalog.known?(lower) || lower.in?("json_each", "json_tree", "jsonb_each", "jsonb_tree")
      unless in_main && known
        full = schema ? "#{schema}.#{name}" : (@view_depth > 0 ? "main.#{name}" : name)
        raise SQLError.new("no such table: #{full}")
      end
      arguments = source.arguments.map { |argument| compile_expression(argument, context) }
      catalog_source(name, source.alias_name.try(&.value) || name, arguments)
    end

    # The files `pragma_table_info('t')` and its kind read. Which one an
    # argument leads to is known here for a constant; any other argument
    # stands for all files. For a foreign_key_check the run finds out
    # (`Session#rows_of_foreign_key_check`).
    # collar: none, only #catalog_source calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def note_function_read(name : String, arguments : Array(Expr)) : Nil
      argument, schema = {0, 1}.map { |position| arguments[position]?.as?(ConstantExpr).try(&.value.as?(String | Int64)).try(&.to_s) }
      if name == "foreign_key_check"
        ForeignKeyCheck.new(@session, argument, schema).note_files_read if arguments.empty? || argument
      elsif arguments.empty? || argument
        # The run of an optimize looks at every file, whatever schema is given.
        @session.note_pragma_read(name, argument, name == "optimize" ? nil : schema)
      else
        @session.note_pragma_read("table_list", nil, nil)
      end
    end

    # collar: none, only this class calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def catalog_source(display_name : String, alias_name : String, arguments : Array(Expr)) : {FromEntry, RowSource}
      name = display_name.downcase
      # C counts every table-valued function as a table of main.
      @session.note_main_read
      note_function_read(name.lchop("pragma_"), arguments) if name.starts_with?("pragma_")
      if name.in?("json_each", "json_tree")
        if arguments.size > 2
          raise SQLError.new("too many arguments on #{display_name}() - max 2")
        end
        slot = allocate_slot
        columns = JsonEachProducer::COLUMNS.map { |column_name| SourceColumn.new(column_name, ExpressionAffinity::Blob, Collation::Binary) }
        correlated = arguments.any? { |argument| !argument.constant? }
        producer = JsonEachProducer.new(arguments, recursive: name == "json_tree")
        entry = FromEntry.new(alias_name, slot, columns, nil, visible_column_count: JsonEachProducer::VISIBLE_COLUMN_COUNT,
          rowid_column: JsonEachProducer::ROWID_COLUMN, database: @session.database)
        return {entry, MaterializedSource.new(slot, producer, correlated).as(RowSource)}
      end
      raise UnsupportedSQL.new("JSON table function #{display_name} (milestone G6)") if name.in?("jsonb_each", "jsonb_tree")
      producer = Catalog.function_producer(name, arguments, @session) || raise SQLError.new("no such table: #{display_name}")
      slot = allocate_slot
      columns = Catalog.function_columns(name).map { |column_name| SourceColumn.new(column_name, ExpressionAffinity::Blob, Collation::Binary) }
      correlated = arguments.any? { |argument| !argument.constant? }
      {FromEntry.new(alias_name, slot, columns, nil, database: @session.database), MaterializedSource.new(slot, producer, correlated).as(RowSource)}
    end
  end

  # The recursive step's view of the queue row: copies the row the
  # RecursiveProducer set into this reference's own slot.
  class LinkedQueueSource < RowSource
    def initialize(@shared : QueueRowSource, @own : QueueRowSource)
    end

    def open(frame : Frame) : Nil
      @own.current = @shared.current
      @own.open(frame)
    end

    def advance(frame : Frame) : Bool
      @own.advance(frame)
    end
  end
end
