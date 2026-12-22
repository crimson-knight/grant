module Grant::SQLiteEngine::Query
  # RENAME COLUMN and DROP COLUMN first put each name in double quotes that
  # names no column, and so stands for its text, in single quotes (alter.c,
  # renameFixQuotes). A column that gets that name then does not take the
  # text's place in a view, a CHECK, a partial index or a trigger.
  class SchemaAlteration
    # Edits the SQL of every table, index, view and trigger of the database.
    # *table* is the one the statement changes.
    # collar: none, #perform reaches it; alter_view_names_differential_spec.cr covers it there
    private def put_texts_in_single_quotes(table : TableInfo) : Nil
      views = uses_in_views { NameUses.new(table) }
      edited = {} of {String, String} => String
      database.schema.list_of_entries.each do |entry|
        sql = entry.sql || next
        # A virtual table's arguments are its module's to read (renameFixQuotes
        # leaves out `create virtual%`).
        next if SQL::Name.same?(sql[0, 14], "create virtual")
        uses = case entry.object_type
               when "view"    then views[entry.object_name]?
               when "trigger" then uses_in_trigger(entry, table)
               else
                 own = @session.table(entry.table_name, @schema_name)
                 own ? uses_in(sql, own: true) { NameUses.new(own) } : nil
               end
        next if uses.nil? || uses.list_of_text_starts.empty?
        edited[{entry.object_type, entry.object_name}] = SchemaAlteration.edit_at(sql, uses.list_of_text_starts, &.in_single_quotes)
      end
      return if edited.empty?
      database.rewrite_schema_rows do |record|
        type, name = record[0]?, record[1]?
        next unless type.is_a?(String) && name.is_a?(String) && (new_sql = edited[{type, name}]?)
        [type, name, record[2]?, record[3]?, new_sql] of Value
      end
      @session.reset_schema
    end

    # The names of the trigger *entry*, compiled as if it fired; nil when it
    # does not compile, and then it fails when it fires too.
    # collar: none, #perform reaches it; alter_view_names_differential_spec.cr covers it there
    private def uses_in_trigger(entry : SchemaEntry, table : TableInfo) : NameUses?
      trigger = @session.trigger_named(entry.object_name, database) || return
      target = trigger_target(trigger) || return
      uses = NameUses.new(table, within: entry.sql)
      program = TriggerProgram.new(trigger, target)
      saved = @session.trigger_compilation
      @session.trigger_compilation = TriggerProgramCache.new
      begin
        program.compile(@session, ConflictAction::Default, uses)
      ensure
        @session.trigger_compilation = saved
      end
      uses
    rescue SQLError | UnsupportedSQL | SQL::ParseError
      nil
    end

    # collar: none, a table's or a view's columns; alter_view_names_differential_spec.cr covers both
    private def trigger_target(trigger : TriggerDefinition) : TriggerTarget?
      if table = @session.table(trigger.table_name, @schema_name)
        TriggerTarget.for_table(table)
      elsif view = @session.view(trigger.table_name)
        ViewWritePlan.target_of(@session, view)
      end
    end
  end
end
