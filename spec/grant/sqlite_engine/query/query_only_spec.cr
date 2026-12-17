require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"

# PRAGMA query_only (#242): while it is on, C SQLite refuses every
# statement that would start a write (OP_Transaction with a write flag)
# with SQLITE_READONLY, "attempt to write a readonly database", and
# changes nothing; reads still work. Each list runs on Grant's engine and
# on libsqlite3, each in a connection of its own on a new file, and every
# statement's code, message and rows are compared.
private module QueryOnlyDifferential
  alias Engine = Grant::SQLite3::Engine

  def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_rows = [] of String
    step = Engine::ROW_CODE
    loop do
      step = statement.step
      break unless step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
    end
    message = step == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "#{step} #{message} #{list_of_rows}"
  end

  def self.outcomes(engine : Engine, path : String, list_of_statements : Array(String)) : Array(String)
    code, database = engine.open(path)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    begin
      list_of_statements.map { |sql| "#{sql} => #{outcome(database, sql)}" }
    ensure
      database.close
    end
  end

  # Grant's outcomes and C's, statement by statement, each in a directory
  # of its own that DIR in a statement names; the last line lists the
  # files each directory holds after the connection closed.
  def self.both(list_of_statements : Array(String)) : {Array(String), Array(String)}
    {run(Engine::GrantEngine.new, list_of_statements), run(Engine::LibSQLite3Engine.new, list_of_statements)}
  end

  def self.run(engine : Engine, list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("query-only")
    Dir.mkdir_p(directory)
    begin
      list = outcomes(engine, File.join(directory, "main.db"), list_of_statements.map(&.gsub("DIR", directory)))
      list.map(&.gsub(directory, "DIR")) << Dir.children(directory).sort!.map { |name| "#{name}:#{File.size(File.join(directory, name))}" }.join(" ")
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # A session of Grant's engine on a new file in *directory*.
  def self.session(directory : String) : Grant::SQLiteEngine::Query::Session
    Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(File.join(directory, "session.db"), read_write: true))
  end

  def self.run_in(session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # Grant's outcome and C's of the last statement of *list_of_statements*,
  # run after the setup.
  def self.last_both(list_of_statements : Array(String)) : {String, String}
    grant, c = both(SETUP + list_of_statements)
    {grant[-2], c[-2]}
  end

  SETUP    = ["CREATE TABLE t (a INTEGER)", "INSERT INTO t VALUES (1)", "CREATE TABLE gone (b)"]
  READONLY = "8 attempt to write a readonly database"
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_transaction" do
    it "refuses each kind of write while query_only is on, as C does, and changes nothing" do
      list = QueryOnlyDifferential::SETUP + [
        "PRAGMA query_only = 1", "PRAGMA query_only", "SELECT a FROM t",
        "INSERT INTO t VALUES (2)", "UPDATE t SET a = 3", "DELETE FROM t", "REPLACE INTO t VALUES (4)",
        "CREATE TABLE u (b)", "DROP TABLE gone", "CREATE INDEX t_a ON t (a)", "CREATE VIEW v AS SELECT 1",
        "ALTER TABLE t ADD COLUMN c", "PRAGMA user_version = 5", "PRAGMA user_version",
        "CREATE TEMP TABLE scratch (x)", "VACUUM", "VACUUM main", "VACUUM INTO ''", "VACUUM INTO ':memory:'", "VACUUM INTO 'DIR/copy.db'", "ANALYZE",
        "BEGIN", "SELECT count(*) FROM t", "COMMIT", "BEGIN IMMEDIATE", "ROLLBACK",
        "SELECT a FROM t", "SELECT name FROM sqlite_schema ORDER BY name",
      ]
      grant, c = QueryOnlyDifferential.both(list)
      grant.should eq(c)
      grant.should contain("INSERT INTO t VALUES (2) => #{QueryOnlyDifferential::READONLY} []")
    end

    context "at the boundary: query_only turned off again" do
      it "lets writes through, as C does" do
        list = QueryOnlyDifferential::SETUP + [
          "PRAGMA query_only = on", "INSERT INTO t VALUES (2)", "PRAGMA query_only = off", "PRAGMA query_only",
          "INSERT INTO t VALUES (3)", "SELECT a FROM t ORDER BY a",
        ]
        grant, c = QueryOnlyDifferential.both(list)
        grant.should eq(c)
        grant[-2].should eq(%(SELECT a FROM t ORDER BY a => 101  ["1", "3"]))
      end
    end

    context "just past the boundary: query_only turned on inside a write transaction" do
      it "refuses the next write, and COMMIT keeps only what came before, as C does" do
        list = QueryOnlyDifferential::SETUP + [
          "BEGIN", "INSERT INTO t VALUES (5)", "PRAGMA query_only = 5", "PRAGMA query_only",
          "INSERT INTO t VALUES (6)", "COMMIT", "PRAGMA query_only = 0", "SELECT a FROM t ORDER BY a",
        ]
        grant, c = QueryOnlyDifferential.both(list)
        grant.should eq(c)
        grant.should contain("INSERT INTO t VALUES (6) => #{QueryOnlyDifferential::READONLY} []")
        grant[-2].should_not contain(%("6"))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#query_only?" do
    it "is off on a new session" do
      directory = File.tempname("query-only-session")
      Dir.mkdir_p(directory)
      session = QueryOnlyDifferential.session(directory)
      session.query_only?.should be_false
    ensure
      FileUtils.rm_rf(directory) if directory
    end

    context "at the boundary: PRAGMA query_only = 1" do
      it "is on" do
        directory = File.tempname("query-only-session")
        Dir.mkdir_p(directory)
        session = QueryOnlyDifferential.session(directory)
        QueryOnlyDifferential.run_in(session, "PRAGMA query_only = 1")
        session.query_only?.should be_true
      ensure
        FileUtils.rm_rf(directory) if directory
      end
    end

    context "just past the boundary: PRAGMA query_only = 0 after 1" do
      it "is off again" do
        directory = File.tempname("query-only-session")
        Dir.mkdir_p(directory)
        session = QueryOnlyDifferential.session(directory)
        QueryOnlyDifferential.run_in(session, "PRAGMA query_only = 1")
        QueryOnlyDifferential.run_in(session, "PRAGMA query_only = 0")
        session.query_only?.should be_false
      ensure
        FileUtils.rm_rf(directory) if directory
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe "#run" do
    it "reads query_only = 5 back as 1, a flag, as C does" do
      grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 5", "PRAGMA query_only"])
      grant.should eq(c)
      grant.should eq(%(PRAGMA query_only => 101  ["1"]))
    end

    context "at the boundary: query_only = on" do
      it "reads back 1, as C does" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = on", "PRAGMA query_only"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: query_only = 0" do
      it "reads back 0, as C does" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 7", "PRAGMA query_only = 0", "PRAGMA query_only"])
        grant.should eq(c)
        grant.should_not contain(%("7"))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementCompiler do
  describe ".compile" do
    it "compiles VACUUM, which C runs" do
      grant, c = QueryOnlyDifferential.last_both(["VACUUM"])
      grant.should eq(c)
    end

    context "at the boundary: VACUUM of a named schema" do
      it "compiles, as C does" do
        grant, c = QueryOnlyDifferential.last_both(["VACUUM main"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: VACUUM of an unknown schema" do
      it "is refused inside a transaction, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["BEGIN", "VACUUM nowhere"])
        grant.should eq(c)
        grant.should_not end_with("101  []")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::VacuumIntoPlan do
  describe "#run" do
    it "copies the database while query_only is off, as C does" do
      grant, c = QueryOnlyDifferential.both(QueryOnlyDifferential::SETUP + ["VACUUM INTO 'DIR/copy.db'"])
      grant.should eq(c)
    end

    context "at the boundary: query_only on, into ':memory:'" do
      it "is refused as a write, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "VACUUM INTO ':memory:'"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: query_only on, into a file" do
      it "is refused as a write after the file is made, as C does" do
        grant, c = QueryOnlyDifferential.both(QueryOnlyDifferential::SETUP + ["PRAGMA query_only = 1", "VACUUM INTO 'DIR/copy.db'"])
        grant.should eq(c)
        grant[-2].should end_with(QueryOnlyDifferential::READONLY + " []")
        grant[-2].should_not end_with("101  []")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::VacuumPlan do
  describe ".new" do
    it "prepares VACUUM main, as C does" do
      grant, c = QueryOnlyDifferential.last_both(["VACUUM main"])
      grant.should eq(c)
    end

    context "at the boundary: VACUUM temp" do
      it "prepares, as C does" do
        grant, c = QueryOnlyDifferential.last_both(["VACUUM temp", "VACUUM temp"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: VACUUM of an unknown schema under query_only" do
      it "is refused as a write, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "VACUUM nowhere"])
        grant.should eq(c)
        grant.should_not end_with("101  []")
      end
    end
  end

  describe "#run" do
    it "succeeds outside a transaction, as C does" do
      grant, c = QueryOnlyDifferential.last_both(["VACUUM"])
      grant.should eq(c)
      grant.should eq("VACUUM => 101  []")
    end

    context "at the boundary: with query_only on" do
      it "is refused as a write, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "VACUUM"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: inside a transaction" do
      it "is refused, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["BEGIN", "VACUUM"])
        grant.should eq(c)
        grant.should_not eq("VACUUM => 101  []")
      end
    end
  end
end
