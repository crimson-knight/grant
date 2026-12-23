module Grant::SQLiteEngine::Query
  # A SAVEPOINT on the session's stack: its name, the pagers' savepoint
  # depth for it, and the point its rows without a parent go back to.
  record SavepointMark, savepoint_name : String, depth : UInt32, lost_parents : UInt32

  class Session
    # PRAGMA foreign_keys (off by default, as C's default build).
    getter? foreign_keys = false

    # What a compiled statement fires depends on it, so statements compile again.
    def foreign_keys=(enforced : Bool) : Bool
      count_schema_change unless enforced == @foreign_keys
      @foreign_keys = enforced
    end

    # PRAGMA defer_foreign_keys: immediate constraints count as deferred.
    getter? defer_foreign_keys = false
    # The rows the open transaction left without a parent, judged at COMMIT.
    getter lost_parents = LostParents.new
    # Whether PRAGMA defer_foreign_keys was turned off while rows waited. C
    # forgets their count and stores them: a named difference (#382). The engine
    # judges them, also under a parent table made again without its key.
    @deferral_ended = false
    # PRAGMA busy_timeout, in milliseconds.
    property busy_timeout = 0
    # The values the PRAGMAs the engine accepts without acting on report.
    getter pragma_values = {} of String => Value

    # PRAGMA case_sensitive_like: LIKE and like() compare ASCII case while
    # it is on (sqlite3RegisterLikeFunctions with caseSensitive).
    property? case_sensitive_like = false

    # Set once PRAGMA case_sensitive_like is given any value: C's
    # sqlite3RegisterLikeFunctions registers like() again without
    # SQLITE_FUNC_CONSTANT, so for the rest of the connection LIKE is a
    # non-deterministic function, which generated columns, index
    # expressions and partial-index WHERE clauses refuse.
    property? like_registered_again = false

    # True for LIKE (the operator, or like() with two or three arguments)
    # once like() is no longer deterministic; GLOB keeps its flag.
    def nondeterministic_like?(expression : SQL::Expression) : Bool
      return false unless like_registered_again?
      case expression
      when SQL::LikeOperation then expression.operator == "LIKE"
      when SQL::FunctionCall  then expression.name.value.compare("like", case_insensitive: true) == 0 && expression.arguments.size.in?(2..3)
      else                         false
      end
    end

    # SQLITE_READONLY.
    READONLY_CODE = 8

    # PRAGMA query_only: every write is refused while it is on.
    def query_only? : Bool
      (@pragma_values["query_only"]? || 0_i64) != 0_i64
    end

    # OP_Transaction with a write flag: the one place C refuses a write
    # under PRAGMA query_only, with SQLITE_READONLY, before anything
    # changes. A statement calls it when C would code a write transaction
    # for it; one that compiles to no write never does, and succeeds.
    def begin_write_check : Nil
      raise SQLError.new("attempt to write a readonly database", READONLY_CODE) if query_only?
    end

    # PRAGMA writable_schema is on: C then lets statements write
    # sqlite_schema rows, which the engine does not do.
    def writable_schema? : Bool
      @pragma_values["writable_schema"]? == 1_i64
    end

    # True between BEGIN (or a SAVEPOINT outside a transaction) and the
    # COMMIT or ROLLBACK that ends it.
    getter? in_transaction = false
    getter list_of_savepoints = [] of SavepointMark
    # The transaction was opened by SAVEPOINT, so releasing its outermost
    # savepoint commits it.
    @opened_by_savepoint = false

    @write_tables = {} of {UInt64, String} => WriteTable
    # The children of one parent, in schema order, with one entry per table.
    private alias ChildTables = Array(WriteTable)

    @child_tables : Hash(Database, Hash(String, ChildTables))? = nil

    def reset_schema : Nil
      previous_def
      @write_tables.clear
      @child_tables = nil
      @database.forget_layouts
      each_secondary_database(&.forget_layouts)
    end

    # The rules for writing rows of *name*, or nil when there is no such
    # table.
    def write_table(name : String, schema : String? = nil) : WriteTable?
      table(name, schema).try { |info| write_table(info) }
    end

    # The rules for writing rows of the table *info*.
    # collar: none, only #write_table and the lookups of a write call it; named_source_differential_spec.cr covers it through SQL
    protected def write_table(info : TableInfo) : WriteTable
      key = {info.database.object_id, info.name.downcase}
      cached = @write_tables[key]?
      return cached if cached && cached.table_info.same?(info)
      info.check_readable
      @write_tables[key] = WriteTable.new(info, info.database.write_layout(info.name))
    end

    # Tests for a view in exactly *database*, including one whose name
    # also belongs to a table in another schema.
    def view_in_schema?(name : String, database : Database) : Bool
      return false if database.page_count == 0
      database.schema.list_of_entries.any? do |entry|
        entry.object_type == "view" && entry.object_name.compare(name, case_insensitive: true) == 0
      end
    end

    # sqlite3FkReferences reads the parent schema's hash. Keep the resolved
    # tables so a second lookup cannot substitute a same-named temp child.
    def list_of_child_tables(parent : WriteTable) : ChildTables
      database = parent.database
      schemas = @child_tables ||= {} of Database => Hash(String, ChildTables)
      map = schemas[database] ||= child_tables_in(database)
      # Keys are lower case: a lower-case name is looked up as it is. With
      # no foreign key in the schema, no name is lowered (a write asks for
      # every row it changes).
      return NO_CHILD_TABLES if map.empty?
      map[parent.name]? || map[parent.name.downcase]? || NO_CHILD_TABLES
    end

    private def child_tables_in(database : Database) : Hash(String, ChildTables)
      found = {} of String => ChildTables
      return found if database.page_count == 0
      schema = schema_name_of(database)
      database.schema.list_of_tables.each do |entry|
        sql = entry.sql
        next unless sql && TextScan.contains_ignoring_case?(sql, "references")
        child = write_table(entry.object_name, schema)
        next unless child
        child.list_of_foreign_keys.each do |rule|
          list = found[rule.parent_table.downcase] ||= [] of WriteTable
          # All of this child's rules are consecutive in the schema walk.
          list << child unless list.last? == child
        end
      end
      found
    end

    # The child tables of a table no foreign key names; nothing changes it.
    NO_CHILD_TABLES = [] of WriteTable

    # --- Transactions -------------------------------------------------------
    #
    # Main, temp and each attached database take part in the open transaction
    # alike. A file in the write holds one pager savepoint for each SAVEPOINT,
    # statement and undo point of the connection. A file that joins later opens
    # the ones it misses (sqlite3BtreeBeginTrans), so a rollback to any of them
    # undoes all it wrote.

    # The savepoints open in each file in the write.
    @savepoint_depth = 0_u32

    private def each_file_in_write(& : Database ->) : Nil
      yield @database if @database.pager.in_write_transaction?
      each_secondary_database do |database|
        yield database if database.pager.in_write_transaction?
      end
    end

    # Whether the open transaction, or the running statement, writes a file.
    private def writing? : Bool
      each_file_in_write { return true }
      false
    end

    private def open_missing_savepoints(pager : Pager) : Nil
      while pager.savepoint_depth < @savepoint_depth
        pager.open_savepoint
      end
    end

    # collar: none, only #run_write, #open_undo_point and WriteRun call it; freed_page_bytes_differential_spec.cr covers it through SQL
    protected def uncount_statement : Nil
      each_file_in_write(&.pager.uncount_statement)
    end

    # collar: none, only WriteRun calls it; statement_journal_spec.cr covers it
    protected def skip_savepoint_images : Nil
      each_file_in_write(&.pager.skip_savepoint_images)
    end

    private def open_savepoint_everywhere : UInt32
      each_file_in_write(&.pager.open_savepoint)
      @savepoint_depth += 1
    end

    private def release_savepoint_everywhere(depth : UInt32) : Nil
      each_file_in_write(&.pager.release_savepoint(depth))
      @savepoint_depth = depth - 1
    end

    private def rollback_to_savepoint_everywhere(depth : UInt32) : Nil
      save_positions_of_open_reads if writing?
      each_file_in_write(&.pager.rollback_to_savepoint(depth))
      @savepoint_depth = depth
    end

    # vdbeCommit. First every file takes the lock its commit needs: COMMIT
    # waits up to busy_timeout for the readers of a rollback-journal database
    # (pager_wait_on_lock), and still refused has written nothing, so the
    # transaction stays open and COMMIT can be tried again. Then every such
    # database is written and synced, and only when all of that went well does
    # the first file become permanent.
    private def commit_everywhere(handler : BusyWait::Handler? = nil) : Nil
      each_file_in_write do |database|
        wait_while_busy(handler: handler) { database.pager.lock_for_commit }
      end
      list_of_committed = PreparedQuery::NO_FILES
      begin
        each_file_in_write(&.pager.write_for_commit)
        # A WAL can still fail to take the changed pages, so it goes before the
        # journals, whose end writes nothing.
        {true, false}.each do |wal_mode|
          each_file_in_write do |database|
            next unless database.pager.wal_mode? == wal_mode
            database.pager.finish_commit
            list_of_committed += only_file(database)
          end
        end
      rescue error : IO::Error
        raise storage_error(error, list_of_committed)
      end
      @savepoint_depth = 0_u32
    end

    # SQLITE_FULL and SQLITE_IOERR.
    FULL_CODE     = 13
    IO_ERROR_CODE = 10

    # What a failed write to a file is to C. A COMMIT that failed after some
    # files became permanent says which: C's message leaves that out.
    # collar: none, only #commit_everywhere and #run_write call it; commit_failure_differential_spec.cr covers it through SQL
    private def storage_error(error : IO::Error, list_of_committed : Array(Database) = PreparedQuery::NO_FILES) : SQLError
      full = error.os_error == {% if flag?(:win32) %} WinError::ERROR_DISK_FULL {% else %} Errno::ENOSPC {% end %}
      message = full ? "database or disk is full" : "disk I/O error"
      unless list_of_committed.empty?
        names = list_of_committed.join(", ") { |database| schema_name_of(database) }
        message += " (COMMIT stored the changes to #{names} and rolled the others back)"
      end
      SQLError.new(message, full ? FULL_CODE : IO_ERROR_CODE)
    end

    private def rollback_everywhere : Nil
      save_positions_of_open_reads
      each_file_in_write(&.pager.rollback)
      @savepoint_depth = 0_u32
    end

    # Starts the write of each file in *list_of_files*, for the open
    # transaction or for one statement, and of no other file
    # (sqlite3BeginWriteOperation). A file whose write cannot start fails the
    # statement. In a transaction the files before it stay in the write, as in C.
    #
    # *exclusive* is BEGIN EXCLUSIVE: with a rollback journal each file also
    # takes the EXCLUSIVE lock. *compiled* is false for a BEGIN, whose program
    # depends on no schema.
    def begin_write_transaction(list_of_files : Array(Database), exclusive : Bool = false, compiled : Bool = true) : Nil
      # A write while PRAGMA query_only is on fails before it changes
      # anything, inside a transaction too.
      begin_write_check
      return if @list_of_attached.empty? && list_of_files.size == 1 && list_of_files[0].pager.in_write_transaction?
      list_of_files_read = @in_transaction && !@list_of_attached.empty? ? files_read_by_writer : PreparedQuery::NO_FILES
      if list_of_files_read.empty?
        list_of_files.each { |file| start_write(file, exclusive, compiled) }
      else
        # OP_Transaction of each file the statement uses, by number: a write,
        # or a read that the transaction keeps.
        in_schema_order(list_of_files + list_of_files_read).each do |file|
          if list_of_files.any?(&.same?(file))
            start_write(file, exclusive, compiled)
          else
            hold_read_lock(file)
          end
        end
      end
    rescue error
      rollback_everywhere if !@in_transaction && writing?
      raise error
    end

    # Takes the write lock of *file*, waiting up to busy_timeout for another
    # connection to finish. The SAVEPOINTs declared before it open in its
    # pager here.
    #
    # A file the transaction has read keeps its snapshot (in WAL mode) or its
    # SHARED lock (with a rollback journal), and so does one another statement
    # still reads: a busy write lock or a newer commit fails at once
    # ("database is locked"), as C skips the busy handler once a read
    # transaction is open (sqlite3BtreeBeginTrans). Otherwise the statement
    # waits, holding no lock on the file between tries, and moves to the newest
    # snapshot; when that changed the schema, it fails with SQLITE_SCHEMA rather
    # than run a plan compiled for the old one.
    private def start_write(file : Database, exclusive : Bool, compiled : Bool) : Nil
      pager = file.pager
      return if pager.in_write_transaction?
      if keeps_its_snapshot?(file)
        begin
          pager.begin_write(refresh_snapshot: false, exclusive: exclusive)
        rescue error : Busy
          raise SQLError.new("database is locked", 5, error.extended_result_code)
        end
      else
        generation = pager.generation
        cookie = file.header.try(&.schema_cookie)
        begin
          # On the statement's busy handler, which its SHARED wait drew
          # from already: one budget per step, as C's nBusy (#216).
          wait_while_busy(yielding: pager, handler: @database.pager.busy_handler) { pager.begin_write(exclusive: exclusive) }
        rescue error : SQLError
          forget_unpinned_transaction_read if file.same?(@database)
          raise error
        end
        if pager.generation != generation && file.header.try(&.schema_cookie) != cookie
          reset_schema
          if compiled
            pager.rollback
            raise SQLError.new("database schema has changed", 17)
          end
        end
      end
      open_missing_savepoints(pager)
      refresh_after_other_connections if file.same?(@database)
    end

    # Whether a read transaction of C's is open on *file*: the open
    # transaction read it in an earlier statement, or another statement reads
    # it now.
    private def keeps_its_snapshot?(file : Database) : Bool
      return @transaction_snapshot_pinned || @open_main_reads > 1 if file.same?(@database)
      return true if @list_of_files_held.any?(&.same?(file))
      file.pager.read_depth > (@running_query.try(&.locks?(file)) ? 1 : 0)
    end

    # Runs *block* until it stops raising Busy, sleeping between tries as
    # C's busy handler does for up to busy_timeout milliseconds
    # (sqlite3_busy_timeout), then raises "database is locked". The
    # reads of *yielding* give up their lock before each sleep
    # (`Pager#yield_read_lock`). *handler* is a busy handler
    # whose earlier waits count (nil: a new one).
    private def wait_while_busy(yielding : Pager? = nil, handler : BusyWait::Handler? = nil, & : ->) : Nil
      loop do
        yield
        return
      rescue Busy
        yielding.try(&.yield_read_lock)
        handler ||= BusyWait::Handler.new(@busy_timeout.milliseconds)
        raise SQLError.new("database is locked", 5) unless handler.waited_for_another_try?
      end
    end

    # A transaction whose first statement could not take the write lock
    # has read nothing: it keeps no read of its own, so its next write
    # waits again, as C's transaction is back to no lock after SQLITE_BUSY.
    private def forget_unpinned_transaction_read : Nil
      return unless @holds_transaction_read_lock
      return if @transaction_snapshot_pinned
      @holds_transaction_read_lock = false
      @database.pager.release_read_lock
    end

    # The statements reading now (stepped and not yet finished), this
    # connection's own read transactions in C's terms.
    @open_statement_reads = 0

    # Those of them that read the main database.
    @open_main_reads = 0_u32

    # The queries among them, whose cursors a write by another statement
    # must leave able to go on (BtShared.pCursor).
    @list_of_open_reads = [] of PreparedQuery

    # *query* reads from its first step until `forget_open_read`.
    def add_open_read(query : PreparedQuery) : Nil
      @list_of_open_reads << query
    end

    def forget_open_read(query : PreparedQuery) : Nil
      position = @list_of_open_reads.rindex(&.same?(query))
      @list_of_open_reads.delete_at(position) if position
    end

    private def save_positions_of_open_reads : Nil
      @list_of_open_reads.each(&.save_position)
    end

    # After a rollback of the open transaction or to one of its savepoints:
    # the queries fail when a statement of the transaction wrote a schema
    # cookie, undone or not.
    private def abort_open_reads_after_schema_change : Nil
      changed = @database.schema_cookie_written?
      each_secondary_database { |database| changed ||= database.schema_cookie_written? }
      return unless changed
      count_schema_change
      forget_schemas
      @list_of_open_reads.each(&.abort_position)
    end

    private def forget_schema_cookie_writes : Nil
      @database.schema_cookie_written = false
      each_secondary_database { |database| database.schema_cookie_written = false }
    end

    # OP_Destroy: a b-tree goes only while no other statement reads.
    # *cookie_written_in* is the database whose schema cookie C's program
    # wrote before it came to the b-tree.
    def check_no_other_statement_reads(cookie_written_in : Database?) : Nil
      return unless @open_statement_reads > 1
      cookie_written_in.schema_cookie_written = true if cookie_written_in
      raise SQLError.new("database table is locked", SQLError::LOCKED)
    end

    @seen_generation = 0
    @holds_transaction_read_lock = false

    # A statement starts reading: a SHARED lock for the statement, and in a
    # transaction one more held until it ends, as C keeps SHARED from the
    # first read to COMMIT. Pages and schema another connection changed are
    # dropped first. The wait for SHARED draws from the statement's busy
    # handler (`Pager#busy_handler`), as C's pager_wait_on_lock does.
    #
    # A *query* that does not use main only looks whether its schema changed,
    # when no other connection has main locked.
    def begin_statement_read(query : PreparedQuery? = nil) : Nil
      if query.nil? || query.uses_main?
        begin_main_read
        query.try(&.main_read = MainRead::Held)
      else
        begin
          @database.pager.with_read_lock { }
        rescue Busy
        end
        query.main_read = MainRead::Skipped
      end
      @open_statement_reads += 1
      refresh_after_other_connections
    end

    # The read of the schema that preparing a statement needs. A main database
    # that another connection has locked is waited for only when its schema was
    # not read yet (sqlite3ReadSchema): false then, and the caller ends no read.
    # collar: none, only the driver's prepare calls it; write_locks_differential_spec.cr covers it through SQL
    def begin_schema_read : Bool
      holds_schema = @database.holds_schema?
      begin
        @database.pager.acquire_read_lock
      rescue Busy
        return false if holds_schema
        begin_main_read(for_transaction: false)
      else
        @open_main_reads += 1
      end
      @open_statement_reads += 1
      begin
        refresh_after_other_connections
        load_schemas
      rescue error
        # The caller ends only a read that it was given.
        end_statement_read
        raise error
      end
      true
    end

    # sqlite3Init: the schema of every file comes into memory with the first
    # that is needed, so a file locked later is still known.
    # collar: none, only #begin_schema_read and SchemaPlan call it; write_locks_differential_spec.cr covers it through SQL
    protected def load_schemas : Nil
      @database.schema unless @database.holds_schema?
      @list_of_attached.each do |(_, file)|
        file.schema unless file.holds_schema?
      rescue Busy
      end
      check_schema
    end

    # collar: none, only #begin_statement_read and PreparedQuery call it; write_locks_differential_spec.cr covers it through SQL
    #
    # With *for_transaction* false (preparing a statement, which reads only
    # the schema) the open transaction keeps no read of its own, as C's
    # schema load opens and closes its own read transaction
    # (sqlite3InitOne): a deferred transaction's first write can then still
    # wait for the write lock and move to the newest snapshot.
    protected def begin_main_read(for_transaction : Bool = true) : Nil
      pager = @database.pager
      wait_while_busy(handler: pager.busy_handler) { pager.acquire_read_lock }
      @open_main_reads += 1
      return unless for_transaction && @in_transaction && !@holds_transaction_read_lock
      pager.acquire_read_lock
      @holds_transaction_read_lock = true
    end

    # collar: none, only the driver calls it; write_locks_differential_spec.cr covers it through SQL
    def end_statement_read(query : PreparedQuery? = nil) : Nil
      @open_statement_reads -= 1
      held = query.nil? || query.main_read.held?
      query.try(&.main_read = MainRead::None)
      if held
        @open_main_reads -= 1
        if query && query.keeps_main? && !@holds_transaction_read_lock && !@in_transaction && other_statement_reads_a_file?(query)
          # The lock stays, for the statement that is still open.
          @holds_transaction_read_lock = true
        else
          @database.pager.release_read_lock
        end
        @transaction_snapshot_pinned = true if @holds_transaction_read_lock
      end
      release_held_files if query && !@in_transaction
    end

    # A statement of the open transaction finished under its read lock, so
    # the transaction has read from its snapshot.
    @transaction_snapshot_pinned = false

    # The schema cache goes when the pager reloaded what another
    # connection committed.
    private def refresh_after_other_connections : Nil
      generation = @database.pager.generation
      return if generation == @seen_generation
      @seen_generation = generation
      reset_schema
    end

    # BEGIN: opens a transaction. IMMEDIATE and EXCLUSIVE take the write
    # lock at once; DEFERRED takes it at the first write, so connections
    # that only read never wait for one another.
    def begin_transaction(immediate : Bool = false, exclusive : Bool = false) : Nil
      raise SQLError.new("cannot start a transaction within a transaction") if @in_transaction
      begin_write_transaction(in_schema_order(list_of_databases).select(&.pager.writable?), exclusive, compiled: false) if immediate
      @in_transaction = true
      hold_main_of_open_reads
      @opened_by_savepoint = false
      forget_schema_cookie_writes
      forget_lost_parents
    end

    # COMMIT / END: deferred foreign keys must hold.
    def commit_transaction : Nil
      raise SQLError.new("cannot commit - no transaction is active") unless @in_transaction
      raise ConstraintError.new("FOREIGN KEY constraint failed") if commit_refused?
      begin
        if writing?
          hold_files_in_write
          commit_everywhere
        end
      rescue error
        # sqlite3VdbeHalt: any failure but SQLITE_BUSY ends the transaction.
        end_failed_transaction unless error.is_a?(SQLError) && error.result_code == 5
        raise error
      end
      end_transaction
    end

    # PRAGMA defer_foreign_keys = ON or OFF. The rows that wait go on waiting.
    def defer_foreign_keys=(@defer_foreign_keys : Bool) : Bool
      @deferral_ended = true unless @defer_foreign_keys || @lost_parents.empty?
      @defer_foreign_keys
    end

    # Whether foreign keys refuse the open transaction's COMMIT: a row that is
    # new without a parent in it has none now.
    def commit_refused? : Bool
      !@lost_parents.empty? && WriteRun.new(self, [] of Value).holds_an_orphan?(@lost_parents, compares_rows: @deferral_ended)
    end

    private def forget_lost_parents : Nil
      @lost_parents.clear
      @deferral_ended = false
    end

    # ROLLBACK of the whole transaction. The schema caches go only when the
    # rollback put back a schema change in some database (its pager's
    # generation moves then), as C resets the schema only after
    # DBFLAG_SchemaChange.
    def rollback_transaction : Nil
      raise SQLError.new("cannot rollback - no transaction is active") unless @in_transaction
      list_of_pagers = [@database.pager] + list_of_secondary_databases.map(&.pager)
      list_of_generations = list_of_pagers.map(&.generation)
      hold_files_in_write
      rollback_everywhere
      abort_open_reads_after_schema_change
      end_transaction
      reset_schema unless list_of_pagers.map(&.generation) == list_of_generations
    end

    # A transaction's end, committed or rolled back, turns PRAGMA
    # defer_foreign_keys off again (vdbe.c sqlite3VdbeHalt, main.c
    # sqlite3RollbackAll).
    private def end_transaction : Nil
      @defer_foreign_keys = false
      @in_transaction = false
      @opened_by_savepoint = false
      @list_of_savepoints.clear
      @savepoint_depth = 0_u32
      forget_lost_parents
      release_held_files
    end

    # SAVEPOINT: a pager savepoint in each file the transaction writes. A file
    # it writes later opens its own then.
    # collar: none, only the SAVEPOINT statement calls it; write_locks_differential_spec.cr covers it through SQL
    def savepoint(name : String) : Nil
      unless @in_transaction
        begin_transaction
        @opened_by_savepoint = true
      end
      @list_of_savepoints << SavepointMark.new(name, open_savepoint_everywhere, @lost_parents.mark)
    end

    private def savepoint_position(name : String) : Int32
      position = @list_of_savepoints.rindex { |mark| mark.savepoint_name.compare(name, case_insensitive: true) == 0 }
      raise SQLError.new("no such savepoint: #{name}") unless position
      position
    end

    # RELEASE: closes the savepoint and those inside it; releasing the
    # outermost savepoint of a transaction SAVEPOINT opened commits it.
    # collar: none, only the RELEASE statement calls it; write_locks_differential_spec.cr covers it through SQL
    def release(name : String) : Nil
      position = savepoint_position(name)
      if position == 0 && @opened_by_savepoint
        commit_transaction
        return
      end
      mark = @list_of_savepoints[position]
      release_savepoint_everywhere(mark.depth)
      @list_of_savepoints.truncate(0, position)
    end

    # ROLLBACK TO: undoes everything since the savepoint, which stays open.
    def rollback_to(name : String) : Nil
      position = savepoint_position(name)
      mark = @list_of_savepoints[position]
      rollback_to_savepoint_everywhere(mark.depth)
      abort_open_reads_after_schema_change
      @list_of_savepoints.truncate(0, position + 1)
      @lost_parents.undo_to(mark.lost_parents)
      reset_schema
    end

    # Runs one write statement, which writes *list_of_files* and no other
    # database: in the open transaction under a statement journal, or in a transaction of its own. A failure undoes the
    # statement (ABORT), keeps its earlier changes (FAIL) or ends the
    # transaction (ROLLBACK); changes() and total_changes() count the rows
    # of a statement that finished.
    #
    # With *returning*, an autocommit statement that returned rows keeps
    # its transaction open until those rows are read (or the statement is
    # reset), as C commits at OP_Halt: `finish_pending_commit`.
    def run_write(list_of_files : Array(Database), list_of_parameters : Array(Value), counts_changes : Bool = true, returning : Bool = false, & : WriteRun -> T) : T forall T
      finish_pending_commit
      autocommit = !@in_transaction
      begin_write_transaction(list_of_files)
      save_positions_of_open_reads
      depth = open_savepoint_everywhere
      # OP_Transaction opens a statement journal only inside a transaction
      # (db->autoCommit==0): an autocommit statement is no savepoint of C's
      # pager.
      uncount_statement if autocommit
      saved_lost_parents = @lost_parents.mark
      run = take_write_run(list_of_parameters)
      run.autocommit = autocommit
      hold = false
      @database.written_by_session = true
      begin
        result = yield run
        run.finish_autoincrement
        # RETURNING hands out one row per changed row.
        hold = autocommit && returning && run.changes > 0
        # sqlite3VdbeCheckFk, by the rows instead of a count.
        if run.leaves_an_orphan? || (autocommit && !hold && commit_refused?)
          raise ConstraintError.new("FOREIGN KEY constraint failed")
        end
      rescue error : ConstraintError
        # sqlite3VdbeHalt: a FAIL that leaves immediate foreign key
        # violations, or deferred ones where it would commit, becomes an
        # ABORT of them.
        if error.action.fail? && (run.leaves_an_orphan? || (autocommit && commit_refused?))
          error = ConstraintError.new("FOREIGN KEY constraint failed")
        end
        if error.action.fail?
          release_savepoint_everywhere(depth)
          commit_statement_transaction if autocommit
          record_changes(run.changes) if counts_changes
        elsif error.action.rollback?
          end_failed_transaction(autocommit)
          record_changes(0_i64) if counts_changes
        else
          undo_statement(depth, autocommit, saved_lost_parents)
          record_changes(0_i64) if counts_changes
        end
        raise error
      rescue error : DatabaseFull
        # sqlite3VdbeHalt: SQLITE_FULL undoes only the statement when it
        # has a statement journal, and otherwise the whole transaction.
        if run.statement_journal?
          undo_statement(depth, autocommit, saved_lost_parents)
        else
          end_failed_transaction(autocommit)
        end
        record_changes(0_i64) if counts_changes
        raise error
      rescue error : IO::Error
        # SQLITE_IOERR ends the transaction whatever statement journal there is.
        end_failed_transaction(autocommit)
        record_changes(0_i64) if counts_changes
        raise storage_error(error)
      rescue error
        if !autocommit && !run.statement_journal? && error.is_a?(SQLError) && writing?
          # The statement keeps the rows it wrote (#490), so COMMIT judges those
          # it left without a parent.
          @lost_parents.add_all(run.lost_parents)
          release_savepoint_everywhere(depth)
        else
          undo_statement(depth, autocommit, saved_lost_parents)
        end
        record_changes(0_i64) if counts_changes
        raise error
      ensure
        @database.written_by_session = false
      end
      release_savepoint_everywhere(depth)
      record_changes(run.changes) if counts_changes
      if autocommit
        if hold
          @pending_commit = true
        else
          commit_statement_transaction
        end
      elsif @list_of_savepoints.empty?
        @lost_parents.forget_changes
      end
      # Nothing holds the run once its statement finished; a run that
      # failed is not kept.
      run.forget_lost_parents
      @spare_write_run = run
      result
    end

    # A finished WriteRun kept for the next write statement, which
    # `WriteRun#restart` makes as new; a write inside another write's run
    # (a nested statement) finds none and makes its own.
    @spare_write_run : WriteRun? = nil

    private def take_write_run(list_of_parameters : Array(Value)) : WriteRun
      if spare = @spare_write_run
        @spare_write_run = nil
        return spare.restart(list_of_parameters)
      end
      WriteRun.new(self, list_of_parameters)
    end

    # An autocommit statement's RETURNING rows are still being read.
    getter? pending_commit = false

    # Commits the transaction of an autocommit statement that returned
    # rows: deferred foreign keys must hold, and a reader of another
    # connection can refuse the commit ("database is locked"). A failed
    # commit undoes the statement.
    def finish_pending_commit : Nil
      return unless @pending_commit
      @pending_commit = false
      if commit_refused?
        rollback_everywhere
        forget_lost_parents
        reset_schema
        # sqlite3VdbeHalt clears nChange, so the undone rows count for nothing.
        @total_changes -= @changes
        @changes = 0_i64
        raise ConstraintError.new("FOREIGN KEY constraint failed")
      end
      commit_statement_transaction
    end

    # Commits one autocommit statement's transaction, waiting for readers
    # on the statement's busy handler, which the statement's cache spills
    # may have used already (vdbeCommit's sqlite3PagerExclusiveLock); a
    # commit still refused rolls back.
    private def commit_statement_transaction : Nil
      forget_lost_parents
      @defer_foreign_keys = false
      begin
        commit_everywhere(@database.pager.busy_handler)
      rescue error
        rollback_everywhere
        reset_schema
        raise error
      end
    end

    # sqlite3RollbackAll for an error that ends the whole transaction.
    private def end_failed_transaction(autocommit : Bool = false) : Nil
      hold_files_in_write
      rollback_everywhere
      abort_open_reads_after_schema_change unless autocommit
      end_transaction
      reset_schema
    end

    private def undo_statement(depth : UInt32, autocommit : Bool, saved_lost_parents : UInt32) : Nil
      if autocommit
        rollback_everywhere
        forget_lost_parents
        @defer_foreign_keys = false
      elsif writing?
        rollback_to_savepoint_everywhere(depth)
        release_savepoint_everywhere(depth)
        @lost_parents.undo_to(saved_lost_parents)
      end
      reset_schema
    end

    # Opens a savepoint inside the running statement and returns its depth,
    # for a delete the same row can still take back. C's pager has none here,
    # so it does not count as one (`Pager#uncount_statement`).
    def open_undo_point : UInt32
      raise Error.new("no write transaction is open") unless writing?
      depth = open_savepoint_everywhere
      uncount_statement
      depth
    end

    # Keeps what was written since the undo point *depth*.
    def close_undo_point(depth : UInt32) : Nil
      release_savepoint_everywhere(depth)
    end

    # Takes back what was written since the undo point *depth*, and closes it.
    def undo_to(depth : UInt32) : Nil
      rollback_to_savepoint_everywhere(depth)
      release_savepoint_everywhere(depth)
    end

    private def record_changes(count : Int64) : Nil
      @changes = count
      @total_changes += count
    end
  end
end
