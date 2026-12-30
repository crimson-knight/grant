require "./sqlite_drop_policy"

module Grant::Schema
  # Raised before a SQLite drop when another table still references its rows.
  class ReferencedTableError < Grant::ErrorBase
  end

  # :nodoc:
  # Reads the live connection's catalogs. The adapter cache cannot distinguish
  # an attachment or a temporary table that shadows the same name in main.
  struct SqliteDropCheck
    getter policy : SqliteDropPolicy

    # Uses the same connection for the catalogs, the savepoint and the drop.
    def initialize(@db : DB::Connection, allow_actions : Bool = false)
      @policy = SqliteDropPolicy.new(@db.scalar("PRAGMA foreign_keys") == 1_i64, allow_actions)
    end

    # Keeps the check and the drop in one snapshot, including when the caller
    # already has a transaction. A later refusal rolls back earlier names.
    # collar: none, this internal runner has its own #run examples in drop_table_spec.cr and is reached through #drop_table.
    def run(list_of_tables : Array(::String), & : ::String ->) : Nil
      @db.exec "SAVEPOINT grant_drop_table"
      begin
        list_of_tables.each do |table|
          check(table)
          yield table
        end
        @db.exec "RELEASE grant_drop_table"
      rescue error
        undo
        raise error
      end
    end

    # Some failures make SQLite end the whole transaction, and the savepoint
    # with it. The first error is the one to report.
    # collar: none, #run calls it on a failure; drop_table_spec.cr covers a savepoint that is there and one that is gone.
    private def undo : Nil
      @db.exec "ROLLBACK TO grant_drop_table"
      @db.exec "RELEASE grant_drop_table"
    rescue error : DB::Error | IO::Error | Grant::SQLite3::Exception | Grant::SQLiteEngine::Error
      Log.debug(exception: error) { "The savepoint of drop_table was gone after a failure" }
    end

    # collar: none, #drop_table in drop_table_spec.cr checks missing, shadowed and qualified names.
    private def check(table : ::String) : Nil
      schema, dot, bare = table.rpartition('.')
      list_of_schemas = @db.query_all("PRAGMA database_list", as: {Int64, ::String, ::String?}).map(&.[1])
      list_of_schemas.unshift("temp") if list_of_schemas.delete("temp")
      list_of_schemas.each do |database|
        next unless dot.empty? || same_name?(database, schema)
        catalog = SqliteStoredSql.quote_name(database)
        list_of_tables = @db.query_all("SELECT name FROM #{catalog}.sqlite_master WHERE type = 'table'", as: ::String)
        if parent = list_of_tables.find { |entry| same_name?(entry, bare) }
          check_children(catalog, parent, list_of_tables)
          return
        end
      end
    end

    # collar: none, #drop_table in drop_table_spec.cr checks zero, one and several matching keys.
    private def check_children(catalog : ::String, parent : ::String, list_of_tables : Array(::String)) : Nil
      facts = [] of SqliteDropPolicy::Key
      list_of_tables.each do |child|
        # SQLite returns one row per column, grouped by key id and sequence.
        sql = "PRAGMA #{catalog}.foreign_key_list(#{Dialect::Sqlite.quote_literal(child)})"
        list_of_keys = @db.query_all(sql, as: {id: Int64, sequence: Int64, parent: ::String, column: ::String,
                                               target: ::String?, on_update: ::String, on_delete: ::String, match: ::String})
        list_of_keys.group_by(&.[:id]).each_value do |parts|
          next unless same_name?(parts.first[:parent], parent)
          list_of_columns = parts.map(&.[:column])
          list_of_targets = parent_columns(catalog, parent, parts.compact_map(&.[:target]), list_of_columns)
          facts << {table: child, action: parts.first[:on_delete], self_reference: child == parent,
                    matches: !list_of_targets.nil? && match?(catalog, child, list_of_columns, parent, list_of_targets)}
        end
      end
      list_of_actions = @policy.refusals(facts)
      return if list_of_actions.empty?
      raise ReferencedTableError.new("Cannot drop #{catalog}.#{SqliteStoredSql.quote_name(parent)} with SQLite foreign keys on. " \
                                     "Referencing rows in #{list_of_actions.join(", ")}. " \
                                     "Run PRAGMA foreign_keys = OFF before the change and PRAGMA foreign_keys = ON afterward, " \
                                     "or pass allow_foreign_key_actions: true to drop_table.")
    end

    # The parent columns of a key: *named* ones, else the primary key. Nil when
    # the parent lacks one for each of *child_columns*. SQLite finds no row by such a
    # key, and drops the parent without a change to the child.
    # collar: none, #drop_table in drop_table_spec.cr checks a key with all of its columns and keys that lack one.
    private def parent_columns(catalog : ::String, parent : ::String, named : Array(::String), child_columns : Array(::String)) : Array(::String)?
      # table_xinfo also lists generated columns, which a key may reference.
      sql = "PRAGMA #{catalog}.table_xinfo(#{Dialect::Sqlite.quote_literal(parent)})"
      list_of_columns = @db.query_all(sql, as: {id: Int64, name: ::String, type: ::String?, not_null: Int64,
                                                default: ::String?, primary: Int64, hidden: Int64})
      if named.empty?
        named = list_of_columns.select { |column| column[:primary] > 0 }.sort_by!(&.[:primary]).map(&.[:name])
      end
      return unless named.size == child_columns.size
      named if named.all? { |name| list_of_columns.any? { |column| same_name?(column[:name], name) } }
    end

    # Asks for one child row whose key has a parent row. Unary + removes a
    # column's affinity, so the other column decides how the values compare:
    # the parent's in SQLite 3.55.0, the child's in the actions of 3.51.0. A
    # row that either finds counts, because the application may link either.
    # collar: none, #drop_table in drop_table_spec.cr checks every pair of column types against the drop itself.
    private def match?(catalog : ::String, child : ::String, list_of_columns : Array(::String),
                       parent : ::String, list_of_targets : Array(::String)) : Bool
      { {"", "+"}, {"+", ""} }.any? do |(parent_sign, child_sign)|
        condition = list_of_columns.zip(list_of_targets).join(" AND ") do |column, target|
          "#{parent_sign}p.#{SqliteStoredSql.quote_name(target)} = #{child_sign}c.#{SqliteStoredSql.quote_name(column)}"
        end
        probe = "SELECT 1 FROM #{catalog}.#{SqliteStoredSql.quote_name(child)} AS c " \
                "JOIN #{catalog}.#{SqliteStoredSql.quote_name(parent)} AS p ON #{condition} LIMIT 1"
        @db.query_one?(probe, as: Int64) == 1_i64
      end
    end

    private def same_name?(left : ::String, right : ::String) : Bool
      left.downcase(:ascii) == right.downcase(:ascii)
    end
  end
end
