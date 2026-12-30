module Grant::SQLiteEngine::Query
  # When the planner may read a table through a partial index
  # (whereUsablePartialIndex): every AND term of the index's WHERE must be
  # implied by some WHERE term of the query, where implied means
  # sqlite3ExprImpliesExpr's cases: the same expression, one side of an OR,
  # or `x IS NOT NULL` after a comparison that is false or NULL when x is
  # NULL (exprImpliesNotNull).
  module PartialIndexUse
    # The WHERE of each partial index, parsed once per CREATE INDEX text.
    @@where_by_sql = {} of String => SQL::Expression?
    @@lock = Mutex.new

    def self.where_of(layout : IndexLayout) : SQL::Expression?
      sql = layout.entry.sql
      return unless sql && layout.partial?
      @@lock.synchronize do
        return @@where_by_sql[sql] if @@where_by_sql.has_key?(sql)
        statement = SQL::Parser.parse_schema(sql)
        @@where_by_sql[sql] = statement.is_a?(SQL::CreateIndex) ? statement.where : nil
      end
    end

    # Whether some term of *terms* lets the planner use the partial index
    # *layout* on the table *entry* reads.
    def self.usable?(layout : IndexLayout, entry : FromEntry, terms : Array(Expr)) : Bool
      where = where_of(layout)
      return false unless where
      table = entry.table
      return false unless table
      conjuncts(where).all? do |part|
        terms.any? { |term| implies?(term, part, entry, table) }
      end
    end

    # Whether the partial index *layout* is out of the question: some AND
    # term of its WHERE has no term in *terms* that may imply it. INDEXED BY
    # such an index has no plan.
    def self.never_usable?(layout : IndexLayout, entry : FromEntry, terms : Array(Expr)) : Bool
      where = where_of(layout)
      table = entry.table
      return false unless where && table
      conjuncts(where).any? do |part|
        terms.none? { |term| may_imply?(term, part, entry, table) }
      end
    end

    # False when C certainly finds no proof of *part* in *term*, and true
    # for every form these rules do not settle:
    #
    # - An OR has to imply the part in both arms. A constant arm may drop out.
    # - A term that reads no column of the part says nothing about it.
    # - An OR in the index is implied through one of its arms.
    # - `column` and `column IS NULL` are implied by themselves alone.
    # - `column IS NOT NULL` is not implied by IS, IS NOT or a NULL test.
    # - `column < 5` is implied by the same comparison with the same literal.
    #   Inside an OR any operator may do, since C joins `= 5 OR < 5` to `<= 5`.
    private def self.may_imply?(term : Expr, part : SQL::Expression, entry : FromEntry, table : TableInfo, inside_or : Bool = false) : Bool
      return true if same?(term, part, entry, table)
      if term.is_a?(LogicalExpr) && !term.conjunction?
        return {term.left, term.right}.all? do |arm|
          ExpressionWalk.constant_term?(arm) ||
            ExpressionWalk.conjuncts(arm).any? { |arm_term| may_imply?(arm_term, part, entry, table, inside_or: true) }
        end
      end
      columns = columns_in(part, table)
      return true if columns.nil? || columns.empty?
      return false unless reads_any?(term, columns, entry)
      if part.is_a?(SQL::BinaryOperation) && part.operator.or?
        return may_imply?(term, part.left, entry, table, inside_or) || may_imply?(term, part.right, entry, table, inside_or)
      end
      return true unless term.is_a?(ComparisonExpr) || term.is_a?(InListExpr) || term.is_a?(NullTestExpr) ||
                         term.is_a?(ColumnExpr) || term.is_a?(RowidExpr)
      return false if part.is_a?(SQL::ColumnReference)
      if operand = null_operand(part)
        return !operand.is_a?(SQL::ColumnReference)
      end
      if operand = not_null_operand(part)
        return true unless operand.is_a?(SQL::ColumnReference)
        return !(term.is_a?(NullTestExpr) || (term.is_a?(ComparisonExpr) && term.operator.null_safe?))
      end
      may_repeat_comparison?(term, part, columns, entry, inside_or)
    end

    # Whether *term* compares the column of `column OP literal` with that
    # literal, on either side; true for a part of another form.
    private def self.may_repeat_comparison?(term : Expr, part : SQL::Expression, columns : Array(Int32), entry : FromEntry,
                                            any_operator : Bool) : Bool
      return true unless part.is_a?(SQL::BinaryOperation) && part.left.is_a?(SQL::ColumnReference)
      operator = comparison_for(part.operator)
      literal = part.right
      return true unless operator && literal.is_a?(SQL::Literal) && settled_literal?(literal)
      return false unless term.is_a?(ComparisonExpr)
      { {term.left, term.operator, term.right}, {term.right, term.operator.commuted, term.left} }.any? do |(column, found, constant)|
        ExpressionWalk.column_of(column, entry) == columns.first && (any_operator || found == operator) &&
          constant.is_a?(ConstantExpr) && literal_equal?(constant.value, literal)
      end
    end

    # A literal `literal_equal?` recognizes in every spelling of a query.
    private def self.settled_literal?(literal : SQL::Literal) : Bool
      kind = literal.kind
      kind.string? || kind.float? || (kind.integer? && NumericText.atoi64(literal.text).code == 0)
    end

    # The columns *part* names; nil when it calls a function. A name that is
    # no column is a constant (TRUE, FALSE or a text in double quotes) or the
    # rowid of a table without an alias for it.
    private def self.columns_in(part : SQL::Expression, table : TableInfo, into = [] of Int32) : Array(Int32)?
      return if part.is_a?(SQL::FunctionCall)
      if part.is_a?(SQL::ColumnReference)
        name = part.column.value
        column = table.column_index(name)
        column ||= table.rowid_alias if RowidName.rowid?(table, name)
        into << column if column
      end
      part.children.each { |child| return unless columns_in(child, table, into) }
      into
    end

    private def self.reads_any?(expression : Expr, columns : Array(Int32), entry : FromEntry) : Bool
      column = ExpressionWalk.column_of(expression, entry)
      return true if column && columns.includes?(column)
      return true if expression.is_a?(SubqueryExpr) && expression.list_of_outer_slots.includes?(entry.slot)
      expression.each_child { |child| return true if reads_any?(child, columns, entry) }
      false
    end

    private def self.conjuncts(expression : SQL::Expression, into = [] of SQL::Expression) : Array(SQL::Expression)
      if expression.is_a?(SQL::BinaryOperation) && expression.operator.and?
        conjuncts(expression.left, into)
        conjuncts(expression.right, into)
      else
        into << expression
      end
      into
    end

    # sqlite3ExprImpliesExpr(term, part).
    def self.implies?(term : Expr, part : SQL::Expression, entry : FromEntry, table : TableInfo) : Bool
      return true if same?(term, part, entry, table)
      if part.is_a?(SQL::BinaryOperation) && part.operator.or?
        return implies?(term, part.left, entry, table) || implies?(term, part.right, entry, table)
      end
      if operand = not_null_operand(part)
        return implies_not_null?(term, operand, entry, table, false)
      end
      false
    end

    # The operand of `x IS NOT NULL` / `x NOTNULL` (TK_NOTNULL after
    # binaryToUnaryIfNull), or nil.
    private def self.not_null_operand(part : SQL::Expression) : SQL::Expression?
      if part.is_a?(SQL::NullTest)
        return part.operand unless part.form.is_null_keyword?
      elsif part.is_a?(SQL::BinaryOperation) && (part.operator.is_not? || part.operator.is_distinct_from?) && null_literal?(part.right)
        return part.left
      end
      nil
    end

    private def self.null_operand(part : SQL::Expression) : SQL::Expression?
      if part.is_a?(SQL::NullTest)
        return part.operand if part.form.is_null_keyword?
      elsif part.is_a?(SQL::BinaryOperation) && (part.operator.is? || part.operator.is_not_distinct_from?) && null_literal?(part.right)
        return part.left
      end
      nil
    end

    private def self.null_literal?(expression : SQL::Expression) : Bool
      expression.is_a?(SQL::Literal) && expression.kind.null?
    end

    # exprImpliesNotNull: *term* is false or NULL whenever *operand* is NULL.
    private def self.implies_not_null?(term : Expr, operand : SQL::Expression, entry : FromEntry, table : TableInfo,
                                       seen_not : Bool) : Bool
      return true if same?(term, operand, entry, table)
      case term
      when InListExpr
        implies_not_null?(term.operand, operand, entry, table, true)
      when LogicalExpr
        return false unless term.between?
        return false if seen_not
        low = term.left.as?(ComparisonExpr)
        high = term.right.as?(ComparisonExpr)
        return false unless low && high
        return true if implies_not_null?(low.right, operand, entry, table, true) || implies_not_null?(high.right, operand, entry, table, true)
        implies_not_null?(low.left, operand, entry, table, true)
      when ComparisonExpr
        return false if term.operator.is? || term.operator.is_not?
        implies_not_null?(term.right, operand, entry, table, true) || implies_not_null?(term.left, operand, entry, table, true)
      when ArithmeticExpr, ConcatExpr, BitwiseExpr
        children = term.children
        return false unless children.size == 2
        implies_not_null?(children[1], operand, entry, table, true) || implies_not_null?(children[0], operand, entry, table, true)
      when NotExpr, BitNotExpr
        implies_not_null?(term.children.first, operand, entry, table, true)
      when CollateExpr, UnaryPlusExpr, NegateExpr
        implies_not_null?(term.children.first, operand, entry, table, seen_not)
      else
        false
      end
    end

    private def self.comparison_for(operator : SQL::BinaryOperator) : ComparisonOperator?
      case operator
      when .equal?, .double_equal?      then ComparisonOperator::Equal
      when .not_equal?, .less_greater?  then ComparisonOperator::NotEqual
      when .less?                       then ComparisonOperator::Less
      when .less_or_equal?              then ComparisonOperator::LessOrEqual
      when .greater?                    then ComparisonOperator::Greater
      when .greater_or_equal?           then ComparisonOperator::GreaterOrEqual
      when .is?, .is_not_distinct_from? then ComparisonOperator::Is
      when .is_not?, .is_distinct_from? then ComparisonOperator::IsNot
      end
    end

    # sqlite3ExprCompare(term, part) == 0 for the forms a partial index's
    # WHERE takes: columns of the table, literals, NULL tests and
    # comparisons of those.
    def self.same?(term : Expr, part : SQL::Expression, entry : FromEntry, table : TableInfo) : Bool
      case part
      when SQL::ColumnReference
        return false if part.schema
        if qualifier = part.table
          return false unless qualifier.value.compare(table.name, case_insensitive: true) == 0
        end
        position = table.column_index(part.column.value)
        if position
          return term.is_a?(ColumnExpr) && term.slot == entry.slot && term.column == position
        end
        term.is_a?(RowidExpr) && term.slot == entry.slot && RowidName.rowid?(table, part.column.value)
      when SQL::Literal
        return false unless term.is_a?(ConstantExpr)
        literal_equal?(term.value, part)
      when SQL::NullTest, SQL::BinaryOperation
        if operand = not_null_operand(part)
          return null_test_on?(term, operand, entry, table, negated: true)
        end
        if operand = null_operand(part)
          return null_test_on?(term, operand, entry, table, negated: false)
        end
        return false unless part.is_a?(SQL::BinaryOperation)
        operator = comparison_for(part.operator)
        return false unless operator && term.is_a?(ComparisonExpr) && term.operator == operator
        same?(term.left, part.left, entry, table) && same?(term.right, part.right, entry, table)
      else
        false
      end
    end

    private def self.null_test_on?(term : Expr, operand : SQL::Expression, entry : FromEntry, table : TableInfo, negated : Bool) : Bool
      if term.is_a?(NullTestExpr)
        return term.negated? == negated && same?(term.operand, operand, entry, table)
      end
      if term.is_a?(ComparisonExpr) && term.operator == (negated ? ComparisonOperator::IsNot : ComparisonOperator::Is)
        right = term.right
        return right.is_a?(ConstantExpr) && right.value.nil? && same?(term.left, operand, entry, table)
      end
      false
    end

    # A literal of the index's WHERE and a constant of the query are the
    # same token (TK_INTEGER and TK_STRING compare by text in C, so 1 and
    # '1' differ, as do 1 and 1.0).
    private def self.literal_equal?(value : Value, literal : SQL::Literal) : Bool
      kind = literal.kind
      case value
      when Nil     then kind.null?
      when Int64   then kind.integer? && NumericText.atoi64(literal.text).value == value && NumericText.atoi64(literal.text).code == 0
      when Float64 then kind.float? && NumericText.ato_f(literal.text).value == value
      when String  then kind.string? && SQL::Parser.dequote(literal.text) == value
      else              false
      end
    end
  end
end
