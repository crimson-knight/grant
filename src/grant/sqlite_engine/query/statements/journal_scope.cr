module Grant::SQLiteEngine::Query
  class JournalCoding
    # How much of an expression C generates code for. Its names are resolved
    # in every case, which is what tells the OLD columns a program reads.
    enum Computing : UInt8
      # Its names alone: a query's result nobody uses.
      Names
      # The aggregate and window functions, which fill their registers
      # before the result is read: the result columns of an EXISTS.
      Functions
      # Those, and every column named: a query that groups or sorts its rows
      # loads the columns first.
      FunctionsAndColumns
      # All of it.
      Everything

      def columns? : Bool
        self >= FunctionsAndColumns
      end
    end

    # What becomes of the rows a query gives.
    enum QueryUse : UInt8
      # Every row is read.
      Rows
      # A scalar subquery.
      OneRow
      # An EXISTS: C drops its ORDER BY, and the result columns of most
      # queries.
      Exists
      # A SELECT that is a trigger's step (SRT_Discard).
      Discarded
      # A subquery in FROM: each result column is computed where it is read.
      WhereRead

      # Whether C cuts the query's LIMIT to 1.
      def takes_one_row? : Bool
        one_row? || exists?
      end
    end

    # One column of a query's result: an expression, or the column of a
    # source that `*` stands for.
    alias ResultValue = SQL::Expression | {Source, UInt32}

    # Where the names of one query's expressions are looked up (NameContext):
    # what its FROM reads, then the queries around it.
    class Scope
      getter outer : Scope?
      getter list_of_sources = [] of Source
      # The names that WHERE, GROUP BY, HAVING and ORDER BY may use for the
      # result columns; empty while anything else is read.
      property list_of_aliases = [] of SQL::ResultColumn
      # What the WINDOW clause defines.
      getter list_of_windows : Array(SQL::WindowDefinition)
      # The WITH clauses in reach, the innermost last.
      getter list_of_with_clauses : Array(Array(SQL::CommonTableExpression))
      # Whether NEW and OLD are rows here.
      getter? in_trigger : Bool
      # Whether C generates code for the part of the query being read. It
      # generates none for an ORDER BY it drops.
      property? coded : Bool

      def initialize(@outer : Scope?, @list_of_windows : Array(SQL::WindowDefinition),
                     @list_of_with_clauses : Array(Array(SQL::CommonTableExpression)), @in_trigger : Bool, @coded : Bool)
      end

      # Whether *reference* names a column of a source here.
      def finds?(reference : SQL::ColumnReference) : Bool
        @list_of_sources.any?(&.holds?(reference))
      end
    end

    # One entry of a FROM, under the name its columns go by.
    class Source
      getter source_name : String
      protected setter source_name
      getter list_of_column_names : Array(String)
      # A table that has VIRTUAL columns, which are computed where they are read.
      getter table : WriteTable?
      # A subquery's, view's or WITH table's result, one list of columns for
      # each SELECT it joins, where its columns are computed only as they
      # are read.
      getter list_of_results : Array({Scope, Array(ResultValue)})
      # Whether every column that is named is computed, whatever is done
      # with it: C cannot merge a query with a LIMIT into the one around it.
      getter? kept_apart : Bool

      def initialize(@source_name : String, @list_of_column_names : Array(String), @table : WriteTable? = nil, @table_info : TableInfo? = nil,
                     @list_of_results = [] of {Scope, Array(ResultValue)}, @kept_apart : Bool = false)
        @list_of_computed = Set(UInt32).new
        @positions = {} of String => UInt32
        @list_of_column_names.each_with_index do |column_name, position|
          @positions[SQL::Name.key(column_name)] ||= position.to_u32
        end
      end

      # The same rows under another name.
      def renamed(source_name : String) : Source
        source = dup
        source.source_name = source_name
        source
      end

      def named?(qualifier : SQL::Name?) : Bool
        qualifier.nil? || qualifier.same?(@source_name)
      end

      # Returns the first matching position, including expanded SELECT lists.
      def position(column_name : String) : UInt32?
        @positions[SQL::Name.key(column_name)]?
      end

      # Whether *reference* names a column of this source, or its rowid.
      def holds?(reference : SQL::ColumnReference) : Bool
        named?(reference.table) && names?(reference.column.value)
      end

      # Whether *column_name* is a column here, or the rowid.
      def names?(column_name : String, place : UInt32? = position(column_name)) : Bool
        table_info = @table_info
        !place.nil? || (!table_info.nil? && !table_info.without_rowid? && RowidName.rowid?(table_info, column_name))
      end

      # Marks the column at *position* as computed. False when it was.
      def computes?(position : UInt32) : Bool
        return false if position >= @list_of_column_names.size
        @list_of_computed.add?(position)
      end
    end
  end
end
