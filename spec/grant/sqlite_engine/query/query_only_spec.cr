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

  # The scenarios of the round-2 review (probe_query_only_spec.cr), each
  # run after SETUP. Statements where the engine reports at step time an
  # error C reports when preparing, and the other differences main has
  # too, are left out (#271).
  SCENARIOS = {
    "attached" => ["ATTACH 'DIR/aux.db' AS aux", "CREATE TABLE aux.a (x)", "INSERT INTO aux.a VALUES (1)", "CREATE INDEX aux.a_i ON a (x)",
                   "PRAGMA query_only = 1",
                   "INSERT INTO aux.a VALUES (2)", "UPDATE aux.a SET x = 5", "CREATE TABLE IF NOT EXISTS aux.a (x)", "DROP TABLE IF EXISTS aux.missing",
                   "CREATE TABLE IF NOT EXISTS aux.t (x)", "DROP TABLE IF EXISTS aux.t", "DROP INDEX IF EXISTS aux.t_idx", "CREATE INDEX IF NOT EXISTS aux.a_i ON a (x)",
                   "CREATE INDEX IF NOT EXISTS aux.t_idx ON a (x)", "DROP TABLE IF EXISTS a", "VACUUM aux", "VACUUM aux INTO 'DIR/c2.db'", "REINDEX aux.a",
                   "SELECT x FROM aux.a", "DETACH aux", "ATTACH 'DIR/aux.db' AS aux2", "SELECT x FROM aux2.a", "PRAGMA aux2.user_version = 3",
                   "PRAGMA aux2.schema_version = 9"],
    "temp" => ["CREATE TEMP TABLE tt (x)", "PRAGMA query_only = 1", "INSERT INTO tt VALUES (1)", "CREATE TEMP TABLE IF NOT EXISTS tt (x)",
               "CREATE TABLE IF NOT EXISTS temp.tt (x)", "CREATE TABLE IF NOT EXISTS tt (x)", "DROP TABLE IF EXISTS temp.missing",
               "DROP TABLE IF EXISTS tt", "VACUUM temp", "CREATE TEMP TABLE IF NOT EXISTS t (a)",
               "CREATE TEMP TRIGGER IF NOT EXISTS st AFTER INSERT ON t BEGIN SELECT 1; END",
               "DROP TRIGGER IF EXISTS temp.st", "SELECT count(*) FROM tt"],
    "temp never made" => ["PRAGMA query_only = 1", "CREATE TEMP TABLE IF NOT EXISTS t (a)", "DROP TABLE IF EXISTS temp.x",
                          "CREATE TABLE IF NOT EXISTS temp.t (a)", "CREATE TEMP TRIGGER IF NOT EXISTS st AFTER INSERT ON t BEGIN SELECT 1; END",
                          "VACUUM temp", "VACUUM temp INTO ':memory:'"],
    "cross kind" => ["PRAGMA query_only = 1", "CREATE TABLE IF NOT EXISTS sv (a)", "CREATE VIEW IF NOT EXISTS t AS SELECT 1",
                     "DROP INDEX IF EXISTS t", "DROP TRIGGER IF EXISTS t",
                     "DROP TABLE IF EXISTS t_idx", "DROP INDEX IF EXISTS sv",
                     "CREATE TRIGGER IF NOT EXISTS t AFTER INSERT ON t BEGIN SELECT 1; END",
                     "CREATE INDEX IF NOT EXISTS t_idx ON t (nocol)",
                     "CREATE TABLE IF NOT EXISTS T (a)", "DROP TABLE IF EXISTS nowhere.x", "CREATE TABLE IF NOT EXISTS nowhere.t (a)",
                     "CREATE TABLE IF NOT EXISTS sqlite_schema (a)"],
    "triggers and views" => ["CREATE TABLE log (m)", "CREATE TRIGGER vi INSTEAD OF INSERT ON sv BEGIN SELECT 1; END",
                             "CREATE VIEW wv AS SELECT a FROM t", "CREATE TRIGGER wi INSTEAD OF INSERT ON wv BEGIN INSERT INTO log VALUES (new.a); END",
                             "PRAGMA query_only = 1", "INSERT INTO sv VALUES (1)", "INSERT INTO wv VALUES (2)", "UPDATE t SET a = a WHERE 0",
                             "DELETE FROM t WHERE 0", "INSERT INTO t SELECT a FROM t WHERE 0", "INSERT OR IGNORE INTO t VALUES (1)",
                             "WITH c AS (SELECT 1) SELECT * FROM c", "SELECT count(*) FROM log", "PRAGMA query_only = 0",
                             "INSERT INTO wv VALUES (3)", "SELECT count(*) FROM log"],
    "vacuum into" => ["PRAGMA query_only = 1", "VACUUM INTO 'DIR/main.db'", "VACUUM nowhere INTO 'DIR/x.db'", "VACUUM temp INTO ':memory:'",
                      "VACUUM main INTO ''", "VACUUM INTO 'DIR/nodir/x.db'", "BEGIN", "VACUUM INTO ':memory:'", "VACUUM INTO 'DIR/y.db'", "COMMIT"],
    "vacuum into off"  => ["VACUUM nowhere INTO 'DIR/x.db'", "VACUUM nowhere", "BEGIN", "VACUUM nowhere", "VACUUM main", "COMMIT", "VACUUM temp"],
    "other statements" => ["PRAGMA query_only = 1", "BEGIN EXCLUSIVE", "BEGIN DEFERRED", "SAVEPOINT s", "RELEASE s", "COMMIT", "SAVEPOINT s2", "ROLLBACK TO s2", "RELEASE s2",
                           "PRAGMA application_id = 5", "PRAGMA application_id", "PRAGMA incremental_vacuum(2)", "PRAGMA main.schema_version = 5",
                           "PRAGMA temp.schema_version = 1", "PRAGMA schema_version", "PRAGMA journal_mode = wal", "PRAGMA journal_mode",
                           "PRAGMA auto_vacuum = 1", "PRAGMA integrity_check", "PRAGMA optimize", "ANALYZE t",
                           "PRAGMA temp.query_only", "PRAGMA query_only = yes", "PRAGMA query_only", "PRAGMA query_only = 'off'", "PRAGMA query_only"],
    "narrow" => ["CREATE TEMP TABLE tt (x)", "PRAGMA query_only = 1", "REINDEX gone", "REINDEX binary", "REINDEX nocase", "REINDEX sv", "REINDEX tt",
                 "VACUUM temp", "VACUUM temp INTO ':memory:'", "VACUUM temp INTO 'DIR/tcopy.db'", "DROP VIEW IF EXISTS st", "DROP TRIGGER IF EXISTS sv",
                 "DROP TABLE IF EXISTS st", "DROP INDEX IF EXISTS gone", "DROP TRIGGER IF EXISTS t_idx", "DROP INDEX IF EXISTS tt", "DROP INDEX IF EXISTS temp.tt"],
    "no indexes"  => ["DROP INDEX t_idx", "PRAGMA query_only = 1", "REINDEX", "REINDEX t", "REINDEX main"],
    "narrow off"  => ["CREATE TEMP TABLE tt (x)", "VACUUM temp INTO ':memory:'", "VACUUM temp INTO 'DIR/tcopy.db'", "VACUUM temp"],
    "reindex off" => ["REINDEX", "REINDEX t", "REINDEX t_idx", "REINDEX nocase", "REINDEX binary", "REINDEX rtrim", "REINDEX missing",
                      "REINDEX main.t", "REINDEX main.t_idx", "REINDEX main.missing", "REINDEX nowhere.t", "REINDEX temp.t", "REINDEX sv",
                      "REINDEX main.nocase", "BEGIN", "REINDEX t", "COMMIT"],
    "reindex on"         => ["PRAGMA query_only = 1", "REINDEX nocase", "REINDEX missing", "REINDEX sv", "REINDEX main.t", "REINDEX nowhere.t"],
    "schema_version off" => ["PRAGMA incremental_vacuum", "PRAGMA incremental_vacuum(3)"],
    # The round-3 review (probe_rr3_spec.cr), the same way.
    "reindex collations" => ["DROP INDEX t_idx", "CREATE INDEX ni ON t (a COLLATE NOCASE)", "PRAGMA query_only = 1", "REINDEX binary", "REINDEX nocase", "REINDEX rtrim", "REINDEX t", "REINDEX ni"],
    "reindex expr"       => ["DROP INDEX t_idx", "CREATE INDEX ei ON t (a + 1)", "PRAGMA query_only = 1", "REINDEX binary", "REINDEX nocase", "REINDEX t", "REINDEX"],
    "reindex wr"         => ["DROP INDEX t_idx", "CREATE TABLE w (k TEXT PRIMARY KEY, v) WITHOUT ROWID", "CREATE TABLE w2 (k TEXT COLLATE NOCASE PRIMARY KEY, v) WITHOUT ROWID", "PRAGMA query_only = 1",
                     "REINDEX binary", "REINDEX nocase", "REINDEX rtrim", "REINDEX w", "REINDEX w2",
                     # The key index holds the other columns with their own collations.
                     "PRAGMA query_only = 0", "DROP TABLE w", "DROP TABLE w2",
                     "CREATE TABLE w3 (k TEXT COLLATE NOCASE PRIMARY KEY, v) WITHOUT ROWID", "PRAGMA query_only = 1",
                     "REINDEX binary", "REINDEX nocase", "REINDEX rtrim",
                     "PRAGMA query_only = 0", "DROP TABLE w3",
                     "CREATE TABLE w4 (k TEXT COLLATE NOCASE PRIMARY KEY, v TEXT COLLATE RTRIM) WITHOUT ROWID", "PRAGMA query_only = 1",
                     "REINDEX binary", "REINDEX rtrim"],
    "reindex autoindex" => ["DROP INDEX t_idx", "CREATE TABLE u (x UNIQUE)", "CREATE TABLE ip (id INTEGER PRIMARY KEY)", "PRAGMA query_only = 1", "REINDEX ip", "REINDEX u", "REINDEX", "REINDEX binary"],
    "reindex shadow"    => ["CREATE TEMP TABLE t (z)", "PRAGMA query_only = 1", "REINDEX t", "REINDEX main.t", "REINDEX temp.t"],
    "reindex shadow2"   => ["DROP INDEX t_idx", "CREATE TEMP TABLE t (z)", "CREATE INDEX temp.tz ON t (z)", "PRAGMA query_only = 1", "REINDEX t", "REINDEX main.t", "REINDEX temp.t", "REINDEX tz", "REINDEX temp.tz"],
    "reindex attached"  => ["DROP INDEX t_idx", "ATTACH 'DIR/aux.db' AS aux", "CREATE TABLE aux.a (x)", "CREATE INDEX aux.a_i ON a (x)", "PRAGMA query_only = 1",
                           "REINDEX a", "REINDEX aux.a", "REINDEX a_i", "REINDEX aux.a_i", "REINDEX", "REINDEX binary", "REINDEX aux", "REINDEX aux.nocase"],
    "reindex txn" => ["PRAGMA query_only = 1", "BEGIN", "REINDEX t", "REINDEX gone", "COMMIT"],
    "alter"       => ["CREATE TABLE w (a, b)", "PRAGMA query_only = 1", "ALTER TABLE w RENAME TO w2", "ALTER TABLE w ADD COLUMN c", "ALTER TABLE w RENAME COLUMN a TO z",
                "ALTER TABLE w DROP COLUMN b", "SELECT sql FROM sqlite_schema WHERE name = 'w'"],
    "alter temp attached" => ["CREATE TEMP TABLE tt (a, b)", "ATTACH 'DIR/aux.db' AS aux", "CREATE TABLE aux.a (x, y)", "PRAGMA query_only = 1",
                              "ALTER TABLE tt ADD COLUMN c", "ALTER TABLE temp.tt RENAME TO tt2", "ALTER TABLE aux.a DROP COLUMN y", "ALTER TABLE aux.a RENAME TO a2"],
    "dml" => ["PRAGMA query_only = 1", "REPLACE INTO t VALUES (1)", "INSERT INTO t DEFAULT VALUES", "DELETE FROM t", "DELETE FROM gone", "UPDATE gone SET b = 1",
              "INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING", "INSERT INTO t VALUES (2) RETURNING a", "CREATE TABLE ct AS SELECT 1",
              "WITH c AS (SELECT 1) INSERT INTO t SELECT * FROM c", "UPDATE t SET a = 1 FROM (SELECT 1) AS s", "DELETE FROM t RETURNING a",
              "INSERT INTO gone SELECT b FROM gone", "SELECT count(*) FROM t"],
    "fk" => ["PRAGMA foreign_keys = 1", "CREATE TABLE p (id INTEGER PRIMARY KEY)", "CREATE TABLE ch (pid REFERENCES p ON DELETE CASCADE)",
             "INSERT INTO p VALUES (1)", "INSERT INTO ch VALUES (1)", "PRAGMA query_only = 1", "DELETE FROM p", "UPDATE p SET id = 2", "DROP TABLE p", "SELECT count(*) FROM ch"],
    "temp trigger" => ["CREATE TABLE log (m)", "CREATE TEMP TABLE tt (x)", "CREATE TEMP TRIGGER tg AFTER INSERT ON tt BEGIN INSERT INTO log VALUES (new.x); END",
                       "PRAGMA query_only = 1", "INSERT INTO tt VALUES (1)", "SELECT count(*) FROM log", "CREATE TRIGGER IF NOT EXISTS tg AFTER INSERT ON tt BEGIN SELECT 1; END",
                       "CREATE TEMP TRIGGER IF NOT EXISTS tg AFTER INSERT ON tt BEGIN SELECT 1; END"],
    "temp trigger off" => ["CREATE TEMP TABLE tt (x)", "CREATE TRIGGER tg AFTER INSERT ON tt BEGIN SELECT 1; END",
                           "CREATE TRIGGER IF NOT EXISTS tg AFTER INSERT ON tt BEGIN SELECT 1; END", "SELECT name FROM temp.sqlite_schema WHERE type = 'trigger'",
                           "SELECT name FROM main.sqlite_schema WHERE type = 'trigger'"],
    "pragmas" => ["PRAGMA query_only = 1", "PRAGMA user_version = 1", "PRAGMA temp.user_version = 2", "PRAGMA application_id = 0", "PRAGMA auto_vacuum = 0", "PRAGMA auto_vacuum = 1",
                  "PRAGMA auto_vacuum = 2", "PRAGMA page_size = 1024", "PRAGMA journal_mode = delete", "PRAGMA journal_mode = memory", "PRAGMA journal_mode = delete",
                  "PRAGMA cache_size = 10", "PRAGMA foreign_keys = 1", "PRAGMA secure_delete = 1", "PRAGMA analysis_limit = 10",
                  "PRAGMA incremental_vacuum(0)", "PRAGMA schema_version", "PRAGMA user_version", "PRAGMA synchronous = 0",
                  "PRAGMA recursive_triggers = 1", "PRAGMA case_sensitive_like = 1", "PRAGMA temp_store = 2", "PRAGMA writable_schema = 1", "PRAGMA writable_schema = 0"],
    # PRAGMA optimize under query_only: 3.55.0 refuses it as a write, an
    # older library (Ubuntu's 3.45) runs it.
    "pragmas optimize" => ["PRAGMA query_only = 1", "PRAGMA optimize(0x10002)", "PRAGMA optimize"],
    "pragmas empty db" => ["DROP TRIGGER st", "DROP VIEW sv", "DROP TABLE t", "DROP TABLE gone", "PRAGMA query_only = 1", "PRAGMA user_version = 1", "PRAGMA page_size = 1024", "PRAGMA auto_vacuum = 1",
                           "PRAGMA incremental_vacuum", "PRAGMA schema_version = 3", "VACUUM", "ANALYZE", "REINDEX"],
    "analyze" => ["PRAGMA query_only = 1", "ANALYZE", "ANALYZE main", "ANALYZE temp", "ANALYZE t", "ANALYZE t_idx", "ANALYZE gone", "ANALYZE sv", "ANALYZE missing", "ANALYZE nowhere.t",
                  "ANALYZE sqlite_schema"],
    "transactions" => ["PRAGMA query_only = 1", "BEGIN IMMEDIATE", "BEGIN", "SAVEPOINT a", "SELECT 1", "ROLLBACK TO a", "RELEASE a", "COMMIT", "SAVEPOINT x", "RELEASE x", "END",
                       "BEGIN EXCLUSIVE", "BEGIN TRANSACTION", "INSERT INTO t VALUES (9)", "ROLLBACK", "SAVEPOINT y", "INSERT INTO t VALUES (9)", "ROLLBACK TO y", "RELEASE y"],
    "ddl" => ["PRAGMA query_only = 1", "CREATE TABLE n (a)", "CREATE INDEX n_i ON t (a)", "CREATE VIEW nv AS SELECT 1", "CREATE TRIGGER nt AFTER INSERT ON t BEGIN SELECT 1; END",
              "DROP TABLE t", "DROP INDEX t_idx", "DROP VIEW sv", "DROP TRIGGER st", "CREATE TEMP TABLE n (a)", "CREATE TEMP TRIGGER nt2 AFTER INSERT ON t BEGIN SELECT 1; END",
              "DROP TABLE IF EXISTS gone", "CREATE UNIQUE INDEX IF NOT EXISTS t_idx ON t (a)", "CREATE TABLE IF NOT EXISTS t AS SELECT * FROM missing"],
    "if exists off" => ["CREATE TABLE IF NOT EXISTS sv (a)", "CREATE VIEW IF NOT EXISTS t AS SELECT 1", "DROP INDEX IF EXISTS t", "DROP TRIGGER IF EXISTS t",
                        "DROP TABLE IF EXISTS t_idx", "DROP TABLE IF EXISTS st", "DROP VIEW IF EXISTS st", "DROP INDEX IF EXISTS sv",
                        "CREATE TABLE IF NOT EXISTS t AS SELECT * FROM missing", "CREATE INDEX IF NOT EXISTS t_idx ON t (nocol)",
                        "CREATE TEMP TABLE IF NOT EXISTS main.t (a)",
                        "CREATE TABLE au (id INTEGER PRIMARY KEY AUTOINCREMENT)", "CREATE TABLE IF NOT EXISTS sqlite_sequence (a)",
                        "CREATE TRIGGER IF NOT EXISTS st AFTER INSERT ON sv BEGIN SELECT 1; END", "CREATE TRIGGER IF NOT EXISTS st AFTER INSERT ON sqlite_sequence BEGIN SELECT 1; END",
                        "SELECT name FROM sqlite_schema ORDER BY name"],
    "if exists on" => ["CREATE TABLE au (id INTEGER PRIMARY KEY AUTOINCREMENT)", "PRAGMA query_only = 1", "CREATE TEMP TABLE IF NOT EXISTS main.t (a)",
                       "CREATE TABLE IF NOT EXISTS sqlite_sequence (a)", "CREATE TRIGGER IF NOT EXISTS st AFTER INSERT ON sv BEGIN SELECT 1; END",
                       "CREATE TABLE IF NOT EXISTS t AS SELECT * FROM missing"],
    "vacuum" => ["PRAGMA query_only = 1", "VACUUM", "VACUUM main", "VACUUM temp", "VACUUM TEMP", "BEGIN", "VACUUM temp", "VACUUM main", "COMMIT", "VACUUM temp INTO 5",
                 "PRAGMA query_only = 0", "VACUUM temp INTO 'DIR/q.db'", "VACUUM main INTO nocol"],
  }

  # VACUUM temp INTO, the collations of sqlite3Reindex and the spellings
  # sqlite3GetBoolean reads make these scenarios specific to the pinned
  # reference.
  REFERENCE_ONLY = {"vacuum into", "vacuum into off", "other statements", "pragmas optimize",
                    "reindex collations", "reindex expr", "reindex wr",
                    "narrow", "narrow off", "temp never made", "vacuum"}

  # Spellings of the PRAGMA's value that C's sqlite3GetBoolean reads
  # otherwise than a plain integer parse would.
  SPELLINGS = ["'0x10'", "1.5", "'1abc'", "'full'", "-1", "'  1'", "4294967296", "256"]
  READONLY  = "8 attempt to write a readonly database"
