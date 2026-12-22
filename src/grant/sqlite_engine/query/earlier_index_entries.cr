module Grant::SQLiteEngine::Query
  # Which indexes of one database file this process has compared with their
  # rows, shared by its connections to the file. Nothing is written to the
  # file. The entry goes when the last connection closes, so a file later
  # made at the same path is compared again.
  class ComparedIndexes
    # An index as compared: its root page, its CREATE INDEX (nil for an
    # automatic one) and its table's CREATE TABLE, which can hold the
    # expression of a key column.
    alias Key = {UInt32, String?, String?}

    enum Outcome : UInt8
      Right
      # Two rows conflict under the UNIQUE index: a rebuild cannot succeed.
      Conflicting
    end

    @@by_path = {} of String => ComparedIndexes
    @@lock = Mutex.new

    # What is known of the file at *path*, for one more connection; a
    # database in memory (an empty *path*) shares with none.
    # collar: none, a lookup without bounds; earlier_index_entries_spec.cr covers it
    def self.for_connection_to(path : String) : ComparedIndexes
      information = path.empty? ? nil : File.info?(path)
      return new(nil) unless information
      @@lock.synchronize do
        known = @@by_path[path]?
        # Another file may have taken the path while the first is still open.
        unless known && known.same_file?(information)
          known = @@by_path[path] = new(information)
        end
        known.connection_count += 1_u32
        known
      end
    end

    # A connection closed.
    # collar: none, it has one path; earlier_index_entries_spec.cr covers it under .for_connection_to
    def leave : Nil
      @@lock.synchronize do
        @connection_count -= 1_u32 if @connection_count > 0
        @@by_path.reject! { |_, known| known.same?(self) } if @connection_count == 0
      end
    end

    protected property connection_count = 0_u32

    # Goes up when the file's contents are replaced (a restore).
    getter epoch = 0_u32
    @outcomes = {} of Key => Outcome
    @outcomes_lock = Mutex.new

    def initialize(@information : File::Info?)
    end

    # collar: none, .for_connection_to calls it; earlier_index_entries_spec.cr covers it there
    protected def same_file?(information : File::Info) : Bool
      @information.try(&.same_file?(information)) || false
    end

    def outcome_of(key : Key) : Outcome?
      @outcomes_lock.synchronize { @outcomes[key]? }
    end

    def record_outcome(key : Key, outcome : Outcome) : Nil
      @outcomes_lock.synchronize { @outcomes[key] = outcome }
    end

    def forget : Nil
      @outcomes_lock.synchronize do
        @outcomes.clear
        @epoch &+= 1_u32
      end
    end
  end

  # Finds the indexes whose entries an earlier Grant release wrote in the
  # wrong order or with the wrong values, and rebuilds them (#455).
  #
  # Grant 0.27.0 through 0.32.1 took `(email COLLATE NOCASE)` for an
  # expression sorted by BINARY and `'email'` for a text. An index of such a
  # form (`EarlierIndexForms`) is compared with its table's rows once per process, before the connection's first statement. A wrong one
  # is rebuilt there, in a transaction of its own. When that cannot be done
  # (rows conflict, the file is read-only, the drive is full, a transaction is
  # open) a statement
  # that uses the index fails with an error that names it, and every other
  # statement works.
  class EarlierIndexEntries
    Log = ::Log.for("grant.sqlite_engine")

    @compared_under : SchemaStamp? = nil
    @epoch = 0_u32
    # The pager generation in which an index was refused: another connection
    # may have repaired it since.
    @refused_in : Int32? = nil
    # An index waits for the open transaction to end before its rebuild.
    @waiting = false

    getter compared : ComparedIndexes

    def initialize(@session : Session)
      @compared = ComparedIndexes.for_connection_to(@session.database.file_name)
    end

    # Whether `settle` has something to do, as far as this connection has
    # read the file.
    # collar: none, a flag read before each statement; earlier_index_entries_spec.cr covers what it lets through under #settle
    def due? : Bool
      return true if @epoch != @compared.epoch || @compared_under != @session.schema_stamp
      return true if @waiting && !@session.in_transaction?
      refused_in = @refused_in
      !refused_in.nil? && refused_in != @session.database.pager.generation
    end

    # Compares the indexes again before the next statement (a REINDEX ran).
    def compare_again : Nil
      @compared_under = nil
    end

    # Compares each index of an affected form not yet found right, and
    # rebuilds or refuses the wrong ones. The caller holds the read lock.
    def settle : Nil
      @waiting = false
      @refused_in = nil
      @session.list_of_databases.each do |database|
        next if database.same?(@session.temp_database) || database.page_count == 0
        refused_before = database.take_refused_indexes
        each_affected_index(database) do |table, layout|
          settle_index(database, table, layout, refused_before.has_key?(layout.entry.root_page))
        end
      end
      @epoch = @compared.epoch
      @compared_under = @session.schema_stamp
    end

    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def each_affected_index(database : Database, & : WriteTable, IndexLayout ->) : Nil
      list_of_affected_tables(database).each do |table_name|
        table = begin
          @session.write_table(table_name, @session.schema_name_of(database))
        rescue UnsupportedSQL | SchemaError | SchemaTokenizer::Malformed
          # The engine cannot use the table: the statement that names it says so.
          nil
        end
        next unless table
        table.list_of_index_layouts.each { |layout| yield table, layout if EarlierIndexForms.changed_form?(table, layout) }
      end
    end

    # The tables whose SQL, with that of an index, can hold an affected form.
    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def list_of_affected_tables(database : Database) : Array(String)
      schema = database.schema
      list_of_indexes = schema.list_of_indexes
      return [] of String if list_of_indexes.empty?
      table_sql = schema.list_of_tables.to_h { |entry| {entry.object_name.downcase, entry.sql || ""} }
      list = [] of String
      list_of_indexes.each do |entry|
        next if list.includes?(entry.table_name)
        list << entry.table_name if EarlierIndexForms.may_hold_one?(table_sql[entry.table_name.downcase]? || "", entry.sql)
      end
      list
    end

    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def settle_index(database : Database, table : WriteTable, layout : IndexLayout, refused_before : Bool) : Nil
      key = {layout.entry.root_page, layout.entry.sql, table.table_info.entry.sql}
      shared = database.same?(@session.database)
      outcome = shared ? @compared.outcome_of(key) : nil
      return if outcome == ComparedIndexes::Outcome::Right
      in_write = database.pager.in_write_transaction?
      if right?(database, table, layout)
        # A rebuild inside the open transaction may still be rolled back.
        return refuse_until_the_transaction_ends(database, layout) if in_write && refused_before
        @compared.record_outcome(key, ComparedIndexes::Outcome::Right) if shared && !in_write
        return
      end
      if @session.in_transaction?
        refuse_until_the_transaction_ends(database, layout)
      elsif outcome == ComparedIndexes::Outcome::Conflicting
        refuse_conflict(database, table, layout)
      else
        rebuild(database, table, layout)
        @compared.record_outcome(key, ComparedIndexes::Outcome::Right) if shared
      end
    rescue error : ConstraintError
      @compared.record_outcome(key, ComparedIndexes::Outcome::Conflicting) if shared && key
      refuse_conflict(database, table, layout)
    rescue error : ReadOnlyDatabase | File::AccessDeniedError
      refuse_read_only(database, layout)
    rescue error : DatabaseFull | IO::Error
      refuse(database, layout, "rebuilding it needs free room for a copy of the index (#{error.message}). " \
                               "Make room, then run REINDEX #{quoted(layout.entry.object_name)}")
    rescue error : SQLError
      raise error unless error.result_code == Session::READONLY_CODE
      refuse_read_only(database, layout)
    end

    # REINDEX in a transaction of its own. Another process may have rebuilt
    # the index before this one got the write lock.
    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def rebuild(database : Database, table : WriteTable, layout : IndexLayout) : Nil
      name = layout.entry.object_name
      @session.run_write([] of Value, counts_changes: false) do |run|
        unless right?(database, table, layout)
          Log.info { "Rebuilding index #{name} of #{table.name}: an earlier Grant release wrote its entries wrongly" }
          database.rebuild_index(layout.entry, run)
          Log.info { "Rebuilt index #{name} of #{table.name}" }
        end
        nil
      end
    end

    # Whether the index holds exactly the entries of its table's rows, in
    # its order, and no two equal keys when it is UNIQUE. The rows come in
    # another order than the entries, so both sides are summed.
    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def right?(database : Database, table : WriteTable, layout : IndexLayout) : Bool
      previous = nil.as(Array(Value)?)
      entry_count = 0_u64
      entry_sum = 0_u64
      database.each_index_entry(layout.entry) do |entry|
        if previous
          return false unless layout.comparator.compare(previous, entry) < 0
          return false if layout.unique? && layout.same_index_key?(previous, entry)
        end
        previous = entry
        entry_count += 1
        entry_sum &+= entry.hash
      end
      run = WriteRun.new(@session, [] of Value)
      run.cursor_rows(table) do |rowid, row|
        values = database.stored_values(table.definition, row)
        next unless run.index_includes?(table, layout, values, rowid)
        return false if entry_count == 0
        entry_count -= 1
        entry_sum &-= run.index_entry(table, layout, values, rowid).hash
      end
      entry_count == 0 && entry_sum == 0
    end

    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def refuse(database : Database, layout : IndexLayout, reason : String) : Nil
      @refused_in = @session.database.pager.generation
      name = layout.entry.object_name
      database.refuse_index(layout.entry.root_page,
        "index #{name} of #{layout.entry.table_name} has wrong entries from an earlier Grant release: #{reason}")
    end

    private def refuse_until_the_transaction_ends(database : Database, layout : IndexLayout) : Nil
      @waiting = true
      refuse(database, layout, "it is rebuilt before the next statement outside a transaction, so end this one and try again")
    end

    private def refuse_read_only(database : Database, layout : IndexLayout) : Nil
      refuse(database, layout, "run REINDEX #{quoted(layout.entry.object_name)} on a connection that can write")
    end

    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def refuse_conflict(database : Database, table : WriteTable, layout : IndexLayout) : Nil
      repair = if layout.entry.sql
                 "DROP INDEX #{quoted(layout.entry.object_name)}, change those rows and create the index again"
               else
                 # An automatic index goes only with its table.
                 "copy the rows to keep into a new table, DROP TABLE #{quoted(table.name)} and rename the new one"
               end
      refuse(database, layout, "REINDEX fails because rows conflict under its UNIQUE rule. " \
                               "List them with: #{conflict_query(table, layout)}; then #{repair}")
    end

    # The query that lists the rows with equal keys in *layout*.
    # collar: none, #settle reaches it; earlier_index_entries_spec.cr covers it there
    private def conflict_query(table : WriteTable, layout : IndexLayout) : String
      statement = layout.entry.sql.try { |sql| SQL::Parser.parse_schema(sql) }
      terms = statement.is_a?(SQL::CreateIndex) ? statement.columns : [] of SQL::OrderingTerm
      keys = layout.list_of_key_positions.map_with_index do |position, index|
        next quoted(table.definition.list_of_columns[position].column_name) if position >= 0
        terms[index]?.try(&.expression.to_sql) || "NULL"
      end
      String.build do |io|
        io << "SELECT " << keys.join(", ") << ", count(*)"
        io << ", group_concat(rowid)" unless table.definition.without_rowid?
        io << " FROM " << quoted(table.name) << " NOT INDEXED WHERE "
        keys.join(io, " AND ") { |key, inner| inner << key << " IS NOT NULL" }
        if statement.is_a?(SQL::CreateIndex) && (where = statement.where)
          io << " AND (" << where.to_sql << ')'
        end
        io << " GROUP BY "
        keys.each_with_index do |key, index|
          io << ", " if index > 0
          io << key << " COLLATE " << layout.comparator.list_of_key_columns[index].collation.to_s.upcase
        end
        io << " HAVING count(*) > 1"
      end
    end

    private def quoted(name : String) : String
      %("#{name.gsub('"', "\"\"")}")
    end
  end

  class Session
    # The indexes earlier releases wrote wrongly, compared and rebuilt.
    getter earlier_index_entries : EarlierIndexEntries { EarlierIndexEntries.new(self) }

    # Before a statement compiles, under its read lock.
    # collar: none, it calls EarlierIndexEntries#settle; earlier_index_entries_spec.cr covers it there
    def settle_earlier_index_entries : Nil
      earlier = earlier_index_entries
      earlier.settle if earlier.due?
    end

    # Before BEGIN or SAVEPOINT opens a transaction, in which no index is
    # rebuilt. These take no lock in C, so when another connection holds the
    # file the comparison is left to the next statement.
    # collar: none, it calls EarlierIndexEntries#settle; earlier_index_entries_spec.cr covers it there
    def settle_earlier_index_entries_before_a_transaction : Nil
      return if in_transaction? || !earlier_index_entries.due?
      begin
        @database.pager.acquire_read_lock
      rescue Busy
        return
      end
      begin
        @open_statement_reads += 1
        refresh_after_other_connections
        settle_earlier_index_entries
      ensure
        end_statement_read
      end
    end

    # The connection closes.
    def forget_earlier_index_entries : Nil
      @earlier_index_entries.try(&.compared.leave)
      @earlier_index_entries = nil
    end
  end
end
