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

  # REINDEX (sqlite3Reindex): the engine's indexes are always in order, so
  # there is nothing to rebuild and no rows. The name resolves as C
  # resolves it when the statement is prepared: a collation (when
  # unqualified), then a table or view, then an index; an unknown schema
  # or name is refused. C codes a write only for an index it rebuilds, so
  # PRAGMA query_only refuses REINDEX only then.
  class ReindexPlan < StatementPlan
    COLLATIONS = {"BINARY" => SQLiteEngine::Collation::Binary, "NOCASE" => SQLiteEngine::Collation::NoCase, "RTRIM" => SQLiteEngine::Collation::RTrim}

    def initialize(@session : Session, @statement : SQL::Reindex)
      rebuilds_an_index?
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      @session.begin_write_check if rebuilds_an_index?
      [] of Array(Value)
    end

    # Whether C would rebuild at least one index; raises C's error for a
    # name it cannot resolve.
    private def rebuilds_an_index? : Bool
      name = @statement.name
      return any_index? { true } unless name
      schema = @statement.schema
      if schema.nil? && (collation = COLLATIONS[name.value.upcase]?)
        return any_index? { |database, entry| uses?(database, entry, collation) }
      end
      list_of_databases = if schema
                            raise SQLError.new("unknown database #{schema.value}") unless @session.schema?(schema.value)
                            [@session.existing_database_named(schema.value)].compact
                          else
                            @session.list_of_databases
                          end
      list_of_databases.each do |database|
        next if database.page_count == 0
        entries = database.schema.list_of_entries
        if entries.any? { |entry| (entry.table? || entry.object_type == "view") && same_name?(entry.object_name, name.value) }
          return entries.any? { |entry| entry.index? && same_name?(entry.table_name, name.value) }
        end
      end
      list_of_databases.each do |database|
        next if database.page_count == 0
        return true if database.schema.list_of_indexes.any? { |entry| same_name?(entry.object_name, name.value) }
      end
      raise SQLError.new("unable to identify the object to be reindexed")
    end

    private def same_name?(left : String, right : String) : Bool
      left.compare(right, case_insensitive: true) == 0
    end

    # Whether the block accepts an index of any database of the
    # connection.
    private def any_index?(& : Database, SchemaEntry -> Bool) : Bool
      @session.list_of_databases.any? do |database|
        database.page_count > 0 && database.schema.list_of_indexes.any? { |entry| yield database, entry }
      end
    end

    # collationMatch: whether a column of the index *entry* sorts by
    # *collation*. A rowid table's index ends in the BINARY rowid.
    private def uses?(database : Database, entry : SchemaEntry, collation : SQLiteEngine::Collation) : Bool
      table = @session.table(entry.table_name, @session.schema_name_of(database))
      return false unless table
      return true if collation.binary? && !table.without_rowid?
      layout = table.list_of_indexes.find { |candidate| same_name?(candidate.entry.object_name, entry.object_name) }
      return false unless layout
      layout.comparator.list_of_key_columns.any? { |key| key.collation == collation }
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
  end
end
