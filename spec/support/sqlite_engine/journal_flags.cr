require "../../../src/grant/sqlite_engine"
require "./reference_library"
require "./sql_oracle"

# Whether a write statement has a statement journal, read from both sides:
# from C SQLite by what a failure leaves behind, and from Grant's engine by
# asking `JournalCoding`.
module JournalFlags
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  # Two halves of a value that is longer than C's limit once they are joined.
  # `||` is no function call, so it adds nothing to the statement's flags.
  TOO_LONG = "('#{"x" * 600}' || '#{"x" * 600}')"

  # C's limit on the length of a value while the statement runs.
  LENGTH_LIMIT = 1000

  # What `SQLiteSQLOracle::LibOracle` leaves out.
  @[Link("sqlite3")]
  lib LibFlags
    fun limit = sqlite3_limit(database : SQLiteSQLOracle::LibOracle::Database, kind : Int32, value : Int32) : Int32
    fun get_autocommit = sqlite3_get_autocommit(database : SQLiteSQLOracle::LibOracle::Database) : Int32
  end

  LIMIT_LENGTH = 0
  # How a statement ends that finds no page, or holds a value too long.
  FULL    = 13
  TOO_BIG = 18

  # An open in-memory C database that holds one schema.
  class Reference
    @database : SQLiteSQLOracle::LibOracle::Database = SQLiteSQLOracle.open_memory

    def initialize(list_of_statements : Array(String))
      list_of_statements.each { |statement| run(statement) }
    end

    # Whether C gives *statement*, which computes `TOO_LONG` or needs a new
    # page, a statement journal. Either failure undoes the statement when it
    # has one, and otherwise ends the open transaction (sqlite3VdbeHalt).
    def journal?(statement : String) : Bool
      run("BEGIN")
      run("PRAGMA max_page_count = 1")
      before = LibFlags.limit(@database, LIMIT_LENGTH, LENGTH_LIMIT)
      status = SQLiteSQLOracle::LibOracle.exec(@database, statement, nil, nil, nil)
      raise "#{statement} ended with #{status}, #{String.new(SQLiteSQLOracle::LibOracle.errmsg(@database))}" unless status.in?(TOO_BIG, FULL)
      is_open = LibFlags.get_autocommit(@database) == 0
      LibFlags.limit(@database, LIMIT_LENGTH, before)
      run("ROLLBACK") if is_open
      run("PRAGMA max_page_count = #{Int32::MAX}")
      is_open
    end

    def close : Nil
      SQLiteSQLOracle::LibOracle.close_v2(@database)
    end

    private def run(statement : String) : Nil
      status = SQLiteSQLOracle::LibOracle.exec(@database, statement, nil, nil, nil)
      raise "#{statement}: #{String.new(SQLiteSQLOracle::LibOracle.errmsg(@database))}" unless status == 0
    end
  end

  # An in-memory database of Grant's engine that holds one schema.
  class Engine
    getter session : Query::Session

    def initialize(list_of_statements : Array(String))
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      @session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      list_of_statements.each { |statement| @session.prepare(statement).step }
    end

    # Whether Grant gives *statement* a statement journal, by the walk that
    # ends as soon as the answer is known.
    def journal?(statement : String) : Bool
      JournalFlags.analyze(@session, Query::JournalCoding.new(@session), statement).journal?
    end

    # Every reason Grant finds in *statement*, by the full walk of *coding*.
    def reasons(statement : String, coding : Query::JournalCoding = Query::JournalCoding.new(@session, lists_every_reason: true)) : Array(Query::JournalReason)
      JournalFlags.analyze(@session, coding, statement).reasons
    end

    def close : Nil
      @session.database.close
    end
  end

  # Runs *coding* over *statement*, a write of a table or view.
  def self.analyze(session : Query::Session, coding : Query::JournalCoding, statement : String) : Query::JournalCoding
    case write = SQL::Parser.parse(statement)
    when SQL::Insert
      policy = write.verb.replace? ? Query::ConflictAction::Replace : Query::ConflictAction.from(write.conflict)
      write_target(session, coding, write, write.table, policy) do |table|
        coding.insert(table, write, policy, Query::StatementJournal.source_positions(table, write), Query::StatementJournal.several_rows?(write))
      end
    when SQL::Update
      policy = Query::ConflictAction.from(write.conflict)
      write_target(session, coding, write, write.table, policy) do |table|
        list_of_positions = write.assignments.flat_map(&.columns).map do |name|
          table.table_info.column_index(name.value) || table.rowid_alias || -1
        end
        coding.update(table, write, policy, list_of_positions)
      end
    when SQL::Delete
      write_target(session, coding, write, write.table, Query::ConflictAction::Default) { |table| coding.delete(table, write) }
    else
      raise "expected a write: #{statement}"
    end
    coding
  end

  private def self.write_target(session : Query::Session, coding : Query::JournalCoding, write : SQL::Statement, reference : SQL::QualifiedTable,
                                policy : Query::ConflictAction, & : Query::WriteTable ->) : Nil
    if view = session.view(reference.name.value)
      coding.view_write(view, write, policy)
    else
      yield session.write_table(reference.name.value) || raise "no table #{reference.name.value}"
    end
  end
end
