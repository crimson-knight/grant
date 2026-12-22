module Grant::SQLiteEngine::Query
  # As in C, DROP COLUMN first puts each name in double quotes that
  # names no column, and so stands for its text, in single quotes (alter.c,
  # renameFixQuotes). Reading the changed schema then takes it for a text, and
  # not for the missing column it would name.
  class SchemaAlteration
    # Edits the CREATE of every table and index of the database that holds
    # such a text in a CHECK, a generated column or an index.
    # collar: none, #perform reaches it; table_check_differential_spec.cr covers it through DROP COLUMN
    private def put_texts_in_single_quotes : Nil
      edited = {} of {String, String} => String
      database.schema.list_of_entries.each do |entry|
        sql = entry.sql
        next unless entry.table? || entry.index?
        next if sql.nil? || !sql.includes?('"') || virtual_table?(sql)
        next unless (table = @session.table(entry.table_name, @schema_name))
        texts = double_quoted_texts(sql, table)
        edited[{entry.object_type, entry.object_name}] = in_single_quotes(sql, texts) unless texts.empty?
      end
      return if edited.empty?
      database.rewrite_schema_rows do |record|
        type, name = record[0]?, record[1]?
        next unless type.is_a?(String) && name.is_a?(String) && (new_sql = edited[{type, name}]?)
        [type, name, record[2]?, record[3]?, new_sql] of Value
      end
      @session.reset_schema
    end

    # Whether *sql* makes a virtual table, whose arguments are its module's to
    # read (renameFixQuotes leaves out `create virtual%`).
    # collar: none, a yes or no without bounds; table_check_differential_spec.cr covers both through DROP COLUMN
    private def virtual_table?(sql : String) : Bool
      SQL::Name.same?(sql[0, 14], "create virtual")
    end

    # The names in double quotes in *sql*, the CREATE of *table* or of an index
    # of it, that name no column of it.
    # collar: none, #perform reaches it; table_check_differential_spec.cr covers it through DROP COLUMN
    private def double_quoted_texts(sql : String, table : TableInfo) : Array(SQL::Name)
      expressions = [] of SQL::Expression
      case statement = SQL::Parser.parse_schema(sql)
      when SQL::CreateTable
        expressions.concat(CheckTableDefinition.checks_of(statement))
        statement.columns.each do |column|
          column.constraints.each { |constraint| expressions << constraint.expression if constraint.is_a?(SQL::GeneratedConstraint) }
        end
      when SQL::CreateIndex
        # In single quotes, a text that is a whole term would name a column.
        statement.columns.each { |term| expressions << term.expression unless names_a_column?(term.expression) }
        statement.where.try { |where| expressions << where }
      end
      expressions.flat_map(&.column_references).compact_map do |reference|
        name = reference.column
        next if reference.table || !name.text.starts_with?('"') || table.column_index(name.value) || RowidName.rowid?(table, name.value)
        name
      end
    end

    # Whether *expression* is a name alone, with any COLLATE.
    # collar: none, a yes or no without bounds; table_check_differential_spec.cr covers both through DROP COLUMN
    private def names_a_column?(expression : SQL::Expression) : Bool
      while expression.is_a?(SQL::Collate)
        expression = expression.operand
      end
      expression.is_a?(SQL::ColumnReference)
    end

    # *sql* with each of *names* as a text in single quotes.
    # collar: none, #perform reaches it; table_check_differential_spec.cr covers it through DROP COLUMN
    private def in_single_quotes(sql : String, names : Array(SQL::Name)) : String
      by_start = names.to_h { |name| {name.start, name.value} }
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      tokens.each_with_index do |token, index|
        text = by_start[token.start.to_u32]? || next
        replacements[index] = "'#{text.gsub('\'', "''")}'"
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end
  end
end
