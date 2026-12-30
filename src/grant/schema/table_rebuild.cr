require "./constraint_definition"
require "./sqlite_column_use"
require "./sqlite_trigger_text"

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
  # the indexes and the triggers, each from the text SQLite keeps for it.
  #
  # Constraints and indexes that do not name a removed column stay.
  # `SqliteColumnUse` has the rules for those that do, and the log has a line
  # about each that goes with the column.
  #
  # Cost: the rewrite copies every row under a write lock.
  #
  # The table's triggers come back in their old order, so they fire in the
  # same order, and none of them fires for the copy or the drop. Triggers and
  # views elsewhere that use the table stay as they are: the RENAME runs with
  # `legacy_alter_table` on, because at that moment the table they name is gone.
  #
  # `AdapterStatements` also recreates the temporary triggers of its
  # connection, and checks that every trigger and view still works before it
  # commits. One that does not, for example because it names a removed column,
  # raises `InvalidDefinition` with its name, and nothing is changed.
  #
  # ```
  # rebuild = Grant::Schema::TableRebuild.new("posts", create_sql, index_sqls)
  # rebuild.remove_column("score")
  # rebuild.statements # => ["PRAGMA foreign_keys = OFF", "BEGIN", ...]
  # ```
  class TableRebuild
    # What comes before the name of the table in the name of the new one, until the RENAME.
    SCRATCH_PREFIX = "__grant_rebuild_"

    # One comma-separated item of the `CREATE TABLE` body.
    class Item
      getter kind : Symbol
      property name : ::String?
      property text : ::String
      @before = ""
      @after = ""

      # The item name, or an empty string for unnamed items. Column items always carry a name.
      def name_or_empty : ::String
        @name || ""
      end

      def initialize(@kind : Symbol, @name : ::String?, @text : ::String)
      end

      # Reads *text*, one column or constraint of a `CREATE TABLE`. The
      # comments *before* and *after* it go where it goes.
      # :nodoc:
      # collar: none, SQL text has no bounds; table_rebuild_spec.cr covers its forms
      def self.read(text : ::String, before : ::String = "", after : ::String = "") : Item
        words = Grant::SQLiteEngine::CreateStatement.tokenize(text)
        kind_of_item = :column
        name = words.first?.try { |word| SqliteStoredSql.unquote(word.text) }
        if words.first?.try { |word| SqliteStoredSql.table_constraint?(word) }
          name = nil
          while words.first?.try(&.keyword?("CONSTRAINT"))
            name = words[1]?.try { |word| SqliteStoredSql.unquote(word.text) }
            words = words.skip(2)
          end
          kind_of_item = KINDS.find { |word, _| words.first?.try(&.keyword?(word)) }.try(&.last) || :constraint
        end
        item_read = new(kind_of_item, name, text.strip)
        item_read.surround(before, after)
        item_read
      end

      # The first word of each table constraint, without its name.
      KINDS = { {"PRIMARY", :primary_key}, {"FOREIGN", :foreign_key}, {"CHECK", :check}, {"UNIQUE", :unique} }

      protected def surround(@before : ::String, @after : ::String) : Nil
      end

      # The item as an error or a log line names it.
      # :nodoc:
      # collar: none, one text for each kind of item; table_rebuild_spec.cr covers them
      def owner : ::String
        return "the column '#{@name}'" if @kind == :column
        "the constraint #{@name.try { |name| "'#{name}'" } || @text}"
      end

      # The item for the table named *table* while it has another name, with its
      # comments. Each comment ends its line, as a `--` comment has to.
      # :nodoc:
      # collar: none, SQL text has no bounds; table_rebuild_spec.cr covers its forms
      def sql(table : ::String) : ::String
        ::String.build do |io|
          io << @before << "\n  " unless @before.empty?
          io << SqliteStoredSql.without_qualifiers(@text, table, owner)
          io << "\n  " << @after << "\n  " unless @after.empty?
        end
      end
    end

    getter table : ::String
    getter items : Array(Item)
    getter removed_columns = [] of ::String
    @suffix : ::String
    # The columns before the change, by `SQL::Name.key`.
    @original_columns : Set(::String)
    # What goes with a removed column: the column, and the constraint or index.
    @gone_with_a_column = [] of {::String, ::String}

    def initialize(@table : ::String, create_sql : ::String, @index_sqls : Array(::String) = [] of ::String,
                   @trigger_sqls : Array(::String) = [] of ::String)
      list_of_items, @suffix = SqliteStoredSql.table_items(create_sql) || raise InvalidDefinition.new("Cannot read the definition of '#{@table}'")
      @items = list_of_items.map { |table_item| Item.read(table_item.text, table_item.before, table_item.after) }
      @original_columns = column_names.map { |name| Grant::SQLiteEngine::SQL::Name.key(name) }.to_set
    end

    # Names of the column items, in order.
    def column_names : Array(::String)
      column_items.map(&.name_or_empty)
    end

    def add_column(text : ::String) : Nil
      column = Item.read(text)
      raise InvalidDefinition.new("Column '#{column.name}' already exists in '#{@table}'") if find_column(column.name_or_empty)
      # Columns go before the table-level constraints.
      position = @items.index { |existing| existing.kind != :column } || @items.size
      @items.insert(position, column)
    end

    # Takes out the column *name*, with each table constraint and index that
    # names it (`SqliteColumnUse`). Raises when the primary key names it, and
    # changes nothing then.
    # collar: none, SQL text has no bounds; table_rebuild_spec.cr covers its forms
    def remove_column(name : ::String) : Nil
      column = find_column(name) || raise InvalidDefinition.new("Column '#{name}' does not exist in '#{@table}'")
      constraints = @items.select do |constraint|
        next false if constraint.kind == :column
        outcome = SqliteColumnUse.of_item(constraint.text, bare_table, name, constraint.owner)
        raise InvalidDefinition.new("Cannot remove '#{name}': it is part of the primary key of '#{@table}'") if outcome.stops?
        outcome.goes?
      end
      indexes = @index_sqls.select { |sql| SqliteColumnUse.of_index(sql, name).goes? }
      owners = constraints.map(&.owner) + indexes.map { |sql| SqliteStoredSql.index_owner(sql) }
      # Every text is read by now, so nothing after this line raises.
      @items -= constraints << column
      @index_sqls -= indexes
      @removed_columns << name
      owners.each { |owner| @gone_with_a_column << {name, owner} }
    end

    # Replaces the definition of column *name*; *block* gets the old text and
    # returns the new one.
    def change_column(name : ::String, & : ::String -> ::String) : Nil
      column = find_column(name) || raise InvalidDefinition.new("Column '#{name}' does not exist in '#{@table}'")
      column.text = yield column.text
      column.name = name
    end

    def add_constraint(text : ::String) : Nil
      @items << Item.read(text)
    end

    # Removes foreign keys matching *name*, or matching *columns*, including
    # `REFERENCES` clauses written on a column. Returns how many were removed.
    def remove_foreign_key(name : ::String? = nil, columns : Array(::String)? = nil) : Int32
      removed = 0
      @items.reject! do |item|
        next false unless item.kind == :foreign_key
        next false unless named?(item, name) || lists?(item, columns)
        removed += 1
        true
      end
      if removed == 0 && (wanted = columns) && wanted.size == 1 && name.nil?
        column_items.each do |item|
          next unless named?(item, wanted.first)
          stripped = Scanner.strip_references(item.text)
          if stripped != item.text
            item.text = stripped
            removed += 1
          end
        end
      end
      removed
    end

    def remove_check(name : ::String? = nil, expression : ::String? = nil) : Int32
      removed = 0
      @items.reject! do |item|
        next false unless item.kind == :check
        by_expression = expression && Scanner.normalize(Scanner.check_expression(item.text)) == Scanner.normalize(expression)
        next false unless named?(item, name) || by_expression
        removed += 1
        true
      end
      removed
    end

    def remove_unique(name : ::String? = nil, columns : Array(::String)? = nil) : Int32
      removed = 0
      @items.reject! do |item|
        next false unless item.kind == :unique
        next false unless named?(item, name) || lists?(item, columns)
        removed += 1
        true
      end
      removed
    end

    # The statements that rebuild the table, to run on one connection.
    # The first and last are `PRAGMA foreign_keys` and must always run. The last
    # is always `ON`, as a list cannot know the value before it; when
    # `AdapterStatements` runs the list, it puts back the value it found.
    # Raises when another column's own definition names a removed column.
    # collar: none, it writes SQL text, without bounds; sqlite_rebuild_triggers_spec.cr runs it on both engines
    def statements : Array(::String)
      check_other_columns
      dialect = Dialect::Sqlite
      schema = Naming.schema_of(@table)
      bare = bare_table
      # The scratch table lives beside the original, in the same attached database.
      scratch = Naming.in_schema_of(@table, "#{SCRATCH_PREFIX}#{bare}")
      kept = column_names.select { |name| @original_columns.includes?(Grant::SQLiteEngine::SQL::Name.key(name)) }
      quoted = kept.map { |column| dialect.quote(column) }.join(", ")
      body = @items.map(&.sql(bare)).join(",\n  ")
      create = "CREATE TABLE #{dialect.quote(scratch)} (\n  #{body}\n)"
      create += " #{@suffix}" unless @suffix.empty?
      result = [
        "PRAGMA foreign_keys = OFF",
        "BEGIN",
        create,
        "INSERT INTO #{dialect.quote(scratch)} (#{quoted}) SELECT #{quoted} FROM #{dialect.quote(@table)}",
        "DROP TABLE #{dialect.quote(@table)}",
        "PRAGMA legacy_alter_table = ON",
        "ALTER TABLE #{dialect.quote(scratch)} RENAME TO #{dialect.quote(bare)}",
        "PRAGMA legacy_alter_table = OFF",
      ]
      @index_sqls.each do |sql|
        result << (schema ? qualify_index(sql, schema) : sql)
      end
      @trigger_sqls.each do |sql|
        result << (schema ? SqliteTriggerText.create_in(sql, schema) : sql)
      end
      result << "COMMIT"
      result << "PRAGMA foreign_keys = ON"
      @gone_with_a_column.each do |column, owner|
        Log.warn { "Removing the column '#{column}' of '#{@table}' also removes #{owner}, which uses it" }
      end
      result
    end

    # collar: none, .statements reaches it; table_rebuild_spec.cr covers it there
    private def check_other_columns : Nil
      gone = @removed_columns.reject { |name| find_column(name) }
      column_items.each do |column|
        gone.each do |name|
          next unless SqliteColumnUse.of_item(column.text, bare_table, name, column.owner).stops?
          raise InvalidDefinition.new("Cannot remove '#{name}': the definition of the column '#{column.name}' of '#{@table}' uses it")
        end
      end
    end

    private def bare_table : ::String
      @table.rpartition('.').last
    end

    private def named?(item_with_name : Item, name : ::String?) : Bool
      own = item_with_name.name
      return false if own.nil? || name.nil?
      Grant::SQLiteEngine::SQL::Name.same?(own, name)
    end

    # True when the first list of *constraint*, a UNIQUE or FOREIGN KEY, is *columns*.
    # collar: none, a yes or no without bounds; table_rebuild_spec.cr covers both
    private def lists?(constraint : Item, columns : Array(::String)?) : Bool
      columns ? Scanner.fk_columns(constraint.text) == columns.map { |name| Grant::SQLiteEngine::SQL::Name.key(name) } : false
    end

    # `CREATE INDEX "name"` => `CREATE INDEX "schema"."name"`, so the index
    # is recreated in the attached database the table lives in.
    private def qualify_index(sql : ::String, schema : ::String) : ::String
      sql.sub(/\A(\s*CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:IF\s+NOT\s+EXISTS\s+)?)("(?:[^"]|"")+"|`[^`]+`|\[[^\]]+\]|\w+)/i) do |_, match|
        "#{match[1]}#{Dialect::Sqlite.quote(schema)}.#{match[2]}"
      end
    end

    private def column_items : Array(Item)
      @items.select { |item| item.kind == :column }
    end

    private def find_column(name : ::String) : Item?
      column_items.find { |column| named?(column, name) }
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

      # The columns in the first list of a `FOREIGN KEY (...)` or
      # `UNIQUE (...)` item, with A to Z in lowercase.
      # collar: none, SQL text has no bounds; table_rebuild_scanner_spec.cr covers its forms
      def self.fk_columns(text : ::String) : Array(::String)
        SqliteStoredSql.key_columns(text)
      end

      # The expression of a `CHECK (...)` item.
      # collar: none, SQL text has no bounds; table_rebuild_scanner_spec.cr covers its forms
      def self.check_expression(text : ::String) : ::String
        SqliteStoredSql.first_parentheses(text) || text
      end

      # *expression* in the form in which two equal conditions are the same
      # text: without comments and parentheses around it, with one space
      # between words, and with A to Z in lowercase outside texts.
      # collar: none, SQL text has no bounds; table_rebuild_scanner_spec.cr covers its forms
      def self.normalize(expression : ::String) : ::String
        words = SqliteStoredSql.unwrap(Grant::SQLiteEngine::CreateStatement.tokenize(expression))
        words.join(' ') { |word| word.text.starts_with?('\'') ? word.text : Grant::SQLiteEngine::SQL::Name.key(word.text) }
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
