require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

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

  SETUP = ["CREATE TABLE t (a INTEGER)", "INSERT INTO t VALUES (1)", "CREATE TABLE gone (b)", "CREATE INDEX t_idx ON t (a)",
           "CREATE VIEW sv AS SELECT 1", "CREATE TRIGGER st AFTER INSERT ON t BEGIN SELECT 1; END"]

  # Schema statements that change nothing: C codes no write for them.
  NO_OPS = ["CREATE TABLE IF NOT EXISTS t (a)", "CREATE INDEX IF NOT EXISTS t_idx ON t (a)",
            "CREATE VIEW IF NOT EXISTS sv AS SELECT 2", "CREATE TRIGGER IF NOT EXISTS st AFTER INSERT ON t BEGIN SELECT 2; END",
            "DROP TABLE IF EXISTS missing", "DROP INDEX IF EXISTS missing", "DROP VIEW IF EXISTS missing", "DROP TRIGGER IF EXISTS missing",
            "DROP TABLE IF EXISTS main.missing"]

  # Spellings of the PRAGMA's value that C's sqlite3GetBoolean reads
  # otherwise than a plain integer parse would.
  SPELLINGS = ["'0x10'", "1.5", "'1abc'", "'full'", "-1", "'  1'", "4294967296", "256"]
  READONLY  = "8 attempt to write a readonly database"
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_transaction" do
    it "refuses each kind of write while query_only is on, as C does, and changes nothing" do
      list = QueryOnlyDifferential::SETUP + [
        "PRAGMA query_only = 1", "PRAGMA query_only", "SELECT a FROM t",
        "INSERT INTO t VALUES (2)", "UPDATE t SET a = 3", "DELETE FROM t", "REPLACE INTO t VALUES (4)",
        "CREATE TABLE u (b)", "DROP TABLE gone", "CREATE INDEX t_a ON t (a)", "CREATE VIEW v AS SELECT 1",
        "ALTER TABLE t ADD COLUMN c", "PRAGMA user_version = 5", "PRAGMA user_version",
        "CREATE TEMP TABLE scratch (x)", "REINDEX", "REINDEX t", "REINDEX t_idx", "PRAGMA incremental_vacuum",
        "PRAGMA schema_version = 99", "PRAGMA schema_version", "VACUUM", "VACUUM main", "VACUUM INTO ''", "VACUUM INTO ':memory:'", "VACUUM INTO 'DIR/copy.db'", "ANALYZE",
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

    it "reads each spelling of the value as C's sqlite3GetBoolean does" do
      list = QueryOnlyDifferential::SETUP + QueryOnlyDifferential::SPELLINGS.flat_map do |spelling|
        ["PRAGMA query_only = #{spelling}", "PRAGMA query_only", "INSERT INTO t VALUES (9)", "PRAGMA query_only = 0"]
      end
      grant, c = QueryOnlyDifferential.both(list)
      grant.should eq(c)
      grant.should contain("PRAGMA query_only = '0x10' => 101  []")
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
      it "is refused when prepared, as C refuses it" do
        # Apple's June 2025 snapshot runs it; 3.51.0 refuses it when prepared.
        pending!(SQLiteEngineReferenceLibrary.pending_reason("VACUUM of an unknown schema")) unless SQLiteEngineReferenceLibrary.linked?
        grant, c = QueryOnlyDifferential.last_both(["VACUUM nowhere"])
        grant.should eq(c)
        grant.should_not end_with("101  []")
        grant.should eq("VACUUM nowhere => 1 unknown database nowhere")
        QueryOnlyDifferential.last_both(["BEGIN", "VACUUM nowhere"]).tap { |inside, in_c| inside.should eq(in_c) }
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
      it "is refused as an unknown database, as C refuses it" do
        # Apple's June 2025 snapshot runs it; 3.51.0 refuses it when prepared.
        pending!(SQLiteEngineReferenceLibrary.pending_reason("VACUUM of an unknown schema")) unless SQLiteEngineReferenceLibrary.linked?
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "VACUUM nowhere"])
        grant.should eq(c)
        grant.should_not end_with("101  []")
        grant.should end_with("1 unknown database nowhere")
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

describe Grant::SQLiteEngine::Query::SchemaPlan do
  describe "#run" do
    it "runs CREATE ... IF NOT EXISTS and DROP ... IF EXISTS that change nothing under query_only, as C does" do
      list = QueryOnlyDifferential::SETUP + ["PRAGMA query_only = 1"] + QueryOnlyDifferential::NO_OPS + ["SELECT name FROM sqlite_schema ORDER BY name"]
      grant, c = QueryOnlyDifferential.both(list)
      grant.should eq(c)
      QueryOnlyDifferential::NO_OPS.each { |sql| grant.should contain("#{sql} => 101  []") }
    end

    context "at the boundary: IF NOT EXISTS naming an object that is missing" do
      it "is refused as a write, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "CREATE TABLE IF NOT EXISTS fresh (a)"])
        grant.should eq(c)
        grant.should end_with(QueryOnlyDifferential::READONLY + " []")
      end
    end

    context "just past the boundary: IF EXISTS naming an object that exists" do
      it "is refused as a write, as C refuses it" do
        {"DROP TABLE IF EXISTS gone", "DROP INDEX IF EXISTS t_idx", "DROP VIEW IF EXISTS sv", "DROP TRIGGER IF EXISTS st"}.each do |sql|
          grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", sql])
          grant.should eq(c)
          grant.should_not end_with("101  []")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ReindexPlan do
  describe "#run" do
    it "succeeds while query_only is off, as C does" do
      grant, c = QueryOnlyDifferential.last_both(["REINDEX t"])
      grant.should eq(c)
      grant.should eq("REINDEX t => 101  []")
    end

    context "at the boundary: query_only on, REINDEX of every index" do
      it "is refused as a write, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "REINDEX"])
        grant.should eq(c)
        grant.should end_with(QueryOnlyDifferential::READONLY + " []")
      end
    end

    context "just past the boundary: query_only turned off again" do
      it "runs, as C does" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "PRAGMA query_only = 0", "REINDEX t_idx"])
        grant.should eq(c)
        grant.should_not end_with(QueryOnlyDifferential::READONLY + " []")
      end
    end
  end
end
