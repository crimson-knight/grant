module Grant::SQLiteEngine::Query
  # When the values of an UPDATE's SET list can be computed. C computes them
  # in the update loop, where a subquery reads the rows as the ones written
  # before left them. That is certain for a subquery C runs once, and for one
  # it runs again for each row by reading one table itself. A view, a WITH
  # table, a subquery in FROM and a join may be read in place, or kept, or
  # read through an index C builds once: those are left unproven.
  class SetListReads
    enum Kind : UInt8
      # No write of the statement changes a value.
      Settled
      # Earlier writes count: compute each value when its row is written.
      Live
      # C's reading order is not worked out here.
      Unproven
    end

    def self.of(session : Session, table : WriteTable, statement : SQL::Update) : Kind
      reads = new(session, table, statement.table.alias_name.try(&.value) || table.name, statement.with_clause)
      statement.assignments.max_of? { |assignment| reads.kind_of(assignment.value) } || Kind::Settled
    end

    def initialize(@session : Session, @table : WriteTable, @table_name : String, @with_clause : SQL::WithClause?)
    end

    # The kind of one value: the least certain of its parts. A function call
    # is Live because it can fail, which C notices only once it has written
    # the rows before.
    def kind_of(value : SQL::Expression) : Kind
      own = case value
            when SQL::ColumnReference                                then kind_of_column(value)
            when SQL::ScalarSubquery, SQL::Exists, SQL::InSelect     then kind_of(value.query)
            when SQL::InTable, SQL::FunctionCall, SQL::LikeOperation then Kind::Live
            when SQL::BinaryOperation
              value.operator.extract? || value.operator.extract_text? ? Kind::Live : Kind::Settled
            else Kind::Settled
            end
      ParameterScan::Walker.children(value).reduce(own) { |kind, child| {kind, kind_of(child)}.max }
    end

    # A VIRTUAL column is its expression, computed where it is read.
    private def kind_of_column(value : SQL::ColumnReference) : Kind
      return Kind::Settled unless position = @table.table_info.column_index(value.column.value)
      return Kind::Settled unless @table.table_info.virtual_column?(position)
      expression = @table.list_of_columns[position].generated_expression
      # Columns that generate each other in a loop: the statement fails when it is prepared.
      return Kind::Settled if expression.nil? || @list_of_virtual_columns.includes?(position)
      @list_of_virtual_columns << position
      kind_of(expression).tap { @list_of_virtual_columns.delete(position) }
    end

    # The virtual columns whose expressions are being read.
    @list_of_virtual_columns = Set(Int32).new

    private def kind_of(query : SQL::SelectStatement) : Kind
      return Kind::Unproven if @with_clause
      # C runs a subquery that names no row once, when a value first needs it (OP_Once).
      return Kind::Live unless UniqueKeyTerm.query_reads_row?(@session, @table, @table_name, query, nil)
      reads_one_table?(query) ? Kind::Live : Kind::Unproven
    end

    # Whether C runs *query* for each row by reading the tables themselves:
    # one plain table, or several the statement leaves alone. An EXISTS or IN
    # inside it that reads the written table may become a join.
    private def reads_one_table?(query : SQL::SelectStatement) : Bool
      return true if reads_other_tables?(query)
      return false unless query.with_clause.nil? && query.cores.size == 1
      core = query.cores[0]
      return false unless core.is_a?(SQL::SelectClause) && core.windows.empty?
      if from = core.from
        return false unless from.items.size == 1 && table_of(from.items[0].source)
      end
      list_of_values(core, query).all? { |value| list_of_queries(value).all? { |inner, scalar| scalar ? reads_one_table?(inner) : reads_other_tables?(inner) } }
    end

    # Whether *query* reads plain tables only, none of them the written one.
    private def reads_other_tables?(query : SQL::SelectStatement) : Bool
      return false if query.with_clause
      query.cores.all? do |core|
        case core
        when SQL::SelectClause
          next false unless core.windows.empty?
          tables = core.from.try(&.items.map { |source_item| table_of(source_item.source) }) || [] of TableInfo?
          next false if tables.any? { |table| table.nil? || written?(table) }
          list_of_values(core, query).all? { |value| list_of_queries(value).all? { |inner, _| reads_other_tables?(inner) } }
        when SQL::ValuesClause
          core.rows.all?(&.all? { |value| list_of_queries(value).all? { |inner, _| reads_other_tables?(inner) } })
        else false
        end
      end
    end

    # The plain table *source* names, or nil for anything else.
    private def table_of(source : SQL::TableSource) : TableInfo?
      @session.table(source.name.value, source.schema.try(&.value)) if source.is_a?(SQL::TableReference)
    end

    private def written?(table : TableInfo) : Bool
      own = @table.table_info
      table.database.same?(own.database) && table.name.compare(own.name, case_insensitive: true) == 0
    end

    # Every expression of *core* and of the clauses around it.
    private def list_of_values(core : SQL::SelectClause, query : SQL::SelectStatement) : Array(SQL::Expression)
      list = [] of SQL::Expression
      core.columns.each { |column| list << column.expression if column.is_a?(SQL::ExpressionColumn) }
      core.from.try(&.items.each { |source_item| source_item.on.try { |condition| list << condition } })
      list.concat(core.group_by)
      {core.where, core.having, query.limit.try(&.count), query.limit.try(&.offset)}.each { |value| list << value if value }
      query.order_by.each { |term| list << term.expression }
      list
    end

    # The subqueries of *value*, not entering them, each with whether it is
    # a scalar subquery.
    private def list_of_queries(value : SQL::Expression, into = [] of {SQL::SelectStatement, Bool}) : Array({SQL::SelectStatement, Bool})
      case value
      when SQL::ScalarSubquery then into << {value.query, true}
      when SQL::Exists         then into << {value.query, false}
      when SQL::InSelect       then into << {value.query, false}
      when SQL::InTable
        source = SQL::TableReference.new(value.schema, value.table, nil, nil, false)
        core = SQL::SelectClause.new(SQL::DistinctMode::None, [] of SQL::ResultColumn, SQL::From.new([SQL::FromItem.new(nil, source, nil, nil)]),
          nil, [] of SQL::Expression, nil, [] of SQL::WindowDefinition)
        into << {SQL::SelectStatement.new(nil, [core] of SQL::SelectCore, [] of SQL::CompoundOperator, [] of SQL::OrderingTerm, nil), false}
      end
      ParameterScan::Walker.children(value).each { |child| list_of_queries(child, into) }
      into
    end
  end
end
