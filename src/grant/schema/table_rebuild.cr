require "./constraint_definition"
require "./sqlite_column_use"

module Grant::Schema
  # Rewrites a SQLite table, for the changes `ALTER TABLE` cannot make: adding
  # or removing a foreign key, check or unique constraint, changing a column,
  # dropping a column that an index or key uses.
  #
  # It follows SQLite's documented procedure. The `CREATE TABLE` text in
  # `sqlite_master` is split into its column and constraint items and edited
  # as text, so everything Grant does not model (collations, generated
  # columns, conflict clauses) survives. Then the statements create the new
  # table, copy the rows, drop the old table, rename the new one and recreate
  # the indexes.
  #
  # Cost: the rewrite copies every row under a write lock. What only
  # served a removed column goes with it: a foreign key, an index or
  # a UNIQUE constraint on no other column. A CHECK, a generated column, or one
  # of the three that covers a column that stays as well, stops the removal, as
  # in SQLite's own `DROP COLUMN`, so no rule on the rest of the table is lost
  # without a word (#475).
  # Triggers and views on the table are not recreated.
  #
  # ```
  # rebuild = Grant::Schema::TableRebuild.new("posts", create_sql, index_sqls)
  # rebuild.remove_column("score")
  # rebuild.statements # => ["PRAGMA foreign_keys = OFF", "BEGIN", ...]
  # ```
  class TableRebuild
    # One comma-separated item of the `CREATE TABLE` body.
    class Item
      getter kind : Symbol
      property name : ::String?
      property text : ::String

      # The item name, or an empty string for unnamed items. Column items always carry a name.
      def name_or_empty : ::String
        @name || ""
      end

      def initialize(@kind : Symbol, @name : ::String?, @text : ::String)
      end
    end

    alias Name = Grant::SQLiteEngine::SQL::Name

    getter table : ::String
    getter items : Array(Item)
    getter removed_columns = [] of ::String
    @suffix : ::String
    @original_columns : Array(::String)

    # collar: none, a constructor; alter_table_spec.cr covers it through a rebuild
    def initialize(@table : ::String, create_sql : ::String, @index_sqls : Array(::String) = [] of ::String)
      open = create_sql.index('(') || raise InvalidDefinition.new("Cannot read the definition of '#{@table}'")
      close = Scanner.matching_paren(create_sql, open) || raise InvalidDefinition.new("Cannot read the definition of '#{@table}'")
      @suffix = create_sql[(close + 1)..].strip
      @items = Scanner.split_items(create_sql[(open + 1)...close]).map { |text| classify(text) }
      @original_columns = column_items.map { |item| Name.key(item.name_or_empty) }
    end

    # Names of the column items, in order.
    def column_names : Array(::String)
      column_items.map(&.name_or_empty)
    end

    def add_column(text : ::String) : Nil
      item = classify(text)
      raise InvalidDefinition.new("Column '#{item.name}' already exists in '#{@table}'") if find_column(item.name_or_empty)
      # Columns go before the table-level constraints.
      position = @items.index { |existing| existing.kind != :column } || @items.size
      @items.insert(position, item)
    end

    # Removes the column *name*. A foreign key, a UNIQUE constraint or an
    # index (partial or not) on removed columns alone goes with them. What
    # covers a column that stays as well, such as an index on another column
    # whose WHERE uses *name*, makes `#statements` raise `InvalidDefinition`,
    # and so does a CHECK or a generated column that uses *name*.
    # collar: none, a name has no bounds; sqlite_column_use_spec.cr covers what goes, stays and stops it
    def remove_column(name : ::String) : Nil
      item = find_column(name) || raise InvalidDefinition.new("Column '#{name}' does not exist in '#{@table}'")
      @items.delete(item)
      @removed_columns << name
      return unless @items.any? { |other| other.kind == :primary_key && SqliteColumnUse.in_constraint?(other.text, name, bare_table, columns_with_removed) }
      raise InvalidDefinition.new("Cannot remove '#{name}': it is part of the primary key of '#{@table}'")
    end

    # Leaves out the index *name*, which the same change removes. False when
    # the table has no index of that name, and for one of another schema, such
    # as `aux.i` where the table is in `main`. A rebuild looks a table without
    # a schema up in `main` alone, so a TEMP table is `temp.t` here.
    # collar: none, a name has no bounds; sqlite_column_use_spec.cr covers one that is there and one that is not
    def remove_index(name : ::String) : Bool
      if schema = Naming.schema_of(name)
        return false unless Name.same?(schema, Naming.schema_of(@table) || "main")
      end
      bare = name.rpartition('.').last
      before = @index_sqls.size
      @index_sqls = @index_sqls.reject { |sql| Name.same?(SqliteColumnUse.index_name(sql), bare) }
      @index_sqls.size < before
    end

    # Replaces the definition of column *name*; *block* gets the old text and
    # returns the new one.
    def change_column(name : ::String, & : ::String -> ::String) : Nil
      item = find_column(name) || raise InvalidDefinition.new("Column '#{name}' does not exist in '#{@table}'")
      item.text = yield item.text
      item.name = name
    end

    def add_constraint(text : ::String) : Nil
      @items << classify(text)
    end

    # Removes foreign keys matching *name*, or matching *columns*, including
    # `REFERENCES` clauses written on a column. Returns how many were removed.
    # collar: none, a name has no bounds; foreign_keys_spec.cr covers it through remove_foreign_key
    def remove_foreign_key(name : ::String? = nil, columns : Array(::String)? = nil) : Int32
      removed = 0
      @items.reject! do |item|
        next false unless item.kind == :foreign_key
        next false unless (name && item.name.try { |own| Name.same?(own, name) }) || (columns && Scanner.fk_columns(item.text) == columns.map { |column| Name.key(column) })
        removed += 1
        true
      end
      if removed == 0 && (wanted = columns) && wanted.size == 1 && name.nil?
        column_items.each do |item|
          next unless Name.same?(item.name_or_empty, wanted.first)
          stripped = Scanner.strip_references(item.text)
          if stripped != item.text
            item.text = stripped
            removed += 1
          end
        end
      end
      removed
    end

    # collar: none, a name has no bounds; check_unique_constraints_spec.cr covers it through remove_check_constraint
    def remove_check(name : ::String? = nil, expression : ::String? = nil) : Int32
      removed = 0
      @items.reject! do |item|
        next false unless item.kind == :check
        by_name = name && item.name.try { |own| Name.same?(own, name) }
        by_expression = expression && Scanner.normalize(Scanner.check_expression(item.text)) == Scanner.normalize(expression)
        next false unless by_name || by_expression
        removed += 1
        true
      end
      removed
    end

    # collar: none, a name has no bounds; check_unique_constraints_spec.cr covers it through remove_unique_constraint
    def remove_unique(name : ::String? = nil, columns : Array(::String)? = nil) : Int32
      removed = 0
      @items.reject! do |item|
        next false unless item.kind == :unique
        by_name = name && item.name.try { |own| Name.same?(own, name) }
        by_columns = columns && Scanner.fk_columns(item.text) == columns.map { |column| Name.key(column) }
        next false unless by_name || by_columns
        removed += 1
        true
      end
      removed
    end

    # The statements that rebuild the table, to run on one connection.
    # The first and last are `PRAGMA foreign_keys` and must always run. *after*
    # runs once the table is rebuilt, in the same transaction, so when one of
    # its statements fails the table is as it was.
    # collar: none, it writes SQL text, without bounds; sqlite_column_use_spec.cr and alter_table_spec.cr run it
    def statements(after : Array(::String) = [] of ::String) : Array(::String)
      drop_what_served_removed_columns
      refuse_lost_columns
      dialect = Dialect::Sqlite
      schema = Naming.schema_of(@table)
      bare = bare_table
      # The scratch table lives beside the original, in the same attached database.
      scratch = Naming.in_schema_of(@table, "__grant_rebuild_#{bare}")
      kept = column_names.map { |column| Name.key(column) } & @original_columns
      quoted = kept.map { |column| dialect.quote(column_case(column)) }.join(", ")
      # A CHECK with the table's name before a column holds only under that name.
      body = @items.join(",\n  ") do |part|
        case part.kind
        when :column then SqliteColumnUse.without_table_name(part.text, bare, column_names, column: true)
        when :check  then SqliteColumnUse.without_table_name(part.text, bare, column_names)
        else              part.text
        end
      end
      create = "CREATE TABLE #{dialect.quote(scratch)} (\n  #{body}\n)"
      create += " #{@suffix}" unless @suffix.empty?
      result = [
        "PRAGMA foreign_keys = OFF",
        "BEGIN",
        create,
        "INSERT INTO #{dialect.quote(scratch)} (#{quoted}) SELECT #{quoted} FROM #{dialect.quote(@table)}",
        "DROP TABLE #{dialect.quote(@table)}",
        "ALTER TABLE #{dialect.quote(scratch)} RENAME TO #{dialect.quote(bare)}",
      ]
      @index_sqls.each do |sql|
        result << (schema ? qualify_index(sql, schema) : sql)
      end
      result.concat after
      result << "COMMIT"
      result << "PRAGMA foreign_keys = ON"
      result
    end

    # The columns the text of a constraint may still name.
    private def columns_with_removed : Array(::String)
      column_names + @removed_columns
    end

    private def bare_table : ::String
      @table.rpartition('.').last
    end

    # The foreign keys, UNIQUE constraints and indexes on removed columns
    # alone. An index's WHERE may use other columns.
    # collar: none, #statements reaches it; sqlite_column_use_spec.cr covers it there
    private def drop_what_served_removed_columns : Nil
      removed = @removed_columns.reject { |column| find_column(column) }
      return if removed.empty?
      @items.reject! do |part|
        next false unless part.kind.in?(:unique, :foreign_key)
        serves_only?(removed) { |column| SqliteColumnUse.in_constraint_key?(part.text, column, bare_table, columns_with_removed) }
      end
      @index_sqls = @index_sqls.reject { |sql| serves_only?(removed) { |column| SqliteColumnUse.in_index_key?(sql, column) } }
    end

    # Whether what the block tells the columns of uses some of *removed* and
    # none of the columns that stay.
    # collar: none, #statements reaches it; sqlite_column_use_spec.cr covers it there
    private def serves_only?(removed : Array(::String), & : ::String -> Bool) : Bool
      removed.any? { |column| yield column } && column_names.none? { |column| yield column }
    end

    # Refuses to remove a column that something left in the table uses.
    # collar: none, #statements reaches it; sqlite_column_use_spec.cr covers it there
    private def refuse_lost_columns : Nil
      @removed_columns.each do |column|
        next if find_column(column)
        @items.each do |part|
          user = case part.kind
                 when :column
                   next unless SqliteColumnUse.in_column?(part.text, column, bare_table)
                   "the definition of column '#{part.name}' uses it. Change that column first"
                 else
                   next unless SqliteColumnUse.in_constraint?(part.text, column, bare_table, columns_with_removed)
                   "the constraint #{part.text} uses it. Remove the constraint first"
                 end
          raise InvalidDefinition.new("Cannot remove '#{column}' from '#{@table}': #{user}")
        end
        if sql = @index_sqls.find { |index_sql| SqliteColumnUse.in_index?(index_sql, column) }
          raise InvalidDefinition.new("Cannot remove '#{column}' from '#{@table}': the index '#{SqliteColumnUse.index_name(sql)}' uses it. Remove the index first")
        end
      end
    end

    # `CREATE INDEX "name"` => `CREATE INDEX "schema"."name"`, so the index
    # is recreated in the attached database the table lives in.
    private def qualify_index(sql : ::String, schema : ::String) : ::String
      sql.sub(/\A(\s*CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:IF\s+NOT\s+EXISTS\s+)?)("(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|\w+)/i) do |_, match|
        "#{match[1]}#{Dialect::Sqlite.quote(schema)}.#{match[2]}"
      end
    end

    # collar: none, #statements reaches it; sqlite_column_use_spec.cr covers it there
    private def column_case(lowered : ::String) : ::String
      column_names.find { |name| Name.key(name) == lowered } || lowered
    end

    private def column_items : Array(Item)
      @items.select { |item| item.kind == :column }
    end

    private def find_column(name : ::String) : Item?
      column_items.find { |item| Name.same?(item.name_or_empty, name) }
    end

    private def classify(text : ::String) : Item
      stripped = text.strip
      if match = stripped.match(/\A(?:CONSTRAINT\s+("(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|\w+)\s+)?(PRIMARY\s+KEY|FOREIGN\s+KEY|CHECK|UNIQUE)\b/i)
        kind = case match[2].upcase.gsub(/\s+/, " ")
               when "PRIMARY KEY" then :primary_key
               when "FOREIGN KEY" then :foreign_key
               when "CHECK"       then :check
               else                    :unique
               end
        Item.new(kind, match[1]?.try { |name| Scanner.unquote(name) }, stripped)
      else
        Item.new(:column, Scanner.unquote(stripped[/\A("(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|'[^']+'|[^\s]+)/]), stripped)
      end
    end

    # Text scanning helpers that respect quotes and nested parentheses.
    module Scanner
      def self.unquote(token : ::String) : ::String
        case token[0]?
        when '"'  then token[1...-1].gsub("\"\"", "\"")
        when '`'  then token[1...-1]
        when '['  then token[1...-1]
        when '\'' then token[1...-1]
        else           token
        end
      end

      # The index of the `)` that closes the `(` at *open*.
      def self.matching_paren(text : ::String, open : Int32) : Int32?
        depth = 0
        quote = nil.as(Char?)
        index = open
        while index < text.size
          char = text[index]
          if q = quote
            quote = nil if char == q || (q == '[' && char == ']')
          elsif char == '"' || char == '\'' || char == '`'
            quote = char
          elsif char == '['
            quote = '['
          elsif char == '('
            depth += 1
          elsif char == ')'
            depth -= 1
            return index if depth == 0
          end
          index += 1
        end
        nil
      end

      # Splits *body* at the commas that are not nested or quoted.
      def self.split_items(body : ::String) : Array(::String)
        items = [] of ::String
        depth = 0
        quote = nil.as(Char?)
        start = 0
        body.each_char_with_index do |char, index|
          if q = quote
            quote = nil if char == q || (q == '[' && char == ']')
          elsif char == '"' || char == '\'' || char == '`'
            quote = char
          elsif char == '['
            quote = '['
          elsif char == '('
            depth += 1
          elsif char == ')'
            depth -= 1
          elsif char == ',' && depth == 0
            items << body[start...index].strip
            start = index + 1
          end
        end
        last = body[start..].strip
        items << last unless last.empty?
        items
      end

      # Lowercase column names inside the first parenthesis pair of a
      # `FOREIGN KEY (...)` or `UNIQUE (...)` item.
      # collar: none, SQL text has no bounds; alter_table_spec.cr covers it through a rebuild
      def self.fk_columns(text : ::String) : Array(::String)
        open = text.index('(') || return [] of ::String
        close = matching_paren(text, open) || return [] of ::String
        text[(open + 1)...close].split(',').map { |part| Name.key(unquote(part.strip)) }
      end

      def self.check_expression(text : ::String) : ::String
        open = text.index('(') || return text
        close = matching_paren(text, open) || return text
        text[(open + 1)...close]
      end

      # collar: none, SQL text has no bounds; check_unique_constraints_spec.cr covers it through remove_check_constraint
      def self.normalize(expression : ::String) : ::String
        trimmed = expression.strip
        while trimmed.starts_with?('(') && matching_paren(trimmed, 0) == trimmed.size - 1
          trimmed = trimmed[1...-1].strip
        end
        Name.key(trimmed.gsub(/\s+/, " "))
      end

      def self.strip_references(text : ::String) : ::String
        text.sub(/\s+REFERENCES\s+(?:"(?:[^"]|"")+"|`[^`]+`|\w+)(?:\s*\([^)]*\))?(?:\s+ON\s+(?:DELETE|UPDATE)\s+(?:SET\s+NULL|SET\s+DEFAULT|CASCADE|RESTRICT|NO\s+ACTION))*(?:\s+(?:NOT\s+)?DEFERRABLE(?:\s+INITIALLY\s+(?:DEFERRED|IMMEDIATE))?)?/i, "")
      end

      # The `DEFAULT ...` clause of a column item, or nil.
      def self.default_clause(text : ::String) : ::String?
        match = text.match(/\sDEFAULT\s+/i) || return
        start = match.begin(0)
        index = match.end(0)
        return if index >= text.size
        char = text[index]
        stop = if char == '('
                 (matching_paren(text, index) || return) + 1
               elsif char == '\'' || char == '"'
                 close = index + 1
                 loop do
                   close = text.index(char, close) || return
                   # A doubled quote is an escaped quote, not the end.
                   break unless text[close + 1]? == char
                   close += 2
                 end
                 close + 1
               else
                 rest = text[index..]
                 index + (rest.index(/[\s,]/) || rest.size)
               end
        text[start...stop].strip
      end
    end
  end
end
