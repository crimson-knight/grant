require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

# "database or disk is full" in a statement whose EXISTS holds an expression
# that C does not compute (#696). Such a statement has no statement journal,
# so C rolls the whole transaction back. Each script runs on Grant's engine
# and on C SQLite 3.51.0, each on a new file, and every code, message and row
# is compared, the rows after COMMIT among them.
private module FullExistsDifferential
  alias Engine = Grant::SQLite3::Engine

  SETUP = [
    "CREATE TABLE kept (a)", "CREATE TABLE t (id INTEGER PRIMARY KEY, a, v)", "CREATE TABLE s (a, g AS (abs(a)))",
    "INSERT INTO s (a) VALUES (1), (2), (3)", "PRAGMA max_page_count = 1",
  ]
  LONG_VALUE = "'#{"x" * 5000}'"

  # The two transactions of the issue around a statement that fails.
  TRANSACTIONS = {
    "BEGIN"                    => {["BEGIN"], ["COMMIT"]},
    "SAVEPOINT"                => {["SAVEPOINT one"], ["RELEASE one"]},
    "a SAVEPOINT inside BEGIN" => {["BEGIN", "SAVEPOINT one"], ["ROLLBACK TO one", "RELEASE one", "COMMIT"]},
  }

  def self.script(expression : String, transaction : {Array(String), Array(String)}) : Array(String)
    opening, closing = transaction
    SETUP + opening + ["INSERT INTO kept VALUES (1)", "INSERT INTO t (a, v) SELECT #{expression}, #{LONG_VALUE} FROM s", "INSERT INTO kept VALUES (2)"] +
      closing + ["SELECT a FROM kept", "SELECT id, a, length(v) FROM t"]
  end

  def self.outcomes(engine : Engine, script : Array(String)) : Array(String)
    directory = File.tempname("full-exists")
    Dir.mkdir_p(directory)
    code, database = engine.open(File.join(directory, "main.db"))
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    begin
      script.map { |sql| "#{sql.sub(LONG_VALUE, "'xxxx'")} => #{outcome(database, sql)}" }
    ensure
      database.close
    end
  ensure
    FileUtils.rm_rf(directory) if directory
  end

  private def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_rows = [] of String
    step = statement.step
    while step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
      step = statement.step
    end
    message = step == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "#{step} #{message} #{list_of_rows}"
  end

  # Registers one example that runs *expression* on both engines. *kept* is
  # what `kept` holds at the end, after BEGIN. *answer* ends the answer to
  # the statement itself.
  def self.check(description : String, expression : String, transaction : {Array(String), Array(String)}, kept : String,
                 answer : String = "database or disk is full []") : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      script = script(expression, transaction)
      expected = outcomes(Engine::LibSQLite3Engine.new, script)
      expected.find!(&.includes?(expression)).should end_with(answer)
      expected[-2].should end_with(kept)
      outcomes(Engine::GrantEngine.new, script).should eq(expected)
    end
  end
end

describe "database or disk is full beside an EXISTS, next to C" do
  FullExistsDifferential::TRANSACTIONS.each do |name, transaction|
    {
      "EXISTS (SELECT abs(a) FROM s)"               => "a function in its result columns",
      "EXISTS (SELECT a FROM s ORDER BY abs(a))"    => "a function in its ORDER BY",
      "EXISTS (SELECT g FROM s)"                    => "a virtual column that calls a function",
      "EXISTS (SELECT 1 UNION ALL SELECT abs(1))"   => "a function in an arm of a UNION ALL",
      "EXISTS (SELECT abs(-9223372036854775807-1))" => "a function that would fail",
    }.each do |expression, what|
      FullExistsDifferential.check("ends the transaction after #{name} with #{what}", expression, transaction, %( ["2"]))
    end
    both = name.includes?("inside") ? %( []) : %( ["1", "2"])
    {
      "EXISTS (SELECT a FROM s WHERE abs(a))"               => "a function in its WHERE",
      "EXISTS (SELECT abs(a) AS x FROM s WHERE x)"          => "a result column its WHERE reads",
      "EXISTS (SELECT sum(abs(a)) FROM s)"                  => "a function inside an aggregate",
      "EXISTS (SELECT g FROM s GROUP BY a)"                 => "a virtual column of groups",
      "EXISTS (SELECT s.g FROM s AS x JOIN s ON s.a = x.a)" => "a virtual column in an index made for a join",
      "EXISTS (SELECT abs(a) FROM s UNION SELECT 1)"        => "a function in an arm of a UNION",
      "(SELECT abs(a) FROM s)"                              => "a function in a value",
    }.each do |expression, what|
      FullExistsDifferential.check("undoes the statement alone after #{name} with #{what}", expression, transaction, both)
    end
  end

  {
    "EXISTS (SELECT a FROM s GROUP BY 0)" => {"a GROUP BY 0", "1 1st GROUP BY term out of range - should be between 1 and 1"},
    "EXISTS (SELECT a FROM s GROUP BY 2)" => {"a GROUP BY past the last result column", "1 1st GROUP BY term out of range - should be between 1 and 1"},
    "EXISTS (VALUES)"                     => {"a VALUES without a row", "1 near \")\": syntax error"},
  }.each do |expression, (what, answer)|
    FullExistsDifferential.check("refuses #{what}", expression, FullExistsDifferential::TRANSACTIONS["BEGIN"], %( ["1", "2"]), answer)
  end
end
