module Grant::SQLiteEngine::Query
  class JournalCoding
    # The parts of a query that hold expressions.
    enum QueryPart : UInt8
      ResultColumns
      # A row of a VALUES after its first.
      LaterRows
      JoinTerms
      Where
      GroupBy
      Having
      OrderBy
      # The ORDER BY of a query that forms one group without a GROUP BY.
      OneGroupOrder

      # Whether a query over groups loads the columns that a query nested in
      # this part names. *grouped_by*: it has a GROUP BY, so it keeps its
      # rows until each group is complete (analyzeAggFuncArgs, AggInfo.aCol).
      # collar: none, both values of the flag for every part are in journal_computing_spec.cr
      def loads_columns?(grouped_by : Bool) : Bool
        case self
        when ResultColumns, Having then true
        when OrderBy               then grouped_by
        else                            false
        end
      end

      # Whether C looks for the aggregates of the query in this part
      # (sqlite3ExprAnalyzeAggList). It computes no other one.
      # collar: none, journal_computing_spec.cr covers it through whole statements
      def gathers_aggregates? : Bool
        result_columns? || having? || order_by? || one_group_order?
      end
    end

    # How much of an expression C generates code for, the least first. Only
    # what it generates code for can give the statement a journal.
    enum Computing : UInt8
      # Nothing, and its names are not looked up either.
      Skipped
      # Nothing. Its names are looked up, and a column of OLD that it names
      # is loaded.
      Names
      # The aggregates in it, and the columns it names once the query forms
      # groups: both are ready before C looks at the result.
      Gathered
      # All of it.
      Everything

      # What C computes in *part* of a query with this *use* (sqlite3Select,
      # selectInnerLoop):
      #
      # * An EXISTS only asks for a row. Its result columns are gathered and
      #   nothing more, unless they are *compared* with those of another
      #   SELECT by a UNION, INTERSECT or EXCEPT. Its ORDER BY is dropped
      #   once its names are known.
      # * A trigger's SELECT step computes its result columns. Its ORDER BY
      #   is dropped first.
      # * One group needs no order: the aggregates in its ORDER BY are all.
      # * An EXISTS and a value read no row of a VALUES after the first:
      #   those are gathered.
      # * Every other part, and every other query, is computed.
      # collar: none, every combination is compared with C in journal_computing_spec.cr
      def self.of(part : QueryPart, use : QueryUse, compared : Bool) : Computing
        if part.order_by? || part.one_group_order?
          return Names if use.exists?
          return Skipped if use.discarded?
          return Gathered if part.one_group_order?
        end
        return Gathered if part.later_rows? && !compared && (use.exists? || use.value?)
        return Gathered if part.result_columns? && !compared && use.exists?
        Everything
      end
    end

    # One SELECT being read: where its names are looked up (NameContext).
    class Scope
      # The query around it.
      getter outer : Scope?
      # How many queries it is inside, itself included.
      getter depth : UInt16
      getter clause : SQL::SelectClause?
      # The WITH clauses in reach of its FROM, the innermost last.
      getter list_of_with_clauses : Array(Array(SQL::CommonTableExpression))
      # What the entries of its FROM are, those of a plain `(a JOIN b)` too.
      getter list_of_sources = [] of SQL::TableSource
      # Whether C generates code for this query at all.
      getter? computed : Bool
      # The part being read.
      property part = QueryPart::ResultColumns
      # Whether an aggregate belongs to it, or it has a GROUP BY.
      property? grouped : Bool
      # The result columns by their aliases, each with its expression until
      # that is computed. Empty while the result columns are read.
      property aliases = {} of String => SQL::Expression?
      # The virtual columns that C loads if this query forms groups.
      getter list_of_loaded_columns = [] of {WriteTable, ColumnRule}

      # collar: none, only JournalCoding makes one; journal_computing_spec.cr covers it through whole statements
      def initialize(@outer : Scope?, @clause : SQL::SelectClause?, @list_of_with_clauses : Array(Array(SQL::CommonTableExpression)),
                     @computed : Bool)
        @depth = (@outer.try(&.depth) || 0_u16) + 1
        @grouped = grouped_by?
        @clause.try(&.from).try { |from| add_sources(from) }
      end

      # collar: none, only JournalCoding asks; journal_computing_spec.cr covers it through whole statements
      def grouped_by? : Bool
        @clause.try(&.group_by.empty?) == false
      end

      # collar: none, only JournalCoding asks; journal_computing_spec.cr covers it through whole statements
      def loads_columns? : Bool
        @part.loads_columns?(grouped_by?)
      end

      # Whether C may join a table of this query through an index it makes for
      # the statement (constructAutomaticIndex): two tables and an equality.
      # That index computes each virtual column the query names. C makes the
      # one table of an EXISTS in a WHERE part of the query around it
      # (existsToJoin). It also counts where C's planner decides otherwise.
      # collar: none, only JournalCoding asks; journal_computing_spec.cr covers it through whole statements
      def may_join_by_index? : Bool
        clause = @clause
        return false unless clause
        joined = @list_of_sources.size > 1 || @outer.try(&.part.where?) || false
        return true if clause.where.try { |where| equality?(where, joined) }
        joins_by_equality?(clause.from, joined)
      end

      # USING compares by equality. So does NATURAL, whose virtual columns all
      # count already (JournalCoding#joined_columns).
      # collar: none, only #may_join_by_index? asks; journal_computing_spec.cr covers it through whole statements
      private def joins_by_equality?(from : SQL::From?, joined : Bool) : Bool
        return false unless from
        from.items.any? do |from_item|
          source = from_item.source
          from_item.using || from_item.on.try { |condition| equality?(condition, joined) } ||
            (source.is_a?(SQL::NestedJoin) && joins_by_equality?(source.from, joined))
        end
      end

      # Whether *term* holds an equality that joins; IN with one value is one. The WHERE
      # of an EXISTS in it joins this query to the table of that one.
      # collar: none, only #may_join_by_index? asks; journal_computing_spec.cr covers it through whole statements
      private def equality?(term : SQL::Expression, joined : Bool) : Bool
        case term
        when SQL::Exists
          return term.query.cores.any? do |core|
            core.is_a?(SQL::SelectClause) && (core.where.try { |where| equality?(where, true) } || false)
          end
        when SQL::InList then return true if joined && term.values.size == 1
        when SQL::BinaryOperation
          operator = term.operator
          return true if joined && (operator.equal? || operator.double_equal? || operator.is? || operator.is_not_distinct_from?)
        end
        ParameterScan::Walker.children(term).any? { |child| equality?(child, joined) }
      end

      private def add_sources(from : SQL::From) : Nil
        from.items.each do |from_item|
          source = from_item.source
          if source.is_a?(SQL::NestedJoin) && source.alias_name.nil?
            add_sources(source.from)
          else
            @list_of_sources << source
          end
        end
      end
    end
  end
end
