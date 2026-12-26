require "db"
require "./constraint_definition"
require "./sqlite_trigger_text"

module Grant::Schema
  # :nodoc:
  #
  # Finds the triggers and views that a table rebuild would break. SQLite
  # creates a trigger without reading its body, so a trigger that names a
  # removed column is noticed only by the next statement that fires it.
  #
  # `#before` tries every trigger and view of the connection while the old
  # table is still there, `#after` tries them on the new table and raises for
  # each one that worked before. One that failed before for a reason of its
  # own, for example a function that only the app registers, is left alone.
  #
  # A try compiles a statement that would fire the trigger, for no row: nothing
  # is written and no trigger runs. Call both inside a transaction.
  class SqliteRebuildCheck
    # A trigger or view, as `sqlite_schema` lists it.
    record Entry, type : ::String, schema : ::String, name : ::String, sql : ::String do
      def trigger? : Bool
        type == "trigger"
      end

      def full_name : ::String
        "#{SqliteTriggerText.quote(schema)}.#{SqliteTriggerText.quote(name)}"
      end
    end

    @table = ""
    @removed_columns = [] of ::String
    @failures_before = {} of Entry => ::String

    def initialize(@connection : DB::Connection)
    end

    # True when the connection has a trigger or a view.
    # collar: none, it answers yes or no; sqlite_rebuild_triggers_spec.cr covers both
    def needed? : Bool
      !entries.empty?
    end

    # Notes what fails already. The scratch table has to be there: its columns
    # tell which ones the rebuild removes.
    # collar: none, it has no bounds; sqlite_rebuild_triggers_spec.cr covers triggers that failed before
    def before : Nil
      read_scratch_table
      @failures_before = failures
    end

    # Raises `InvalidDefinition` for the triggers and views that the rebuild broke.
    # collar: none, it has no bounds; sqlite_rebuild_triggers_spec.cr covers each kind of trigger
    def after : Nil
      broken = failures.reject { |entry, reason| @failures_before[entry]? == reason }
      return if broken.empty?
      list = broken.join("; ") { |entry, reason| "the #{entry.type} '#{entry.name}' would no longer work (#{reason})" }
      drops = broken.keys.join("; ") { |entry| "DROP #{entry.type.upcase} #{entry.full_name}" }
      raise InvalidDefinition.new("Cannot change '#{@table}': #{list}. Nothing was changed. " \
                                  "Run #{drops} before this change, and after it create it again in a form that fits the new table")
    end

    # What does not compile, each entry tried with no other trigger there, so
    # that a reason belongs to the entry itself and not to one it fires.
    private def failures : Hash(Entry, ::String)
      list = entries
      suspicious = list.any? { |entry| !double_quoted(entry).empty? || failure_of(entry) }
      return {} of Entry => ::String unless suspicious
      @connection.exec "SAVEPOINT grant_rebuild_check"
      begin
        list.each { |entry| drop entry if entry.trigger? }
        list.each_with_object({} of Entry => ::String) do |entry, found|
          reason = reason_alone(entry)
          found[entry] = reason if reason
        end
      ensure
        @connection.exec "ROLLBACK TO grant_rebuild_check"
        @connection.exec "RELEASE grant_rebuild_check"
      end
    end

    private def reason_alone(entry : Entry) : ::String?
      drop entry unless entry.trigger?
      names = double_quoted(entry)
      unless names.empty?
        create entry, SqliteTriggerText.with_strict_names(entry.sql, names)
        reason = failure_of(entry)
        drop entry
      end
      create entry, entry.sql
      if own = failure_of(entry)
        reason = own
      elsif reason
        reason = "#{reason}; a name in double quotes would be read as text, which belongs in single quotes"
      end
      # Later triggers and views may read this view.
      drop entry if entry.trigger?
      reason
    end

    # SQLite's message when *entry* does not compile, or nil.
    private def failure_of(entry : Entry) : ::String?
      sql = entry.trigger? ? statement_that_fires(entry) : "SELECT * FROM #{entry.full_name} LIMIT 0"
      @connection.unprepared(sql).query(&.move_next) if sql
      nil
    rescue error : DB::Error
      # The connection itself failed.
      raise error
    rescue error : ::Exception
      # The class of SQLite's errors is there only when an app loads the SQLite adapter.
      error.message || error.class.name
    end

    # A statement that fires the trigger *entry*, for no row.
    private def statement_that_fires(entry : Entry) : ::String?
      header = SqliteTriggerText.header(entry.sql) || return
      # A temporary trigger finds an unqualified table as any statement does.
      schema = header.schema
      schema ||= SqliteTriggerText.quote(entry.schema) unless SqliteTriggerText.temp?(entry.schema)
      table = schema ? "#{schema}.#{header.table}" : header.table
      case header.event
      in .delete? then "DELETE FROM #{table} WHERE 0"
      in .insert?
        column = first_column(schema, header.table)
        "INSERT INTO #{table} (#{column}) SELECT #{column} FROM #{table} WHERE 0"
      in .update?
        columns = header.update_columns
        columns = [first_column(schema, header.table)] if columns.empty?
        "UPDATE #{table} SET #{columns.join(", ") { |column| "#{column} = #{column}" }} WHERE 0"
      end
    end

    # The first column of *table* that a statement may write, quoted.
    private def first_column(schema : ::String?, table : ::String) : ::String
      SqliteTriggerText.quote(column_names("PRAGMA #{"#{schema}." if schema}table_info(#{table})").first)
    end

    # The names in the rows of `PRAGMA table_info`.
    private def column_names(sql : ::String) : Array(::String)
      @connection.unprepared(sql).query_all do |row|
        row.read # cid
        row.read(::String)
      end
    end

    private def read_scratch_table : Nil
      schemas.each do |schema|
        quoted = SqliteTriggerText.quote(schema)
        prefix = TableRebuild::SCRATCH_PREFIX
        scratch = @connection.query_one?("SELECT name FROM #{quoted}.sqlite_master WHERE type = 'table' AND substr(name, 1, #{prefix.size}) = ?", prefix, as: ::String)
        next unless scratch
        @table = scratch.lchop(prefix)
        kept = column_names("PRAGMA #{quoted}.table_xinfo(#{SqliteTriggerText.quote(scratch)})")
        old = column_names("PRAGMA #{quoted}.table_xinfo(#{SqliteTriggerText.quote(@table)})")
        @removed_columns = old.reject { |column| SqliteTriggerText.among?(kept, column) }
      end
    end

    private def double_quoted(entry : Entry) : Array(::String)
      SqliteTriggerText.double_quoted(entry.sql, @removed_columns)
    end

    private def create(entry : Entry, sql : ::String) : Nil
      @connection.exec SqliteTriggerText.create_in(sql, entry.schema)
    end

    private def drop(entry : Entry) : Nil
      @connection.exec "DROP #{entry.type.upcase} #{entry.full_name}"
    end

    # The views first, because a trigger may read them.
    private def entries : Array(Entry)
      %w[view trigger].flat_map do |type|
        schemas.flat_map do |schema|
          rows = @connection.query_all("SELECT name, sql FROM #{SqliteTriggerText.quote(schema)}.sqlite_master WHERE type = ? AND sql IS NOT NULL ORDER BY rowid", type, as: {::String, ::String})
          rows.map { |name, sql| Entry.new(type, schema, name, sql) }
        end
      end
    end

    # main, temp when the connection has one, and the attached databases.
    private def schemas : Array(::String)
      column_names("PRAGMA database_list")
    end
  end
end
