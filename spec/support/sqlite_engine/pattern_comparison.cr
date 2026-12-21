require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "./reference_library"

# Keeps step order and storage class visible. Each engine owns its database.
module PatternComparison
  alias Engine = Grant::SQLite3::Engine

  def self.connect(engine : Engine, path : String, & : Engine::Database -> Array(String)) : Array(String)
    code, database = engine.open(path)
    code.should eq(Engine::OK_CODE)
    begin
      yield database
    ensure
      database.close
    end
  end

  def self.read(database : Engine::Database, statement : Engine::PreparedStatement) : String
    list_of_rows = [] of String
    loop do
      code = statement.step
      unless code == Engine::ROW_CODE
        return "#{code} #{code == Engine::DONE_CODE ? "" : database.error_message} #{list_of_rows}"
      end
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
    end
  end

  def self.query(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message} []" unless code == Engine::OK_CODE
    begin
      read(database, statement)
    ensure
      statement.finalize_statement
    end
  end

  def self.run(engine : Engine, setup : String, statements : Array(String)) : Array(String)
    connect(engine, ":memory:") do |database|
      database.exec(setup).should eq(Engine::OK_CODE)
      statements.map { |sql| "#{sql} => #{query(database, sql)}" }
    end
  end

  def self.compare(setup : String, statements : Array(String)) : Array(String)
    expected = run(Engine::LibSQLite3Engine.new, setup, statements)
    actual = run(Engine::GrantEngine.new, setup, statements)
    actual.should eq(expected)
    actual
  end
end
