require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "./reference_library"

# One connection per sequence. Keep preparation errors distinct from step
# errors because the same message at the wrong time breaks prepared queries.
module PragmaComparison
  alias Engine = Grant::SQLite3::Engine

  def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "prepare #{code} #{database.error_message}" unless code == Engine::OK_CODE
    begin
      list_of_rows = [] of String
      step = statement.step
      while step == Engine::ROW_CODE
        row = (0...statement.column_count).map do |column|
          statement.column_type(column) == Grant::SQLite3::Type::NULL ? "NULL" : statement.column_text(column)
        end
        list_of_rows << row.join('|')
        step = statement.step
      end
      step == Engine::DONE_CODE ? list_of_rows.join("\n") : "step #{step} #{database.error_message}"
    ensure
      statement.finalize_statement
    end
  end

  def self.with_database(engine : Engine, path : String, & : Engine::Database ->) : Nil
    code, database = engine.open(path)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    begin
      yield database
    ensure
      database.close.should eq(Engine::OK_CODE)
    end
  end

  # Check every transition against the stated answers even on systems
  # whose libsqlite3 differs from the pinned build.
  def self.differences(list_of_cases : Array(Tuple(String, String))) : Array(String)
    list_of_differences = [] of String
    list_of_engines = [Engine::GrantEngine.new] of Engine
    list_of_engines << Engine::LibSQLite3Engine.new if SQLiteEngineReferenceLibrary.linked?
    list_of_engines.each do |engine|
      with_database(engine, ":memory:") do |database|
        list_of_cases.each do |sql, expected|
          actual = outcome(database, sql)
          list_of_differences << "#{engine.class} #{sql} expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
        end
      end
    end
    list_of_differences
  end
end