end

describe "SQL errors during a STRICT schema change" do
  it "reports the reference codes and leaves the table writable after each refusal" do
    pending!(SQLiteEngineReferenceLibrary.pending_reason("strict column checks")) unless SQLiteEngineReferenceLibrary.linked?
    grant, reference = QueryOnlyDifferential.both(["CREATE TABLE t(a INT) STRICT", "INSERT INTO t VALUES(1)",
                                                   "ALTER TABLE t ADD b INT DEFAULT 'x'", "ALTER TABLE t ADD c INT AS ('x')",
                                                   "INSERT INTO t VALUES(2)", "SELECT * FROM t ORDER BY a"])
    grant.should eq(reference)
    grant[-2].should end_with(%(["1", "2"]))
  end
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

    it_with_the_reference_library "reads each spelling of the value as C's sqlite3GetBoolean does" do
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
        # Apple's June 2025 snapshot runs it; 3.55.0 refuses it when prepared.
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
  describe ".new" do
    it "prepares VACUUM main INTO, as C does" do
      grant, c = QueryOnlyDifferential.both(QueryOnlyDifferential::SETUP + ["VACUUM main INTO 'DIR/copy.db'"])
      grant.should eq(c)
    end

    context "at the boundary: VACUUM temp INTO before the temp database exists" do
      it_with_the_reference_library "writes one empty page, as C does" do
        grant, c = QueryOnlyDifferential.both(QueryOnlyDifferential::SETUP + ["VACUUM temp INTO 'DIR/copy.db'"])
        grant.should eq(c)
        grant.last.should contain("copy.db:4096")
      end
    end

    context "just past the boundary: VACUUM INTO from an unknown schema" do
      it "is refused when prepared, as C refuses it" do
        # Apple's June 2025 snapshot runs it; 3.55.0 refuses it when prepared.
        pending!(SQLiteEngineReferenceLibrary.pending_reason("VACUUM INTO from an unknown schema")) unless SQLiteEngineReferenceLibrary.linked?
        grant, c = QueryOnlyDifferential.last_both(["VACUUM nowhere INTO ':memory:'"])
        grant.should eq(c)
        grant.should_not end_with("101  []")
        grant.should eq("VACUUM nowhere INTO ':memory:' => 1 unknown database nowhere")
      end
    end
  end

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
        # Apple's June 2025 snapshot runs it; 3.55.0 refuses it when prepared.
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

    it "refuses CREATE INDEX IF NOT EXISTS on sqlite_sequence with C's message, before the name is looked at" do
      grant, c = QueryOnlyDifferential.last_both(["CREATE TABLE au (id INTEGER PRIMARY KEY AUTOINCREMENT)",
                                                  "CREATE INDEX IF NOT EXISTS t_idx ON sqlite_sequence (name)"])
      # C reports it when preparing, the engine when running (#271).
      grant.should end_with("1 table sqlite_sequence may not be indexed []")
      c.should end_with("1 table sqlite_sequence may not be indexed")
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

