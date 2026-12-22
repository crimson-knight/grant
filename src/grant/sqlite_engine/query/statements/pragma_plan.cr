module Grant::SQLiteEngine::Query
  # The PRAGMAs Grant, micrate and the Amber CLI send (pragma.html), with
  # the rows and column names pragma.c returns. A PRAGMA C does not know
  # does nothing and returns no rows, as in C.
  class PragmaPlan < StatementPlan
    USER_VERSION_OFFSET   = 60
    APPLICATION_ID_OFFSET = 68

    # PRAGMAs that only report a value the engine keeps for the session,
    # with C's default and the column name of the row they return.
    REMEMBERED = {
      "synchronous"               => {2_i64, "synchronous"},
      "cache_size"                => {Pager::DEFAULT_CACHE_SIZE, "cache_size"},
      "wal_autocheckpoint"        => {1000_i64, "wal_autocheckpoint"},
      "temp_store"                => {0_i64, "temp_store"},
      "recursive_triggers"        => {0_i64, "recursive_triggers"},
      "ignore_check_constraints"  => {0_i64, "ignore_check_constraints"},
      "automatic_index"           => {1_i64, "automatic_index"},
      "legacy_alter_table"        => {0_i64, "legacy_alter_table"},
      "cell_size_check"           => {0_i64, "cell_size_check"},
      "mmap_size"                 => {0_i64, "mmap_size"},
      "query_only"                => {0_i64, "query_only"},
      "reverse_unordered_selects" => {0_i64, "reverse_unordered_selects"},
      "trusted_schema"            => {1_i64, "trusted_schema"},
      "threads"                   => {0_i64, "threads"},
      "writable_schema"           => {0_i64, "writable_schema"},
    }

    # PRAGMAs that answer with one row named after themselves.
    KNOWN_QUERIES = %w[foreign_keys defer_foreign_keys journal_mode user_version application_id schema_version
      page_size page_count freelist_count encoding]

    # PRAGMAs whose setting returns the new value as a row.
    SETTING_RETURNS_ROW = %w[busy_timeout wal_autocheckpoint mmap_size threads]

    @foreign_key_check : ForeignKeyCheck?

    def initialize(@session : Session, @statement : SQL::Pragma)
      if schema = @statement.schema
        unless @session.schema?(schema.value)
          raise SQLError.new("unknown database #{schema.text}")
        end
      end
      name = @statement.name.value.downcase
      @session.note_pragma_read(name, @statement.value.try { |text| PragmaPlan.unquote(text) }, @statement.schema.try(&.value))
      @list_of_column_names = case name
                              when "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list"
                                Catalog.function_columns("pragma_#{name}")
                              when "database_list"                  then %w[seq name file]
                              when "case_sensitive_like"            then [] of String
                              when "secure_delete"                  then %w[secure_delete]
                              when "max_page_count"                 then %w[max_page_count]
                              when "table_list"                     then Catalog.function_columns("pragma_table_list")
                              when "integrity_check", "quick_check" then [name]
                              when "busy_timeout"                   then %w[timeout]
                              when "cache_spill"                    then @statement.value ? [] of String : %w[cache_spill]
                              when "wal_checkpoint"                 then %w[busy log checkpointed]
                              when "foreign_key_check"
                                value = @statement.value.try { |text| PragmaPlan.unquote(text) }
                                @foreign_key_check = ForeignKeyCheck.new(@session, value, @statement.schema.try(&.value)).note_files_read
                                %w[table rowid parent fkid]
                              else
                                if extra_columns = PragmaExtras.columns(name, @statement.value)
                                  extra_columns
                                elsif REMEMBERED.has_key?(name)
                                  @statement.value && !SETTING_RETURNS_ROW.includes?(name) ? [] of String : [REMEMBERED[name][1]]
                                elsif KNOWN_QUERIES.includes?(name) && (@statement.value.nil? || name == "journal_mode")
                                  [name]
                                else
                                  [] of String
                                end
                              end
    end

    # The name PRAGMA encoding gives an encoding (encnames).
    def self.encoding_name(encoding : TextEncoding) : String
      case encoding
      in .utf8?     then "UTF-8"
      in .utf16_le? then "UTF-16le"
      in .utf16_be? then "UTF-16be"
      end
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      if check = @foreign_key_check
        return check.rows
      end
      name = @statement.name.value.downcase
      value = @statement.value.try { |text| PragmaPlan.unquote(text) }
      # C codes these as writes (sqlite3BeginWriteOperation, OP_SetCookie)
      # whether or not they change anything.
      @session.begin_write_check if name == "incremental_vacuum" || (name == "schema_version" && value)
      case name
      when "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list"
        return [] of Array(Value) unless value
        Catalog.rows("pragma_#{name}", value, @session)
      when "database_list"
        @session.database_list_rows
      when "table_list"
        Catalog.table_list(value, @session, @statement.schema.try(&.value))
      when "foreign_keys"
        return [[@session.foreign_keys? ? 1_i64 : 0_i64] of Value] unless value
        @session.foreign_keys = PragmaPlan.boolean(value) unless @session.in_transaction?
        [] of Array(Value)
      when "defer_foreign_keys"
        return [[@session.defer_foreign_keys? ? 1_i64 : 0_i64] of Value] unless value
        @session.defer_foreign_keys = PragmaPlan.boolean(value)
        [] of Array(Value)
      when "busy_timeout"
        if value
          @session.busy_timeout = Math.max(value.to_i? || 0, 0)
          @session.database.pager.busy_timeout = @session.busy_timeout.milliseconds
        end
        [[@session.busy_timeout.to_i64] of Value]
      when "case_sensitive_like"
        # PragTyp_CASE_SENSITIVE_LIKE: set only (sqlite3GetBoolean, off for
        # a value that is no boolean); reading it returns nothing.
        if value
          @session.case_sensitive_like = PragmaValue.boolean(value, false)
          @session.like_registered_again = true
        end
        [] of Array(Value)
      when "secure_delete"
        secure_delete(value)
      when "max_page_count"
        max_page_count(value)
      when "cache_spill"
        cache_spill(value)
      when "journal_mode"
        journal_mode(value)
      when "wal_checkpoint"
        wal_checkpoint(value)
      when "user_version", "application_id"
        offset = name == "user_version" ? USER_VERSION_OFFSET : APPLICATION_ID_OFFSET
        if value
          number = (PragmaPlan.integer(value) || 0_i64).to_i32!
          @session.run_write(@session.only_main, list_of_parameters, counts_changes: false) do
            @session.database.write_header_field(offset, number.to_u32!)
          end
          return [] of Array(Value)
        end
        [[header_field(offset).to_i32!.to_i64] of Value]
      when "schema_version"
        [[header_field(40).to_i64] of Value]
      when "page_size"
        # Setting it reports nothing; a database with no page yet takes it.
        if value
          # sqlite3Atoi: leading digits, so 1024.0 and 0x400 are 1,024.
          size = PragmaValue.int32(value)
          @session.database.pager.request_page_size(size.to_u32) if size && size > 0
          return [] of Array(Value)
        end
        [[@session.database.pager.current_page_size.to_i64] of Value]
      when "page_count"
        [[@session.database.page_count.to_i64] of Value]
      when "freelist_count"
        [[header_field(36).to_i64] of Value]
      when "encoding"
        [[PragmaPlan.encoding_name(@session.database.text_encoding)] of Value]
      when "integrity_check", "quick_check"
        check = IntegrityCheck.new(@session, quick: name == "quick_check", schema: @statement.schema.try(&.value), argument: @statement.value)
        rows = check.rows
        @error_after_rows = check.error
        rows
      else
        return PragmaExtras.rows(@session, name, value, @statement.schema.try(&.value)) if PragmaExtras.columns(name, value)
        if remembered = REMEMBERED[name]?
          if value
            number = if name.in?("query_only", "ignore_check_constraints")
                       # A flag (PragTyp_FLAG): sqlite3GetBoolean, and only
                       # whether it is on is kept, as C's db->flags bit.
                       PragmaValue.boolean(value, false) ? 1_i64 : 0_i64
                     elsif name == "cache_size"
                       # PragTyp_CACHE_SIZE: sqlite3Atoi, so a value past
                       # the 32-bit range, or no number, is 0.
                       PragmaValue.atoi(value).to_i64
                     else
                       PragmaPlan.integer(value) || PragmaPlan.named_level(name, value)
                     end
            @session.pragma_values[name] = number
            @session.count_schema_change if name == "recursive_triggers"
            apply_to_pager(name, number)
            return SETTING_RETURNS_ROW.includes?(name) ? [[number] of Value] : [] of Array(Value)
          end
          return [[@session.pragma_values[name]? || remembered[0]] of Value]
        end
        [] of Array(Value)
      end
    end

    # PRAGMA [schema.]secure_delete [= value] (PragTyp_SECURE_DELETE):
    # "fast" sets 2, any other value 1 or 0 as sqlite3GetBoolean reads it.
    # Without a schema the setting reaches every database of the
    # connection. The row is the named database's mode. Naming `temp` opens
    # the temp database first, as C's sqlite3Pragma does.
    private def secure_delete(value : String?) : Array(Array(Value))
      mode = value.try { |text| PragmaPlan.secure_delete_mode(text) }
      schema = @statement.schema
      database = schema ? @session.database_named(schema.value) : @session.database
      return [] of Array(Value) unless database
      if mode
        if schema
          database.pager.secure_delete = mode
        else
          @session.list_of_databases.each { |each_database| each_database.pager.secure_delete = mode }
        end
      end
      [[database.pager.secure_delete.value.to_i64] of Value]
    end

    # The secure_delete mode *text* sets: Fast for "fast" in any case, else
    # On or Off as sqlite3GetBoolean reads it (Off for a value that is no
    # boolean).
    def self.secure_delete_mode(text : String) : SecureDelete
      return SecureDelete::Fast if text.compare("fast", case_insensitive: true) == 0
      PragmaValue.boolean(text, false) ? SecureDelete::On : SecureDelete::Off
    end

    # PRAGMA max_page_count (PragTyp_PAGE_COUNT): a value
    # sqlite3DecOrHexToI64 reads whole, clamped to 0 through 4294967294,
    # sets the limit of the named database's pager; anything else reads
    # it. Either way the row is the limit in force. Naming `temp` opens the
    # temp database first, as C's sqlite3CodeVerifySchema does, so a limit
    # set before the first temp table holds.
    private def max_page_count(value : String?) : Array(Array(Value))
      requested = value ? PragmaPlan.page_limit(value) : 0_u32
      schema = @statement.schema
      database = schema ? @session.database_named(schema.value) : @session.database
      return [] of Array(Value) unless database
      [[database.pager.max_page_count(requested).to_i64] of Value]
    end

    # sqlite3DecOrHexToI64 of *text* for PRAGMA max_page_count: decimal with
    # an optional sign and surrounding spaces, or 0x and up to 16 hex digits
    # after any leading zeros (which may wrap negative), clamped to 0
    # through 4294967294; 0 when the text is not wholly such a number.
    def self.page_limit(text : String) : UInt32
      number = if text.size > 2 && text[0] == '0' && text[1].in?('x', 'X')
                 digits = text[2..].lstrip('0')
                 hex = digits.size <= 16 && digits.each_char.all?(&.hex?)
                 hex && !digits.empty? ? digits.to_u64(16).to_i64! : 0_i64
               else
                 text.to_i64?(whitespace: true) || 0_i64
               end
      return 0_u32 if number <= 0
      Math.min(number, Limits::MAX_PAGE_NUMBER.to_i64).to_u32
    end

    # PRAGMA cache_spill (pragma.c, PragTyp_CACHE_SPILL): read, the spill
    # size in pages, or 0 while spills are off. Set, a value that reads as
    # a 32-bit integer (sqlite3GetInt32) sets the size, and the value as a
    # boolean (sqlite3GetBoolean, defaulting to whether that integer, else
    # 1, is nonzero) turns spills on or off.
    private def cache_spill(value : String?) : Array(Array(Value))
      pager = @session.database.pager
      return [[pager.cache_spill_report] of Value] unless value
      size = PragmaValue.int32(value)
      pager.cache_spill_size = size.to_i64 if size
      pager.cache_spill_allowed = PragmaValue.boolean(value, (size || 1) != 0)
      [] of Array(Value)
    end

    JOURNAL_MODES = %w[delete persist off truncate memory wal]

    # journal_mode: WAL, or a rollback journal (the engine deletes it at
    # each commit whichever rollback mode is named, and reports the mode
    # named). Changing into or out of WAL is refused inside a transaction and
    # while a SELECT on any file is open,
    # and leaving WAL needs every other connection closed. An in-memory
    # database reports "memory".
    private def journal_mode(value : String?) : Array(Array(Value))
      if @session.database.file_name.empty?
        return [["memory"] of Value]
      end
      pager = @session.database.pager
      current = pager.wal_mode? ? "wal" : (@session.pragma_values["journal_mode"]?.as?(String) || "delete")
      mode = value.try(&.downcase)
      return [[current] of Value] unless mode && JOURNAL_MODES.includes?(mode)
      if mode == "wal" || pager.wal_mode?
        if mode != current && (@session.in_transaction? || @session.other_statement_reads_a_file?)
          raise SQLError.new("cannot change #{mode == "wal" ? "into" : "out of"} wal mode from within a transaction")
        end
        begin
          mode == "wal" ? pager.enter_wal_mode : pager.leave_wal_mode
        rescue Busy
          raise SQLError.new("database is locked", 5)
        end
      end
      @session.pragma_values["journal_mode"] = mode
      [[mode] of Value]
    end

    # wal_checkpoint(MODE): busy, the WAL's frames and the frames copied;
    # 0, -1, -1 outside WAL mode. Refused inside a transaction.
    private def wal_checkpoint(value : String?) : Array(Array(Value))
      raise SQLError.new("database table is locked", 6) if @session.in_transaction?
      mode = case value.try(&.downcase)
             when "full"     then CheckpointMode::Full
             when "restart"  then CheckpointMode::Restart
             when "truncate" then CheckpointMode::Truncate
             else                 CheckpointMode::Passive
             end
      result = @session.database.pager.checkpoint(mode)
      [[result.busy ? 1_i64 : 0_i64, result.log_frames.to_i64, result.checkpointed_frames.to_i64] of Value]
    end

    # synchronous and wal_autocheckpoint act on the pager as well.
    private def apply_to_pager(name : String, number : Int64) : Nil
      pager = @session.database.pager
      case name
      when "synchronous"
        pager.synchronous = Synchronous.from_value(number.clamp(0_i64, 3_i64).to_i32)
      when "cache_size"
        pager.cache_size = number
      when "wal_autocheckpoint"
        pager.wal_autocheckpoint = number.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
      end
    end

    private def header_field(offset : Int32) : UInt32
      return 0_u32 if @session.database.page_count == 0
      @session.database.pager.header_field(offset)
    end

    def self.unquote(text : String) : String
      return text if text.empty?
      first = text[0]
      if (first == '\'' || first == '"') && text.size >= 2 && text[-1] == first
        return text[1...-1].gsub("#{first}#{first}", first.to_s)
      end
      text
    end

    # sqlite3GetBoolean.
    def self.boolean(text : String) : Bool
      if number = integer(text)
        return number != 0
      end
      text.downcase.in?("on", "yes", "true", "full")
    end

    def self.integer(text : String) : Int64?
      text.strip.to_i64?
    end

    # The keyword levels of synchronous and temp_store.
    def self.named_level(name : String, text : String) : Int64
      word = text.downcase
      case name
      when "synchronous"
        {"off" => 0_i64, "normal" => 1_i64, "full" => 2_i64, "extra" => 3_i64}[word]? || 1_i64
      when "temp_store"
        {"default" => 0_i64, "file" => 1_i64, "memory" => 2_i64}[word]? || 0_i64
      else
        boolean(text) ? 1_i64 : 0_i64
      end
    end
  end

  # PRAGMA integrity_check and quick_check (*quick*): every table and index
  # b-tree is read, and each row is checked (`IntegrityRowCheck`). Without a
  # *schema* every database of the connection is checked, as in C. The
  # *argument*, as the statement writes it, is the most faults to report or
  # the one table to check: C reads the token after a minus sign as the number,
  # so -1 is 1, and a quoted number is a name.
  class IntegrityCheck
    # SQLITE_INTEGRITY_CHECK_ERROR_MAX: C stops at this many faults.
    MAXIMUM_PROBLEMS = 100_u32

    # The most faults this check reports.
    getter maximum_problems : UInt32 = MAXIMUM_PROBLEMS

    # The table the argument names; nil checks every table.
    @only_table : String? = nil
    @only_database : Database? = nil

    # An error a row's CHECK or generated column raised; C reports it after
    # the faults found before it.
    getter error : SQLError? = nil

    def initialize(@session : Session, @quick : Bool = false, @schema : String? = nil, argument : String? = nil)
      return unless argument
      if number = PragmaValue.int32(argument.lchop('-'))
        @maximum_problems = number.to_u32 if number > 0
      else
        @only_table = PragmaPlan.unquote(argument)
      end
    end

    def rows : Array(Array(Value))
      problems = [] of String
      find_the_only_table
      list_of_checks = list_of_schemas.map { |schema| row_checks(schema, problems) }
      # C compiles the whole check before it reads a row.
      list_of_checks.each &.each(&.compile)
      list_of_checks.each do |checks|
        run(checks, problems)
        break if @error
      end
      return [["ok"] of Value] if problems.empty? && @error.nil?
      problems.first(maximum_problems).map { |problem| [problem] of Value }
    end

    # sqlite3LocateTable: the argument names a table or a view, of the named
    # database or of the first that has one. A view has no row to check.
    private def find_the_only_table : Nil
      return unless name = @only_table
      list_of_databases = (schema = @schema) ? [@session.existing_database_named(schema)].compact : @session.list_of_databases
      @only_database = list_of_databases.find do |database|
        next false if database.page_count == 0
        database.schema.list_of_entries.any? do |entry|
          entry.object_type.in?("table", "view") && same_name?(entry.object_name, name)
        end
      end
      return if @only_database || SCHEMA_TABLES.includes?(name.downcase)
      raise SQLError.new("no such table: #{schema.try { |given| "#{given}." }}#{name}")
    end

    SCHEMA_TABLES = %w[sqlite_schema sqlite_master sqlite_temp_schema sqlite_temp_master]

    private def checks_table?(database : Database, name : String) : Bool
      return true unless only = @only_table
      same_name?(name, only) && database.same?(@only_database)
    end

    private def same_name?(name : String, other : String) : Bool
      name.compare(other, case_insensitive: true) == 0
    end

    # The databases to check, in C's order: main, temp, then the attached ones.
    private def list_of_schemas : Array(String)
      if schema = @schema
        return [schema]
      end
      ["main", "temp"] + @session.list_of_attached.map(&.first)
    end

    # The checks of every table of *schema*, whose name may be in use in
    # another database too.
    private def row_checks(schema : String, problems : Array(String)) : Array(IntegrityRowCheck)
      database = @session.existing_database_named(schema)
      return [] of IntegrityRowCheck if database.nil? || database.page_count == 0
      database.schema.list_of_tables.compact_map do |entry|
        next unless entry.has_a_btree? && checks_table?(database, entry.object_name)
        table = @session.write_table(entry.object_name, schema)
        IntegrityRowCheck.new(@session, table, @quick, problems, maximum_problems) if table
      rescue error : CorruptDatabase
        problems << (error.message || "database disk image is malformed")
        nil
      end
    end

    # Damage ends the check of its database; an error in a row ends the PRAGMA.
    private def run(checks : Array(IntegrityRowCheck), problems : Array(String)) : Nil
      checks.each do |check|
        return if problems.size >= maximum_problems
        check.check
      end
    rescue error : CorruptDatabase
      problems << (error.message || "database disk image is malformed")
    rescue error : SQLError
      @error = error if problems.size < maximum_problems
    end
  end
end
