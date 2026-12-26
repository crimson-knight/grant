module Grant::SQLiteEngine::Query
  module ExpressionCompiler
    # The functions compiled apart from `ScalarFunctions`, all constant.
    CONSTANT_INLINE_FUNCTIONS = {"coalesce", "ifnull", "iif", "if", "likely", "unlikely", "likelihood", "subtype"}

    # sqlite3ExprIsConstant as parse.y asks it, before any name resolves: an
    # expression of literals, bound parameters, bare TRUE and FALSE, and
    # functions that always give the same result for them.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def parser_constant?(expression : SQL::Expression) : Bool
      case expression
      when SQL::Exists, SQL::ScalarSubquery, SQL::InSelect, SQL::InTable, SQL::Raise
        return false
      when SQL::ColumnReference
        # sqlite3ExprIdToTrueFalse: a quoted name stays a name.
        return expression.table.nil? && expression.column.text.downcase.in?("true", "false")
      when SQL::FunctionCall
        return false if expression.over || expression.over_name || expression.filter
        return false unless parser_constant_function?(expression.name.value, expression.arguments.size)
      when SQL::LikeOperation
        return false unless parser_constant_function?(expression.operator, expression.escape ? 3 : 2)
      when SQL::InList
        # The parser has already made `x IN ()` 0 and `x NOT IN ()` 1.
        return true if expression.values.empty?
      end
      children_of(expression).all? { |child| parser_constant?(child) }
    end

    # exprNodeIsConstantFunction: a scalar function the engine has, marked
    # SQLITE_FUNC_CONSTANT or SQLITE_FUNC_SLOCHNG. A function the
    # application registers carries neither mark.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def parser_constant_function?(name : String, count : Int32) : Bool
      return false if @session.user_function(name, count)
      lower = name.downcase
      return true if CONSTANT_INLINE_FUNCTIONS.includes?(lower)
      ScalarFunctions.accepts?(lower, count) && !ExpressionWalk::NONDETERMINISTIC.includes?(lower)
    end
  end
end
