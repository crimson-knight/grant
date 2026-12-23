# What a table name in a statement means: the one lookup that the compiler, the
# journal rules and the write plans share, so that a run looks in the same
# files as the compilation did.
module Grant::SQLiteEngine::Query
  class Session
    # The file whose tables and views the names without a schema mean first:
    # the file of the trigger outside TEMP, or main for the body of a view
    # (sqlite3FixSelect). nil outside of both.
    @file_of_names : Database? = nil

    # Runs the block with the names without a schema bound to *file*.
    # collar: none, only #with_trigger_scope and the readers of a view's body call it; named_source_differential_spec.cr covers it through SQL
    protected def with_names_of(file : Database?, & : -> T) : T forall T
      saved, @file_of_names = @file_of_names, file
      begin
        yield
      ensure
        @file_of_names = saved
      end
    end

    # Runs the block for the body of a view: its names are not those of the
    # trigger that reads it, and mean main first.
    # collar: none, only the readers of a view's body call it; named_source_differential_spec.cr covers it through SQL
    protected def within_view(& : -> T) : T forall T
      with_trigger_scope(nil) { with_names_of(@database) { yield } }
    end

    # The table or view that *name*, or *schema*.*name*, means, or nil
    # (sqlite3LocateTable): in the file the name is bound to, else in TEMP,
    # main and the attached files in this order. Its file counts as read,
    # which for a view is main, where every view is stored.
    #
    # C refuses a trigger or a view when the bound file lacks the name; it is
    # then looked for in every file, as outside of them.
    # collar: none, only the compiler, the journal rules and the write plans call it; named_source_differential_spec.cr covers it through SQL
    protected def named_source(name : String, schema : String?) : TableInfo | ViewInfo | Nil
      if schema.nil? && (bound = @file_of_names)
        found = source_in(name, schema_name_of(bound))
      end
      found ||= source_in(name, schema)
      case found
      when TableInfo then note_file_read(found)
      when ViewInfo  then note_view_read(found)
      end
      found
    end

    # The file of the table or view that *name* means, or nil.
    # collar: none, only SchemaPlan, SchemaAlteration and the TEMP triggers call it; named_source_differential_spec.cr covers it through SQL
    protected def file_of_source(name : String) : Database?
      case found = named_source(name, nil)
      when TableInfo then found.database
      when ViewInfo  then @database
      end
    end

    # collar: none, only #named_source calls it; named_source_differential_spec.cr covers it through SQL
    private def source_in(name : String, schema : String?) : TableInfo | ViewInfo | Nil
      table = look_up_table(name, schema)
      # A view of main comes after a table of TEMP and before one of an
      # attached file.
      return table if table && (table.database.same?(@database) || table.database.same?(@temp_database))
      return table unless schema.nil? || schema.compare("main", case_insensitive: true).zero?
      view(name) || table
    end
  end
end
