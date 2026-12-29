module Grant::SQLiteEngine::SQL
  abstract class Expression
    # The sub-expressions of a name, literal or parameter, shared: nothing
    # adds to it.
    NO_CHILDREN = [] of Expression

    # The sub-expressions, not entering subqueries.
    # collar: none, a tree of any shape; expression_children_spec.cr covers each kind that holds a name
    def children : Array(Expression)
      case node = self
      when UnaryOperation  then [node.operand] of Expression
      when BinaryOperation then [node.left, node.right] of Expression
      when LikeOperation
        list = [node.operand, node.pattern] of Expression
        if escape = node.escape
          list << escape
        end
        list
      when NullTest then [node.operand] of Expression
      when Between  then [node.operand, node.low, node.high] of Expression
      when InList   then [node.operand] + node.values
      when InSelect then [node.operand] of Expression
      when InTable  then [node.operand] of Expression
      when Cast     then [node.operand] of Expression
      when Collate  then [node.operand] of Expression
      when RowValue then node.elements
      when FunctionCall
        list = node.arguments.dup
        if filter = node.filter
          list << filter
        end
        list
      when CaseExpression
        list = [] of Expression
        if operand = node.operand
          list << operand
        end
        node.branches.each do |branch|
          list << branch.condition
          list << branch.result
        end
        if else_result = node.else_result
          list << else_result
        end
        list
      else
        NO_CHILDREN
      end
    end

    # Every column the expression names, in the order written. The parser has
    # told a name from a word of SQL, so a column `desc` is here and the DESC
    # of an index is not. A name in double quotes that is no column of the
    # table is a text to SQLite; only the caller knows the columns.
    # collar: none, a tree of any shape; expression_children_spec.cr covers each kind that holds a name
    def column_references : Array(ColumnReference)
      found = [] of ColumnReference
      waiting = [self] of Expression
      while node = waiting.pop?
        found << node if node.is_a?(ColumnReference)
        node.children.reverse_each { |child| waiting << child }
      end
      found
    end
  end
end
