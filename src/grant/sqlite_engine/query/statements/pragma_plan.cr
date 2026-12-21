module Grant::SQLiteEngine::Query
  # The PRAGMAs Grant, micrate and the Amber CLI send (pragma.html), with
  # the rows and column names pragma.c returns. A PRAGMA C does not know
  # does nothing and returns no rows, as in C.
  class PragmaPlan < StatementPlan
    USER_VERSION_OFFSET   = 60
    APPLICATION_ID_OFFSET = 68

    # PRAGMAs that report a setting held by the session or a pager,
    # with C's default and the column name of the row they return.
    REMEMBERED = {
      "synchronous"               => {2_i64, "synchronous"},
      "cache_size"                => {Pager::DEFAULT_CACHE_SIZE, "cache_size"},
      "wal_autocheckpoint"        => {1000_i64, "wal_autocheckpoint"},
      "temp_store"                => {0_i64, "temp_store"},
      "recursive_triggers"        => {0_i64, "recursive_triggers"},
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

    def initialize(@session : Session, @statement : SQL::Pragma)
      if schema = @statement.schema
        unless @session.schema?(schema.value)
          raise SQLError.new("unknown database #{schema.text}")
        end
      end
      name = @statement.name.value.downcase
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
                              when "cache_spill"                    then @statement.value ? [] of String : [name]
                              when "wal_checkpoint"                 then %w[busy log checkpointed]
                              when "foreign_key_check"              then ForeignKeyCheck.columns(@session, @statement.value.try { |text| PragmaPlan.unquote(text) }, @statement.schema.try(&.value))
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

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      name = @statement.name.value.downcase
      value = @statement.value.try { |text| PragmaPlan.unquote(text) }
      # C codes these as writes (sqlite3BeginWriteOperation, OP_SetCookie)
      # whether or not they change anything.
      @session.begin_write_check if name == "incremental_vacuum" || (name == "schema_version" && value)
      case name
      when "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list"
        return [] of Array(Value) unless value
        Catalog.rows("pragma_#{name}", value, @session, @statement.schema.try(&.value))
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
          @session.run_write(list_of_parameters, counts_changes: false) do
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
          pragma_database.pager.request_page_size(size.to_u32) if size && size > 0
          return [] of Array(Value)
        end
        [[pragma_database.pager.current_page_size.to_i64] of Value]
      when "page_count"
        [[pragma_database.page_count.to_i64] of Value]
      when "freelist_count"
        [[header_field(36).to_i64] of Value]
      when "encoding"
        [["UTF-8"] of Value]
      when "integrity_check", "quick_check"
        integrity_check(name, value)
      when "foreign_key_check"
        ForeignKeyCheck.new(@session, value, @statement.schema.try(&.value)).rows
      else
        return PragmaExtras.rows(@session, name, value, @statement.schema.try(&.value)) if PragmaExtras.columns(name, value)
        if name == "synchronous" && !value && (schema = @statement.schema)
          return [[0_i64] of Value] if schema.same?("temp")
          return [[pragma_database.pager.synchronous.value.to_i64] of Value] unless schema.same?("main")
        end
        if remembered = REMEMBERED[name]?
          if value
            number = if name == "query_only"
                       # A flag (PragTyp_FLAG): sqlite3GetBoolean, and only
                       # whether it is on is kept, as C's db->flags bit.
                       PragmaValue.boolean(value, false) ? 1_i64 : 0_i64
                     elsif name == "cache_size"
                       # PragTyp_CACHE_SIZE belongs to the schema. Keep
                       # sqlite3Atoi's signed int on the pager only.
                       apply_to_pager(name, PragmaValue.atoi(value))
                       return [] of Array(Value)
                     else
                       PragmaPlan.integer(value) || PragmaPlan.named_level(name, value)
                     end
            @session.pragma_values[name] = number
            apply_to_pager(name, number)
            return SETTING_RETURNS_ROW.includes?(name) ? [[number] of Value] : [] of Array(Value)
          end
          return [[cache_size.to_i64] of Value] if name == "cache_size"
          return [[@session.pragma_values[name]? || remembered[0].to_i64] of Value]
        end
        [] of Array(Value)
      end
    end

    # pragmaVtabFilter quotes the value, so even an integer supplied to a
    # table-valued check names a table. An unquoted integer limits errors.
    private def integrity_check(name : String, value : String?) : Array(Array(Value))
      schema = @statement.schema.try(&.value)
      if value && !PragmaValue.int32(@statement.value || "")
        table = @session.table(value, schema)
        unless table
          qualified = schema ? "#{schema}.#{value}" : value
          raise SQLError.new("no such table: #{qualified}")
        end
        return IntegrityCheck.new(@session, name == "quick_check", table.database, value).rows
      end
      IntegrityCheck.new(@session, name == "quick_check", pragma_database).rows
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

    # PragTyp_CACHE_SIZE belongs to the named schema. A fresh temp schema
    # reports zero even though its pager uses the default spill floor until
    # the first explicit assignment (including an assignment of zero).
    private def cache_size : Int32
      database = pragma_database
      pager = database.pager
      return 0 if database.same?(@session.temp_database) && !pager.has_explicit_cache_size?
      pager.cache_size
    end

    private def pragma_database : Database
      schema = @statement.schema
      return @session.database unless schema
      @session.database_named(schema.value) || raise SQLError.new("unknown database #{schema.text}")
    end

    # PRAGMA cache_spill (pragma.c, PragTyp_CACHE_SPILL): read, the spill
    # size in pages, or 0 while spills are off. Set, a value that reads as
    # a 32-bit integer (sqlite3GetInt32) sets the size, and the value as a
    # boolean (sqlite3GetBoolean, defaulting to whether that integer, else
    # 1, is nonzero) turns spills on or off.
    private def cache_spill(value : String?) : Array(Array(Value))
      pager = pragma_database.pager
      return [[pager.cache_spill_report.to_i64] of Value] unless value
      size = PragmaValue.int32(value)
      pager.cache_spill_size = size if size
      # SQLite_CacheSpill is connection-wide, unlike the numeric threshold.
      allowed = PragmaValue.boolean(value, (size || 1) != 0)
      @session.each_database_in_search_order(&.pager.cache_spill_allowed=(allowed))
      [] of Array(Value)
    end

    JOURNAL_MODES = %w[delete persist off truncate memory wal]

    # journal_mode: WAL, or a rollback journal (the engine deletes it at
    # each commit whichever rollback mode is named, and reports the mode
    # named). Changing into or out of WAL is refused inside a transaction,
    # and leaving WAL needs every other connection closed. An in-memory
    # database reports "memory".
    private def journal_mode(value : String?) : Array(Array(Value))
      database = pragma_database
      if database.file_name.empty?
        mode = database.same?(@session.temp_database) ? "delete" : "memory"
        return [[mode] of Value]
      end
      pager = database.pager
      if value.nil? && !database.same?(@session.database)
        return [[pager.wal_mode? ? "wal" : "delete"] of Value]
      end
      current = pager.wal_mode? ? "wal" : (@session.pragma_values["journal_mode"]?.as?(String) || "delete")
      mode = value.try(&.downcase)
      return [[current] of Value] unless mode && JOURNAL_MODES.includes?(mode)
      if mode == "wal" || pager.wal_mode?
        if mode != current && @session.in_transaction?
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
      return unless name == "synchronous" || name == "wal_autocheckpoint"
      apply_to_pager(name, number.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32)
    end

    private def apply_to_pager(name : String, number : Int32) : Nil
      pager = @session.database.pager
      case name
      when "synchronous"
        pager.synchronous = Synchronous.from_value(number.clamp(0_i64, 3_i64).to_i32)
      when "cache_size"
        pragma_database.pager.cache_size = number
      when "wal_autocheckpoint"
        pager.wal_autocheckpoint = number.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
      end
    end

    private def header_field(offset : Int32) : UInt32
      return 0_u32 if @session.database.page_count == 0
      @session.database.pager.header_field(offset)
    end

    # Dequotes a PRAGMA token just once, using the same delimiter and
    # doubled-quote rules as identifiers in a table definition.
    def self.unquote(text : String) : String
      WriteTable.dequoted(text)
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

  # PRAGMA integrity_check: every table and index b-tree is read, each
  # row's whole entry (key and rowid) in every index of its table is
  # present, and an index without a WHERE holds no others (C counts the
  # entries of a partial index nowhere). PRAGMA quick_check (*quick*,
  # C's isQuick) skips the per-row lookup and keeps the entry count.
  class IntegrityCheck
    # Checks the selected database, optionally restricting the scan to one table.
    def initialize(@session : Session, @quick : Bool, @database : Database, @table_name : String? = nil)
    end

    def rows : Array(Array(Value))
      problems = [] of String
      database = @database
      return [["ok"] of Value] if database.page_count == 0
      begin
        database.schema.list_of_tables.each do |entry|
          next unless entry.has_a_btree?
          if target = @table_name
            next unless entry.object_name.compare(target, case_insensitive: true) == 0
          end
          table = @session.write_table(entry.object_name, @session.schema_name_of(database))
          next unless table
          counts = Hash(String, Int64).new(0_i64)
          run = WriteRun.new(@session, [] of Value)
          run.cursor_rows(table) do |rowid, row|
            table.list_of_index_layouts.each do |index|
              next unless run.index_includes?(table, index, row, rowid)
              counts[index.entry.object_name] += 1
              next if @quick
              entry_values = run.index_entry(table, index, database.stored_values(table.definition, row), rowid)
              unless database.index_holds?(index, entry_values)
                problems << "row #{rowid} missing from index #{index.entry.object_name}"
              end
            end
          end
          table.list_of_index_layouts.each do |index|
            next if index.partial?
            entries = 0_i64
            database.each_index_entry(index.entry) { entries += 1 }
            if entries != counts[index.entry.object_name]
              problems << "wrong # of entries in index #{index.entry.object_name}"
            end
          end
        end
      rescue error : CorruptDatabase
        problems << (error.message || "database disk image is malformed")
      end
      return [["ok"] of Value] if problems.empty?
      problems.first(100).map { |problem| [problem] of Value }
    end
  end
end
