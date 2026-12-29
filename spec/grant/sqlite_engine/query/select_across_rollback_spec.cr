require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# The same prepared statement, stepped on both sides of a rollback and
# again after reset. Each engine has its own files and connection.
private module SelectAcrossRollback
  alias Engine = Grant::SQLite3::Engine

  SEED = "CREATE TABLE t(a,b); CREATE INDEX i ON t(a); " \
         "INSERT INTO t VALUES(10,100),(30,300),(40,400),(50,500),(60,600); " \
         "CREATE TABLE u(x); INSERT INTO u VALUES(1),(2); CREATE TABLE spill(x); " \
         "CREATE TABLE aux.t(a); CREATE INDEX aux.i ON t(a); INSERT INTO aux.t SELECT a FROM t; " \
         "CREATE TEMP TABLE s(a); CREATE INDEX temp.si ON s(a); INSERT INTO s SELECT a FROM t; BEGIN"
  UPDATE     = "UPDATE t SET a=a+1"
  DESCENDING = "SELECT a FROM t ORDER BY a DESC"

  # Each line names the change, the open query and the intervening command.
  CASES = {
    "all changed keys"         => {UPDATE, DESCENDING, "ROLLBACK"},
    "one changed key"          => {"DELETE FROM t WHERE a>30; COMMIT; BEGIN; UPDATE t SET a=11 WHERE a=10", DESCENDING, "ROLLBACK"},
    "table scan"               => {UPDATE, "SELECT a FROM t NOT INDEXED", "ROLLBACK"},
    "descending rowids"        => {UPDATE, "SELECT a FROM t ORDER BY rowid DESC", "ROLLBACK"},
    "index with table lookups" => {UPDATE, "SELECT b FROM t INDEXED BY i ORDER BY a DESC", "ROLLBACK"},
    "forward covering index"   => {"UPDATE t SET a=a-1", "SELECT a FROM t ORDER BY a", "ROLLBACK"},
    "completed sorter"         => {UPDATE, "SELECT a FROM t ORDER BY a+0 DESC", "ROLLBACK"},
    "join"                     => {UPDATE, "SELECT t.a FROM t CROSS JOIN u ORDER BY t.a DESC", "ROLLBACK"},
    "attached file"            => {"UPDATE aux.t SET a=a+1", "SELECT a FROM aux.t ORDER BY a DESC", "ROLLBACK"},
    "TEMP"                     => {"UPDATE temp.s SET a=a+1", "SELECT a FROM temp.s ORDER BY a DESC", "ROLLBACK"},
    "insert disappears"        => {"INSERT INTO t(a) VALUES (70)", DESCENDING, "ROLLBACK"},
    "deletes on both sides"    => {"DELETE FROM t WHERE a IN (60,40)", DESCENDING, "ROLLBACK"},
    "before savepoint"         => {"", DESCENDING, "SAVEPOINT p; UPDATE t SET a=a+1; ROLLBACK TO p"},
    "after savepoint"          => {"SAVEPOINT p; UPDATE t SET a=a+1", DESCENDING, "ROLLBACK TO p"},
    "schema rollback"          => {"CREATE TABLE n(x)", DESCENDING, "ROLLBACK"},
    "reset immediately"        => {UPDATE, DESCENDING, "ROLLBACK"},
    "empty tree"               => {"DELETE FROM t; COMMIT; BEGIN; INSERT INTO t(a) VALUES(10)", DESCENDING, "ROLLBACK"},
    "missing predecessor"      => {"INSERT INTO t(a) VALUES(5)", "SELECT a FROM t WHERE a<=5 ORDER BY a DESC", "ROLLBACK"},
    "equal keys"               => {"INSERT INTO t(a,b) VALUES(60,601); COMMIT; BEGIN; UPDATE t SET a=9 WHERE a=10", "SELECT b FROM t ORDER BY a DESC, rowid DESC", "ROLLBACK"},
    "ties in one column"       => {"INSERT INTO t(a,b) VALUES(60,601); COMMIT; BEGIN; UPDATE t SET a=a+1", "SELECT b FROM t ORDER BY a DESC", "ROLLBACK"},
    "range"                    => {UPDATE, "SELECT a FROM t WHERE a>=30 AND a<60 ORDER BY a DESC", "ROLLBACK"},
    "no index"                 => {UPDATE, "SELECT a FROM t NOT INDEXED ORDER BY a DESC", "ROLLBACK"},
    "filtered scan"            => {UPDATE, "SELECT a FROM t WHERE b>0 ORDER BY a DESC", "ROLLBACK"},
  }

  {% unless flag?(:win32) %}
    CASES["failed commit"] = {"UPDATE t SET a=a+1; INSERT INTO spill VALUES(zeroblob(200000))", DESCENDING, "COMMIT"}
  {% end %}

  def self.answers(engine : Engine, mode : String, scenario : String) : Array(String)
    directory = File.tempname("grant-open-select")
    Dir.mkdir(directory)
    begin
      code, database = engine.open(File.join(directory, "main.db"))
      code.should eq(Engine::OK_CODE)
      begin
        run(database, "ATTACH '#{File.join(directory, "aux.db")}' AS aux")
        {"main", "aux"}.each do |schema|
          TwoFileScenarios.run(database, "PRAGMA #{schema}.journal_mode = #{mode}").should eq(%(101 ["#{mode.downcase}"]))
        end
        run(database, SEED)
        change, sql, event = CASES[scenario]
        run(database, change) unless change.empty?
        code, statement = database.prepare(sql)
        code.should eq(Engine::OK_CODE)
        begin
          statement.step.should eq(Engine::ROW_CODE)
          list_of_steps = [statement.column_text(0)]
          if event == "COMMIT"
            refuse_commit(database)
          else
            run(database, event)
          end
          finish(database, statement, list_of_steps) unless scenario == "reset immediately"
          list_of_steps << "reset #{statement.reset}"
          finish(database, statement, list_of_steps)
          list_of_steps
        ensure
          statement.finalize_statement
        end
      ensure
        database.close
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  private def self.run(database : Engine::Database, sql : String) : Nil
    raise "#{sql}: #{database.error_message}" unless database.exec(sql) == Engine::OK_CODE
  end

  private def self.refuse_commit(database : Engine::Database) : Nil
    TwoFileScenarios.limit_file_size(100_000_u64)
    begin
      code = database.exec("COMMIT")
    ensure
      TwoFileScenarios.limit_file_size(nil)
    end
    code.should eq(10)
    database.error_message.should eq("disk I/O error")
  end

  private def self.finish(database : Engine::Database, statement : Engine::PreparedStatement, list_of_steps : Array(String)) : Nil
    while (code = statement.step) == Engine::ROW_CODE
      list_of_steps << (statement.column_type(0).null? ? "NULL" : statement.column_text(0))
    end
    list_of_steps << (code == Engine::DONE_CODE ? "done" : "#{code}/#{database.extended_error_code} #{database.error_message}")
  end
end

describe "SQLite engine: a SELECT open across rollback (#606)" do
  {"DELETE", "WAL"}.each do |mode|
    SelectAcrossRollback::CASES.each_key do |scenario|
      it "matches C through reset for #{scenario} in #{mode} mode" do
        pending!("requires the pinned C SQLite 3.51.0") unless SQLiteEngineReferenceLibrary.linked?
        expected = SelectAcrossRollback.answers(Grant::SQLite3::Engine::LibSQLite3Engine.new, mode, scenario)
        SelectAcrossRollback.answers(Grant::SQLite3::Engine::GrantEngine.new, mode, scenario).should eq(expected)
      end
    end
  end
end
