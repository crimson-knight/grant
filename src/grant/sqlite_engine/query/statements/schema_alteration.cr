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

    # The column DROP COLUMN takes out.
    @dropped_position : Int32? = nil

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
      entry = alterable_table
      action = @statement.action
      list_of_old_keys = @session.lost_parents.empty? ? nil : @run.table(entry.object_name, @schema_name).list_of_foreign_keys
      case action
      when SQL::RenameTable  then rename_table(entry, action.new_name)
      when SQL::RenameColumn then rename_column(entry, action.old_name, action.new_name)
      when SQL::AddColumn    then add_column(entry, action.column)
      when SQL::DropColumn   then drop_column(entry, action.column_name)
      end
      @session.reset_schema
      renumber_lost_parents(entry.object_name, action, list_of_old_keys) if list_of_old_keys
    end

    private def alterable_table : SchemaEntry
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
      entry
    end

    private def check_alias(altered_table : TableInfo, column : String, operation : String) : Nil
      return if altered_table.without_rowid?
      if ExpressionCompiler::ROWID_NAMES.includes?(column.downcase)
        raise SQLError.new("cannot #{operation} rowid alias: #{column}")
      end
    end

    # ADD COLUMN puts the foreign key of its column before those the table
    # declares by themselves, and DROP COLUMN takes one out. The rows that wait
    # for COMMIT follow their key to its new place.
    private def renumber_lost_parents(table_name : String, action : SQL::AlterAction, list_of_old_keys : Array(ForeignKeyRule)) : Nil
      case action
      when SQL::AddColumn
        table = @run.table(table_name, @schema_name)
        added = table.list_of_columns.size - 1
        list_of_ordinals = table.list_of_foreign_keys.reject(&.list_of_child_positions.includes?(added)).map(&.ordinal.as(UInt32?))
      when SQL::DropColumn
        next_ordinal = 0_u32
        list_of_ordinals = list_of_old_keys.map do |rule|
          next if rule.list_of_child_positions.includes?(@dropped_position)
          next_ordinal += 1
          next_ordinal - 1
        end
      else
        return
      end
      @session.lost_parents.renumber(database, table_name, list_of_ordinals)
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

    private def rename_table(entry : SchemaEntry, new_name : SQL::Name) : Nil
      old_name = entry.object_name
      target = new_name.value
      if database.schema.list_of_entries.any? { |other| other.object_name.compare(target, case_insensitive: true) == 0 }
        raise SQLError.new("there is already another table or index with this name: #{target}")
      end
      raise SQLError.new("object name reserved for internal use: #{target}") if target.downcase.starts_with?("sqlite_")
      # C checks no view when this is on, which its rebuild procedure relies on.
      check_views("") unless @session.legacy_alter_table?
      leave_lost_parents_unrepaired(target)
      @session.lost_parents.rename_table(database, old_name, target)
      replacement = SchemaAlteration.quoted(target)
      rewrite_table_names(old_name, target, replacement)
      rename_sequence(old_name, target)
    end

    private def rewrite_table_names(old_name : String, target : String, replacement : String) : Nil
      database.rewrite_schema_rows do |record|
        type, name, table_name, root, sql = record[0]?, record[1]?, record[2]?, record[3]?, record[4]?
        next unless type.is_a?(String) && name.is_a?(String) && table_name.is_a?(String)
        own = table_name.compare(old_name, case_insensitive: true) == 0
        new_sql = sql.is_a?(String) ? rename_in(sql, type, old_name, replacement, own, type == "table" ? target : name) : sql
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
    end

    private def rename_sequence(old_name : String, target : String) : Nil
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

    # The rows that wait for a parent in the dropped table *name*, which another
    # table is about to be called, go on waiting (C counts no repair).
    private def leave_lost_parents_unrepaired(name : String) : Nil
      list_of_keys = [] of {WriteTable, ForeignKeyRule}
      @session.lost_parents.each_key do |child_database, table_name, ordinal, _|
        next unless child_database.same?(database)
        table = @run.table(table_name, @schema_name)
        rule = table.list_of_foreign_keys[ordinal]?
        list_of_keys << {table, rule} if rule && rule.parent_table.compare(name, case_insensitive: true) == 0
      end
      list_of_keys.each { |table, rule| @session.lost_parents.leave_unrepaired(table, rule) }
    end

    # The stored statement with references to the table *old_name* renamed.
    # With legacy_alter_table on, C leaves the bodies of triggers and views as
    # they are, and a REFERENCES too unless foreign_keys is on. A CHECK or an
    # index that writes the old name before a column (`p.v`) then stops it, with
    # an error that calls the table or index *label*.
    private def rename_in(sql : String, type : String, old_name : String, replacement : String, own : Bool, label : String) : String
      tokens = SchemaAlteration.tokens(sql)
      replacements = {} of Int32 => String
      table_index = table_index_of(tokens)
      tokens.each_with_index do |token, index|
        next unless token.same_name?(old_name)
        named = table_reference?(tokens, index, table_index, type, own, label)
        replacements[index] = replacement if named
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    # The first ON of an index or a trigger stands before its table, which a
    # trigger may write with its schema.
    private def table_index_of(tokens : Array(SourceToken)) : Int32?
      on_index = tokens.index(&.kind.on?) || return
      tokens[on_index + 2]?.try(&.kind.dot?) ? on_index + 3 : on_index + 1
    end

    private def table_reference?(tokens : Array(SourceToken), index : Int32, table_index : Int32?, type : String, own : Bool, label : String) : Bool
      return false if index == 0
      legacy = @session.legacy_alter_table?
      previous = tokens[index - 1].kind
      return !legacy || @session.foreign_keys? if previous.references?
      return type == "table" if own && (previous.table? || previous.exists?)
      return type.in?("index", "trigger") if own && index == table_index
      if own && type != "trigger" && tokens[index + 1]?.try(&.kind.dot?)
        refuse_table_before_column(tokens, index, type, label) if legacy && !@session.writable_schema?
        return !legacy
      end
      return false if legacy || !type.in?("trigger", "view")
      source_reference?(tokens, index, previous, type == "trigger")
    end

    # C resolves `p.v` in a CHECK or an index against the new name only.
    private def refuse_table_before_column(tokens : Array(SourceToken), index : Int32, type : String, label : String) : NoReturn
      table_name = SQL::Parser.dequote(tokens[index].text)
      column = tokens[index + 2]?.try { |token| SQL::Parser.dequote(token.text) }
      raise SQLError.new("error in #{type} #{label} after rename: no such column: #{table_name}.#{column}")
    end

    private def source_reference?(tokens : Array(SourceToken), index : Int32, previous : SQL::TokenKind, trigger : Bool) : Bool
      return true if trigger && (previous.into? || previous.update?)
      return true if previous.from? || previous.join_keyword? || previous.join?
      return true if previous.comma? && view_from_list?(tokens, index)
      tokens[index + 1]?.try(&.kind.dot?) || false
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
    private def rename_column(entry : SchemaEntry, old_name : SQL::Name, new_name : SQL::Name) : Nil
      old_column = old_name.value
      info = @session.table(entry.object_name, @schema_name) || raise SQLError.new("no such table: #{entry.object_name}")
      position = info.column_index(old_column)
      raise SQLError.new(%(no such column: "#{old_name.text}")) unless position
      target = new_name.value
      check_alias(info, old_column, "rename from")
      check_alias(info, target, "rename to")
      check_views("")
      check_join_keys(info, info.list_of_column_names[position])
      refuse_column_change_under_triggers(entry.object_name, old_column)
      if info.list_of_column_names.each_with_index.any? { |column, index| index != position && column.compare(target, case_insensitive: true) == 0 }
        raise SQLError.new("error in table #{entry.object_name} after rename: duplicate column name: #{target}")
      end
      new_quoted = new_name.text != new_name.value || new_name.text.empty? || new_name.text[0].in?('"', '`', '[', '\'')
      table_name = entry.object_name
      rewrite_column_names(table_name, old_column, target, new_quoted)
      @session.reset_schema
      check_indexes_after("after rename")
    end

    private def rewrite_column_names(table_name : String, old_column : String, target : String, new_quoted : Bool) : Nil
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
    end

    # A USING key names the first matching source on the left and the
    # source on the right. NATURAL synthesizes those keys from common names.
    private def check_join_keys(altered_table : TableInfo, column : String) : Nil
      database.schema.list_of_entries.each do |entry|
        next unless entry.object_type.in?("view", "trigger")
        sql = entry.sql || next
        case statement = SQL::Parser.parse_schema(sql)
        when SQL::CreateView
          check_select_joins(statement.query, altered_table, column, entry)
        when SQL::CreateTrigger
          statement.body.each do |step|
            check_select_joins(step, altered_table, column, entry) if step.is_a?(SQL::SelectStatement)
          end
        end
      end
    end

    private def check_select_joins(query : SQL::SelectStatement, altered_table : TableInfo, column : String, entry : SchemaEntry) : Nil
      query.with_clause.try &.tables.each { |cte| check_select_joins(cte.query, altered_table, column, entry) }
      query.cores.each do |core|
        next unless core.is_a?(SQL::SelectClause)
        from = core.from || next
        check_sources(from, altered_table, column, entry)
      end
    end

    private def check_sources(from : SQL::From, altered_table : TableInfo, column : String, entry : SchemaEntry) : Nil
      left = nil
      from.items.each do |join_source|
        source = join_source.source
        if source.is_a?(SQL::SubquerySource)
          check_select_joins(source.query, altered_table, column, entry)
        end
        next unless source.is_a?(SQL::TableReference)
        right = @session.table(source.name.value, @schema_name) || next
        next unless right.column_index(column)
        if left && (left.entry.root_page == altered_table.entry.root_page || right.entry.root_page == altered_table.entry.root_page)
          refuse_join_key(join_source, column, entry)
        end
        left ||= right
      end
    end

    private def refuse_join_key(join_source : SQL::FromItem, column : String, entry : SchemaEntry) : Nil
      natural = join_source.join.try &.keywords.any? { |word| word.upcase == "NATURAL" }
      return unless natural || join_source.using.try(&.any?(&.same?(column)))
      reason = natural ? "participates in a NATURAL JOIN" : "appears in a USING clause"
      location = entry.object_type == "trigger" ? "within TRIGGER" : (natural ? "in VIEW" : "of VIEW")
      raise SQLError.new("cannot rename #{column} because it #{reason} #{location} #{entry.object_name}")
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
      depth = 0_u32
      column_start = false
      foreign_depth : UInt32? = nil
      tokens.each_with_index do |token, index|
        case token.kind
        when .left_paren?
          depth += 1
          column_start = depth == 1
          next
        when .right_paren?
          foreign_depth = nil if depth == foreign_depth
          depth -= 1
          next
        when .comma?
          column_start = depth == 1
          next
        end
        if token.kind.references?
          referenced = tokens[index + 1]?
          foreign_depth = referenced && !referenced.same_name?(table_name) ? depth + 1 : nil
        end
        at_start = column_start
        column_start = false if at_start
        next unless at_start || local_column?(depth, foreign_depth)
        replacements[index] = column_replacement(token, target, new_quoted) if token.same_name?(old_column)
      end
      SchemaAlteration.edit(sql, tokens, replacements)
    end

    private def local_column?(depth : UInt32, foreign_depth : UInt32?) : Bool
      depth >= 2 && (foreign_depth.nil? || depth < foreign_depth)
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
      check_alias(info, name, "add")
      @session.check_no_other_writer(info)
      validate_added_column(entry, column)
    end

    private def validate_added_column(entry : SchemaEntry, column : SQL::ColumnDefinition) : Nil
      constraints = column.constraints
      default = constraints.find(&.is_a?(SQL::DefaultConstraint)).as?(SQL::DefaultConstraint)
      generated = constraints.find(&.is_a?(SQL::GeneratedConstraint)).as?(SQL::GeneratedConstraint)
      has_rows = false
      @run.cursor_rows(@run.table(entry.object_name, @schema_name)) { |_rowid, _row| has_rows = true; break }
      check_existing_rows(column, default, generated) if has_rows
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
      return unless has_rows
      check_added_values(table_name, column, default, generated)
    end

    private def check_existing_rows(column : SQL::ColumnDefinition, default : SQL::DefaultConstraint?, generated : SQL::GeneratedConstraint?) : Nil
      constraints = column.constraints
      if generated && generated.storage.try(&.same?("STORED"))
        raise SQLError.new("cannot add a STORED column")
      end
      if default && !SchemaAlteration.constant_default?(default)
        raise SQLError.new("Cannot add a column with non-constant default")
      end
      default_null = null_default?(default)
      if constraints.any?(SQL::NotNullConstraint) && default_null && generated.nil?
        raise SQLError.new("Cannot add a NOT NULL column with default value NULL")
      end
      if @session.foreign_keys? && constraints.any?(SQL::ReferencesConstraint) && !default_null
        raise SQLError.new("Cannot add a REFERENCES column with non-NULL default value")
      end
    end

    private def null_default?(default : SQL::DefaultConstraint?) : Bool
      return true unless default
      value = default.value
      while value.is_a?(SQL::UnaryOperation) && value.operator.plus?
        value = value.operand
      end
      value.is_a?(SQL::Literal) && value.kind.null?
    end

    # sqlite_check_type reads one old record for a literal default. For
    # generated columns the type and nullability can vary with every row.
    private def check_added_values(table_name : String, column : SQL::ColumnDefinition, default : SQL::DefaultConstraint?, generated : SQL::GeneratedConstraint?) : Nil
      strict = @run.table(table_name, @schema_name).definition.strict?
      required = column.constraints.any?(SQL::NotNullConstraint)
      check_type = strict && (generated || !null_default?(default))
      return unless check_type || (generated && required)
      @session.reset_schema
      table = @run.table(table_name, @schema_name)
      added = table.definition.list_of_columns.last
      @run.cursor_rows(table) do |_rowid, row|
        value = row.last
        raise SQLError.new("NOT NULL constraint failed") if required && value.nil?
        StoredValue.for_strict_column(added.declared_type, added.column_name, value) if strict
        break unless generated
      end
    rescue ConstraintError
      # The generated expression fails inside pragma_quick_check.
      raise ConstraintError.new("constraint failed")
    rescue ConstraintViolation
      raise SQLError.new("type mismatch on DEFAULT")
    end

    # A default ALTER TABLE ADD COLUMN accepts: a literal, a signed number,
    # or a name read as a string (sqlite3ValueFromExpr succeeds).
    def self.constant_default?(default : SQL::DefaultConstraint) : Bool
      value = default.value
      while value.is_a?(SQL::UnaryOperation) && (value.operator.negate? || value.operator.plus?)
        value = value.operand
      end
      return true if value.is_a?(SQL::ColumnReference)
      value.is_a?(SQL::Literal) && !value.kind.current_time? && !value.kind.current_date? && !value.kind.current_timestamp?
    end

    # The column definition as the ALTER statement wrote it, from its name.
    private def column_definition_text : String
      tokens = SchemaAlteration.tokens(@text)
      add = tokens.index(&.kind.add?) || raise Error.new("ADD COLUMN without ADD")
      start = add + 1
      start += 1 if tokens[start]?.try(&.kind.column?)
      first = tokens[start]? || raise Error.new("ADD COLUMN without a column")
      finish = fragment_end(tokens.last.finish)
      @text.byte_slice(first.start, finish - first.start)
    end

    # alterRtrimFragment keeps a closed block comment but drops a trailing
    # comment that would swallow the closing parenthesis of CREATE TABLE.
    # The tokenizer has already consumed every quoted value and identifier.
    private def fragment_end(finish : Int32) : Int32
      offset = finish
      while offset < @text.bytesize
        case @text.byte_at(offset)
        when '/'.ord
          closing = @text.byte_index("*/", offset + 2) || break
          finish = offset = closing + 2
        when '-'.ord
          newline = @text.byte_index('\n', offset) || break
          offset = newline + 1
        else
          offset += 1
        end
      end
      finish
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
      check_alias(info, column_name, "drop")
      refuse_column_change_under_triggers(entry.object_name, column_name)
      @dropped_position = position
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
      @session.check_no_other_statement_reads(cookie_written_in: database)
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
