require "../../../src/grant/sqlite_engine"
require "./reference_library"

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

  @[Link("sqlite3")]
  lib LibFlags
    type Database = Void*

    fun open_v2 = sqlite3_open_v2(filename : UInt8*, database : Database*, flags : Int32, vfs : UInt8*) : Int32
    fun close_v2 = sqlite3_close_v2(database : Database) : Int32
    fun exec = sqlite3_exec(database : Database, sql : UInt8*, callback : Void*, argument : Void*, error : UInt8**) : Int32
    fun errmsg = sqlite3_errmsg(database : Database) : UInt8*
    fun limit = sqlite3_limit(database : Database, kind : Int32, value : Int32) : Int32
    fun get_autocommit = sqlite3_get_autocommit(database : Database) : Int32
  end

  OPEN_READWRITE_CREATE_MEMORY = 0x02 | 0x04 | 0x80
  LIMIT_LENGTH                 =  0
  TOO_BIG                      = 18

  # An open in-memory C database that holds one schema.
  class Reference
    @database : LibFlags::Database

    def initialize(list_of_statements : Array(String))
      status = LibFlags.open_v2(":memory:", out database, OPEN_READWRITE_CREATE_MEMORY, nil)
      raise "sqlite3_open_v2 failed: #{status}" unless status == 0
      @database = database
      list_of_statements.each { |statement| run(statement) }
    end

    # Whether C gives *statement*, which computes `TOO_LONG`, a statement
    # journal. A value past the limit undoes the statement when it has one,
    # and otherwise ends the open transaction (sqlite3VdbeHalt).
    def journal?(statement : String) : Bool
      run("BEGIN")
      before = LibFlags.limit(@database, LIMIT_LENGTH, LENGTH_LIMIT)
      status = LibFlags.exec(@database, statement, nil, nil, nil)
      raise "#{statement} ended with #{status}, #{String.new(LibFlags.errmsg(@database))}" unless status == TOO_BIG
      is_open = LibFlags.get_autocommit(@database) == 0
      LibFlags.limit(@database, LIMIT_LENGTH, before)
      run("ROLLBACK") if is_open
      is_open
    end

    def close : Nil
      LibFlags.close_v2(@database)
    end

    private def run(statement : String) : Nil
      status = LibFlags.exec(@database, statement, nil, nil, nil)
      raise "#{statement}: #{String.new(LibFlags.errmsg(@database))}" unless status == 0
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

    # Whether Grant gives *statement* a statement journal.
    def journal?(statement : String) : Bool
      coding = Query::JournalCoding.new(@session)
      case write = SQL::Parser.parse(statement)
      when SQL::Insert
        table = table(write.table)
        coding.insert(table, write, policy(write), Query::StatementJournal.source_positions(table, write),
          Query::StatementJournal.several_rows?(write))
      when SQL::Update
        table = table(write.table)
        list_of_positions = write.assignments.flat_map(&.columns).map do |name|
          table.table_info.column_index(name.value) || table.rowid_alias || -1
        end
        coding.update(table, write, Query::ConflictAction.from(write.conflict), list_of_positions)
      when SQL::Delete
        coding.delete(table(write.table), write)
      else
        raise "expected a write: #{statement}"
      end
      coding.journal?
    end

    def close : Nil
      @session.database.close
    end

    private def policy(write : SQL::Insert) : Query::ConflictAction
      write.verb.replace? ? Query::ConflictAction::Replace : Query::ConflictAction.from(write.conflict)
    end

    private def table(reference : SQL::QualifiedTable) : Query::WriteTable
      @session.write_table(reference.name.value) || raise "no table #{reference.name.value}"
    end
  end
end
