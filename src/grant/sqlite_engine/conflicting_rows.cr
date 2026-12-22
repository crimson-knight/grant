module Grant::SQLiteEngine
  # Tells which rows a UNIQUE index of an earlier Grant release let in and C's
  # reading of it refuses, for the error of the REINDEX that finds them.
  struct ConflictingRows
    def initialize(@table : TableDefinition, @layout : IndexLayout)
    end

    # What is said of the entries *left* and *right*, which have equal keys.
    # collar: none, it writes text; index_readings_spec.cr covers its forms through REINDEX
    def describe(left : Array(Value), right : Array(Value)) : String
      rows = @table.without_rowid? ? "" : "rows #{left.last?} and #{right.last?} have equal keys; "
      "(#{rows}an earlier Grant release let them in. List all with: #{query})"
    end

    # The query that lists every group of rows with equal keys. The `+` keeps
    # C from taking the groups from the index, which is in another order: on a
    # WITHOUT ROWID table it ignores NOT INDEXED.
    # collar: none, it writes text; index_readings_spec.cr runs the query it gives
    def query : String
      statement = @layout.entry.sql.try { |sql| SQL::Parser.parse_schema(sql) }
      index = statement.as?(SQL::CreateIndex)
      keys = @layout.list_of_key_positions.map_with_index do |position, term|
        next quoted(@table.list_of_columns[position].column_name) if position >= 0
        index.try(&.columns[term]?).try(&.expression.to_sql) || "NULL"
      end
      String.build do |io|
        io << "SELECT " << keys.join(", ") << ", count(*)"
        io << ", group_concat(rowid)" unless @table.without_rowid?
        io << " FROM " << quoted(@layout.entry.table_name) << " NOT INDEXED WHERE "
        keys.join(io, " AND ") { |key, inner| inner << key << " IS NOT NULL" }
        if where = index.try(&.where)
          io << " AND (" << where.to_sql << ')'
        end
        io << " GROUP BY "
        keys.each_with_index do |key, term|
          io << ", " if term > 0
          io << '+' << key << " COLLATE " << @layout.comparator.list_of_key_columns[term].collation.to_s.upcase
        end
        io << " HAVING count(*) > 1"
      end
    end

    private def quoted(name : String) : String
      %("#{name.gsub('"', "\"\"")}")
    end
  end
end
