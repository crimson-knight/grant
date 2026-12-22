require "./sqlite_stored_sql"

module Grant::Schema
  # Tells whether a part of a CREATE TABLE, or a CREATE INDEX, uses a column.
  # It asks the parsed text, so the column's name in a string, in a comment,
  # as a word of SQL or as the name of something else (a constraint, a
  # collation, a function, a type) is no use of the column (#475). Where the
  # parser cannot read a text that holds the name, each method raises
  # `InvalidDefinition`; see `SqliteStoredSql.parsed`.
  # :nodoc:
  module SqliteColumnUse
    alias SQL = Grant::SQLiteEngine::SQL

    # Whether the CREATE INDEX *sql* uses the column *name*, in its key or its
    # WHERE.
    # collar: none, a yes or no without bounds; sqlite_column_use_spec.cr covers both
    def self.in_index?(sql : ::String, name : ::String) : Bool
      index = SqliteStoredSql.parsed_index(sql, name) || return false
      in_key?(index.columns, name) || (index.where.try { |where| in_expression?(where, name) } || false)
    end

    # Whether the key of the CREATE INDEX *sql* uses the column *name*.
    # collar: none, a yes or no without bounds; sqlite_column_use_spec.cr covers both
    def self.in_index_key?(sql : ::String, name : ::String) : Bool
      index = SqliteStoredSql.parsed_index(sql, name) || return false
      in_key?(index.columns, name)
    end

    # Whether the table constraint *text* (CHECK, UNIQUE, PRIMARY KEY or
    # FOREIGN KEY) of the table *table* uses its column *name*.
    # *column_names* are all the columns the constraint may name.
    # collar: none, a yes or no without bounds; sqlite_column_use_spec.cr covers both
    def self.in_constraint?(text : ::String, name : ::String, table : ::String, column_names : Array(::String)) : Bool
      constraints_of(text, name, table, column_names).any? do |constraint|
        case constraint
        when SQL::CheckTableConstraint      then in_expression?(constraint.expression, name)
        when SQL::ForeignKeyTableConstraint then constraint.columns.any?(&.same?(name)) || in_own_reference?(constraint.clause, name, table)
        else                                     in_key_of?(constraint, name)
        end
      end
    end

    # Whether the UNIQUE or FOREIGN KEY *text* is about the column *name* of
    # its own table: what it refers to is left out.
    # collar: none, a yes or no without bounds; sqlite_column_use_spec.cr covers both
    def self.in_constraint_key?(text : ::String, name : ::String, table : ::String, column_names : Array(::String)) : Bool
      constraints_of(text, name, table, column_names).any? { |constraint| in_key_of?(constraint, name) }
    end

    # Whether the definition *text* of another column uses the column *name*,
    # in a CHECK, as what it is generated from or in a reference to the table
    # itself.
    # collar: none, a yes or no without bounds; sqlite_column_use_spec.cr covers both
    def self.in_column?(text : ::String, name : ::String, table : ::String) : Bool
      column = parsed_table(text, text, name, table).try(&.columns.first?) || return false
      column.constraints.any? do |constraint|
        case constraint
        when SQL::CheckColumnConstraint, SQL::GeneratedConstraint then in_expression?(constraint.expression, name)
        when SQL::ReferencesConstraint                            then in_own_reference?(constraint.clause, name, table)
        else                                                           false
        end
      end
    end

    # *text*, a column or a constraint of the table *table*, with `t.a` in its
    # CHECKs and generated columns written as `"a"`, so that it also holds
    # under another table's name. A CHECK sees one table alone, so both mean the
    # same. *column_names* are the table's columns; a name that is none of them
    # stays as it is, since alone in double quotes it would be a text. A text
    # the parser cannot read stays as well, for SQLite to take or refuse.
    # collar: none, SQL text has no bounds; sqlite_column_use_spec.cr covers its forms
    def self.without_table_name(text : ::String, table : ::String, column_names : Array(::String), column : Bool = false) : ::String
      head = column ? head_of(table) : "#{head_of(table)}#{column_list(column_names)}"
      statement = begin
        SQL::Parser.parse_schema("#{head}#{text}\n)")
      rescue Grant::SQLiteEngine::Error
        nil
      end
      return text unless statement.is_a?(SQL::CreateTable)
      checks = [] of SQL::Expression
      statement.columns.flat_map(&.constraints).each do |constraint|
        checks << constraint.expression if constraint.is_a?(SQL::CheckColumnConstraint) || constraint.is_a?(SQL::GeneratedConstraint)
      end
      checks.concat(statement.constraints.compact_map(&.as?(SQL::CheckTableConstraint)).map(&.expression))
      places = checks.flat_map(&.column_references).compact_map do |reference|
        next unless reference.table.try(&.same?(table)) && (column_names + ROWID_NAMES).any? { |name| reference.column.same?(name) }
        first = (reference.schema || reference.table).try(&.start)
        last = reference.column.start
        next unless first && last
        {first - head.bytesize, last - head.bytesize + reference.column.text.bytesize, name_alone(reference.column)}
      end
      SqliteStoredSql.replace(text, places)
    end

    # The names of the rowid, which SQLite reads without quotes alone where no
    # column has the name.
    ROWID_NAMES = %w[rowid oid _rowid_]

    # *name* as it reads without its table before it: in quotes, since
    # `current_date`, `'n'` and `true` alone are no names.
    # collar: none, .without_table_name reaches it; sqlite_column_use_spec.cr covers it there
    private def self.name_alone(name : SQL::Name) : ::String
      ROWID_NAMES.any? { |word| name.same?(word) } ? name.text : SqliteStoredSql.quote_name(name.value)
    end

    # The name of the index that *sql* creates.
    # collar: none, it reads one name; sqlite_column_use_spec.cr covers its forms
    def self.index_name(sql : ::String) : ::String
      Grant::SQLiteEngine::CreateStatement.index(sql).object_name
    end

    # collar: none, .in_constraint? reaches it; sqlite_column_use_spec.cr covers it there
    private def self.constraints_of(text : ::String, name : ::String, table : ::String, column_names : Array(::String)) : Array(SQL::TableConstraint)
      statement = parsed_table("#{column_list(column_names)}#{text}", text, name, table)
      statement ? statement.constraints : [] of SQL::TableConstraint
    end

    # The CREATE TABLE of *table* with *body*. Only *text* of it is the
    # table's own.
    # collar: none, the public methods reach it; sqlite_column_use_spec.cr covers it there
    private def self.parsed_table(body : ::String, text : ::String, name : ::String, table : ::String) : SQL::CreateTable?
      SqliteStoredSql.parsed("#{head_of(table)}#{body}\n)", name, text, "the table '#{table}' at #{text[0, 200].inspect}").as?(SQL::CreateTable)
    end

    private def self.head_of(table : ::String) : ::String
      "CREATE TABLE #{SqliteStoredSql.quote_name(table)}("
    end

    private def self.column_list(column_names : Array(::String)) : ::String
      column_names.uniq { |column| SQL::Name.key(column) }.join { |column| "#{SqliteStoredSql.quote_name(column)}, " }
    end

    # collar: none, the public methods reach it; sqlite_column_use_spec.cr covers it there
    private def self.in_key_of?(constraint : SQL::TableConstraint, name : ::String) : Bool
      case constraint
      when SQL::PrimaryKeyTableConstraint, SQL::UniqueTableConstraint then in_key?(constraint.columns, name)
      when SQL::ForeignKeyTableConstraint                             then constraint.columns.any?(&.same?(name))
      else                                                                 false
      end
    end

    # Key terms: an expression, or a string that is a whole term with at most
    # one COLLATE, which SQLite reads as the column's name.
    # collar: none, the public methods reach it; sqlite_column_use_spec.cr covers it there
    private def self.in_key?(terms : Array(SQL::OrderingTerm), name : ::String) : Bool
      terms.any? do |term|
        next true if in_expression?(term.expression, name)
        expression = term.expression
        expression = expression.operand if expression.is_a?(SQL::Collate)
        expression.is_a?(SQL::Literal) && expression.kind.string? && SQL::Name.same?(SQL::Parser.dequote(expression.text), name)
      end
    end

    private def self.in_expression?(expression : SQL::Expression, name : ::String) : Bool
      expression.column_references.any?(&.column.same?(name))
    end

    # Whether a REFERENCES to the table itself names the column.
    # collar: none, the public methods reach it; sqlite_column_use_spec.cr covers it there
    private def self.in_own_reference?(clause : SQL::ForeignKeyClause, name : ::String, table : ::String) : Bool
      clause.table.same?(table) && (clause.columns.try(&.any?(&.same?(name))) || false)
    end
  end
end
