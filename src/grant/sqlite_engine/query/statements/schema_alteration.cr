module Grant::SQLiteEngine::Query
  # ALTER TABLE: RENAME TO, RENAME COLUMN, ADD COLUMN and DROP COLUMN
  # (lang_altertable.html). The stored CREATE statements are edited token
  # by token as alter.c's sqlite_rename_* functions edit them, so the text
  # in sqlite_schema matches C's.
  class SchemaAlteration
    TABLE_CONSTRAINT_STARTS = %w[CONSTRAINT PRIMARY UNIQUE CHECK FOREIGN]

    # A token of a stored statement: its kind, byte offset, size and text.
    record SourceToken, kind : SQL::TokenKind, start : Int32, size : Int32, text : String do
      def finish : Int32
        start + size
      end

      def same_name?(name : String) : Bool
        (kind.identifier? || kind.string? || SQL::Keywords.falls_back_to_identifier?(kind)) &&
          SQL::Parser.dequote(text).compare(name, case_insensitive: true) == 0
      end

      def quoted? : Bool
        !text.empty? && text[0].in?('"', '`', '[', '\'')
      end

      # The text the token holds, in single quotes.
      # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME COLUMN
      protected def in_single_quotes : String
        "'#{SQL::Parser.dequote(text).gsub('\'', "''")}'"
      end
    end

    # The database holding the table: the one the statement names, else
    # temp when it has the table, else main.
    @database : Database
    @schema_name : String

    def initialize(@session : Session, @run : WriteRun, @statement : SQL::AlterTable, @text : String)
      schema = @statement.schema.try(&.value)
      @database = if schema
                    @session.database_named(schema) || raise SQLError.new("unknown database #{schema}")
                  else
                    @session.table(@statement.table.value).try(&.database) || @session.database
                  end
      @schema_name = @session.schema_name_of(@database)
    end

    private def database : Database
      @database
    end

    def perform : Nil
      name = @statement.table.value
      entry = database.page_count == 0 ? nil : database.schema.list_of_entries.find { |candidate| candidate.object_name.compare(name, case_insensitive: true) == 0 }
      if entry && entry.object_type == "view"
        raise SQLError.new("view #{entry.object_name} may not be altered")
      end
      if schema_table = Session.schema_table_name(name, @schema_name)
        raise SQLError.new("table #{schema_table} may not be altered")
      end
      raise SQLError.new("no such table: #{name}") unless entry && entry.table?
      if entry.object_name.downcase.starts_with?("sqlite_")
        raise SQLError.new("table #{entry.object_name} may not be altered")
      end
      action = @statement.action
      if action.is_a?(SQL::DropColumn)
        refuse_column_change_under_triggers(entry.object_name, action.column_name.value)
      elsif action.is_a?(SQL::RenameColumn)
        refuse_column_change_under_triggers(entry.object_name, action.old_name.value)
      end
      case action
      when SQL::RenameTable  then rename_table(entry, action.new_name)
      when SQL::RenameColumn then rename_column(entry, action.old_name, action.new_name)
      when SQL::AddColumn    then add_column(entry, action.column)
      when SQL::DropColumn   then drop_column(entry, action.column_name)
      end
      @session.reset_schema
    end

    # renameColumnFunc and the DROP COLUMN schema test also rewrite and
    # check trigger bodies, which the engine does not do: a change to a
    # column that a trigger on (or naming) the table also names is refused.
    private def refuse_column_change_under_triggers(table_name : String, column_name : String) : Nil
      database.schema.list_of_entries.each do |candidate|
        next unless candidate.object_type == "trigger"
        sql = candidate.sql || ""
        tokens = SchemaAlteration.tokens(sql)
        named = candidate.table_name.compare(table_name, case_insensitive: true) == 0 || tokens.any?(&.same_name?(table_name))
        next unless named && tokens.any?(&.same_name?(column_name))
        raise UnsupportedSQL.new("ALTER TABLE ... #{@statement.action.is_a?(SQL::DropColumn) ? "DROP" : "RENAME"} COLUMN #{column_name} of table #{table_name}, which trigger #{candidate.object_name} names")
      end
    end

    def self.tokens(sql : String) : Array(SourceToken)
      tokenizer = SQL::Tokenizer.new(sql)
      list = [] of SourceToken
      loop do
        token = tokenizer.next_token
        break if token.kind.end_of_input? || token.kind.illegal?
        list << SourceToken.new(token.kind, token.start, token.size, tokenizer.text(token))
      end
      list
    end

    # *sql* with each token the block names replaced by the block's text.
    def self.edit(sql : String, tokens : Array(SourceToken), replacements : Hash(Int32, String)) : String
      return sql if replacements.empty?
      String.build do |io|
        position = 0
        tokens.each_with_index do |token, index|
          replacement = replacements[index]?
          next unless replacement
          io << sql.byte_slice(position, token.start - position)
          io << replacement
          position = token.finish
        end
        io << sql.byte_slice(position)
      end
    end

    # *sql* with each token that starts at one of *starts* replaced by what
    # the block gives for it.
    # collar: none, it has no bounds; alter_column_names_differential_spec.cr covers it through RENAME COLUMN
    def self.edit_at(sql : String, starts : Set(UInt32), & : SourceToken -> String) : String
      return sql if starts.empty?
      tokens = tokens(sql)
      replacements = {} of Int32 => String
      tokens.each_with_index { |token, index| replacements[index] = yield token if starts.includes?(token.start.to_u32) }
      edit(sql, tokens, replacements)
    end

    # Whether the token at *index* names the column *name*. A word before a
    # parenthesis is a function, one after COLLATE a collation, one after AS
    # an alias or a type; and a text in single quotes is a value, but where
    # C's grammar takes only a name (#450).
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    protected def self.names_column?(tokens : Array(SourceToken), index : Int32, name : String) : Bool
      token = tokens[index]
      return false unless token.same_name?(name)
      previous = index > 0 ? tokens[index - 1].kind : nil
      return false if previous && (previous.collate? || previous == SQL::TokenKind::As)
      return previous.try(&.dot?) || key_term?(tokens, index) if token.kind.string?
      !tokens[index + 1]?.try(&.kind.left_paren?)
    end

    # Whether the text at *index* is a whole term of a key list, with at most
    # one COLLATE (build.c, sqlite3StringToId): of CREATE INDEX, PRIMARY KEY,
    # UNIQUE, FOREIGN KEY or REFERENCES.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def self.key_term?(tokens : Array(SourceToken), index : Int32) : Bool
      first = index - 1
      last = index + 1
      has_a_collation = false
      while (before = tokens[first]?) && (after = tokens[last]?)
        if after.kind.collate?
          return false if has_a_collation
          has_a_collation = true
          last += 2
        elsif after.kind.asc? || after.kind.desc?
          last += 1
        elsif before.kind.left_paren? && after.kind.right_paren? && !key_list?(tokens, first)
          first -= 1
          last += 1
        else
          return false unless before.kind.left_paren? || before.kind.comma?
          return false unless after.kind.right_paren? || after.kind.comma?
          open = opening_parenthesis(tokens, first)
          return !open.nil? && key_list?(tokens, open)
        end
      end
      false
    end

    # The parenthesis that opens the list the token at *index* stands in, or
    # is, when it is one itself.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def self.opening_parenthesis(tokens : Array(SourceToken), index : Int32) : Int32?
      depth = 0
      index.downto(0) do |position|
        kind = tokens[position].kind
        depth += 1 if kind.right_paren?
        next unless kind.left_paren?
        return position if depth == 0
        depth -= 1
      end
      nil
    end

    # Whether the parenthesis at *open* starts a list of column names.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def self.key_list?(tokens : Array(SourceToken), open : Int32) : Bool
      return false if open < 2
      return true if tokens[open - 1].kind.key? || tokens[open - 1].kind.unique?
      before_name = tokens[open - 2].kind
      before_name.references? || (before_name.on? && index_statement?(tokens))
    end

    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def self.index_statement?(tokens : Array(SourceToken)) : Bool
      (1..2).any? { |position| tokens[position]?.try(&.kind.index?) }
    end

    def self.quoted(name : String) : String
      %("#{name.gsub('"', "\"\"")}")
    end

    # --- RENAME TO ----------------------------------------------------------

    # collar: none, #perform reaches it; alter_view_names_differential_spec.cr covers it there
    private def rename_table(entry : SchemaEntry, new_name : SQL::Name) : Nil
      old_name = entry.object_name
      target = new_name.value
      if database.schema.list_of_entries.any? { |other| other.object_name.compare(target, case_insensitive: true) == 0 }
        raise SQLError.new("there is already another table or index with this name: #{target}")
      end
      raise SQLError.new("object name reserved for internal use: #{target}") if target.downcase.starts_with?("sqlite_")
      check_views("")
      table = @session.table(old_name, @schema_name) || raise SQLError.new("no such table: #{old_name}")
      views = uses_in_views { NameUses.new(table) }
      replacement = SchemaAlteration.quoted(target)
      database.rewrite_schema_rows do |record|
        type, name, table_name, root, sql = record[0]?, record[1]?, record[2]?, record[3]?, record[4]?
        next unless type.is_a?(String) && name.is_a?(String) && table_name.is_a?(String)
        own = table_name.compare(old_name, case_insensitive: true) == 0
        new_sql = sql
        if sql.is_a?(String)
          new_sql = if type == "view"
                      SchemaAlteration.edit_at(sql, views[name]?.try(&.list_of_starts) || Set(UInt32).new) { replacement }
                    else
                      starts = type == "trigger" || !own ? Set(UInt32).new : uses_in(sql, own) { NameUses.new(table) }.list_of_starts
                      rename_in(sql, type, old_name, replacement, own, starts)
                    end
        end
        new_object = name
        new_table = table_name
        if own
          new_table = target
          if type == "table"
            new_object = target
          elsif type == "index" && name.starts_with?("sqlite_autoindex_#{old_name}_")
            new_object = "sqlite_autoindex_#{target}_#{name.rpartition('_').last}"
          end
        end
        next if new_sql == sql && new_object == name && new_table == table_name
        [type, new_object, new_table, root, new_sql] of Value
      end
      if database.sequence_of(old_name)
        sequence_entry = database.schema.list_of_entries.find { |candidate| candidate.object_name == Database::SEQUENCE_TABLE }
        if sequence_entry
          rows = [] of {Int64, Array(Value)}
          database.each_table_btree_record(sequence_entry.root_page) do |rowid, values|
            rows << {rowid, values} if values[0]?.as?(String).try(&.compare(old_name, case_insensitive: true)) == 0
          end
          rows.each do |rowid, values|
            database.tree_writer.table_insert(sequence_entry.root_page, rowid,
              RecordEncoder.encode([target, values[1]?] of Value, database.text_encoding))
          end
        end
      end
    end

    # The stored statement with references to the table *old_name* renamed.
    # collar: none, #perform reaches it; alter_view_names_differential_spec.cr covers it there
    private def rename_in(sql : String, type : String, old_name : String, replacement : String, own : Bool, starts : Set(UInt32)) : String
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      tokens.each_with_index do |token, index|
        next unless token.same_name?(old_name)
        if starts.includes?(token.start.to_u32)
          replacements[index] = replacement
          next
        end
        previous = index > 0 ? tokens[index - 1] : nil
        following = tokens[index + 1]?
        named = case
                when previous.nil?                then false
                when previous.kind.table? && own  then type == "table"
                when previous.kind.exists? && own then type == "table"
                when previous.kind.references?    then true
                when previous.kind.on? && own     then type == "index" || type == "trigger"
                when type == "trigger"
                  previous.kind.into? || previous.kind.update? || previous.kind.from? || previous.kind.join_keyword? ||
                    previous.kind.join? || (previous.kind.comma? && view_from_list?(tokens, index)) || following.try(&.kind.dot?) || false
                else
                  false
                end
        replacements[index] = replacement if named
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # True when the comma before *index* separates FROM items.
    private def view_from_list?(tokens : Array(SourceToken), index : Int32) : Bool
      depth = 0
      position = index - 1
      while position >= 0
        token = tokens[position]
        depth += 1 if token.kind.right_paren?
        depth -= 1 if token.kind.left_paren?
        return false if depth < 0
        if depth == 0
          return true if token.kind.from?
          return false if token.kind.select? || token.kind.where? || token.kind.on?
        end
        position -= 1
      end
      false
    end

    # --- RENAME COLUMN ------------------------------------------------------

    # C reports a missing column by its token as written, quotes and all
    # (%T), inside its own double quotes.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def rename_column(entry : SchemaEntry, old_name : SQL::Name, new_name : SQL::Name) : Nil
      old_column = old_name.value
      info = @session.table(entry.object_name, @schema_name) || raise SQLError.new("no such table: #{entry.object_name}")
      position = info.column_index(old_column)
      raise SQLError.new(%(no such column: "#{old_name.text}")) unless position
      check_views("")
      check_indexes("")
      target = new_name.value
      if info.list_of_column_names.each_with_index.any? { |column, index| index != position && column.compare(target, case_insensitive: true) == 0 }
        raise SQLError.new("error in table #{entry.object_name} after rename: duplicate column name: #{target}")
      end
      new_quoted = new_name.text != new_name.value || new_name.text.empty? || new_name.text[0].in?('"', '`', '[', '\'')
      table_name = entry.object_name
      put_texts_in_single_quotes(info)
      views = uses_in_views { NameUses.new(info, position) }
      database.rewrite_schema_rows do |record|
        type, name, record_table, root, sql = record[0]?, record[1]?, record[2]?, record[3]?, record[4]?
        next unless type.is_a?(String) && name.is_a?(String) && sql.is_a?(String) && record_table.is_a?(String)
        own = record_table.compare(table_name, case_insensitive: true) == 0
        uses = type == "view" ? views[name]? || next : uses_in(sql, own) { NameUses.new(info, position) }
        starts = uses.list_of_starts
        starts.concat(key_term_strings(sql, old_column, table_name)) if own && type.in?("table", "index")
        new_sql = SchemaAlteration.edit_at(sql, starts) { |token| column_replacement(token, target, new_quoted) }
        next if new_sql == sql
        [type, name, record_table, root, new_sql] of Value
      end
      @session.reset_schema
      check_indexes("after rename")
      check_views("after rename")
    end

    # renameTestSchema with double-quoted strings off: every index must
    # still name columns of its table.
    # collar: none, #perform reaches it; alter_view_names_differential_spec.cr covers it there
    private def check_indexes(moment : String) : Nil
      database.schema.list_of_indexes.each do |entry|
        sql = entry.sql
        next unless sql
        if missing = missing_index_column(entry, sql)
          raise SQLError.new("error in index #{entry.object_name}#{moment.empty? ? "" : " #{moment}"}: no such column: #{missing}")
        end
      end
    end

    private def column_replacement(token : SourceToken, target : String, new_quoted : Bool) : String
      plain = !new_quoted && !token.quoted? && SchemaPlan.identifier(target) == target
      plain ? target : SchemaAlteration.quoted(target)
    end

    # The texts in single quotes that are whole key terms of the table's own
    # CREATE, or of its index, and name the column: C's grammar takes them for
    # names (#450).
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def key_term_strings(sql : String, column_name : String, table_name : String) : Set(UInt32)
      tokens = SchemaAlteration.tokens(sql)
      starts = Set(UInt32).new
      tokens.each_with_index do |token, index|
        next unless token.kind.string? && SchemaAlteration.names_column?(tokens, index, column_name)
        starts << token.start.to_u32 unless in_reference_to_another?(tokens, index, table_name)
      end
      starts
    end

    # Whether the token at *index* stands in the list of a REFERENCES to
    # another table than *table_name*.
    # collar: none, a yes or no without bounds; alter_column_names_differential_spec.cr covers both
    private def in_reference_to_another?(tokens : Array(SourceToken), index : Int32, table_name : String) : Bool
      open = index
      while open > 0 && !tokens[open].kind.left_paren?
        open -= 1
      end
      open > 1 && tokens[open - 2].kind.references? && !tokens[open - 1].same_name?(table_name)
    end

    # Where the names the block's `NameUses` looks for stand in *sql*, a
    # CREATE TABLE or CREATE INDEX of the table (*own*) or of another one.
    # collar: none, it has no bounds; alter_column_names_differential_spec.cr covers it through RENAME
    private def uses_in(sql : String, own : Bool, & : -> NameUses) : NameUses
      uses = yield
      statement = SQL::Parser.parse_schema(sql)
      case statement
      when SQL::CreateTable then uses.note_create_table(statement, own, name_compiler)
      when SQL::CreateIndex then uses.note_create_index(statement, name_compiler) if own
      end
      uses
    end

    private getter name_compiler : Compiler { Compiler.new(@session) }

    # Where the names the block's `NameUses` looks for stand in each view of
    # the database, by the view's name.
    # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME
    private def uses_in_views(& : -> NameUses) : Hash(String, NameUses)
      found = {} of String => NameUses
      # A view names the tables of its own database.
      session = database.same?(@session.database) ? @session : Session.new(database)
      database.schema.list_of_entries.each do |entry|
        next unless entry.object_type == "view" && (sql = entry.sql)
        statement = SQL::Parser.parse_schema(sql)
        next unless statement.is_a?(SQL::CreateView)
        uses = yield
        Compiler.new(session).note_names(statement.query, uses)
        found[entry.object_name] = uses
      end
      found
    end

    # --- ADD COLUMN ---------------------------------------------------------

    # collar: none, #perform reaches it; table_check_differential_spec.cr covers it through ALTER TABLE
    private def add_column(entry : SchemaEntry, column : SQL::ColumnDefinition) : Nil
      info = @session.table(entry.object_name, @schema_name) || raise SQLError.new("no such table: #{entry.object_name}")
      name = column.name.value
      if info.column_index(name)
        raise SQLError.new("duplicate column name: #{name}")
      end
      constraints = column.constraints
      if constraints.any?(SQL::PrimaryKeyColumnConstraint)
        raise SQLError.new("Cannot add a PRIMARY KEY column")
      end
      if constraints.any?(SQL::UniqueColumnConstraint)
        raise SQLError.new("Cannot add a UNIQUE column")
      end
      default = constraints.find(&.is_a?(SQL::DefaultConstraint)).as?(SQL::DefaultConstraint)
      generated = constraints.find(&.is_a?(SQL::GeneratedConstraint)).as?(SQL::GeneratedConstraint)
      has_rows = false
      @run.cursor_rows(@run.table(entry.object_name, @schema_name)) { |_rowid, _row| has_rows = true; break }
      if has_rows
        if generated && generated.storage.try(&.same?("STORED"))
          raise SQLError.new("cannot add a STORED column")
        end
        default_null = default.nil? || (default.value.is_a?(SQL::Literal) && default.value.as(SQL::Literal).kind.null?)
        if constraints.any?(SQL::NotNullConstraint) && default_null && generated.nil?
          raise SQLError.new("Cannot add a NOT NULL column with default value NULL")
        end
        if default && !SchemaAlteration.constant_default?(default)
          raise SQLError.new("Cannot add a column with non-constant default")
        end
        if @session.foreign_keys? && constraints.any?(SQL::ReferencesConstraint) && !default_null
          raise SQLError.new("Cannot add a REFERENCES column with non-NULL default value")
        end
      end
      sql = entry.sql || raise SQLError.new("table #{entry.object_name} has no CREATE statement")
      column_text = column_definition_text
      offset = SchemaAlteration.column_list_end(sql)
      new_sql = "#{sql.byte_slice(0, offset)}, #{column_text}#{sql.byte_slice(offset)}"
      table_name = entry.object_name
      # The other CHECKs are not read again, and what was wrong with a generated
      # column before does not stop the change: a file an earlier Grant release
      # left with a CHECK over a missing column is repaired by adding it (#473).
      check = CheckTableDefinition.for_new_table(@session, new_sql, database).allow_errors_of(CheckTableDefinition.new(@session, info))
      message = check.generated_error(CheckTableDefinition.checks_of(column).compact_map { |expression| check.error_of_check(expression) }.first?)
      if message
        # C reads the new text without looking functions up, and misses one
        # when its quick_check of the rows calls it.
        if name = message.lchop?("no such function: ")
          raise SQLError.new("unknown function: #{name}()")
        end
        raise SQLError.new("error in table #{table_name} after add column: #{message}")
      end
      database.rewrite_schema_rows do |record|
        next unless record[0]? == "table" && record[1]? == table_name
        [record[0]?, record[1]?, record[2]?, record[3]?, new_sql] of Value
      end
      refuse_null_in_added_generated_column(table_name) if generated && has_rows && constraints.any?(SQL::NotNullConstraint)
    end

    # C checks the rows of the table against a new NOT NULL generated
    # column (the ALTER's own `raise(ABORT, ...)` test over quick_check).
    private def refuse_null_in_added_generated_column(table_name : String) : Nil
      @session.reset_schema
      table = @run.table(table_name, @schema_name)
      position = table.list_of_columns.size - 1
      @run.cursor_rows(table) do |_rowid, row|
        raise SQLError.new("NOT NULL constraint failed") if row[position].nil?
      end
    end

    # A default ALTER TABLE ADD COLUMN accepts: a literal, a signed number,
    # or a name read as a string (sqlite3ValueFromExpr succeeds).
    def self.constant_default?(default : SQL::DefaultConstraint) : Bool
      value = default.value
      while value.is_a?(SQL::UnaryOperation) && (value.operator.negate? || value.operator.plus?)
        value = value.operand
      end
      return true if value.is_a?(SQL::ColumnReference)
      value.is_a?(SQL::Literal) && !value.kind.current_time? && !value.kind.current_date? && !value.kind.current_timestamp? &&
        !default.form.parenthesized?
    end

    # The column definition as the ALTER statement wrote it, from its name.
    private def column_definition_text : String
      tokens = SchemaAlteration.tokens(@text)
      add = tokens.index(&.kind.add?) || raise Error.new("ADD COLUMN without ADD")
      start = add + 1
      start += 1 if tokens[start]?.try(&.kind.column?)
      first = tokens[start]? || raise Error.new("ADD COLUMN without a column")
      @text.byte_slice(first.start).rstrip.rstrip(';').rstrip
    end

    # addColOffset: where the column list ends in a stored CREATE TABLE,
    # the comma before the first table constraint or the closing
    # parenthesis.
    def self.column_list_end(sql : String) : Int32
      tokens = tokens(sql)
      depth = 0
      tokens.each_with_index do |token, index|
        case token.kind
        when .left_paren?
          depth += 1
        when .right_paren?
          depth -= 1
          return token.start if depth == 0
        when .comma?
          if depth == 1 && (following = tokens[index + 1]?) && TABLE_CONSTRAINT_STARTS.includes?(following.text.upcase)
            return token.start
          end
        end
      end
      sql.bytesize
    end

    # --- DROP COLUMN --------------------------------------------------------

    # collar: none, #perform reaches it; alter_view_names_differential_spec.cr covers it there
    private def drop_column(entry : SchemaEntry, column_syntax : SQL::Name) : Nil
      column_name = column_syntax.value
      table = @run.table(entry.object_name, @schema_name)
      info = table.table_info
      position = info.column_index(column_name)
      raise SQLError.new(%(no such column: "#{column_syntax.text}")) unless position
      actual = info.list_of_column_names[position]
      definition = info.definition
      if definition.list_of_primary_key_columns.any? { |key| key.compare(actual, case_insensitive: true) == 0 }
        raise SQLError.new(%(cannot drop PRIMARY KEY column: "#{actual}"))
      end
      sql = entry.sql || raise SQLError.new("table #{entry.object_name} has no CREATE statement")
      if unique_by_itself?(sql, position)
        raise SQLError.new(%(cannot drop UNIQUE column: "#{actual}"))
      end
      if info.list_of_column_names.size == 1
        raise SQLError.new(%(cannot drop column "#{actual}": no other columns exist))
      end
      check_views("")
      put_texts_in_single_quotes(info)
      before = CheckTableDefinition.new(@session, @session.table(entry.object_name, @schema_name) || info, after_alter: true)
      table_name = entry.object_name
      new_sql = SchemaAlteration.without_column(database.schema.entry(table_name).sql || sql, position)
      rows = [] of {Int64?, Array(Value)}
      @run.cursor_rows(table) { |rowid, row| rows << {rowid, row} }
      database.rewrite_schema_rows do |record|
        next unless record[0]? == "table" && record[1]? == table_name
        [record[0]?, record[1]?, record[2]?, record[3]?, new_sql] of Value
      end
      @session.reset_schema
      check_after_drop(info, position)
      before = CheckTableDefinition.new(@session, @session.table(entry.object_name, @schema_name) || info, after_alter: true)
      layout = database.write_layout(table_name)
      raise UnsupportedSQL.new("DROP COLUMN of a WITHOUT ROWID table") if layout.definition.without_rowid?
      rows.each do |rowid, row|
        row.delete_at(position)
        database.write_row(layout, rowid, database.stored_values(layout.definition, row), [] of {IndexLayout, Array(Value)})
      end
    end

    # C re-parses the schema after the edit (renameTestSchema, with
    # double-quoted strings off), object by object in sqlite_schema order:
    # the first index, CHECK, foreign key or view that names the dropped
    # column fails the statement.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def check_after_drop(before : TableInfo, position : Int32) : Nil
      table_name = before.name
      column_name = before.list_of_column_names[position]
      before = CheckTableDefinition.new(@session, @session.table(entry.object_name, @schema_name) || info, after_alter: true)
      info = @session.table(table_name, @schema_name) || return
      database.schema.list_of_entries.each do |entry|
        if entry.table? && entry.object_name.compare(table_name, case_insensitive: true) == 0
          check_table_after_drop(info, table_name, column_name, before)
        elsif entry.index?
          sql = entry.sql
          next unless sql
          own = entry.table_name.compare(table_name, case_insensitive: true) == 0
          if own && (message = dropped_column_in_index(sql, before, position))
            raise SQLError.new("error in index #{entry.object_name} after drop column: #{message}")
          elsif missing = missing_index_column(entry, sql)
            raise SQLError.new("error in index #{entry.object_name} after drop column: no such column: #{missing}")
          end
        elsif entry.object_type == "view"
          check_view(entry, "after drop column")
        end
      end
    end

    # C's message for the first place, after the table's name, where an index
    # of the table names the dropped column; nil when none does.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    private def dropped_column_in_index(sql : String, before : TableInfo, position : Int32) : String?
      starts = uses_in(sql, own: true) { NameUses.new(before, position) }.list_of_starts
      starts.concat(key_term_strings(sql, before.list_of_column_names[position], before.name))
      first = starts.min? || return
      tokens = SchemaAlteration.tokens(sql)
      index = tokens.index! { |token| token.start == first }
      SchemaAlteration.qualified_no_such_column(tokens, index) || SchemaAlteration.no_such_column(tokens[index].text)
    end

    # Whether the column at *position* of the CREATE TABLE *sql* has a UNIQUE
    # of its own (COLFLAG_UNIQUE). A UNIQUE of the table fails the statement
    # once the column is gone, as any other rule that names it.
    # collar: none, a yes or no without bounds; alter_view_names_differential_spec.cr covers both
    private def unique_by_itself?(sql : String, position : Int32) : Bool
      statement = SQL::Parser.parse_schema(sql)
      return false unless statement.is_a?(SQL::CreateTable)
      statement.columns[position].constraints.any?(SQL::UniqueColumnConstraint)
    end

    # The table re-parsed: its FOREIGN KEY clauses, then what sqlite3EndTable
    # reads, every CHECK and generated column.
    # collar: none, #perform reaches it; table_check_differential_spec.cr covers it through ALTER TABLE
    private def check_table_after_drop(info : TableInfo, table_name : String, column_name : String, before : CheckTableDefinition) : Nil
      sql = info.entry.sql || return
      statement = begin
        SQL::Parser.parse_schema(sql)
      rescue error : SQL::ParseError
        # A FOREIGN KEY or UNIQUE clause naming the dropped column fails the parse.
        raise SQLError.new("error in table #{table_name} after drop column: #{error.message}")
      end
      return unless statement.is_a?(SQL::CreateTable)
      statement.constraints.each do |constraint|
        next unless constraint.is_a?(SQL::ForeignKeyTableConstraint) && constraint.columns.any?(&.same?(column_name))
        raise SQLError.new(%(error in table #{table_name} after drop column: unknown column "#{column_name}" in foreign key definition))
      end
      check = CheckTableDefinition.new(@session, info, after_alter: true).allow_errors_of(before)
      if message = check.error
        raise SQLError.new("error in table #{table_name} after drop column: #{message}")
      end
    end

    # resolve.c lookupName's message for a column name *text* (as written)
    # that names no column: a double-quoted name, which renameTestSchema
    # reads with double-quoted strings off after DROP COLUMN, gets the hint
    # about quotes.
    def self.no_such_column(text : String) : String
      if text.size >= 2 && text[0] == '"'
        %(no such column: "#{SQL::Parser.dequote(text)}" - should this be a string literal in single-quotes?)
      else
        "no such column: #{SQL::Parser.dequote(text)}"
      end
    end

    # The message for a name written after its table's, `t.a`; nil when the
    # name at *position* stands alone.
    # collar: none, #perform reaches it; alter_column_names_differential_spec.cr covers it there
    protected def self.qualified_no_such_column(tokens : Array(SourceToken), position : Int32) : String?
      return unless position >= 2 && tokens[position - 1].kind.dot?
      "no such column: #{SQL::Parser.dequote(tokens[position - 2].text)}.#{SQL::Parser.dequote(tokens[position].text)}"
    end

    # renameTestSchema before ALTER TABLE edits the schema: every view of
    # the database must still resolve (a view naming a table that was
    # dropped fails RENAME TO, RENAME COLUMN and DROP COLUMN).
    private def check_views(moment : String) : Nil
      return unless database.same?(@session.database)
      database.schema.list_of_entries.each do |entry|
        check_view(entry, moment) if entry.object_type == "view"
      end
    end

    # The view of *entry* resolved as a query in main reads it, failing as
    # "error in view NAME[ MOMENT]: MESSAGE".
    private def check_view(entry : SchemaEntry, moment : String) : Nil
      return unless database.same?(@session.database)
      return unless @session.view(entry.object_name)
      query = SQL::Parser.parse("SELECT * FROM main.#{SchemaAlteration.quoted(entry.object_name)}").as?(SQL::SelectStatement)
      Compiler.new(@session).compile(query) if query
    rescue error : SQLError
      raise SQLError.new("error in view #{entry.object_name}#{moment.empty? ? "" : " #{moment}"}: #{error.message}")
    end

    # The first indexed name of *entry* that is no column of its table.
    private def missing_index_column(entry : SchemaEntry, sql : String) : String?
      statement = SQL::Parser.parse_schema(sql)
      return unless statement.is_a?(SQL::CreateIndex)
      table = @session.table(entry.table_name, @schema_name) || return
      statement.columns.each do |term|
        expression = term.expression
        while expression.is_a?(SQL::Collate)
          expression = expression.operand
        end
        next unless expression.is_a?(SQL::ColumnReference) && expression.table.nil?
        name = expression.column.value
        return name if table.column_index(name).nil? && !RowidName.rowid?(table, name)
      end
      nil
    end

    # The CREATE TABLE text without column *position* (sqlite3AlterDropColumn).
    def self.without_column(sql : String, position : Int32) : String
      tokens = tokens(sql)
      starts = [] of Int32
      depth = 0
      column_start = false
      list_end = column_list_end(sql)
      tokens.each do |token|
        case token.kind
        when .left_paren?
          depth += 1
          column_start = depth == 1
          next
        when .right_paren?
          depth -= 1
          next
        when .comma?
          column_start = depth == 1
          next
        end
        if depth == 1 && column_start
          starts << token.start if token.start < list_end
          column_start = false
        end
      end
      start = starts[position]? || return sql
      if position < starts.size - 1
        finish = starts[position + 1]
        return "#{sql.byte_slice(0, start)}#{sql.byte_slice(finish)}"
      end
      comma = sql.byte_slice(0, start).rindex(',') || start
      "#{sql.byte_slice(0, comma)}#{sql.byte_slice(list_end)}"
    end
  end
end
