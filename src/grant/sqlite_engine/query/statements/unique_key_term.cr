module Grant::SQLiteEngine::Query
  # One AND term of a WHERE that sets a column of the written table equal to
  # a value no row of the table decides: what C's planner needs to see that
  # a write names one row (whereScanNext with WO_EQ and WO_IS).
  struct UniqueKeyTerm
    # The column's position, -1 for the rowid.
    getter position : Int32
    # `IS` or `IS NOT DISTINCT FROM`, which finds NULLs too (WO_IS).
    getter? is : Bool
    # The collation the comparison uses, nil for one the engine lacks.
    getter collation : Collation?

    def initialize(@position : Int32, @is : Bool, @collation : Collation?, @affinity_fits : Bool)
    end

    # Whether an index that orders the column with *collation* finds the
    # rows the term accepts.
    def serves?(collation : Collation) : Bool
      @affinity_fits && @collation == collation
    end

    # The terms of *where*, for a write of *table* under the name *reference*
    # gives it. In a trigger, NEW and OLD are rows of *trigger_table*; it is
    # nil in a view's trigger and outside one. *with_clause* is the write's:
    # its tables hide the schema's.
    def self.list(session : Session, table : WriteTable, reference : SQL::QualifiedTable, where : SQL::Expression,
                  trigger_table : WriteTable? = nil, with_clause : SQL::WithClause? = nil) : Array(UniqueKeyTerm)
      reader = Reader.new(session, table, reference.alias_name.try(&.value) || table.name, trigger_table, with_clause)
      reader.condition(where) unless reader.always_false?(where)
      reader.list_of_terms
    end

    # Whether *value* is a column of NEW or OLD.
    def self.trigger_row?(value : SQL::ColumnReference) : Bool
      qualifier = value.table
      return false unless qualifier
      qualifier.same?("new") || qualifier.same?("old")
    end

    # Reads the terms out of one WHERE.
    private class Reader
      # A table a subquery reads, under the name its columns go by there.
      private record InnerTable, name : String, table_info : TableInfo

      getter list_of_terms = [] of UniqueKeyTerm

      def initialize(@session : Session, @table : WriteTable, @table_name : String, @trigger_table : WriteTable?,
                     @with_clause : SQL::WithClause?)
      end

      # sqlite3WhereSplit and exprAnalyze.
      def condition(where : SQL::Expression) : Nil
        case where = without_hint(where)
        when SQL::BinaryOperation
          case where.operator
          when .and?
            condition(where.left)
            condition(where.right)
          when .equal?, .double_equal?      then equality(where.left, where.right, is: false)
          when .is?, .is_not_distinct_from? then equality(where.left, where.right, is: true) unless null_or_truth?(where.right)
          end
        when SQL::InList
          # The parser turns `x IN (constant)` into `x = +constant`.
          value = where.values.first?
          return if where.negated || value.nil? || where.values.size > 1 || where.operand.is_a?(SQL::RowValue) || !constant?(value)
          equality(where.operand, SQL::UnaryOperation.new(SQL::UnaryOperator::Plus, value), is: false)
        end
      end

      # Whether C may turn *where* into 0 (sqlite3ExprSimplifiedAndOr), which
      # leaves no term to find a row by. Any constant but a true one counts:
      # taking a WHERE for false gives the write a journal it may do without.
      def always_false?(where : SQL::Expression) : Bool
        if where.is_a?(SQL::BinaryOperation)
          return always_false?(where.left) || always_false?(where.right) if where.operator.and?
          return always_false?(where.left) && always_false?(where.right) if where.operator.or?
        end
        return false if where.is_a?(SQL::Literal) && where.kind.integer? && (where.to_sql.to_i64? || 0_i64) != 0
        return false if where.is_a?(SQL::ColumnReference) && where.column.text.downcase == "true"
        constant?(where)
      end

      private def equality(left : SQL::Expression, right : SQL::Expression, is : Bool) : Nil
        if left.is_a?(SQL::RowValue) && right.is_a?(SQL::RowValue)
          left.elements.zip?(right.elements) { |one, other| equality(one, other, is) if other }
          return
        end
        collation = explicit_collation(left) || explicit_collation(right) || implicit_collation(left) || implicit_collation(right) || "BINARY"
        {({left, right}), ({right, left})}.each do |column, value|
          # A key inside likely() is none C searches by.
          while column.is_a?(SQL::Collate)
            column = column.operand
          end
          next unless column.is_a?(SQL::ColumnReference) && (position = own_position(column)) && !reads_row?(value, [] of InnerTable)
          @list_of_terms << UniqueKeyTerm.new(position, is, Collation.named?(collation), affinity_fits?(position, value))
        end
      end

      # sqlite3ExprSkipCollateAndLikely.
      private def without_hint(value : SQL::Expression) : SQL::Expression
        loop do
          case value
          when SQL::Collate then value = value.operand
          when SQL::FunctionCall
            return value unless value.name.value.downcase.in?("likely", "unlikely", "likelihood") && (first = value.arguments.first?)
            value = first
          else return value
          end
        end
      end

      # The operands that make `IS` a test of its own: `IS NULL` (TK_ISNULL)
      # and `IS TRUE` (TK_TRUTH).
      private def null_or_truth?(value : SQL::Expression) : Bool
        case value
        when SQL::Literal         then value.kind.null?
        when SQL::ColumnReference then truth?(value) && own_position(value).nil?
        else                           false
        end
      end

      # TRUE or FALSE, which a column of that name comes before.
      private def truth?(value : SQL::ColumnReference) : Bool
        value.table.nil? && value.column.text.downcase.in?("true", "false")
      end

      # The position of the written table's column *value* names, -1 for the
      # rowid, or nil when it names something else.
      private def own_position(value : SQL::ColumnReference) : Int32?
        qualifier = value.table
        return if qualifier && !qualifier.same?(@table_name)
        name = value.column.value
        position = @table.table_info.column_index(name)
        return position == @table.rowid_alias ? -1 : position if position
        -1 if !@table.without_rowid? && RowidName.rowid?(@table.table_info, name)
      end

      # WhereTerm.prereqRight: *value* reads the row being looked for.
      # *list_of_inner* holds the tables of the subqueries around it.
      private def reads_row?(value : SQL::Expression, list_of_inner : Array(InnerTable)) : Bool
        case value
        when SQL::ColumnReference then return !inner?(value, list_of_inner) && !own_position(value).nil?
        when SQL::Exists          then return query_reads_row?(value.query, list_of_inner)
        when SQL::ScalarSubquery  then return query_reads_row?(value.query, list_of_inner)
        when SQL::InSelect        then return true if query_reads_row?(value.query, list_of_inner)
        when SQL::InList          then return false if value.values.empty?                 # The parser drops x of `x IN ()`.
        when SQL::BinaryOperation then return true if ExpressionWalker.always_true?(value) # `x OR 1` reads no file of x; the journal it gets is one too many.
        end
        ExpressionWalker.children(value).any? { |child| reads_row?(child, list_of_inner) }
      end

      private def inner?(value : SQL::ColumnReference, list_of_inner : Array(InnerTable)) : Bool
        qualifier = value.table
        name = value.column.value
        list_of_inner.any? do |inner|
          next qualifier.same?(inner.name) if qualifier
          !inner.table_info.column_index(name).nil? || (!inner.table_info.without_rowid? && RowidName.rowid?(inner.table_info, name))
        end
      end

      # A subquery over anything but plain tables counts as reading the row,
      # which gives the write a journal it may do without.
      private def query_reads_row?(query : SQL::SelectStatement, list_of_inner : Array(InnerTable)) : Bool
        return true if query.with_clause
        query.cores.any? do |core|
          case core
          when SQL::SelectClause
            next true unless core.windows.empty? && (list = inner_tables(core.from))
            list += list_of_inner
            list_of_values = core.columns.compact_map { |column| column.expression if column.is_a?(SQL::ExpressionColumn) }
            list_of_values.concat(core.group_by).concat(query.order_by.map(&.expression))
            list_of_values.concat([core.where, core.having].compact)
            core.from.try { |from| list_of_values.concat(from.items.compact_map(&.on)) }
            list_of_values.any? { |value| reads_row?(value, list) }
          when SQL::ValuesClause
            core.rows.any?(&.any? { |value| reads_row?(value, list_of_inner) })
          else true
          end
        end
      end

      # The plain tables *from* reads, or nil when it reads something else.
      private def inner_tables(from : SQL::From?) : Array(InnerTable)?
        list = [] of InnerTable
        from.try &.items.each do |source_item|
          source = source_item.source
          return unless source.is_a?(SQL::TableReference)
          return if @with_clause.try(&.tables.any?(&.name.same?(source.name.value)))
          table_info = @session.named_source(source.name.value, source.schema.try(&.value)).as?(TableInfo)
          return unless table_info
          list << InnerTable.new(source.alias_name.try(&.value) || source.name.value, table_info)
        end
        list
      end

      # sqlite3ExprIsConstant as the parser asks it, before names resolve.
      private def constant?(value : SQL::Expression) : Bool
        case value
        when SQL::Literal
          return !value.kind.current_time? && !value.kind.current_date? && !value.kind.current_timestamp?
        when SQL::ColumnReference then return truth?(value)
        when SQL::BinaryOperation then return false if value.operator.extract? || value.operator.extract_text?
        when SQL::FunctionCall, SQL::LikeOperation, SQL::Raise, SQL::Exists, SQL::ScalarSubquery, SQL::InSelect, SQL::InTable
          return false
        end
        ExpressionWalker.children(value).all? { |child| constant?(child) }
      end

      # The COLLATE operator that decides *value*'s collation (EP_Collate).
      private def explicit_collation(value : SQL::Expression) : String?
        return value.collation.value if value.is_a?(SQL::Collate)
        ExpressionWalker.children(value).each do |child|
          explicit_collation(child).try { |collation| return collation }
        end
        nil
      end

      # The collation of the column *value* is, through + and CAST. The one
      # of a view's NEW or OLD column is not worked out: its name is empty,
      # which serves no index.
      private def implicit_collation(value : SQL::Expression) : String?
        case value
        when SQL::Cast then implicit_collation(value.operand)
        when SQL::UnaryOperation
          implicit_collation(value.operand) if value.operator.plus?
        when SQL::ColumnReference
          position = own_position(value)
          return @table.table_info.list_of_collations[position].to_s if position && position >= 0
          return if position || !UniqueKeyTerm.trigger_row?(value)
          trigger_table = @trigger_table
          return "" unless trigger_table
          position = trigger_table.table_info.column_index(value.column.value)
          trigger_table.table_info.list_of_collations[position].to_s if position && position != trigger_table.rowid_alias
        end
      end

      # sqlite3IndexAffinityOk: the affinity the comparison applies leaves
      # the column's own order in use.
      private def affinity_fits?(position : Int32, value : SQL::Expression) : Bool
        return true if position < 0
        column = @table.table_info.list_of_affinities[position]
        affinity = value_affinity(value)
        return false unless affinity
        case ValueSemantics.comparison_affinity(column, affinity)
        when .none?, .blob? then true
        when .text?         then column.text?
        else                     !column.none? && !column.blob? && !column.text?
        end
      end

      # sqlite3ExprAffinity of *value*, or nil for a subquery's, which is not
      # worked out.
      private def value_affinity(value : SQL::Expression) : ExpressionAffinity?
        case value
        when SQL::Collate        then value_affinity(value.operand)
        when SQL::ScalarSubquery then nil
        when SQL::Cast
          ExpressionAffinity.from(Affinity.from_declared_type(value.type_name.try(&.words.map(&.value).join(' ')) || ""))
        when SQL::ColumnReference then rowid_of_trigger_table?(value) ? ExpressionAffinity::Integer : ExpressionAffinity::None
        else                           ExpressionAffinity::None
        end
      end

      # The rowid is the one column of NEW and OLD with an affinity.
      private def rowid_of_trigger_table?(value : SQL::ColumnReference) : Bool
        trigger_table = @trigger_table
        return false if trigger_table.nil? || trigger_table.without_rowid? || !UniqueKeyTerm.trigger_row?(value)
        position = trigger_table.table_info.column_index(value.column.value)
        position ? position == trigger_table.rowid_alias : RowidName.rowid?(trigger_table.table_info, value.column.value)
      end
    end
  end
end
