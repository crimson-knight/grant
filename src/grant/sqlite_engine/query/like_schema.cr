module Grant::SQLiteEngine::Query
  class Session
    # sqlite3InitOne resolves stored expressions with the functions of
    # this connection. Registering LIKE leaves an already loaded schema
    # alone. Grant's per-table memoization can be cleared much more often.
    @main_schema_loaded = false

    # Records the first schema read, including DDL and PRAGMAs that need
    # the schema without referring to a table through name resolution.
    def load_schema_for(statement : SQL::Statement) : Nil
      return if @main_schema_loaded
      case statement
      when SQL::Pragma
        return unless PragmaFileAccess.compile_reads_schema?(statement.name.value)
      when SQL::Begin, SQL::Commit, SQL::Rollback, SQL::Savepoint, SQL::Release, SQL::Attach, SQL::Detach
        return
      end
      # Even a constant SELECT prepares with the schema loaded.
      check_like_schema(@database)
      @main_schema_loaded = true
    end

    # Reports the first invalid schema row. ALTER's rename functions
    # report an SQL error during validation, while a load reports CORRUPT.
    def check_like_schema(database : Database, renaming : Bool = false) : Nil
      return unless like_registered_again? && !writable_schema? && database.page_count > 0
      database.schema.list_of_entries.each do |entry|
        next unless entry.table? || entry.index?
        sql = entry.sql
        next unless sql && sql.downcase.includes?("like")
        context = prohibited_like_context(SQL::Parser.parse_schema(sql))
        next unless context
        reason = "non-deterministic functions prohibited in #{context}"
        if renaming
          raise SQLError.new("error in #{entry.object_type} #{entry.object_name}: #{reason}")
        end
        raise SQLError.new("malformed database schema (#{entry.object_name}) - #{reason}", 11)
      end
    end

    private def prohibited_like_context(statement : SQL::Statement?) : String?
      case statement
      when SQL::CreateTable
        statement.columns.each do |column|
          column.constraints.each do |constraint|
            if constraint.is_a?(SQL::GeneratedConstraint) && uses_like?(constraint.expression)
              return "generated columns"
            end
          end
        end
      when SQL::CreateIndex
        if (condition = statement.where) && uses_like?(condition)
          return "partial index WHERE clauses"
        end
        return "index expressions" if statement.columns.any? { |column| uses_like?(column.expression) }
      end
      nil
    end

    private def uses_like?(expression : SQL::Expression) : Bool
      return true if nondeterministic_like?(expression)
      ParameterScan::Walker.each_child(expression) { |child| return true if uses_like?(child) }
      false
    end
  end
end
