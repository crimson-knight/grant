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
      return any_table? { |table| !collations_of_indexes(table).empty? } unless name
      schema = @statement.schema
      if schema.nil? && (collation = COLLATIONS[name.value.upcase]?)
        # reindexDatabases with a collation: collationMatch.
        return any_table? { |table| collations_of_indexes(table).any?(&.includes?(collation)) }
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
        return false unless entry.table?
        table = @session.table(entry.object_name, @session.schema_name_of(database))
        return table ? !collations_of_indexes(table).empty? : false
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

    # Whether the block accepts a table of any database of the connection.
    private def any_table?(& : TableInfo -> Bool) : Bool
      @session.list_of_databases.any? do |database|
        next false if database.page_count == 0
        database.schema.list_of_tables.any? do |entry|
          next false if entry.object_name.downcase.starts_with?("sqlite_")
          table = @session.table(entry.object_name, @session.schema_name_of(database))
          table ? yield table : false
        end
      end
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
  end
end
