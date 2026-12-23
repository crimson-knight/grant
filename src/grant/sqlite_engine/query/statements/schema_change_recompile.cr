module Grant::SQLiteEngine::Query
  # A prepared statement compiled before the schema changed (its tables
  # dropped and created again, so their root pages moved) compiles again
  # from its text when it next starts, as sqlite3_step re-prepares on
  # SQLITE_SCHEMA. The schema cookies of main, temp and the attached files
  # tell. Those of an attached file are read under a SHARED lock that the
  # statement keeps until it ends, as OP_Transaction takes one on each file
  # the statement uses: another connection cannot change the schema between
  # the check and the last row. Taking the lock also drops the pages another
  # connection's commit changed.
  # What a statement that runs holds of the main database.
  enum MainRead : UInt8
    # It does not run, or was started without `Session#begin_statement_read`.
    None
    # It does not use main.
    Skipped
    # A SHARED lock.
    Held
  end

  class PreparedQuery
    @sql = ""
    @compiled_schema_cookie : SchemaStamp? = nil
    # The attached files the statement reads, its trigger programs included.
    # collar: none, only Session#compile_query and #lock_attached_files call it; attached_schema_change_differential_spec.cr covers it through SQL
    protected property list_of_attached_files : Array(Database) = NO_FILES
    # The files the statement reads or writes, by number, as OP_Transaction
    # comes to them: main when it uses main, TEMP when it writes it, and the
    # attached ones.
    # collar: none, Session#start_files_of_old_plan reads it; old_plan_locks_differential_spec.cr covers it through SQL
    protected getter list_of_files_used : Array(Database) = NO_FILES
    # Those of them that it writes. A DDL statement finds its file by the name
    # it changes, so a change of the schema can hide which file that was.
    # collar: none, Session#start_files_of_old_plan reads it; old_plan_locks_differential_spec.cr covers it through SQL
    protected getter list_of_files_to_write : Array(Database) = NO_FILES

    # Whether another schema than those of the files it uses can change
    # nothing in the statement: a SELECT, INSERT, UPDATE or DELETE, or DDL that
    # has found its file. The PRAGMAs look through every file.
    # collar: none, only #keeps_its_plan? calls it; used_files_recompile_differential_spec.cr covers it through SQL
    private def depends_on_its_files_only? : Bool
      return false if @names_a_missing_table
      @names_its_files || @compiled.producer.as?(PlanProducer).try(&.found_its_file?) || false
    end

    # A SELECT, INSERT, UPDATE or DELETE: its run finds what its names meant
    # when it was compiled. DDL changes that as it runs.
    # collar: none, Session#named_source reads it; used_files_recompile_differential_spec.cr covers it through SQL
    protected getter? names_its_files = false
    # collar: none, only Session#compile_query sets it; named_source_differential_spec.cr covers it through SQL
    protected setter names_a_missing_table = false
    # What the names meant when the statement was compiled, by the file they
    # were bound to, the name and the schema: C's program has the tables in it.
    # Kept while a file is attached, since a name can then mean another file.
    # collar: none, only Session calls it; used_files_recompile_differential_spec.cr covers it through SQL
    protected property sources_of_names : Session::SourcesOfNames? = nil
    # The files whose SHARED lock this run holds.
    @list_of_locked_files = NO_FILES
    # The attached files that were there when it was compiled, with their names.
    @list_of_attached_then = PreparedQuery::NONE_ATTACHED

    # Whether the statement reads or writes the main database.
    # collar: none, the session reads it; write_locks_differential_spec.cr covers it through SQL
    getter? uses_main = true
    # collar: none, the session sets it; write_locks_differential_spec.cr covers it through SQL
    protected property main_read = MainRead::None
    # Whether another open statement keeps main's lock when this one ends: not
    # for a PRAGMA on another file, whose read of main C does not do.
    # collar: none, Session#end_statement_read reads it; open_read_locks_differential_spec.cr covers it through SQL
    protected getter? keeps_main = false

    # A statement on main alone shares this list; nothing adds to it.
    NO_FILES      = [] of Database
    NONE_ATTACHED = [] of {String, Database}

    # The cookies are those from before the compilation: it can start with
    # tables the session remembers and then read a file that another
    # connection has changed. Such a plan is an old one, whatever the
    # cookies are at its end.
    def initialize(@session : Session, sql : String)
      stamp = @session.schema_stamp
      previous_def
      @sql = sql
      @compiled_schema_cookie = stamp
    end

    # Both `#step` and the driver's step (which starts the busy handler
    # itself) come through here, so a statement stepped either way
    # compiles again after a schema change.
    # collar: none, the driver and #step call it; attached_schema_change_differential_spec.cr covers it through SQL
    def step_on_started_busy_handler : Bool
      recompile_after_schema_change if @frame.nil? && !@done
      more = @session.while_running(self) { previous_def }
      unlock_attached_files unless more
      more
    rescue error
      unlock_attached_files
      raise error
    end

    # The databases a run changes: none for a SELECT.
    # collar: none, only Session and #lock_attached_files call it; write_locks_differential_spec.cr covers it
    def list_of_files_written : Array(Database)
      @compiled.producer.as?(PlanProducer).try(&.list_of_files_written) || NO_FILES
    end

    # collar: none, the driver calls it; attached_schema_change_differential_spec.cr covers it through SQL
    def reset : Nil
      previous_def
      unlock_attached_files
    end

    # The busy handler goes on as the step started it: C finds the schema
    # changed in OP_Transaction after that step's lock waits, so its
    # re-prepare (which starts nBusy over) comes after every wait. A new
    # plan may read a file the old one did not, which is then checked too.
    #
    # In a transaction the locks of the old plan stay until it ends, also when
    # the statement does not compile again or a file is locked. One that has
    # expired compiles again in any case, and locks nothing before that when a
    # name it uses is gone, or when the schemas are read again.
    # collar: none, only #step_on_started_busy_handler calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def recompile_after_schema_change : Nil
      loop do
        has_expired = expired?
        if !has_expired || (!@session.schemas_forgotten? && follow_names)
          begin
            lock_attached_files
          rescue error : SQLError
            @session.start_files_of_old_plan(self)
            raise error
          end
          unless has_expired
            cookie = @session.schema_stamp
            if cookie == @compiled_schema_cookie || keeps_its_plan?(cookie)
              @session.remember_schemas_of(list_of_files_used)
              return
            end
          end
          if moved_file = list_of_files_used.find { |file| moved?(file) }
            @session.start_files_of_old_plan(self)
            @session.remember_schemas_of([moved_file])
          end
        end
        fresh = @session.prepare(@sql)
        @compiled = fresh.@compiled
        # The kept frame has the old plan's slots.
        @select_frame = nil
        @list_of_column_names = fresh.list_of_column_names
        @list_of_attached_files = fresh.list_of_attached_files
        @list_of_files_used = fresh.list_of_files_used
        @list_of_attached_then = fresh.@list_of_attached_then
        @sources_of_names = fresh.sources_of_names
        @list_of_files_to_write = fresh.list_of_files_to_write
        @compiled_schema_cookie = fresh.@compiled_schema_cookie
        @uses_main = fresh.uses_main?
        @keeps_main = fresh.keeps_main?
        @reads_temp = fresh.reads_temp?
        if @uses_main && @main_read.skipped?
          @session.begin_main_read
          @main_read = MainRead::Held
        end
      end
    end

    # Whether C has marked the statement expired (sqlite3ExpirePreparedStatements):
    # what `SchemaStamp#change_count` counts, or a change of TEMP (OP_SetCookie).
    # ATTACH expires only itself (codeAttach).
    # collar: none, only #recompile_after_schema_change and #moved? call it; old_plan_locks_differential_spec.cr covers it through SQL
    private def expired? : Bool
      stamp = @compiled_schema_cookie
      stamp.nil? || @session.expired_since?(stamp)
    end

    # Takes the files that now have the names of the detached ones, and tells
    # whether every name still has a file.
    # collar: none, only #recompile_after_schema_change calls it; old_plan_locks_differential_spec.cr covers it through SQL
    private def follow_names : Bool
      return true if @list_of_files_used.none? { |file| @session.detached?(file) }
      list_of_files_to_write = files_named_as(@list_of_files_to_write)
      list_of_files_used = files_named_as(@list_of_files_used)
      return false unless list_of_files_to_write && list_of_files_used
      @list_of_files_to_write = list_of_files_to_write
      @list_of_files_used = @session.in_schema_order(list_of_files_used)
      true
    end

    # *files* with each detached one replaced by the file of its name, or nil
    # when a name has none.
    # collar: none, only #follow_names calls it; old_plan_locks_differential_spec.cr covers it through SQL
    private def files_named_as(files : Array(Database)) : Array(Database)?
      files.map do |file|
        next file unless @session.detached?(file)
        name = @list_of_attached_then.find(&.[1].same?(file)).try(&.[0]) || return
        @session.database_named(name) || return
      end
    end

    # Locks the attached files up to the first file whose schema has changed,
    # where C's program stops.
    # collar: none, only #recompile_after_schema_change calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def lock_attached_files : Nil
      return if @session.list_of_attached.empty?
      @list_of_files_used.each do |file|
        if @session.attached?(file)
          lock_attached_file(file)
          # The transaction keeps the locks of the files that a write reads as
          # its writes start (`Session#begin_write_transaction`).
          @session.hold_read_lock(file) unless writes_files?
        end
        return if moved?(file)
      end
    end

    # Whether *stamp* differs only in files that the statement does not use:
    # OP_Transaction compares the cookies of its own files alone. After ATTACH a
    # name can mean another file, so the statement compiles again.
    # collar: none, only #recompile_after_schema_change calls it; used_files_recompile_differential_spec.cr covers it through SQL
    private def keeps_its_plan?(stamp : SchemaStamp) : Bool
      compiled = @compiled_schema_cookie
      return false unless compiled && depends_on_its_files_only?
      return false unless stamp.list_of_attached.try(&.size) == compiled.list_of_attached.try(&.size)
      return false if list_of_files_used.any? { |file| moved?(file) }
      @compiled.producer.as?(PlanProducer).try(&.keep_plan)
      true
    end

    # Whether the schema of *file* is not the one the statement was compiled
    # with, or for one that has expired, not the one the session read last.
    # collar: none, only this class and Session#start_files_of_old_plan call it; old_plan_locks_differential_spec.cr covers it through SQL
    protected def moved?(file : Database) : Bool
      stamp = @compiled_schema_cookie
      return @session.moved_since_read?(file) if stamp.nil? || expired?
      @session.moved_since?(stamp, file)
    end

    # collar: none, only this class and Session call it; write_locks_differential_spec.cr covers it through SQL
    protected def writes_files? : Bool
      @compiled.producer.as?(PlanProducer).try(&.writes_files?) || false
    end

    # Whether the run holds a lock of its own on *file*, an attached one.
    # collar: none, only Session#start_write and #check_lock_of_run call it; write_locks_differential_spec.cr covers it through SQL
    protected def locks?(file : Database) : Bool
      @list_of_locked_files.any?(&.same?(file))
    end

    # Whether the statement reads a table of TEMP.
    # collar: none, only #reads_a_file? and a recompile call it; write_locks_differential_spec.cr covers it through SQL
    protected getter? reads_temp : Bool = false

    # Whether the open statement reads a file, TEMP too: one that C counts in
    # nVdbeRead.
    # collar: none, only Session#other_statement_reads_a_file? calls it; write_locks_differential_spec.cr covers it through SQL
    protected def reads_a_file? : Bool
      @main_read.held? || @reads_temp || !@list_of_locked_files.empty?
    end

    # Notes what the compiled statement uses: *reads_main*, the attached
    # files its compilation looked tables up in, and TEMP.
    # collar: none, only Session#compile_query calls it; write_locks_differential_spec.cr covers it through SQL
    protected def note_files_used(reads_main : Bool, @list_of_attached_files : Array(Database), @reads_temp : Bool) : Nil
      @list_of_files_to_write = writes_files? ? list_of_files_written : NO_FILES
      @uses_main = if writes_files?
                     reads_main || @list_of_files_to_write.any?(&.same?(@session.database))
                   else
                     reads_main || (@runs_a_plan && !@compiled.producer.as?(PlanProducer).try(&.reads_only_noted_files?))
                   end
      @keeps_main = reads_main || @list_of_files_to_write.any?(&.same?(@session.database)) || @compiled.producer.as?(PlanProducer).try(&.keeps_main?) || false
      used = @list_of_attached_files
      used = @list_of_files_to_write | used unless @list_of_files_to_write.empty?
      used = @session.only_main | used if @uses_main
      @list_of_files_used = used.size > 1 ? @session.in_schema_order(used) : used
      @list_of_attached_then = @session.list_of_attached.dup unless @session.list_of_attached.empty?
    end

    # collar: none, only #lock_attached_files calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def lock_attached_file(file : Database) : Nil
      return if @list_of_locked_files.any?(&.same?(file)) || !@session.attached?(file)
      @session.wait_for_read_lock(file)
      @list_of_locked_files = [] of Database if @list_of_locked_files.same?(NO_FILES)
      @list_of_locked_files << file
    end

    # collar: none, only #step_on_started_busy_handler and #reset call it; attached_schema_change_differential_spec.cr covers it through SQL
    private def unlock_attached_files : Nil
      return if @list_of_locked_files.empty?
      file = @list_of_locked_files.pop
      begin
        # A transaction that began while this SELECT ran keeps its lock, and
        # without one another open statement does.
        @session.hold_read_lock(file, self) unless writes_files? && @session.in_transaction?
      ensure
        # A file that fails here leaves no other one locked.
        file.pager.release_read_lock
        unlock_attached_files
      end
    end
  end

  class Session
    # The attached files whose tables the statement being compiled reads;
    # nil while none is compiled, or none is attached.
    @list_of_files_read : Array(Database)? = nil
    # Whether the statement being compiled reads a table of main.
    @main_noted = false
    # Whether it reads a table of TEMP.
    @temp_noted = false
    # Whether #noting_files_of_views has come to a view.
    @view_noted = false

    # Compiles *sql*. A schema that has to be read from a file another
    # connection holds is waited for on the busy handler, as in C
    # (sqlite3InitOne), and then refused with SQLITE_BUSY.
    # collar: none, only #prepare calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def compile_when_free(sql : String) : PreparedQuery
      return compile_query(sql) if @list_of_attached.empty?
      query : PreparedQuery? = nil
      wait_while_busy(handler: @database.pager.busy_handler) { query = compile_query(sql) }
      query || raise Error.new("no statement was compiled")
    end

    # The statement that steps now.
    @running_query : PreparedQuery? = nil

    # collar: none, only PreparedQuery calls it; write_locks_differential_spec.cr covers it through SQL
    protected def while_running(query : PreparedQuery, & : -> T) : T forall T
      saved, @running_query = @running_query, query
      begin
        yield
      ensure
        @running_query = saved
      end
    end

    # Whether a SELECT that is open beside the running statement reads a file
    # (`db->nVdbeRead > 1`).
    # collar: none, only PRAGMA journal_mode calls it; write_locks_differential_spec.cr covers it through SQL
    protected def other_statement_reads_a_file?(query : PreparedQuery? = @running_query) : Bool
      @list_of_open_reads.any? { |open| !open.same?(query) && open.reads_a_file? }
    end

    # Compiles *sql* and notes the files whose tables it looked up, for a
    # write those of the programs it fires too.
    # collar: none, only #prepare calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def compile_query(sql : String) : PreparedQuery
      @main_noted = false
      @temp_noted = false
      @name_is_missing = false
      files = @list_of_attached.empty? ? PreparedQuery::NO_FILES : [] of Database
      outer_sources = @sources_of_names
      @sources_of_names = sources = @list_of_attached.empty? ? nil : SourcesOfNames.new
      query = begin
        noting_files_in(files) do
          compiled = PreparedQuery.new(self, sql)
          compiled.list_of_files_written if compiled.writes_files? && (has_temp_triggers? || !@list_of_attached.empty?)
          compiled
        end
      ensure
        @sources_of_names = outer_sources
      end
      query.sources_of_names = sources
      query.names_a_missing_table = @name_is_missing
      query.note_files_used(@main_noted, files, @temp_noted)
      query
    end

    # Whether tables are looked up for a statement being compiled, or for
    # what reads no rows under the running one's locks.
    @noting_files = false

    # Adds the attached files whose tables the block looks up to *files*.
    # collar: none, only #compile_query and #without_noting_files call it; write_locks_differential_spec.cr covers it through SQL
    private def noting_files_in(files : Array(Database), & : -> T) : T forall T
      saved, @list_of_files_read = @list_of_files_read, @list_of_attached.empty? ? nil : files
      was_noting, @noting_files = @noting_files, true
      begin
        yield
      ensure
        @list_of_files_read = saved
        @noting_files = was_noting
      end
    end

    # Looks tables up that the statement does not read.
    # collar: none, only the PRAGMAs, ReindexPlan and ALTER TABLE call it; write_locks_differential_spec.cr covers it through SQL
    protected def without_noting_files(& : -> T) : T forall T
      main_noted, temp_noted = @main_noted, @temp_noted
      noting_files_in([] of Database) { yield }
    ensure
      @main_noted = main_noted || false
      @temp_noted = temp_noted || false
    end

    # collar: none, only #table calls it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def note_file_read(info : TableInfo?) : Nil
      return unless info
      return check_lock_of_run(info.database, info.name) unless @noting_files
      if info.database.same?(@database)
        @main_noted = true
      elsif info.database.same?(@temp_database)
        @temp_noted = true
      elsif files = @list_of_files_read
        files << info.database if attached?(info.database) && files.none?(&.same?(info.database))
      end
    end

    # Whether a trigger that a foreign key action fires can read a view. Such a
    # trigger is compiled as it fires, and a view is stored in main, also one
    # made in an attached file (#356), which the statement need not use otherwise.
    # collar: none, only StatementPlan calls it; named_source_differential_spec.cr covers it through SQL
    protected def actions_can_read_a_view? : Bool
      @noting_files && @foreign_keys && !@list_of_attached.empty? && @database.schema.list_of_entries.any? { |entry| entry.object_type == "view" }
    end

    # Notes the files that the block looks tables up in when it reads a view,
    # and none otherwise.
    # collar: none, only StatementPlan calls it; named_source_differential_spec.cr covers it through SQL
    protected def noting_files_of_views(& : ->) : Nil
      files, main_noted, temp_noted = @list_of_files_read.dup, @main_noted, @temp_noted
      @view_noted = false
      yield
      return if @view_noted
      @list_of_files_read.try(&.replace(files || PreparedQuery::NO_FILES))
      @main_noted, @temp_noted = main_noted, temp_noted
    end

    # A view is part of main's schema, even when its rows come from no file.
    # collar: none, only #named_source calls it; named_source_differential_spec.cr covers it through SQL
    private def note_view_read(view : ViewInfo) : Nil
      return @main_noted = @view_noted = true if @noting_files
      check_lock_of_run(@database, view.name)
    end

    # A run looks tables up only in the files that its own statement has locked
    # or that are being written. Any other file was not noted when the
    # statement was compiled, so its rows could be of two states.
    # collar: none, only #note_file_read and #note_view_read call it; write_locks_differential_spec.cr covers it
    private def check_lock_of_run(file : Database, name : String) : Nil
      return unless query = @running_query
      return if file.same?(@temp_database) || file.pager.in_write_transaction?
      return if file.same?(@database) ? !query.main_read.skipped? : (query.locks?(file) || !attached?(file))
      # A trigger that is compiled as it fires names a table its own file lacks.
      if own_file = @trigger_scope.try(&.own_file)
        raise SQLError.new("no such table: #{schema_name_of(own_file)}.#{name}") unless own_file.same?(file)
      end
      raise Error.new("internal error: table #{name} read in a file its statement has not locked. #{Pager::REPORT_FAULT}")
    end

    # collar: none, only the compiler of FROM calls it; write_locks_differential_spec.cr covers it through SQL
    protected def note_main_read : Nil
      @main_noted = true
    end

    # Whether the schema cookie of *file* is another one than in *stamp*.
    # collar: none, only PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    protected def moved_since?(stamp : SchemaStamp, file : Database) : Bool
      now = stamp_of(file)
      return now != stamp.main if file.same?(@database)
      return now != stamp.temp if file.same?(@temp_database)
      position = @list_of_attached.index { |(_, attached)| attached.same?(file) }
      list = stamp.list_of_attached
      # A file that was attached or detached since.
      return true unless position && list && position < list.size
      now != list[position]
    end

    # Whether every statement compiled under *stamp* has expired in C.
    # collar: none, only PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    protected def expired_since?(stamp : SchemaStamp) : Bool
      stamp.change_count != @change_count || stamp.temp != @temp_database.try { |database| stamp_of(database) }
    end

    # Whether *file* was attached to this connection and is no longer.
    # collar: none, only PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    protected def detached?(file : Database) : Bool
      !file.same?(@database) && !file.same?(@temp_database) && !attached?(file)
    end

    # What C's program does before it finds that a schema has changed, or that
    # a file is locked: OP_Transaction of each file by number, a write or a
    # read, up to the first file that moved. A transaction keeps those locks,
    # whatever becomes of the statement; without one they end with it.
    # collar: none, only PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    protected def start_files_of_old_plan(query : PreparedQuery) : Nil
      return unless @in_transaction
      begin_write_check unless query.list_of_files_to_write.empty?
      while_running(query) do
        query.list_of_files_used.each do |file|
          if query.list_of_files_to_write.any?(&.same?(file))
            start_write(file, exclusive: false, compiled: false)
          else
            hold_read_lock(file)
          end
          break if query.moved?(file)
        end
        nil
      end
    end

    # A DDL statement that finds nothing to do has read the schema of the file
    # named *schema*, or of every file without a name.
    # collar: none, only SchemaPlan calls it; old_plan_locks_differential_spec.cr covers it through SQL
    protected def note_schema_check(schema : String?) : Nil
      note_schema_read(schema)
    end

    # The attached files that the running statement, a write, reads.
    # collar: none, only #begin_write_transaction calls it; write_locks_differential_spec.cr covers it through SQL
    private def files_read_by_writer : Array(Database)
      query = @running_query
      query && query.writes_files? ? query.list_of_attached_files : PreparedQuery::NO_FILES
    end

    # Notes the attached files that PRAGMA *name* reads, where C starts a read
    # of them: for a table, an index or a foreign key it finds, the file that
    # holds it; for the whole schema, the file named *schema* or every file.
    # collar: none, only PragmaPlan and the compiler of FROM call it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def note_pragma_read(name : String, argument : String?, schema : String?) : Nil
      return if @list_of_files_read.nil?
      case name
      when "table_info", "table_xinfo"
        note_schema_read(schema) if argument
      when "table_list", "integrity_check", "quick_check"
        note_schema_read(schema)
      when "optimize"
        note_schema_read(schema) if argument.nil? || PragmaOptimize.runs?(argument)
      when "index_list"
        table(argument, schema) if argument
      when "index_info", "index_xinfo"
        note_index_read(argument, schema) if argument
      when "foreign_key_list"
        return unless argument
        # C reads a table's file here only when the table has a foreign key,
        # so it is noted after the look.
        found = without_noting_files { write_table(argument, schema).as(WriteTable?) }
        note_file_read(found.table_info) if found && !found.list_of_foreign_keys.empty?
      end
    end

    # collar: none, only #note_pragma_read calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def note_index_read(name : String, schema : String?) : Nil
      each_database_in_search_order do |database|
        next if database.page_count == 0 || (schema && schema_name_of(database).compare(schema, case_insensitive: true) != 0)
        next unless entry = database.schema.list_of_indexes.find { |index| index.object_name.compare(name, case_insensitive: true) == 0 }
        table(entry.table_name, schema_name_of(database))
        return
      end
    end

    # sqlite3CodeVerifyNamedSchema for a PRAGMA: a read of the attached file
    # named *schema*, or of every one without a name.
    # collar: none, only #note_pragma_read calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def note_schema_read(schema : String?) : Nil
      @main_noted = true if schema.nil? || schema.compare("main", case_insensitive: true).zero?
      files = @list_of_files_read
      return unless files
      @list_of_attached.each do |(name, file)|
        next unless schema.nil? || name.compare(schema, case_insensitive: true) == 0
        files << file if files.none?(&.same?(file))
      end
    end

    # Whether the connection has a TEMP trigger, the one kind that can write
    # another database than its table's.
    # collar: none, only StatementPlan calls it; write_locks_differential_spec.cr covers it through SQL
    protected def has_temp_triggers? : Bool
      return false unless temp_database = @temp_database
      list_of_triggers.any?(&.database.same?(temp_database))
    end

    # The list of one database that a write of it alone shares; nothing adds
    # to it.
    @lists_of_one_file = {} of Database => Array(Database)

    # collar: none, only StatementPlan calls it; write_locks_differential_spec.cr covers it through SQL
    protected def only_file(database : Database) : Array(Database)
      return only_main if database.same?(@database)
      @lists_of_one_file[database] ||= [database]
    end

    # collar: none, only #only_file and the PRAGMA writes call it; write_locks_differential_spec.cr covers it through SQL
    protected getter only_main : Array(Database) { [@database] }

    # The databases of *list*, each once, as C numbers them: main, temp,
    # then the attached ones. C starts its writes in that order.
    # collar: none, only the plans call it; write_locks_differential_spec.cr covers it through SQL
    protected def in_schema_order(list : Array(Database)) : Array(Database)
      return only_file(list[0]) if list.size == 1
      ordered = [@database]
      each_secondary_database { |database| ordered << database }
      ordered.select! { |database| list.any?(&.same?(database)) }
    end

    # collar: none, only PreparedQuery and #note_file_read call it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def attached?(database : Database) : Bool
      @list_of_attached.any? { |(_, attached)| attached.same?(database) }
    end

    # The SHARED lock of an attached *file*, waited for on the busy handler
    # of the step. It drops the pages another connection's commit changed.
    # collar: none, only PreparedQuery calls it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def wait_for_read_lock(file : Database) : Nil
      wait_while_busy(handler: @database.pager.busy_handler) { file.pager.acquire_read_lock }
    end

    # The rows of `pragma_foreign_key_check(table)`. A column can name another
    # table for each row of the statement, and C runs the PRAGMA for each. So
    # the files are locked here, and by a transaction until it ends.
    # collar: none, only PragmaExtras calls it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def rows_of_foreign_key_check(table_name : String?) : Array(Array(Value))
      list_of_locked = [] of Database
      begin
        loop do
          # Looking the table up can itself read a new schema, so the stamp
          # comes first. A new schema can lead to a file not locked yet.
          stamp = schema_stamp
          # This lookup finds which files to lock; the rows are read below,
          # under those locks and with the schema the lookup saw.
          check = without_noting_files { ForeignKeyCheck.new(self, table_name) }
          check.list_of_files_read.each do |file|
            next if !attached?(file) || list_of_locked.any?(&.same?(file))
            wait_for_read_lock(file)
            list_of_locked << file
            hold_read_lock(file)
          end
          return check.rows if schema_stamp == stamp
          reset_schema
        end
      ensure
        list_of_locked.each(&.pager.release_read_lock)
      end
    end

    # The attached files whose SHARED locks outlive the statement that took
    # them: until the transaction ends, or without one until no open statement
    # reads a file. In C btreeEndTransaction leaves every file in its read
    # transaction while another statement reads, whichever file that one reads.
    @list_of_files_held = [] of Database

    # Keeps the SHARED lock of *file* past the statement: in a transaction, or
    # beside an open statement other than *query*, which ends.
    # collar: none, only this class and PreparedQuery call it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def hold_read_lock(file : Database, query : PreparedQuery? = nil) : Nil
      return if !attached?(file) || @list_of_files_held.any?(&.same?(file))
      return unless @in_transaction || (query && other_statement_reads_a_file?(query))
      file.pager.acquire_read_lock
      @list_of_files_held << file
    rescue Busy
      # Its SHARED lock was given up for a write that waited.
      raise SQLError.new("database is locked", 5)
    end

    # Keeps a SHARED lock of each file in the write that is about to end, when
    # another open statement reads.
    # collar: none, only the end of a transaction calls it; open_read_locks_differential_spec.cr covers it through SQL
    private def hold_files_in_write : Nil
      return unless other_statement_reads_a_file?
      each_file_in_write do |file|
        next hold_read_lock(file) unless file.same?(@database)
        next if @holds_transaction_read_lock
        file.pager.acquire_read_lock
        @holds_transaction_read_lock = true
      end
    end

    # A SELECT that is open as a transaction begins gives its lock on main to
    # the transaction, whichever of them ends first.
    # collar: none, only #begin_transaction calls it; open_read_locks_differential_spec.cr covers it through SQL
    private def hold_main_of_open_reads : Nil
      return if @holds_transaction_read_lock
      return unless @list_of_open_reads.any? { |query| !query.same?(@running_query) && query.main_read.held? }
      @database.pager.acquire_read_lock
      @holds_transaction_read_lock = true
      @transaction_snapshot_pinned = true
    end

    # Gives back the locks that outlived their statements, main's too, unless
    # another open statement reads.
    # collar: none, only the end of a transaction and #end_statement_read call it; attached_schema_change_differential_spec.cr covers it through SQL
    private def release_held_files : Nil
      return if other_statement_reads_a_file?
      @transaction_snapshot_pinned = false
      if @holds_transaction_read_lock
        @holds_transaction_read_lock = false
        @database.pager.release_read_lock
      end
      @list_of_files_held.each(&.pager.release_read_lock)
      @list_of_files_held.clear
    end

    # Whether another connection changed the schema of an attached file
    # since *stamp* was taken. A file that is locked is left as it was.
    # collar: none, only #prepare calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def attached_schema_moved?(stamp : SchemaStamp) : Bool
      return false if @list_of_attached.empty?
      @list_of_attached.each do |(_, file)|
        file.pager.with_read_lock { }
      rescue Busy
      end
      schema_stamp != stamp
    end
  end
end
