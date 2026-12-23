module Grant::SQLiteEngine::Query
  class Session
    # Counts schema resets; a compiled write statement older than this is
    # compiled again before it runs.
    getter schema_epoch = 0

    def reset_schema : Nil
      previous_def
      @schema_epoch += 1
    end
  end

  # Compiles a statement other than SELECT to its plan.
  module StatementCompiler
    def self.compile(session : Session, statement : SQL::Statement, text : String) : StatementPlan
      plan = case statement
             when SQL::Insert then insert_plan(session, statement)
             when SQL::Update then update_plan(session, statement)
             when SQL::Delete then delete_plan(session, statement)
             when SQL::Begin, SQL::Commit, SQL::Rollback, SQL::Savepoint, SQL::Release
               TransactionPlan.new(session, statement)
             when SQL::Pragma then PragmaPlan.new(session, statement)
             when SQL::CreateTable, SQL::CreateIndex, SQL::CreateView, SQL::Drop, SQL::AlterTable,
                  SQL::CreateTrigger, SQL::CreateVirtualTable
               SchemaPlan.new(session, statement, text)
             when SQL::Explain             then ExplainPlan.new(session, statement)
             when SQL::Analyze             then AnalyzePlan.new(session, statement)
             when SQL::Reindex             then ReindexPlan.new(session, statement)
             when SQL::Vacuum              then VacuumIntoPlan.for(session, statement) || VacuumPlan.new(session, statement)
             when SQL::Attach, SQL::Detach then AttachPlan.new(session, statement)
             else
               raise UnsupportedSQL.new("#{PreparedQuery.statement_kind(statement)} statements")
             end
      plan.schema_generation = session.schema_epoch
      plan
    end
  end

  # REINDEX (sqlite3Reindex): each index the name selects is emptied and
  # refilled from its table's rows (sqlite3RefillIndex), so an index whose
  # WHERE or expressions call LIKE follows PRAGMA case_sensitive_like. The
  # name resolves as C resolves it when the statement is prepared: a
  # collation (when unqualified), then a table or view, then an index; an
  # unknown schema or name is refused. C codes a write only for an index
  # it rebuilds, so PRAGMA query_only refuses REINDEX only then.
  class ReindexPlan < StatementPlan
    # collar: none, only PreparedQuery calls it; attached_schema_change_differential_spec.cr covers it through SQL
    def writes_files? : Bool
      true
    end

    # collar: none, only #run and PreparedQuery call it; write_locks_differential_spec.cr covers it through SQL
    def list_of_files_written : Array(Database)
      @session.in_schema_order(@rebuilds.map(&.[0].database))
    end

    COLLATIONS = {"BINARY" => SQLiteEngine::Collation::Binary, "NOCASE" => SQLiteEngine::Collation::NoCase, "RTRIM" => SQLiteEngine::Collation::RTrim}

    # One index C rebuilds: its table, and its schema row (nil for a
    # WITHOUT ROWID table's primary key, which holds the rows themselves
    # and comes back from the rebuild as it was).
    alias Rebuild = {TableInfo, SchemaEntry?}

    def initialize(@session : Session, @statement : SQL::Reindex)
      # C reads no table to find the indexes, only the schema it holds.
      @rebuilds = @session.without_noting_files { list_of_rebuilds }
    end

    # What C's program names when it is prepared. A schema that has changed
    # since, in a file it writes, compiles the statement again.
    @rebuilds : Array(Rebuild)

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      list = @rebuilds
      return [] of Array(Value) if list.empty?
      @session.begin_write_check
      @session.run_write(list_of_files_written, list_of_parameters, counts_changes: false) do |run|
        list.each do |(table, entry)|
          table.database.rebuild_index(entry, run) if entry
        end
      rescue error : SchemaError
        raise SQLError.new(error.message || "schema error")
      end
      [] of Array(Value)
    end

    # The indexes C would rebuild, each table's newest first as C walks
    # pTab->pIndex (so of two UNIQUE indexes that now collide, the newer
    # one fails); raises C's error for a name it cannot resolve.
    private def list_of_rebuilds : Array(Rebuild)
      name = @statement.name
      return rebuilds_everywhere { true } unless name
      schema = @statement.schema
      if schema.nil? && (collation = COLLATIONS[name.value.upcase]?)
        # reindexDatabases with a collation: collationMatch.
        return rebuilds_everywhere(&.includes?(collation))
      end
      list_of_databases = if schema
                            raise SQLError.new("unknown database #{schema.value}") unless @session.schema?(schema.value)
                            [@session.existing_database_named(schema.value)].compact
                          else
                            @session.list_of_databases
                          end
      list_of_databases.each do |database|
        next if database.page_count == 0
        entry = database.schema.list_of_entries.find { |candidate| (candidate.table? || candidate.object_type == "view") && same_name?(candidate.object_name, name.value) }
        next unless entry
        # reindexTable: every index of the table; a view has none.
        return [] of Rebuild unless entry.table?
        table = @session.table(entry.object_name, @session.schema_name_of(database))
        return table ? rebuilds_of(table) { true } : [] of Rebuild
      end
      list_of_databases.each do |database|
        next if database.page_count == 0
        index = database.schema.list_of_indexes.find { |entry| same_name?(entry.object_name, name.value) }
        next unless index
        table = @session.table(index.table_name, @session.schema_name_of(database))
        return table ? [{table, index.as(SchemaEntry?)}] : [] of Rebuild
      end
      raise SQLError.new("unable to identify the object to be reindexed")
    end

    private def same_name?(left : String, right : String) : Bool
      left.compare(right, case_insensitive: true) == 0
    end

    # reindexDatabases: the indexes of every table of every database of the
    # connection whose column collations the block accepts.
    private def rebuilds_everywhere(& : Array(SQLiteEngine::Collation) -> Bool) : Array(Rebuild)
      list = [] of Rebuild
      @session.list_of_databases.each do |database|
        next if database.page_count == 0
        database.schema.list_of_tables.each do |entry|
          next if entry.object_name.downcase.starts_with?("sqlite_")
          table = @session.table(entry.object_name, @session.schema_name_of(database))
          list.concat(rebuilds_of(table) { |collations| yield collations }) if table
        end
      end
      list
    end

    # reindexTable: the indexes of *table* whose column collations the
    # block accepts, newest first (sqlite3CreateIndex puts each new index
    # at the head of pTab->pIndex), then a WITHOUT ROWID primary key.
    private def rebuilds_of(table : TableInfo, & : Array(SQLiteEngine::Collation) -> Bool) : Array(Rebuild)
      list = [] of Rebuild
      list_of_collations = collations_of_indexes(table)
      index_count = table.list_of_indexes.size
      (index_count - 1).downto(0) do |position|
        list << {table, table.list_of_indexes[position].entry.as(SchemaEntry?)} if yield list_of_collations[position]
      end
      list_of_collations[index_count..].each do |collations|
        list << {table, nil.as(SchemaEntry?)} if yield collations
      end
      list
    end

    # The indexes C keeps on *table* (pTab->pIndex), each as the collations
    # of its columns that are table columns, as collationMatch reads them
    # (aiColumn >= 0): the rowid and expression columns are left out. A
    # WITHOUT ROWID table's primary key is one of them, though it has no
    # sqlite_schema row: its key columns, then the table's other stored
    # columns as BINARY.
    private def collations_of_indexes(table : TableInfo) : Array(Array(SQLiteEngine::Collation))
      list = table.list_of_indexes.map do |layout|
        keys = layout.comparator.list_of_key_columns
        collations = [] of SQLiteEngine::Collation
        layout.list_of_key_positions.each_with_index do |position, index|
          collations << keys[index].collation if position >= 0
        end
        layout.list_of_tail_positions.each_with_index do |position, index|
          collations << (keys[layout.key_count + index]?.try(&.collation) || SQLiteEngine::Collation::Binary) if position >= 0
        end
        collations
      end
      if table.without_rowid?
        # convertToWithoutRowidTable: the key columns, then every other
        # column that is not VIRTUAL, as BINARY.
        definition = table.definition
        key = IndexLayout.primary_key_columns(definition)
        collations = key.map { |(_, column)| column.collation }
        definition.stored_column_order.each do |index|
          collations << SQLiteEngine::Collation::Binary unless key.any? { |(position, _)| position == index }
        end
        list << collations
      end
      list
    end
  end

  # EXPLAIN QUERY PLAN: C's four columns with one row per FROM table (Grant
  # only displays the text); plain EXPLAIN (bytecode) has no equivalent.
  class ExplainPlan < StatementPlan
    def initialize(@session : Session, @statement : SQL::Explain)
      raise UnsupportedSQL.new("EXPLAIN without QUERY PLAN (VDBE bytecode)") unless @statement.query_plan
      @list_of_column_names = %w[id parent notused detail]
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      inner = @statement.statement
      names = [] of String
      if inner.is_a?(SQL::SelectStatement)
        inner.cores.each do |core|
          next unless core.is_a?(SQL::SelectClause)
          core.from.try(&.items.each do |item|
            source = item.source
            names << source.name.value if source.is_a?(SQL::TableReference)
          end)
        end
      end
      names = ["CONSTANT ROW"] if names.empty?
      names.map_with_index do |name, index|
        [(index + 2).to_i64, 0_i64, 0_i64, name == "CONSTANT ROW" ? "SCAN CONSTANT ROW" : "SCAN #{name}"] of Value
      end
    end
  end

  # Runs a statement plan when its query is first stepped and hands out
  # the rows it returned.
  class PlanProducer < Producer
    @rows = StatementPlan::NO_ROWS
    @position = 0

    def initialize(@session : Session, @plan : StatementPlan, @statement : SQL::Statement, @text : String)
    end

    def open(frame : Frame) : Nil
      if @plan.schema_generation != @session.schema_epoch && !@plan.is_a?(TransactionPlan)
        @plan = StatementCompiler.compile(@session, @statement, @text)
      end
      @position = 0
      @session.finish_pending_commit
      @rows = begin
        @plan.run(frame.list_of_parameters)
      rescue error : SQLError | UnsupportedSQL
        raise error
      rescue error : ConstraintViolation
        raise ConstraintError.new(error.message || "constraint failed")
      rescue Busy
        raise SQLError.new("database is locked", 5)
      rescue error : CorruptDatabase
        raise SQLError.new(error.message || "database disk image is malformed", 11)
      rescue ReadOnlyDatabase
        raise SQLError.new("attempt to write a readonly database", 8)
      rescue DatabaseFull
        raise SQLError.new("database or disk is full", 13)
      rescue error : Error
        raise SQLError.new(error.message || "SQL logic error")
      end
    end

    # After the last row, an autocommit write that returned rows commits.
    def next_row(frame : Frame) : Array(Value)?
      if row = @rows[@position]?
        @position += 1
        return row
      end
      @session.finish_pending_commit
      nil
    end

    def list_of_column_names : Array(String)
      @plan.list_of_column_names
    end

    # collar: none, only PreparedQuery calls it; used_files_recompile_differential_spec.cr covers it through SQL
    def found_its_file? : Bool
      @plan.found_its_file?
    end

    # The plan stays the statement's, though the session has read its schemas
    # again: no file that the statement uses has another one.
    # collar: none, only PreparedQuery calls it; used_files_recompile_differential_spec.cr covers it through SQL
    protected def keep_plan : Nil
      @plan.schema_generation = @session.schema_epoch
    end

    # collar: none, only PreparedQuery calls it; attached_schema_change_differential_spec.cr covers it through SQL
    def writes_files? : Bool
      @plan.writes_files?
    end

    # collar: none, only PreparedQuery calls it; write_locks_differential_spec.cr covers it through SQL
    def list_of_files_written : Array(Database)
      @plan.list_of_files_written
    end

    # collar: none, only PreparedQuery calls it; open_read_locks_differential_spec.cr covers it through SQL
    def keeps_main? : Bool
      @plan.keeps_main?
    end

    # collar: none, only PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    def reads_only_noted_files? : Bool
      @plan.reads_only_noted_files?
    end
  end
end
