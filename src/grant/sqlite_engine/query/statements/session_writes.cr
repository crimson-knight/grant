module Grant::SQLiteEngine::Query
  # A SAVEPOINT on the session's stack: its name, the pager's savepoint
  # depth for it, and the point its rows without a parent go back to.
  record SavepointMark, savepoint_name : String, depth : Int32, lost_parents : UInt32

  class Session
    # PRAGMA foreign_keys (off by default, as C's default build).
    property? foreign_keys = false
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

    # PRAGMA legacy_alter_table is on: RENAME TO then checks no view and
    # leaves the bodies of triggers and views as they are.
    # collar: none, it is on or off; pragma_extras_spec.cr covers both
    def legacy_alter_table? : Bool
      @pragma_values["legacy_alter_table"]? == 1_i64
    end

    # True between BEGIN (or a SAVEPOINT outside a transaction) and the
    # COMMIT or ROLLBACK that ends it.
    getter? in_transaction = false
    getter list_of_savepoints = [] of SavepointMark
    # The transaction was opened by SAVEPOINT, so releasing its outermost
    # savepoint commits it.
    @opened_by_savepoint = false

    @write_tables = {} of String => WriteTable?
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
      info = table(name, schema)
      return unless info
      key = "#{schema.try(&.downcase)}\0#{name.downcase}"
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
    # The pagers of temp and of each attached database follow the main
    # pager's transaction: each joins a write transaction when one is open,
    # and commits or rolls back with main. Every file in the write has the
    # same savepoints open, so one depth names a savepoint in all of them
    # (`db->nSavepoint`): one that joins late opens the missing ones then
    # (sqlite3BtreeBeginTrans, sqlite3PagerOpenSavepoint).

    # A file that refuses its write fails the statement, or the BEGIN. Outside
    # a transaction the files before it, main among them, give their locks back
    # (sqlite3VdbeHalt, sqlite3BtreeRollback); inside one they stay in it.
    #
    # A busy file is waited for only if *waits*: nothing has read yet, neither
    # the transaction nor another open statement (sqlite3BtreeBeginTrans).
    private def join_secondary_writes(exclusive : Bool, waits : Bool, checks_schema : Bool) : Nil
      each_secondary_database { |database| join_one_write(database, exclusive, waits, checks_schema) }
    rescue error
      begin
        rollback_everywhere unless @in_transaction
      ensure
        raise error
      end
    end

    private def join_one_write(database : Database, exclusive : Bool = false, waits : Bool = false, checks_schema : Bool = true) : Nil
      pager = database.pager
      return if pager.in_write_transaction?
      cookie = schema_cookie_of(database)
      begin
        pager.begin_write(exclusive: exclusive)
      rescue error : Busy
        handler = @database.pager.busy_handler
        unless waits && handler.waited_for_another_try?
          raise SQLError.new("database is locked", SQLError::BUSY, error.extended_result_code)
        end
        wait_while_busy(handler) { pager.begin_write(exclusive: exclusive) }
        refuse_changed_schema(database) if checks_schema && schema_cookie_of(database) != cookie
      end
      while pager.savepoint_depth < @database.pager.savepoint_depth
        pager.open_savepoint
      end
    end

    # The number of the schema *database* has. A file without a page has the
    # schema 0, as after its first page is made (sqlite3BtreeBeginTrans).
    private def schema_cookie_of(database : Database) : UInt32
      header = database.header
      header ? header.schema_cookie : 0_u32
    end

    # The statement was compiled for the schema *database* had before the wait
    # for its write lock (OP_Transaction): it ends without a change.
    private def refuse_changed_schema(database : Database) : NoReturn
      database.pager.rollback
      reset_schema
      raise SQLError.new("database schema has changed", SQLError::SCHEMA)
    end

    private def each_secondary_in_write(& : Database ->) : Nil
      each_secondary_database do |database|
        yield database if database.pager.in_write_transaction?
      end
    end

    private def open_savepoint_everywhere : Int32
      depth = @database.pager.open_savepoint
      each_secondary_in_write(&.pager.open_savepoint)
      depth
    end

    private def release_savepoint_everywhere(depth : Int32) : Nil
      @database.pager.release_savepoint(depth)
      each_secondary_in_write(&.pager.release_savepoint(depth))
    end

    # Every file stays in the write and keeps its locks (sqlite3BtreeSavepoint).
    private def rollback_to_savepoint_everywhere(depth : Int32) : Nil
      save_positions_of_open_reads
      @database.pager.rollback_to_savepoint(depth)
      each_secondary_in_write(&.pager.rollback_to_savepoint(depth))
    end

    # Main, temp, then the attached databases, those in the write.
    private def each_database_in_write(& : Database ->) : Nil
      yield @database if @database.pager.in_write_transaction?
      each_secondary_in_write { |database| yield database }
    end

    # vdbeCommit: every changed file is locked before one is written, and
    # every one is written before one becomes permanent, so the commit keeps
    # all of the transaction or none of it. The locks wait for the readers of
    # a rollback-journal database on the statement's one busy handler, which
    # its cache spills may have used already (pager_wait_on_lock); still
    # refused (code 5), nothing is written and the transaction is whole.
    #
    # A WAL can still fail to take its frames, so the WALs come before the
    # rollback journals, whose end writes nothing.
    private def commit_everywhere : Nil
      handler = @database.pager.busy_handler
      each_database_in_write do |database|
        wait_while_busy(handler) { database.pager.lock_for_commit }
      end
      each_database_in_write(&.pager.write_for_commit)
      each_database_in_write { |database| database.pager.finish_commit if database.pager.wal_mode? }
      each_database_in_write(&.pager.finish_commit)
    end

    private def rollback_everywhere : Nil
      count_undone_schema_changes if @in_transaction
      save_positions_of_open_reads
      @database.pager.rollback
      each_secondary_in_write(&.pager.rollback)
    end

    # A rollback of the open transaction, or to one of its savepoints, changes
    # the schema of each database whose cookie the transaction wrote, so a
    # statement prepared before it is prepared again (sqlite3RollbackAll and
    # OP_Savepoint call sqlite3ExpirePreparedStatements).
    private def count_undone_schema_changes : Nil
      @database.count_undone_schema_change
      each_secondary_database(&.count_undone_schema_change)
    end

    # Takes the write lock for the open transaction or for one statement,
    # waiting up to busy_timeout for another connection to finish. The
    # SAVEPOINTs of a deferred transaction declared before its first write
    # open in the pager here.
    #
    # A transaction that already read keeps its snapshot (in WAL mode) or
    # its SHARED lock (with a rollback journal), and so does a connection
    # with another statement still reading: a busy write lock or a newer
    # commit fails at once ("database is locked"), as C skips the busy
    # handler once a read transaction is open (sqlite3BtreeBeginTrans). A
    # statement that starts a write otherwise waits, holding no lock
    # between tries, and moves to the newest snapshot; when that changed
    # the schema, the statement fails with SQLITE_SCHEMA rather than run a
    # plan compiled for the old one. Without *checks_schema* it goes on: a
    # BEGIN has no plan (sqlite3BeginTransaction codes its OP_Transaction
    # without the check).
    #
    # The attached files follow main by the same rules, on the same busy
    # handler.
    #
    # *exclusive* is BEGIN EXCLUSIVE: the transaction also takes the EXCLUSIVE
    # lock of each file with a rollback journal.
    def begin_write_transaction(exclusive : Bool = false, checks_schema : Bool = true) : Nil
      # A write while PRAGMA query_only is on fails before it changes
      # anything, inside a transaction too.
      begin_write_check
      pager = @database.pager
      has_read = @transaction_snapshot_pinned || @open_statement_reads > 1
      if pager.in_write_transaction?
        join_secondary_writes(exclusive, waits: !has_read, checks_schema: checks_schema)
        return
      end
      if has_read
        begin
          pager.begin_write(refresh_snapshot: false, exclusive: exclusive)
        rescue error : Busy
          raise SQLError.new("database is locked", 5, error.extended_result_code)
        end
      else
        cookie = schema_cookie_of(@database)
        begin
          # On the statement's busy handler, which its SHARED wait drew
          # from already: one budget per step, as C's nBusy (#216).
          wait_while_busy(pager.busy_handler, yielding_reads: true) { pager.begin_write(exclusive: exclusive) }
        rescue error : SQLError
          forget_unpinned_transaction_read
          raise error
        end
        refuse_changed_schema(@database) if checks_schema && schema_cookie_of(@database) != cookie
      end
      # Before another file can refuse the write: main stays in the open
      # transaction's write then, with its savepoints.
      @list_of_savepoints.each_with_index do |mark, position|
        next unless mark.depth < 0
        @list_of_savepoints[position] = mark.copy_with(depth: open_savepoint_everywhere)
      end
      join_secondary_writes(exclusive, waits: !has_read, checks_schema: checks_schema)
      refresh_after_other_connections
    end

    # Runs *block* until it stops raising Busy, sleeping between tries as
    # C's busy handler does for up to busy_timeout milliseconds
    # (sqlite3_busy_timeout), then raises "database is locked". The earlier
    # waits of *handler* count. With *yielding_reads* the connection's reads
    # give up their lock before each sleep (`Pager#yield_read_lock`).
    private def wait_while_busy(handler : BusyWait::Handler, yielding_reads : Bool = false, & : ->) : Nil
      loop do
        yield
        return
      rescue Busy
        @database.pager.yield_read_lock if yielding_reads
        raise SQLError.new("database is locked", SQLError::BUSY) unless handler.waited_for_another_try?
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
      @list_of_open_reads.each(&.abort_position) if changed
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
    # With *for_transaction* false (preparing a statement, which reads only
    # the schema) the open transaction keeps no read of its own, as C's
    # schema load opens and closes its own read transaction
    # (sqlite3InitOne): a deferred transaction's first write can then still
    # wait for the write lock and move to the newest snapshot.
    def begin_statement_read(for_transaction : Bool = true) : Nil
      pager = @database.pager
      wait_while_busy(pager.busy_handler) { pager.acquire_read_lock }
      @open_statement_reads += 1
      if for_transaction && @in_transaction && !@holds_transaction_read_lock
        pager.acquire_read_lock
        @holds_transaction_read_lock = true
      end
      refresh_after_other_connections
    end

    def end_statement_read : Nil
      @open_statement_reads -= 1
      @database.pager.release_read_lock
      @transaction_snapshot_pinned = true if @holds_transaction_read_lock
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
      begin_write_transaction(exclusive, checks_schema: false) if immediate
      @in_transaction = true
      @opened_by_savepoint = false
      forget_schema_cookie_writes
      forget_lost_parents
    end

    # COMMIT / END: deferred foreign keys must hold. Refused by a reader
    # (code 5), the transaction stays open with every change, for another
    # COMMIT or a ROLLBACK; any other failure rolls all of it back
    # (sqlite3VdbeHalt). With *releasing*, the outermost RELEASE commits.
    def commit_transaction(releasing : Bool = false) : Nil
      raise SQLError.new("cannot commit - no transaction is active") unless @in_transaction
      raise ConstraintError.new("FOREIGN KEY constraint failed") if commit_refused?
      begin
        commit_everywhere
      rescue error
        roll_back_failed_commit(releasing) unless error.is_a?(SQLError) && error.result_code == SQLError::BUSY
        raise error
      end
      end_transaction
    end

    # A failed COMMIT ends the transaction. A failed RELEASE leaves it open
    # and empty, its savepoints too (OP_Savepoint sets autoCommit back to 0).
    # Open queries read on, also after a schema change: sqlite3VdbeHalt rolls
    # back with SQLITE_OK, where ROLLBACK gives SQLITE_ABORT_ROLLBACK.
    private def roll_back_failed_commit(releasing : Bool) : Nil
      rollback_everywhere
      list_of_names = @list_of_savepoints.map(&.savepoint_name)
      end_transaction
      reset_schema
      list_of_names.each { |name| savepoint(name) } if releasing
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
    # rollback put back a schema change in some database, or storage refused
    # the rollback of one (its pager's generation moves then), as C resets
    # the schema only after DBFLAG_SchemaChange or when the file changed.
    def rollback_transaction : Nil
      raise SQLError.new("cannot rollback - no transaction is active") unless @in_transaction
      list_of_pagers = [@database.pager] + list_of_secondary_databases.map(&.pager)
      list_of_generations = list_of_pagers.map(&.generation)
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
      @transaction_snapshot_pinned = false
      @opened_by_savepoint = false
      @list_of_savepoints.clear
      forget_lost_parents
      if @holds_transaction_read_lock
        @holds_transaction_read_lock = false
        @database.pager.release_read_lock
      end
    end

    # SAVEPOINT: a pager savepoint once the transaction writes (depth -1
    # until then, since nothing before the first write needs undoing).
    def savepoint(name : String) : Nil
      unless @in_transaction
        begin_transaction
        @opened_by_savepoint = true
      end
      depth = @database.pager.in_write_transaction? ? open_savepoint_everywhere : -1
      @list_of_savepoints << SavepointMark.new(name, depth, @lost_parents.mark)
    end

    private def savepoint_position(name : String) : Int32
      position = @list_of_savepoints.rindex { |mark| mark.savepoint_name.compare(name, case_insensitive: true) == 0 }
      raise SQLError.new("no such savepoint: #{name}") unless position
      position
    end

    # RELEASE: closes the savepoint and those inside it; releasing the
    # outermost savepoint of a transaction SAVEPOINT opened commits it.
    def release(name : String) : Nil
      position = savepoint_position(name)
      if position == 0 && @opened_by_savepoint
        commit_transaction(releasing: true)
        return
      end
      mark = @list_of_savepoints[position]
      release_savepoint_everywhere(mark.depth) if mark.depth >= 0
      @list_of_savepoints.truncate(0, position)
    end

    # ROLLBACK TO: undoes everything since the savepoint, which stays open.
    def rollback_to(name : String) : Nil
      position = savepoint_position(name)
      mark = @list_of_savepoints[position]
      count_undone_schema_changes
      rollback_to_savepoint_everywhere(mark.depth) if mark.depth >= 0
      abort_open_reads_after_schema_change
      @list_of_savepoints.truncate(0, position + 1)
      @lost_parents.undo_to(mark.lost_parents)
      reset_schema
    end

    # Runs one write statement: in the open transaction under a statement
    # journal, or in a transaction of its own. A failure undoes the
    # statement (ABORT), keeps its earlier changes (FAIL) or ends the
    # transaction (ROLLBACK); changes() and total_changes() count the rows
    # of a statement that finished.
    #
    # With *returning*, an autocommit statement that returned rows keeps
    # its transaction open until those rows are read (or the statement is
    # reset), as C commits at OP_Halt: `finish_pending_commit`.
    def run_write(list_of_parameters : Array(Value), counts_changes : Bool = true, returning : Bool = false, & : WriteRun -> T) : T forall T
      finish_pending_commit
      autocommit = !@in_transaction
      begin_write_transaction
      save_positions_of_open_reads
      pager = @database.pager
      depth = open_savepoint_everywhere
      # OP_Transaction opens a statement journal only inside a transaction
      # (db->autoCommit==0): an autocommit statement is no savepoint of C's
      # pager.
      pager.uncount_statement if autocommit
      saved_lost_parents = @lost_parents.mark
      run = take_write_run(list_of_parameters)
      run.autocommit = autocommit
      hold = false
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
          rollback_everywhere
          abort_open_reads_after_schema_change unless autocommit
          end_transaction
          reset_schema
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
          rollback_everywhere
          abort_open_reads_after_schema_change unless autocommit
          end_transaction
          reset_schema
        end
        record_changes(0_i64) if counts_changes
        raise error
      rescue error
        if !autocommit && !run.statement_journal? && error.is_a?(SQLError) && pager.in_write_transaction?
          # The statement keeps the rows it wrote (#490), so COMMIT judges those
          # it left without a parent.
          @lost_parents.add_all(run.lost_parents)
          release_savepoint_everywhere(depth)
        else
          undo_statement(depth, autocommit, saved_lost_parents)
        end
        record_changes(0_i64) if counts_changes
        raise error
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

    # Commits one autocommit statement's transaction; a commit still
    # refused undoes the statement in every file.
    private def commit_statement_transaction : Nil
      forget_lost_parents
      @defer_foreign_keys = false
      begin
        commit_everywhere
      rescue error
        rollback_everywhere
        reset_schema
        raise error
      end
    end

    private def undo_statement(depth : Int32, autocommit : Bool, saved_lost_parents : UInt32) : Nil
      pager = @database.pager
      if autocommit
        rollback_everywhere
        forget_lost_parents
        @defer_foreign_keys = false
      elsif pager.in_write_transaction?
        rollback_to_savepoint_everywhere(depth)
        release_savepoint_everywhere(depth)
        @lost_parents.undo_to(saved_lost_parents)
      end
      reset_schema
    end

    # Opens a savepoint inside the running statement and returns its depth,
    # for a delete the same row can still take back. C's pager has none here,
    # so it does not count as one (`Pager#uncount_statement`).
    def open_undo_point : Int32
      depth = open_savepoint_everywhere
      @database.pager.uncount_statement
      depth
    end

    # Keeps what was written since the undo point *depth*.
    def close_undo_point(depth : Int32) : Nil
      release_savepoint_everywhere(depth)
    end

    # Takes back what was written since the undo point *depth*, and closes it.
    def undo_to(depth : Int32) : Nil
      rollback_to_savepoint_everywhere(depth)
      release_savepoint_everywhere(depth)
    end

    private def record_changes(count : Int64) : Nil
      @changes = count
      @total_changes += count
    end
  end
end
