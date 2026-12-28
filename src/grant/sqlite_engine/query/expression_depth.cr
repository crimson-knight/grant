module Grant::SQLiteEngine::Query
  class Compiler
    # sqlite3ResolveExprNames charges the entire expression while resolving
    # any contained SELECT. Sibling expressions get the same budget back.
    @enclosing_height = 0_u16

    # Resolves an expression within the height left by enclosing expressions.
    def resolve_expression(expression : SQL::Expression, context : QueryContext) : Expr
      height = @enclosing_height + expression.height
      if height > SQL::Limits::MAX_EXPRESSION_DEPTH
        raise SQLError.new("Expression tree is too large (maximum depth #{SQL::Limits::MAX_EXPRESSION_DEPTH})")
      end
      saved = @enclosing_height
      @enclosing_height = height.to_u16
      begin
        super
      ensure
        @enclosing_height = saved
      end
    end

    # The outermost SELECT itself is outside the nested SELECT budget.
    private def nested_queries : UInt16
      @query_depth > 0 ? (@query_depth - 1).to_u16 : 0_u16
    end

    protected def compile_query(statement : SQL::SelectStatement, parent : QueryContext?, ctes : CteScope?, use : QueryUse = QueryUse::Rows,
                                reader : QueryContext? = nil) : QueryPlan
      if @query_depth > SQL::Limits::MAX_EXPRESSION_DEPTH
        raise SQLError.new("VIEWs and/or subqueries nested too deep")
      end
      previous_def
    end
  end
end
