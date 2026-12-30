require "../../../src/grant/sqlite_engine"
require "./reference_library"
require "./sql_oracle"

# Whether a write has a statement journal, asked of C SQLite, by what a
# full database leaves of the transaction, and of Grant's engine, by the walk
# that decides it before the statement runs.
module JournalComparison
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  @[Link("sqlite3")]
  lib LibTransaction
    fun get_autocommit = sqlite3_get_autocommit(database : SQLiteSQLOracle::LibOracle::Database) : Int32
  end

  # SQLITE_FULL.
  FULL = 13
  # A value that needs a page of its own. It calls no function.
  LONG_VALUE = "'#{"x" * 5000}'"

  # An in-memory C database that holds *setup*.
  class Reference
    @database : SQLiteSQLOracle::LibOracle::Database = SQLiteSQLOracle.open_memory

    def initialize(setup : Array(String))
      setup.each { |statement| run(statement) }
    end

    # Whether *statement*, which stores `LONG_VALUE`, has a statement
    # journal. A full database then undoes the statement alone, and without
    # one it ends the transaction (sqlite3VdbeHalt). Nil when C refuses the
    # statement, or when it finds no row to store the value in.
    def journal?(statement : String) : Bool?
      return unless SQLiteSQLOracle::LibOracle.exec(@database, "EXPLAIN #{statement}", nil, nil, nil) == 0
      run("BEGIN")
      run("PRAGMA max_page_count = 1")
      status = SQLiteSQLOracle::LibOracle.exec(@database, statement, nil, nil, nil)
      raise "#{statement} ended with #{status}, #{error_message}" unless status == FULL || status == 0
      open = LibTransaction.get_autocommit(@database) == 0
      run("ROLLBACK") if open
      run("PRAGMA max_page_count = #{Int32::MAX}")
      open if status == FULL
    end

    def close : Nil
      SQLiteSQLOracle::LibOracle.close_v2(@database)
    end

    def run(statement : String) : Nil
      status = SQLiteSQLOracle::LibOracle.exec(@database, statement, nil, nil, nil)
      raise "#{statement}: #{error_message}" unless status == 0
    end

    private def error_message : String
      String.new(SQLiteSQLOracle::LibOracle.errmsg(@database))
    end
  end

  # An in-memory database of Grant's engine that holds *setup*.
  class Engine
    @session : Query::Session

    def initialize(setup : Array(String))
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      @session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      setup.each { |statement| run(statement) }
    end

    def journal?(statement : String) : Bool
      write = SQL::Parser.parse(statement)
      case write
      when SQL::Insert
        table = table_of(write.table)
        Query::StatementJournal.for_insert(@session, table, write, Query::ConflictAction.from(write.conflict),
          Query::StatementJournal.source_positions(table, write), Query::StatementJournal.several_rows?(write)).last
      when SQL::Update
        if view = @session.view(write.table.name.value)
          return Query::StatementJournal.for_view_write(@session, view, write, Query::ConflictAction::Default)
        end
        table = table_of(write.table)
        list_of_changed = write.assignments.flat_map(&.columns).map { |name| table.table_info.column_index(name.value) || raise "no column #{name.value}" }
        Query::StatementJournal.for_update(@session, table, write, Query::ConflictAction::Default, list_of_changed)
      when SQL::Delete
        view = @session.view(write.table.name.value) || raise "a DELETE stores nothing unless a trigger of a view does"
        Query::StatementJournal.for_view_write(@session, view, write, Query::ConflictAction::Default)
      else
        raise "expected a write: #{statement}"
      end
    end

    private def table_of(name : SQL::QualifiedTable) : Query::WriteTable
      @session.write_table(name.name.value) || raise "no table #{name.name.value}"
    end

    def run(statement : String) : Nil
      @session.prepare(statement).step
    end

    def close : Nil
      @session.database.close
    end
  end
end
