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
  class PreparedQuery
    @sql = ""
    @compiled_schema_cookie : SchemaStamp? = nil
    # The attached files a SELECT reads. Any other statement that writes
    # takes the write lock of all of them.
    # collar: none, only Session#compile_query and #lock_attached_files call it; attached_schema_change_differential_spec.cr covers it through SQL
    protected property list_of_attached_files : Array(Database) = NO_FILES
    # The files whose SHARED lock this run holds.
    @list_of_locked_files = NO_FILES

    # A statement on main alone shares this list; nothing adds to it.
    NO_FILES = [] of Database

    def initialize(@session : Session, sql : String)
      previous_def
      @sql = sql
      @compiled_schema_cookie = @session.schema_stamp
    end

    # Both `#step` and the driver's step (which starts the busy handler
    # itself) come through here, so a statement stepped either way
    # compiles again after a schema change.
    # collar: none, the driver and #step call it; attached_schema_change_differential_spec.cr covers it through SQL
    def step_on_started_busy_handler : Bool
      recompile_after_schema_change if @frame.nil? && !@done
      more = previous_def
      unlock_attached_files unless more
      more
    rescue error
      unlock_attached_files
      raise error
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
    # collar: none, only #step_on_started_busy_handler calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def recompile_after_schema_change : Nil
      loop do
        lock_attached_files
        cookie = @session.schema_stamp
        return if cookie == @compiled_schema_cookie
        fresh = @session.prepare(@sql)
        @compiled = fresh.@compiled
        # The kept frame has the old plan's slots.
        @select_frame = nil
        @list_of_column_names = fresh.list_of_column_names
        @list_of_attached_files = fresh.list_of_attached_files
        @compiled_schema_cookie = fresh.@compiled_schema_cookie
      end
    end

    # collar: none, only #recompile_after_schema_change calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def lock_attached_files : Nil
      return if @session.list_of_attached.empty?
      if @compiled.producer.as?(PlanProducer).try(&.writes_files?)
        @session.list_of_attached.each { |(_, file)| lock_attached_file(file) }
      else
        @list_of_attached_files.each do |file|
          lock_attached_file(file)
          @session.hold_read_lock(file)
        end
      end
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
      @list_of_locked_files.each(&.pager.release_read_lock)
      @list_of_locked_files.clear
    end
  end

  class Session
    # The attached files whose tables the statement being compiled reads;
    # nil while none is compiled.
    @list_of_files_read : Array(Database)? = nil

    # Compiles *sql* and notes the attached files whose tables it looked up.
    # collar: none, only #prepare calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def compile_query(sql : String) : PreparedQuery
      return PreparedQuery.new(self, sql) if @list_of_attached.empty?
      files = @list_of_files_read = [] of Database
      query = begin
        PreparedQuery.new(self, sql)
      ensure
        @list_of_files_read = nil
      end
      query.list_of_attached_files = files
      query
    end

    # collar: none, only #table calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def note_file_read(info : TableInfo?) : Nil
      return unless info && (files = @list_of_files_read)
      files << info.database if attached?(info.database) && files.none?(&.same?(info.database))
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

    # The attached files a SELECT of the open transaction read. Their SHARED
    # locks stay until it ends, as C's do.
    @list_of_files_held = [] of Database

    # collar: none, only PreparedQuery calls it; attached_schema_change_differential_spec.cr covers it through SQL
    protected def hold_read_lock(file : Database) : Nil
      return if !@in_transaction || !attached?(file) || @list_of_files_held.any?(&.same?(file))
      file.pager.acquire_read_lock
      @list_of_files_held << file
    end

    # collar: none, only the end of a transaction calls it; attached_schema_change_differential_spec.cr covers it through SQL
    private def release_held_files : Nil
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
