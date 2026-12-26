require "./sqlite_rebuild_check"

module Grant::Schema
  # :nodoc:
  #
  # Runs the statements of a `TableRebuild` on one connection, so that a
  # failure leaves the table, its rows, its indexes and its triggers as they
  # were. It adds what the statement list cannot say: the temporary triggers of
  # the table, which live in this connection only, and the
  # `SqliteRebuildCheck` of the triggers and views.
  class SqliteRebuildRun
    @leading : Array(::String)
    @rebuild : Array(::String)
    @trailing : Array(::String)

    # *statements* are those of `TableRebuild#statements`, with the ones that
    # run before and after the rebuild around them.
    def initialize(@connection : DB::Connection, statements : Array(::String))
      first = statements.index!("BEGIN")
      last = statements.index!("COMMIT")
      @leading = statements[0...first].reject(&.starts_with?("PRAGMA foreign_keys"))
      @rebuild = statements[(first + 1)...last]
      @trailing = statements[(last + 1)..].reject(&.starts_with?("PRAGMA foreign_keys"))
    end

    # Runs in the transaction that the caller has open, with foreign keys off.
    # collar: none, a list of statements has no bounds; sqlite_rebuild_triggers_spec.cr runs it through migrations
    def join_transaction : Nil
      keeping_legacy_alter_table do
        @connection.exec "SAVEPOINT grant_table_rebuild"
        begin
          @leading.each { |sql| @connection.exec sql }
          rebuild
          @trailing.each { |sql| @connection.exec sql }
        rescue error
          best_effort "ROLLBACK TO grant_table_rebuild"
          best_effort "RELEASE grant_table_rebuild"
          raise error
        end
        @connection.exec "RELEASE grant_table_rebuild"
      end
    end

    # Runs in a transaction of its own.
    # collar: none, a list of statements has no bounds; sqlite_rebuild_triggers_spec.cr runs it with and without rows to fill
    def own_transaction : Nil
      keeping_legacy_alter_table do
        try_without_rows unless @leading.empty?
        @leading.each { |sql| @connection.exec sql }
        @connection.exec "PRAGMA foreign_keys = OFF"
        @connection.exec "BEGIN"
        rebuild
        @connection.exec "COMMIT"
        @connection.exec "PRAGMA foreign_keys = ON"
        @trailing.each { |sql| @connection.exec sql }
      rescue error
        best_effort "ROLLBACK"
        best_effort "PRAGMA foreign_keys = ON"
        raise error
      end
    end

    # The leading statements change rows, with foreign keys on and so outside
    # the transaction. A rebuild that breaks a trigger has to fail before them.
    private def try_without_rows : Nil
      return unless SqliteRebuildCheck.new(@connection).needed?
      enforced = pragma("foreign_keys")
      @connection.exec "PRAGMA foreign_keys = OFF"
      @connection.exec "BEGIN"
      begin
        rebuild(copy_rows: false)
      ensure
        @connection.exec "ROLLBACK"
        @connection.exec "PRAGMA foreign_keys = #{enforced}"
      end
    end

    private def rebuild(copy_rows : Bool = true) : Nil
      check = SqliteRebuildCheck.new(@connection)
      temp_triggers = [] of ::String
      @rebuild.each do |sql|
        next if !copy_rows && sql.starts_with?("INSERT INTO ")
        if sql.starts_with?("DROP TABLE ")
          check.before
          temp_triggers = temp_trigger_texts
        end
        @connection.exec sql
      end
      temp_triggers.each { |sql| @connection.exec sql }
      check.after
    end

    # Statements that create the temporary triggers of this connection. Those
    # of other tables are still there after the rebuild, so `IF NOT EXISTS`
    # leaves them alone. SQLite keeps none of these words.
    private def temp_trigger_texts : Array(::String)
      texts = @connection.query_all("SELECT sql FROM sqlite_temp_master WHERE type = 'trigger' ORDER BY rowid", as: ::String)
      texts.map(&.sub(/\ACREATE\s+TRIGGER\s+/i, "CREATE TEMP TRIGGER IF NOT EXISTS "))
    end

    # The rebuild switches `legacy_alter_table` on for its RENAME. Some builds
    # of SQLite, and some apps, have it on always.
    private def keeping_legacy_alter_table(&) : Nil
      value = pragma("legacy_alter_table")
      begin
        yield
      ensure
        best_effort "PRAGMA legacy_alter_table = #{value}"
      end
    end

    private def pragma(name : ::String) : Int64
      @connection.scalar("PRAGMA #{name}").as(Int).to_i64
    end

    # For the way out of a failure: the first error is the one to report.
    private def best_effort(sql : ::String) : Nil
      @connection.exec sql
    rescue error : ::Exception
      Log.debug(exception: error) { "#{sql} failed" }
    end
  end
end
