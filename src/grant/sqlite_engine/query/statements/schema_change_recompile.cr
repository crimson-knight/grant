module Grant::SQLiteEngine::Query
  # A prepared statement compiled before the schema changed (its tables
  # dropped and created again, so their root pages moved) compiles again
  # from its text when it next starts, as sqlite3_step re-prepares on
  # SQLITE_SCHEMA, also while the transaction that changed it is open. The
  # stamps of the connection's databases tell (`SchemaStamp`).
  class PreparedQuery
    # sqlite3CreateFunc expires prepared statements when LIKE is replaced.
    # Only the first registration changes folding. Matching reads the live flag.
    @compiled_with_registered_like = false
    @sql = ""
    @compiled_schema_cookie : SchemaStamp? = nil

    def initialize(@session : Session, sql : String)
      previous_def
      @sql = sql
      @compiled_schema_cookie = @session.schema_stamp
      @compiled_with_registered_like = @session.like_registered_again?
    end

    # Both `#step` and the driver's step (which starts the busy handler
    # itself) come through here, so a statement stepped either way
    # compiles again after a schema change.
    def step_on_started_busy_handler : Bool
      recompile_after_schema_change if @frame.nil? && !@done
      previous_def
    end

    # The busy handler goes on as the step started it: C finds the schema
    # changed in OP_Transaction after that step's lock waits, so its
    # re-prepare (which starts nBusy over) comes after every wait.
    private def recompile_after_schema_change : Nil
      cookie = @session.schema_stamp
      return if InRules.reusable?(cookie == @compiled_schema_cookie, @compiled_with_registered_like, @session.like_registered_again?)
      fresh = @session.prepare(@sql)
      @compiled = fresh.@compiled
      # The kept frame has the old plan's slots.
      @select_frame = nil
      @list_of_column_names = fresh.list_of_column_names
      @compiled_schema_cookie = fresh.@compiled_schema_cookie
      @compiled_with_registered_like = fresh.@compiled_with_registered_like
    end
  end
end
