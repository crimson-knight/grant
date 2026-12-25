require "spec"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

# The end of every spec in which two connections or two programs use one
# database file: C SQLite reads the whole file and every row the spec saved.
# A row can be gone from a file that passes integrity_check, and a file can be
# damaged while the rows a spec looks at are there, so it asks for both.
# `sqlite_file_check_rule_spec.cr` fails when such a spec file leaves it out.
module SQLiteFileCheck
  alias Engine = Grant::SQLite3::Engine

  # Expects the database at *path* to pass integrity_check, and the *column*
  # of *table* to hold *saved* (in any order, as text), read from the table
  # and read from an index that starts with *column*. Call it when every
  # connection of the spec is closed: closing this one drops the locks this
  # process holds on the file. It looks twice, because closing copies a log
  # that was left behind into the file.
  def self.expect_sound(path : String, saved : Enumerable, table : String = "t", column : String = "a") : Nil
    expected = saved.map(&.to_s).to_a.sort!
    2.times do
      code, database = Engine::LibSQLite3Engine.new.open(path)
      code.should eq(Engine::OK_CODE)
      begin
        first_column(database, "PRAGMA integrity_check").should eq(["ok"])
        first_column(database, "SELECT #{column} FROM #{table} NOT INDEXED").sort!.should eq(expected)
        index = first_column(database, "SELECT l.name FROM pragma_index_list('#{table}') l JOIN pragma_index_info(l.name) i WHERE i.seqno = 0 AND i.name = '#{column}'").first?
        raise "#{table} needs an index on #{column}: damage often shows between a table and its index" unless index
        first_column(database, "SELECT #{column} FROM #{table} INDEXED BY #{index} ORDER BY #{column}").sort!.should eq(expected)
      ensure
        database.close
      end
    end
  end

  private def self.first_column(database : Engine::Database, sql : String) : Array(String)
    code, statement = database.prepare(sql)
    raise "#{sql}: #{database.error_message}" unless code == Engine::OK_CODE
    list_of_values = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      list_of_values << statement.column_text(0)
    end
    message = database.error_message
    statement.finalize_statement
    raise "#{sql}: #{message}" unless code == Engine::DONE_CODE
    list_of_values
  end
end