describe Grant::SQLiteEngine::Query::Session do
  describe "#begin_write_check" do
    it "refuses a statement that writes under query_only, and changes nothing, as C does" do
      grant, c = QueryOnlyDifferential.both(QueryOnlyDifferential::SETUP + ["PRAGMA query_only = 1", "INSERT INTO t VALUES (2)", "SELECT count(*) FROM t"])
      grant.should eq(c)
      grant[-3].should end_with(QueryOnlyDifferential::READONLY + " []")
    end

    QueryOnlyDifferential::SCENARIOS.each do |name, list|
      it "answers the #{name} scenario as C does" do
        if QueryOnlyDifferential::REFERENCE_ONLY.includes?(name) && !SQLiteEngineReferenceLibrary.linked?
          pending!(SQLiteEngineReferenceLibrary.pending_reason("the #{name} scenario"))
        end
        grant, c = QueryOnlyDifferential.both(QueryOnlyDifferential::SETUP + list)
        grant.should eq(c)
      end
    end

    context "at the boundary: a statement that compiles to no write" do
      it "succeeds under query_only, as C does" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "DROP INDEX IF EXISTS t"])
        grant.should eq(c)
        grant.should eq("DROP INDEX IF EXISTS t => 101  []")
      end
    end

    context "just past the boundary: a statement that rebuilds an index" do
      it "is refused under query_only, as C refuses it" do
        grant, c = QueryOnlyDifferential.last_both(["PRAGMA query_only = 1", "REINDEX t"])
        grant.should eq(c)
        grant.should_not end_with("101  []")
        grant.should end_with(QueryOnlyDifferential::READONLY + " []")
      end
    end
  end
end
