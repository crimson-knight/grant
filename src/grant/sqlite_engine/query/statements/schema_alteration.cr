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

    # collar: none, only ALTER TABLE calls it; schema_bound_names_differential_spec.cr covers it through SQL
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
      # C reads the schema again after each but this one.
      @session.forget_temp_trigger_tables unless action.is_a?(SQL::AddColumn) && database.same?(@session.temp_database)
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

    def self.quoted(name : String) : String
      %("#{name.gsub('"', "\"\"")}")
    end

    # --- RENAME TO ----------------------------------------------------------

    # collar: none, only #perform calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def rename_table(entry : SchemaEntry, new_name : SQL::Name) : Nil
      old_name = entry.object_name
      target = new_name.value
      if database.schema.list_of_entries.any? { |other| other.object_name.compare(target, case_insensitive: true) == 0 }
        raise SQLError.new("there is already another table or index with this name: #{target}")
      end
      raise SQLError.new("object name reserved for internal use: #{target}") if target.downcase.starts_with?("sqlite_")
      check_views("")
      refuse_trigger_on_namesake(old_name)
      replacement = SchemaAlteration.quoted(target)
      rename_in_temp_schema(old_name, target)
      database.rewrite_schema_rows do |record|
        type, name, table_name, root, sql = record[0]?, record[1]?, record[2]?, record[3]?, record[4]?
        next unless type.is_a?(String) && name.is_a?(String) && table_name.is_a?(String)
        own = table_name.compare(old_name, case_insensitive: true) == 0
        new_sql = sql.is_a?(String) ? rename_in(sql, type, old_name, replacement, own) : sql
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

    # The TEMP triggers that read the table *old_name* of this database, or
    # fire on it, with the new name. A name without a schema
    # means this table only where it leads to it.
    # collar: none, only #rename_table calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def rename_in_temp_schema(old_name : String, target : String) : Nil
      temp_database = @session.temp_database
      return if temp_database.nil? || database.same?(temp_database) || temp_database.page_count == 0
      @bare_name_leads_here = @session.database_led_to(old_name).same?(database)
      temp_database.rewrite_schema_rows do |record|
        type, name, table_name, root, sql = record[0]?, record[1]?, record[2]?, record[3]?, record[4]?
        next unless type.is_a?(String) && sql.is_a?(String) && type == "trigger"
        own = fires_on_this_table?(sql, old_name)
        new_sql = rename_in(sql, type, old_name, SchemaAlteration.quoted(target), own)
        [type, name, own ? target : table_name, root, new_sql] of Value unless new_sql == sql
      end
    ensure
      @bare_name_leads_here = true
    end

    # Whether *old_name* without a schema means this database's table: always
    # in its own schema, and in the TEMP schema unless another table hides it.
    @bare_name_leads_here = true

    # Whether the TEMP trigger *sql* is on the table *old_name* of this database.
    # collar: none, only #rename_in_temp_schema calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def fires_on_this_table?(sql : String, old_name : String) : Bool
      statement = SQL::Parser.parse_schema(sql).as?(SQL::CreateTrigger) || return false
      return false unless statement.table.same?(old_name)
      schema = statement.table_schema
      schema ? @session.existing_database_named(schema.value).same?(database) : @bare_name_leads_here
    end

    # C refuses to rename a TEMP table while a TEMP trigger is on the table
    # of that name in another database, with no text after the colon, unless
    # PRAGMA writable_schema is on.
    # collar: none, only the rename calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def refuse_trigger_on_namesake(table_name : String) : Nil
      return if @session.writable_schema?
      database.schema.list_of_entries.each do |entry|
        next unless entry.object_type == "trigger" && entry.table_name.compare(table_name, case_insensitive: true) == 0
        next unless (sql = entry.sql) && on_another_database?(sql)
        raise SQLError.new("error in trigger #{entry.object_name} after rename: ")
      end
    end

    # Whether the trigger *sql* of the TEMP schema names the table of another
    # database, whose name a TEMP table's RENAME leaves.
    # collar: none, only the rename calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def on_another_database?(sql : String) : Bool
      return false unless database.same?(@session.temp_database)
      schema = SQL::Parser.parse_schema(sql).as?(SQL::CreateTrigger).try(&.table_schema)
      !schema.nil? && !@session.existing_database_named(schema.value).same?(database)
    end

    # The stored statement with references to the table *old_name* of this
    # database renamed. A name after another database's stays, and so does
    # `name.column` in a statement that reads no such table.
    # collar: none, only #rename_table calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def rename_in(sql : String, type : String, old_name : String, replacement : String, own : Bool) : String
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      tokens.each_with_index do |token, index|
        next unless token.same_name?(old_name)
        qualified = index > 1 && tokens[index - 1].kind.dot?
        next if qualified && !names_this_database?(tokens[index - 2])
        previous_index = qualified ? index - 3 : index - 1
        previous = previous_index >= 0 ? tokens[previous_index] : nil
        following = tokens[index + 1]?
        dotted = following.try(&.kind.dot?) || false
        named = case
                when previous.nil?                                   then false
                when !(qualified || dotted || @bare_name_leads_here) then false
                when previous.kind.table? && own                     then type == "table"
                when previous.kind.exists? && own                    then type == "table"
                when previous.kind.references?                       then true
                when previous.kind.on? && own                        then type == "index" || type == "trigger"
                when type == "trigger" || type == "view"
                  if dotted
                    reads_table?(tokens, index, old_name)
                  else
                    source_name?(tokens, previous_index)
                  end
                else
                  false
                end
        replacements[index] = replacement if named
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # Whether *token*, before a dot, names the database being altered.
    # collar: none, only the rename calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def names_this_database?(token : SourceToken) : Bool
      @session.existing_database_named(SQL::Parser.dequote(token.text)).same?(database)
    end

    # Whether the name after the token at *previous_index* is a table read
    # or written.
    # collar: none, only the rename calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def source_name?(tokens : Array(SourceToken), previous_index : Int32) : Bool
      return false if previous_index < 0
      kind = tokens[previous_index].kind
      # UPDATE OR IGNORE name
      return true if previous_index > 1 && tokens[previous_index - 1].kind.or? && tokens[previous_index - 2].kind.update?
      kind.into? || kind.update? || kind.from? || kind.join_keyword? || kind.join? || (kind.comma? && view_from_list?(tokens, previous_index + 1))
    end

    # Whether the statement around *index* reads or writes the table
    # *old_name* of this database, so that `old_name.column` means it.
    # collar: none, only the rename calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def reads_table?(tokens : Array(SourceToken), index : Int32, old_name : String) : Bool
      first = (tokens.rindex(index) { |token| ends_statement?(token) } || -1) + 1
      last = tokens.index(index) { |token| ends_statement?(token) } || tokens.size
      (first...last).any? do |position|
        next false unless tokens[position].same_name?(old_name)
        qualified = position > first + 1 && tokens[position - 1].kind.dot?
        next false unless qualified ? names_this_database?(tokens[position - 2]) : @bare_name_leads_here
        source_name?(tokens, position - (qualified ? 3 : 1))
      end
    end

    # Whether *token* parts two statements of a trigger, or its WHEN from them.
    # collar: none, only #reads_table? calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def ends_statement?(token : SourceToken) : Bool
      token.kind.semicolon? || token.kind.begin?
    end

    # True when the comma before *index* separates FROM items.
    # collar: none, only the rename calls it; schema_bound_names_differential_spec.cr covers it through SQL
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
    private def rename_column(entry : SchemaEntry, old_name : SQL::Name, new_name : SQL::Name) : Nil
      old_column = old_name.value
      info = @session.table(entry.object_name, @schema_name) || raise SQLError.new("no such table: #{entry.object_name}")
      position = info.column_index(old_column)
      raise SQLError.new(%(no such column: "#{old_name.text}")) unless position
      check_views("")
      target = new_name.value
      if info.list_of_column_names.each_with_index.any? { |column, index| index != position && column.compare(target, case_insensitive: true) == 0 }
        raise SQLError.new("error in table #{entry.object_name} after rename: duplicate column name: #{target}")
      end
      new_quoted = new_name.text != new_name.value || new_name.text.empty? || new_name.text[0].in?('"', '`', '[', '\'')
      table_name = entry.object_name
      database.rewrite_schema_rows do |record|
        type, name, record_table, root, sql = record[0]?, record[1]?, record[2]?, record[3]?, record[4]?
        next unless type.is_a?(String) && sql.is_a?(String) && record_table.is_a?(String)
        own = record_table.compare(table_name, case_insensitive: true) == 0
        new_sql = if own && type == "table"
                    column_in_table(sql, old_column, target, new_quoted, table_name)
                  elsif own && type == "index"
                    column_in_index(sql, old_column, target, new_quoted)
                  elsif type == "table"
                    column_in_references(sql, table_name, old_column, target, new_quoted)
                  elsif type == "view"
                    column_in_view(sql, table_name, old_column, target, new_quoted)
                  else
                    sql
                  end
        next if new_sql == sql
        [type, name, record_table, root, new_sql] of Value
      end
      @session.reset_schema
      check_indexes_after("after rename")
    end

    # renameTestSchema with double-quoted strings off: every index must
    # still name columns of its table.
    private def check_indexes_after(moment : String) : Nil
      database.schema.list_of_indexes.each do |entry|
        sql = entry.sql
        next unless sql
        if missing = missing_index_column(entry, sql)
          raise SQLError.new("error in index #{entry.object_name} #{moment}: no such column: #{missing}")
        end
      end
    end

    private def column_replacement(token : SourceToken, target : String, new_quoted : Bool) : String
      plain = !new_quoted && !token.quoted? && SchemaPlan.identifier(target) == target
      plain ? target : SchemaAlteration.quoted(target)
    end

    # Column names in the table's own CREATE: each column-name position at
    # the top of the column list, and names inside constraint expressions
    # and key lists (not inside REFERENCES to another table).
    private def column_in_table(sql : String, old_column : String, target : String, new_quoted : Bool, table_name : String) : String
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      depth = 0
      column_start = false
      foreign_depth = -1
      tokens.each_with_index do |token, index|
        case token.kind
        when .left_paren?
          depth += 1
          column_start = depth == 1
          next
        when .right_paren?
          foreign_depth = -1 if depth == foreign_depth
          depth -= 1
          next
        when .comma?
          column_start = depth == 1
          next
        end
        if token.kind.references?
          referenced = tokens[index + 1]?
          foreign_depth = referenced && !referenced.same_name?(table_name) ? depth + 1 : -1
        end
        if depth == 1 && column_start
          replacements[index] = column_replacement(token, target, new_quoted) if token.same_name?(old_column)
          column_start = false
          next
        end
        next if depth < 2 || (foreign_depth > 0 && depth >= foreign_depth)
        replacements[index] = column_replacement(token, target, new_quoted) if token.same_name?(old_column)
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # Column names in an index of the table: its key list and WHERE.
    private def column_in_index(sql : String, old_column : String, target : String, new_quoted : Bool) : String
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      on = tokens.index(&.kind.on?) || return sql
      tokens.each_with_index do |token, index|
        next if index <= on + 1
        replacements[index] = column_replacement(token, target, new_quoted) if token.same_name?(old_column)
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # Column references in a view that reads the table (renameColumnFunc
    # walks the view's SELECT; names used as aliases or functions stay).
    private def column_in_view(sql : String, table_name : String, old_column : String, target : String, new_quoted : Bool) : String
      tokens = SchemaAlteration.tokens(sql)
      return sql unless tokens.any?(&.same_name?(table_name))
      replacements = {} of Int32 => String
      tokens.each_with_index do |token, index|
        next unless token.same_name?(old_column)
        previous = index > 0 ? tokens[index - 1] : nil
        next if previous && (previous.kind == SQL::TokenKind::As || previous.kind.view?)
        next if tokens[index + 1]?.try(&.kind.left_paren?)
        replacements[index] = column_replacement(token, target, new_quoted)
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # `REFERENCES table(old)` in another table's CREATE.
    private def column_in_references(sql : String, table_name : String, old_column : String, target : String, new_quoted : Bool) : String
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      tokens.each_with_index do |token, index|
        next unless token.kind.references? && tokens[index + 1]?.try(&.same_name?(table_name))
        open = tokens[index + 2]?
        next unless open && open.kind.left_paren?
        position = index + 3
        while (inner = tokens[position]?) && !inner.kind.right_paren?
          replacements[position] = column_replacement(inner, target, new_quoted) if inner.same_name?(old_column)
          position += 1
        end
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # --- ADD COLUMN ---------------------------------------------------------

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
      if message = CheckGeneratedColumnsOfTable.for_new_table(@session, new_sql, database).parse_error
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
      if definition.list_of_unique_constraints.any? { |columns| columns.any? { |key| key.compare(actual, case_insensitive: true) == 0 } }
        raise SQLError.new(%(cannot drop UNIQUE column: "#{actual}"))
      end
      if info.list_of_column_names.size == 1
        raise SQLError.new(%(cannot drop column "#{actual}": no other columns exist))
      end
      check_views("")
      sql = entry.sql || raise SQLError.new("table #{entry.object_name} has no CREATE statement")
      new_sql = SchemaAlteration.without_column(sql, position)
      table_name = entry.object_name
      rows = [] of {Int64?, Array(Value)}
      @run.cursor_rows(table) { |rowid, row| rows << {rowid, row} }
      database.rewrite_schema_rows do |record|
        next unless record[0]? == "table" && record[1]? == table_name
        [record[0]?, record[1]?, record[2]?, record[3]?, new_sql] of Value
      end
      @session.reset_schema
      check_after_drop(table_name, actual)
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
    private def check_after_drop(table_name : String, column_name : String) : Nil
      info = @session.table(table_name, @schema_name) || return
      database.schema.list_of_entries.each do |entry|
        if entry.table? && entry.object_name.compare(table_name, case_insensitive: true) == 0
          check_table_after_drop(info, table_name, column_name)
        elsif entry.index?
          sql = entry.sql
          next unless sql
          if entry.table_name.compare(table_name, case_insensitive: true) == 0
            # An index of this table that names the column.
            if token = SchemaAlteration.tokens(sql).find(&.same_name?(column_name))
              raise SQLError.new("error in index #{entry.object_name} after drop column: #{SchemaAlteration.no_such_column(token.text)}")
            end
          elsif missing = missing_index_column(entry, sql)
            raise SQLError.new("error in index #{entry.object_name} after drop column: no such column: #{missing}")
          end
        elsif entry.object_type == "view"
          check_view(entry, "after drop column")
        end
      end
    end

    # The table re-parsed as sqlite3EndTable reads it: its CHECK and
    # FOREIGN KEY clauses, then its generated columns.
    private def check_table_after_drop(info : TableInfo, table_name : String, column_name : String) : Nil
      sql = info.entry.sql || return
      statement = begin
        SQL::Parser.parse_schema(sql)
      rescue error : SQL::ParseError
        # A FOREIGN KEY clause naming the dropped column fails the parse.
        raise SQLError.new("error in table #{table_name} after drop column: #{error.message}")
      end
      return unless statement.is_a?(SQL::CreateTable)
      statement.constraints.each do |constraint|
        case constraint
        when SQL::CheckTableConstraint
          if constraint.expression.to_sql.downcase.includes?(column_name.downcase) &&
             SchemaAlteration.tokens(constraint.expression.to_sql).any?(&.same_name?(column_name))
            raise SQLError.new("error in table #{table_name} after drop column: no such column: #{column_name}")
          end
        when SQL::ForeignKeyTableConstraint
          if constraint.columns.any?(&.same?(column_name))
            raise SQLError.new(%(error in table #{table_name} after drop column: unknown column "#{column_name}" in foreign key definition))
          end
        end
      end
      if message = CheckGeneratedColumnsOfTable.new(@session, info).parse_error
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
    # collar: none, only ALTER TABLE calls it; migration_parity_spec.cr covers it through SQL
    private def check_view(entry : SchemaEntry, moment : String) : Nil
      return unless database.same?(@session.database)
      return unless @session.view(entry.object_name, @schema_name)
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
