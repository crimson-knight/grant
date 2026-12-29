require "./reference_library"

# An in-memory database of the linked C library, reached through the driver's
# own binding, so that the library has one link owner.
class SQLiteEngineReferenceConnection
  alias Engine = Grant::SQLite3::Engine

  @database : Engine::Database

  def initialize
    code, @database = Engine::LibSQLite3Engine.new.open(":memory:")
    raise "SQLite reference open failed (#{code})" unless code == Engine::OK_CODE
  end

  def close : Nil
    raise "SQLite reference close failed" unless @database.close == Engine::OK_CODE
  end

  # The rows of *sql*, or nil when C refuses it.
  def rows(sql : String) : Array(Array(String?))?
    code, statement = @database.prepare(sql)
    return unless code == Engine::OK_CODE
    begin
      rows = [] of Array(String?)
      while (step = statement.step) == Engine::ROW_CODE
        rows << Array(String?).new(statement.column_count) do |position|
          statement.column_text(position) unless statement.column_type(position) == Grant::SQLite3::Type::NULL
        end
      end
      rows if step == Engine::DONE_CODE
    ensure
      statement.finalize_statement
    end
  end
end
