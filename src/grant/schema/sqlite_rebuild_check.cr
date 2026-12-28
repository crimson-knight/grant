require "./constraint_definition"
require "./sqlite_trigger_text"

module Grant::Schema
  # :nodoc:
  #
  # Finds the triggers and views that a table rebuild would break. SQLite
  # creates a trigger without reading its body, so a trigger that names a
  # removed column is noticed only by the next statement that fires it.
  #
  # `#before` tries every trigger and view of the connection while the old table
  # is still there, `#after` tries them on the new table and raises for each one
  # that worked before. One that failed before for a reason of its own, for
  # example a function that only the app registers, is left alone.
  #
  # A try compiles a statement that would fire the trigger, for no row: nothing
  # is written and no trigger runs. Call both inside a transaction.
  class SqliteRebuildCheck
    # A trigger or view, as `sqlite_schema` lists it.
    record Entry, type : ::String, schema : ::String, name : ::String, sql : ::String do
      # Returns true for a trigger and false for a view.
      def trigger? : Bool
        type == "trigger"
      end

      # Returns the schema and the name, both quoted, as `DROP TRIGGER` takes them.
      def full_name : ::String
        "#{SqliteTriggerText.quote(schema)}.#{SqliteTriggerText.quote(name)}"
      end
    end

    @table = ""
    @removed_columns = [] of ::String
    @failures_before = {} of Entry => ::String

    def initialize(@adapter : Grant::Adapter::Base)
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
    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def failures : Hash(Entry, ::String)
      list = entries
      suspicious = list.any? { |entry| !double_quoted(entry).empty? || failure_of(entry) }
      return {} of Entry => ::String unless suspicious
      execute "SAVEPOINT grant_rebuild_check"
      begin
        list.each { |entry| drop entry if entry.trigger? }
        list.each_with_object({} of Entry => ::String) do |entry, found|
          reason = reason_alone(entry)
          found[entry] = reason if reason
        end
      ensure
        execute "ROLLBACK TO grant_rebuild_check"
        execute "RELEASE grant_rebuild_check"
      end
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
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
    # collar: none, #after reaches it; sqlite_rebuild_triggers_spec.cr covers both answers
    private def failure_of(entry : Entry) : ::String?
      sql = entry.trigger? ? statement_that_fires(entry) : "SELECT * FROM #{entry.full_name} LIMIT 0"
      @adapter.open(&.query(sql, &.move_next)) if sql
      nil
    rescue error : Grant::StatementInvalid
      error.message || "it does not compile"
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def statement_that_fires(entry : Entry) : ::String?
      header = SqliteTriggerText.header(entry.sql) || return
      # A temporary trigger finds an unqualified table as any statement does.
      schema = header.schema
      schema ||= SqliteTriggerText.quote(entry.schema) unless SqliteTriggerText.temp?(entry.schema)
      table = schema ? "#{schema}.#{header.table}" : header.table
      case header.event
      in .delete? then "DELETE FROM #{table} WHERE 0"
      in .insert?
        column = first_column(schema, header.table) || return
        "INSERT INTO #{table} (#{column}) SELECT #{column} FROM #{table} WHERE 0"
      in .update?
        columns = header.update_columns
        if columns.empty?
          column = first_column(schema, header.table) || return
          columns = [column]
        end
        "UPDATE #{table} SET #{columns.join(", ") { |column| "#{column} = #{column}" }} WHERE 0"
      end
    end

    # The first column of *table* that a statement may write, quoted.
    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def first_column(schema : ::String?, table : ::String) : ::String?
      prefix = "#{schema}." if schema
      name = SqliteTriggerText.quote(SqliteTriggerText.unquote(table))
      # Grant's engine lists no columns for a view, whose columns are all alike here.
      column = column_names("PRAGMA #{prefix}table_info(#{name})").first?
      unless column
        @adapter.open do |db|
          db.query("SELECT * FROM #{prefix}#{name} LIMIT 0") do |rows|
            column = rows.column_name(0)
          end
        end
      end
      column ? SqliteTriggerText.quote(column) : nil
    end

    # The names in the rows of `PRAGMA table_info`.
    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def column_names(sql : ::String) : Array(::String)
      names = [] of ::String
      @adapter.open do |db|
        db.query_each(sql) do |rows|
          rows.read # cid
          names << rows.read(::String)
        end
      end
      names
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def read_scratch_table : Nil
      schemas.each do |schema|
        quoted = SqliteTriggerText.quote(schema)
        prefix = TableRebuild::SCRATCH_PREFIX
        scratch = @adapter.open(&.query_one?("SELECT name FROM #{quoted}.sqlite_master WHERE type = 'table' AND substr(name, 1, #{prefix.size}) = ?", prefix, as: ::String))
        next unless scratch
        @table = scratch.lchop(prefix)
        kept = column_names("PRAGMA #{quoted}.table_xinfo(#{SqliteTriggerText.quote(scratch)})")
        old = column_names("PRAGMA #{quoted}.table_xinfo(#{SqliteTriggerText.quote(@table)})")
        @removed_columns = old.reject { |column| SqliteTriggerText.among?(kept, column) }
      end
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def double_quoted(entry : Entry) : Array(::String)
      SqliteTriggerText.double_quoted(entry.sql, @removed_columns)
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def create(entry : Entry, sql : ::String) : Nil
      execute SqliteTriggerText.create_in(sql, entry.schema)
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def execute(sql : ::String) : Nil
      @adapter.open(&.exec(sql))
    end

    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def drop(entry : Entry) : Nil
      execute "DROP #{entry.type.upcase} #{entry.full_name}"
    end

    # The views first, because a trigger may read them.
    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def entries : Array(Entry)
      found = [] of Entry
      %w[view trigger].each do |type|
        schemas.each do |schema|
          @adapter.open do |db|
            db.query_each("SELECT name, sql FROM #{SqliteTriggerText.quote(schema)}.sqlite_master WHERE type = ? AND sql IS NOT NULL ORDER BY rowid", type) do |rows|
              name, sql = rows.read(::String, ::String)
              found << Entry.new(type, schema, name, sql)
            end
          end
        end
      end
      found
    end

    # main, temp when the connection has one, and the attached databases.
    # collar: none, #before and #after reach it; sqlite_rebuild_triggers_spec.cr covers it there
    private def schemas : Array(::String)
      column_names("PRAGMA database_list")
    end
  end
end
