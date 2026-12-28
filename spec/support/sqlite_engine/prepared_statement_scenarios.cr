require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "./reference_library"

# Lines that one connection with a main and an attached file runs, among them
# statements it prepared earlier, on C SQLite and on Grant's engine, each engine
# on files of its own.
module PreparedStatementScenarios
  alias Engine = Grant::SQLite3::Engine

  CONSTRAINT_CODE = 19

  # A connection and the statements it keeps, by name.
  class Connection
    @database : Engine::Database
    @kept = {} of String => Engine::PreparedStatement
    # The texts bound so far: a statement reads them where they are.
    @list_of_bound_texts = [] of String

    def initialize(engine : Engine, main_path : String, aux_path : String)
      code, @database = engine.open(main_path)
      code.should eq(Engine::OK_CODE)
      answer("ATTACH '#{aux_path}' AS aux").should eq("101 [] []")
    end

    # Only scenarios that ask for application functions replace trim.
    private def register_text_functions : String
      # `same_text(X)` is a function the application adds, and `trim(X)` one it
      # replaces: both return X.
      same_text = Engine::UserFunction.new { |list_of_arguments| list_of_arguments[0] }
      {"same_text", "trim"}.each { |name| @database.create_function(name, 1, &same_text).should eq(Engine::OK_CODE) }
      "registered"
    end

    # A line is SQL, or a verb for the statement called NAME:
    # `keep NAME: SQL` prepares it, `bind NAME: N` binds N to its first
    # parameter, `text NAME: WORDS` binds WORDS there, `run NAME` reads all
    # of its rows and resets it, `step NAME` reads one row, and `reset NAME`
    # ends it. `code: SQL` runs SQL and answers its result code alone.
    def answer(line : String) : String
      command, _, rest = line.partition(": ")
      verb, _, name = command.partition(' ')
      case verb
      when "register-text-functions" then register_text_functions
      when "keep"                    then keep(name, rest)
      when "bind"                    then with_kept(name, &.bind_int64(1, rest.to_i64).to_s)
      when "text"                    then with_kept(name, &.bind_text(1, keep_text(rest)).to_s)
      when "run"                     then with_kept(name) { |statement| read_all(statement) }
      when "step"                    then with_kept(name) { |statement| read_one(statement) }
      when "reset"                   then with_kept(name) { |statement| "#{statement.reset} #{@database.error_message}" }
      when "code"                    then run(rest).partition(' ').first
      else                                run(line)
      end
    end

    # The names of the columns, too, as they are before the first step.
    private def keep(name : String, sql : String) : String
      code, statement = @database.prepare(sql)
      return failure(code) unless code == Engine::OK_CODE
      @kept[name] = statement
      column_names(statement)
    end

    private def keep_text(text : String) : String
      @list_of_bound_texts << text
      text
    end

    private def with_kept(name : String, & : Engine::PreparedStatement -> String) : String
      statement = @kept[name]?
      statement ? yield(statement) : "not prepared"
    end

    # An error at prepare reads like one at the first step: when each engine
    # finds a missing table of a DROP or ALTER is #271.
    private def run(sql : String) : String
      code, statement = @database.prepare(sql)
      return "#{failure(code)} [] []" unless code == Engine::OK_CODE
      answer = read_all(statement)
      statement.finalize_statement
      answer
    end

    # The result code, an error's message, the column names and the rows.
    private def read_all(statement : Engine::PreparedStatement) : String
      list_of_rows = [] of String
      while (code = statement.step) == Engine::ROW_CODE
        list_of_rows << row(statement)
      end
      result = code == Engine::DONE_CODE ? code.to_s : failure(code)
      names = column_names(statement)
      statement.reset
      "#{result} #{names} #{list_of_rows}"
    end

    private def read_one(statement : Engine::PreparedStatement) : String
      case code = statement.step
      when Engine::ROW_CODE  then "#{column_names(statement)} #{row(statement)}"
      when Engine::DONE_CODE then code.to_s
      else                        failure(code)
      end
    end

    # The extended code as well, but for a constraint: C tells which kind of
    # constraint it was (2067 for UNIQUE), and Grant's engine answers 19.
    private def failure(code : Int32) : String
      extended_code = @database.extended_error_code
      extended_code = code if code == CONSTRAINT_CODE
      "#{code}/#{extended_code} #{@database.error_message}"
    end

    private def column_names(statement : Engine::PreparedStatement) : String
      "[#{(0...statement.column_count).join('|') { |column| statement.column_name(column) }}]"
    end

    private def row(statement : Engine::PreparedStatement) : String
      (0...statement.column_count).join('|') do |column|
        type = statement.column_type(column)
        type.null? ? "NULL" : "#{type.to_s[0]}:#{statement.column_text(column)}"
      end
    end

    def close : Nil
      @kept.each_value(&.finalize_statement)
      @database.close.should eq(Engine::OK_CODE)
    end
  end

  # What C reads from the file at *path*: its check, its schema and its rows.
  def self.stored(path : String) : Array(String)
    code, database = Engine::LibSQLite3Engine.new.open(path)
    code.should eq(Engine::OK_CODE)
    begin
      first_column(database, "PRAGMA integrity_check").should eq(["ok"])
      schema = first_column(database, "SELECT type || ' ' || name || ' ' || ifnull(sql, '') FROM sqlite_schema ORDER BY 1")
      rows = first_column(database, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY 1").flat_map do |table|
        first_column(database, "SELECT '#{table} ' || count(*) FROM \"#{table}\"")
      end
      schema + rows
    ensure
      database.close
    end
  end

  private def self.first_column(database : Engine::Database, sql : String) : Array(String)
    code, statement = database.prepare(sql)
    code.should eq(Engine::OK_CODE)
    list_of_values = [] of String
    while statement.step == Engine::ROW_CODE
      list_of_values << statement.column_text(0)
    end
    statement.finalize_statement
    list_of_values
  end

  # The answers of *engine* to *list_of_lines*, then what its files hold once
  # they are closed.
  def self.answers(engine : Engine, list_of_lines : Array(String), journal_mode : String) : Array(String)
    folder = File.tempname("grant_prepared")
    Dir.mkdir_p(folder)
    begin
      list_of_paths = {File.join(folder, "main.db"), File.join(folder, "aux.db")}
      list_of_paths.each do |path|
        code, database = engine.open(path)
        code.should eq(Engine::OK_CODE)
        database.exec("PRAGMA journal_mode = #{journal_mode}; CREATE TABLE first(a)").should eq(Engine::OK_CODE)
        database.close
      end
      connection = Connection.new(engine, *list_of_paths)
      list_of_answers = begin
        list_of_lines.map { |line| "#{line} -> #{connection.answer(line)}" }
      ensure
        connection.close
      end
      list_of_answers + list_of_paths.flat_map { |path| stored(path) }
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  # An example: both engines answer *list_of_lines* alike and store the same.
  def self.matches_c(description : String, list_of_lines : Array(String), journal_mode : String = "DELETE") : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      list_of_c_answers = answers(Engine::LibSQLite3Engine.new, list_of_lines, journal_mode)
      list_of_answers = answers(Engine::GrantEngine.new, list_of_lines, journal_mode)
      # The lines answered differently, first C's answer, then Grant's.
      list_of_c_answers.zip?(list_of_answers).reject { |c_answer, answer| c_answer == answer }.should be_empty
      list_of_answers.should eq(list_of_c_answers)
    end
  end
end
