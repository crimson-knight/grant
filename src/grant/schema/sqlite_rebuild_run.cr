require "./sqlite_rebuild_check"

module Grant::Schema
  # :nodoc:
  #
  # Runs the statements of a `TableRebuild`, so that a failure leaves the
  # table, its rows, its indexes and its triggers as they were. It adds what
  # the statement list cannot say: the temporary triggers of the table, which
  # live in this connection only, and the `SqliteRebuildCheck` of the triggers
  # and views.
  #
  # Hold one connection around each call (`Adapter::Base#with_connection`).
  class SqliteRebuildRun
    # The `CREATE TABLE` of the new table, as `TableRebuild#statements` writes
    # it. In an attached database the schema stands before the name.
    CREATES_SCRATCH_TABLE = /\ACREATE TABLE (?:"(?:[^"]|"")+"\.)?"#{TableRebuild::SCRATCH_PREFIX}(?:[^"]|"")*" \(/

    @leading : Array(::String)
    @rebuild : Array(::String)
    @trailing : Array(::String)

    # Returns true when *statements* rebuild a table: one `BEGIN`, one `COMMIT`
    # after it, and between them the `CREATE TABLE` of the scratch table. A list
    # with a second transaction is no single rebuild, so it is not one either.
    # collar: none, AdapterStatements#execute_batch alone calls it; sqlite_rebuild_run_spec.cr covers it at and past its boundary
    def self.rebuild?(statements : Array(::String)) : Bool
      return false unless statements.count("BEGIN") == 1 && statements.count("COMMIT") == 1
      first, last = statements.index!("BEGIN"), statements.index!("COMMIT")
      first < last && statements[first...last].any?(&.matches?(CREATES_SCRATCH_TABLE))
    end

    # *statements* are those of `TableRebuild#statements`, with the ones that
    # run before and after the rebuild around them.
    def initialize(@adapter : Grant::Adapter::Base, statements : Array(::String))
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
        execute "SAVEPOINT grant_table_rebuild"
        begin
          @leading.each { |sql| execute sql }
          rebuild
          @trailing.each { |sql| execute sql }
        rescue error
          best_effort "ROLLBACK TO grant_table_rebuild"
          best_effort "RELEASE grant_table_rebuild"
          raise error
        end
        execute "RELEASE grant_table_rebuild"
      end
    end

    # Runs in a transaction of its own. Afterward `PRAGMA foreign_keys` has the
    # value it had before, also when the rebuild fails.
    # collar: none, a list of statements has no bounds; sqlite_rebuild_triggers_spec.cr runs it with and without rows to fill
    def own_transaction : Nil
      enforced = pragma("foreign_keys")
      keeping_legacy_alter_table do
        try_without_rows unless @leading.empty?
        @leading.each { |sql| execute sql }
        execute "PRAGMA foreign_keys = OFF"
        execute "BEGIN"
        rebuild
        execute "COMMIT"
        execute "PRAGMA foreign_keys = #{enforced}"
        @trailing.each { |sql| execute sql }
      rescue error
        best_effort "ROLLBACK"
        best_effort "PRAGMA foreign_keys = #{enforced}"
        raise error
      end
    end

    # The leading statements change rows, with foreign keys on and so outside
    # the transaction. A rebuild that breaks a trigger has to fail before them.
    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def try_without_rows : Nil
      return unless SqliteRebuildCheck.new(@adapter).needed?
      enforced = pragma("foreign_keys")
      begin
        execute "PRAGMA foreign_keys = OFF"
        execute "BEGIN"
        rebuild(copy_rows: false)
      ensure
        # SQLite may have ended the transaction itself, on a full disk for example.
        best_effort "ROLLBACK"
        best_effort "PRAGMA foreign_keys = #{enforced}"
      end
    end

    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def rebuild(copy_rows : Bool = true) : Nil
      check = SqliteRebuildCheck.new(@adapter)
      temp_triggers = [] of ::String
      @rebuild.each do |sql|
        next if !copy_rows && sql.starts_with?("INSERT INTO ")
        if sql.starts_with?("DROP TABLE ")
          check.before
          temp_triggers = temp_trigger_texts
        end
        execute sql
      end
      temp_triggers.each { |sql| execute sql }
      check.after
    end

    # Statements that create the temporary triggers of this connection. Those
    # of other tables are still there after the rebuild, so `IF NOT EXISTS`
    # leaves them alone. SQLite keeps none of these words.
    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def temp_trigger_texts : Array(::String)
      texts = [] of ::String
      @adapter.open do |db|
        db.query_each("SELECT sql FROM sqlite_temp_master WHERE type = 'trigger' ORDER BY rowid") do |rows|
          texts << rows.read(::String)
        end
      end
      texts.map(&.sub(/\ACREATE\s+TRIGGER\s+/i, "CREATE TEMP TRIGGER IF NOT EXISTS "))
    end

    # The rebuild switches `legacy_alter_table` on for its RENAME. Some builds
    # of SQLite, and some apps, have it on always.
    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def keeping_legacy_alter_table(&) : Nil
      value = pragma("legacy_alter_table")
      begin
        yield
      ensure
        best_effort "PRAGMA legacy_alter_table = #{value}"
      end
    end

    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def pragma(name : ::String) : Int64
      @adapter.open(&.query_one?("PRAGMA #{name}", as: Int64)) || 0_i64
    end

    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def execute(sql : ::String) : Nil
      @adapter.open(&.exec(sql))
    end

    # For the way out of a failure: the first error is the one to report.
    # collar: none, #own_transaction and #join_transaction reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def best_effort(sql : ::String) : Nil
      execute sql
    rescue error : Grant::ErrorBase
      Log.debug(exception: error) { "#{sql} failed" }
    end
  end
end
