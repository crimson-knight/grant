module Grant::SQLiteEngine::Query
  # One trigger of a schema (lang_createtrigger.html): its CREATE TRIGGER,
  # parsed from the sqlite_schema row, and the database that holds it.
  class TriggerDefinition
    getter trigger_name : String
    # The table or view the trigger fires on: sqlite_schema's tbl_name, or
    # for a TEMP trigger the name in its SQL.
    getter table_name : String
    getter statement : SQL::CreateTrigger
    getter database : Database

    def initialize(@trigger_name : String, @table_name : String, @statement : SQL::CreateTrigger, @database : Database)
    end

    def event : SQL::TriggerEvent
      @statement.event
    end

    # sqlite3BeginTrigger codes INSTEAD OF as a BEFORE trigger of a view,
    # and a trigger with no time as BEFORE.
    def before? : Bool
      !@statement.time.after?
    end

    def instead_of? : Bool
      @statement.time.instead_of?
    end

    # checkColumnOverlap: an UPDATE OF trigger fires when the statement
    # assigns one of its columns, matched by the names the SET list wrote.
    # *list_of_changed_names* is nil for INSERT and DELETE.
    def fires_for?(list_of_changed_names : Array(String)?) : Bool
      columns = @statement.update_columns
      return true if columns.nil? || list_of_changed_names.nil?
      columns.any? { |column| list_of_changed_names.any? { |changed| column.same?(changed) } }
    end
  end

  class Session
    # Every trigger of every database, temp first, each database's in
    # schema order; read again after a schema change.
    @list_of_triggers : Array(TriggerDefinition)? = nil

    def reset_schema : Nil
      previous_def
      @list_of_triggers = nil
    end

    # PRAGMA recursive_triggers (off by default, as in C).
    def recursive_triggers? : Bool
      @pragma_values["recursive_triggers"]? == 1_i64
    end

    def list_of_triggers : Array(TriggerDefinition)
      check_schema
      @list_of_triggers ||= read_triggers
    end

    # The trigger named *name* in *database* (case-insensitive), or nil. C
    # does not load a TEMP trigger whose table it cannot find.
    # collar: none, only CREATE TRIGGER and DROP TRIGGER call it; schema_bound_names_differential_spec.cr covers it through SQL
    def trigger_named(name : String, database : Database) : TriggerDefinition?
      found = list_of_triggers.find { |trigger| trigger.database.same?(database) && trigger.trigger_name.compare(name, case_insensitive: true) == 0 }
      found if found && table_database_of(found)
    end

    # sqlite3TriggerList: the triggers of the table or view *name* of
    # *database* in the order C fires them. TEMP triggers on a table of
    # another database come first, oldest first; then the database's own,
    # newest first (each new trigger goes to the head of its table's list).
    def list_of_triggers_on(name : String, database : Database) : Array(TriggerDefinition)
      all = list_of_triggers
      return NO_TRIGGERS if all.empty?
      list = [] of TriggerDefinition
      temp_database = @temp_database
      if temp_database && !database.same?(temp_database)
        all.each do |trigger|
          next unless trigger.database.same?(temp_database) && trigger.table_name.compare(name, case_insensitive: true) == 0
          list << trigger if table_database_of(trigger).same?(database)
        end
      end
      all.reverse_each do |trigger|
        next unless trigger.database.same?(database) && trigger.table_name.compare(name, case_insensitive: true) == 0
        next if database.same?(temp_database) && !table_database_of(trigger).same?(database)
        list << trigger
      end
      list
    end

    # The list of a table no trigger names; nothing changes it.
    NO_TRIGGERS = [] of TriggerDefinition

    # The database of the table a trigger fires on (pTabSchema): its own, or
    # the one a TEMP trigger's name led to when it was looked up; nil when
    # the lookup found no table.
    # collar: none, only the trigger code calls it; schema_bound_names_differential_spec.cr covers it through SQL
    def table_database_of(trigger : TriggerDefinition) : Database?
      return trigger.database unless trigger.database.same?(@temp_database)
      refresh_temp_trigger_tables
      @temp_trigger_tables.try &.[trigger.trigger_name.downcase]?
    end

    # The database of each TEMP trigger's table, by the trigger's name in
    # lower case; nil until this connection creates a TEMP trigger. C looks a
    # name up when the trigger is created and when it reads the schema again,
    # not when a later table takes the name.
    @temp_trigger_tables : Hash(String, Database?)? = nil
    # Whether C would read the schema again before its next use of a trigger.
    @forgot_temp_trigger_tables = false
    # A write statement runs: a cookie that moves now is its own change.
    @holds_temp_trigger_tables = false
    # The databases as of the last lookup or write statement of this
    # connection, each with its schema cookie.
    @list_of_known_cookies = [] of {Database, UInt32}
    # How often the names were forgotten. No cookie tells a prepared
    # statement of it.
    @temp_trigger_generation = 0_u32

    # Notes that the TEMP trigger *name* fires on a table of *database*.
    # collar: none, only CREATE TRIGGER calls it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def bind_temp_trigger(name : String, database : Database) : Nil
      (@temp_trigger_tables ||= {} of String => Database?)[name.downcase] = database
    end

    # Has the names looked up again before their next use. C reads the schema
    # again after an ALTER TABLE, a VACUUM, the rollback of a schema change
    # and an ATTACH that fails.
    # collar: none, only the statements after which C reads the schema again call it; schema_bound_names_differential_spec.cr covers it through SQL
    def forget_temp_trigger_tables : Nil
      return unless @temp_trigger_tables
      @forgot_temp_trigger_tables = true
      @temp_trigger_generation &+= 1
    end

    # Looks the names up again when they were forgotten or another connection
    # moved a schema cookie. C notices another connection's change when a
    # statement uses that file; the engine compares every file, one statement
    # earlier.
    # collar: none, only the write statements and #table_database_of call it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def refresh_temp_trigger_tables : Nil
      return if @temp_trigger_tables.nil? || @holds_temp_trigger_tables
      return unless @forgot_temp_trigger_tables || @list_of_known_cookies.any? { |known, cookie| cookie_of(known) != cookie }
      look_up_temp_trigger_tables
    end

    # Runs the block, a write statement under its locks, with the TEMP
    # triggers on the tables they had before it.
    # collar: none, only #run_write calls it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def hold_temp_trigger_tables(& : -> T) : T forall T
      refresh_temp_trigger_tables
      @holds_temp_trigger_tables = true
      begin
        yield
      ensure
        @holds_temp_trigger_tables = false
      end
    end

    # Notes every schema cookie, so that a later move is another connection's.
    # collar: none, only #run_write and the lookup call it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def note_schema_cookies : Nil
      return unless @temp_trigger_tables
      @list_of_known_cookies.clear
      note_schema_cookie(@database)
      each_secondary_database { |database| note_schema_cookie(database) }
    end

    # collar: none, only ATTACH and #note_schema_cookies call it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def note_schema_cookie(database : Database) : Nil
      @list_of_known_cookies << {database, cookie_of(database)} if @temp_trigger_tables
    end

    # collar: none, only DETACH and an ATTACH that fails call it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def forget_schema_cookie(database : Database) : Nil
      @list_of_known_cookies.reject!(&.[0].same?(database))
    end

    # Looks the table of every TEMP trigger up, as C does when it reads the
    # schema again. It reads the TEMP schema in row order, so a TEMP table
    # hides another only from the triggers after it.
    # collar: none, only #refresh_temp_trigger_tables calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def look_up_temp_trigger_tables : Nil
      return unless tables = @temp_trigger_tables
      @forgot_temp_trigger_tables = false
      tables.clear
      list_of_seen = [] of SchemaEntry
      if (temp_database = @temp_database) && temp_database.page_count > 0
        definitions = read_triggers.select(&.database.same?(temp_database))
        temp_database.schema.list_of_entries.each do |entry|
          if entry.object_type == "trigger"
            next unless trigger = definitions.find(&.trigger_name.==(entry.object_name))
            tables[entry.object_name.downcase] = looked_up_database(trigger, temp_database, list_of_seen)
          else
            list_of_seen << entry
          end
        end
      end
      note_schema_cookies
    end

    # The first database, in search order, with the table or view that
    # *trigger* names; of *temp_database*, only the entries read before it count.
    # collar: none, only #look_up_temp_trigger_tables calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def looked_up_database(trigger : TriggerDefinition, temp_database : Database, list_of_seen : Array(SchemaEntry)) : Database?
      schema = trigger.statement.table_schema.try { |written| existing_database_named(written.value) || return }
      return temp_database if (schema.nil? || schema.same?(temp_database)) && names_table?(list_of_seen, trigger.table_name)
      list_of_databases.find do |database|
        next false if database.same?(temp_database) || (schema && !schema.same?(database)) || database.page_count == 0
        names_table?(database.schema.list_of_entries, trigger.table_name)
      end
    end

    # collar: none, only #looked_up_database calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def names_table?(list_of_entries : Array(SchemaEntry), name : String) : Bool
      list_of_entries.any? { |entry| (entry.table? || entry.object_type == "view") && entry.object_name.compare(name, case_insensitive: true) == 0 }
    end

    # The database that *name*, without a schema, leads to now.
    # collar: none, only the rename of a table calls it; schema_bound_names_differential_spec.cr covers it through SQL
    protected def database_led_to(name : String) : Database?
      list_of_databases.find { |database| database.page_count > 0 && names_table?(database.schema.list_of_entries, name) }
    end

    # The schema cookie as it is now, in an open transaction too, where
    # `Database#header` still shows the committed one; 0 for an empty file.
    # collar: none, only the TEMP trigger lookup calls it; schema_bound_names_differential_spec.cr covers it through SQL
    private def cookie_of(database : Database) : UInt32
      pager = database.pager
      pager.with_read_lock { pager.page_count == 0 ? 0_u32 : pager.header_field(Pager::SCHEMA_COOKIE_OFFSET) }
    end

    private def read_triggers : Array(TriggerDefinition)
      list = [] of TriggerDefinition
      each_database_in_search_order do |database|
        next if database.page_count == 0
        database.schema.list_of_entries.each do |entry|
          next unless entry.object_type == "trigger"
          sql = entry.sql
          next unless sql
          statement = begin
            SQL::Parser.parse_schema(sql)
          rescue error : SQL::ParseError
            raise CorruptDatabase.new("malformed database schema (#{entry.object_name}) - #{error.message}")
          end
          next unless statement.is_a?(SQL::CreateTrigger)
          # C matches the name in the SQL. The two differ for a TEMP trigger
          # once a namesake of its table was renamed under writable_schema.
          table_name = database.same?(@temp_database) ? statement.table.value : entry.table_name
          list << TriggerDefinition.new(entry.object_name, table_name, statement, database)
        end
      end
      list
    end
  end
end
