module Grant::SQLiteEngine::Query
  module ExpressionCompiler
    # The functions compiled apart from `ScalarFunctions`, all constant.
    CONSTANT_INLINE_FUNCTIONS = {"coalesce", "ifnull", "iif", "if", "likely", "unlikely", "likelihood", "subtype"}

    # sqlite3ExprIsConstant as parse.y asks it, before any name resolves: an
    # expression of literals, bound parameters, bare TRUE and FALSE, and
    # functions that always give the same result for them.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def parser_constant?(expression : SQL::Expression) : Bool
      node = InRules::Node::Operator
      stable = false
      case expression
      when SQL::Exists, SQL::ScalarSubquery, SQL::InSelect, SQL::InTable, SQL::Raise
        node = InRules::Node::Dependent
      when SQL::Literal, SQL::Parameter
        node = InRules::Node::Fixed
      when SQL::ColumnReference
        # sqlite3ExprIdToTrueFalse leaves quoted and qualified names alone.
        bare_boolean = expression.table.nil? && expression.column.text.downcase.in?("true", "false")
        node = bare_boolean ? InRules::Node::Fixed : InRules::Node::Dependent
      when SQL::FunctionCall
        node = InRules::Node::Call
        stable = !expression.over && !expression.over_name && !expression.filter &&
                 parser_constant_function?(expression.name.value, expression.arguments.size.to_u16)
      when SQL::LikeOperation
        node = InRules::Node::Call
        stable = parser_constant_function?(expression.operator, expression.escape ? 3_u16 : 2_u16)
      when SQL::InList
        # The empty list has already discarded its operand in parse.y.
        node = InRules::Node::Fixed if expression.values.empty?
      end
      inputs = (node.operator? || node.call?) && children_of(expression).all? { |child| parser_constant?(child) }
      InRules.constant?(node, inputs, stable, node.call? && @session.nondeterministic_like?(expression))
    end

    # exprNodeIsConstantFunction: a scalar function the engine has, marked
    # SQLITE_FUNC_CONSTANT or SQLITE_FUNC_SLOCHNG. A function the
    # application registers carries neither mark.
    # collar: none, only the compiler calls it; in_one_value_differential_spec.cr covers it through SELECT and writes
    private def parser_constant_function?(name : String, count : UInt16) : Bool
      return false if @session.user_function(name, count.to_i)
      lower = name.downcase
      return true if CONSTANT_INLINE_FUNCTIONS.includes?(lower)
      ScalarFunctions.accepts?(lower, count.to_i) && !ExpressionWalk::NONDETERMINISTIC.includes?(lower)
    end
  end
end
