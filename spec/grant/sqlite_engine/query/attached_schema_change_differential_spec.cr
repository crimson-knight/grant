require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../support/sqlite_engine/reference_library"

# A statement prepared on a table of an attached file, run after another
# connection changed that file's schema (#489). C SQLite 3.51.0 compares the
# schema cookie of every file the statement uses under the lock it reads
# with, and prepares the statement again. Each scenario runs on both
# engines, each on files of its own; the answers and what C reads from the
# files afterward are compared.
private module AttachedSchemaChange
  alias Engine = Grant::SQLite3::Engine

  # A line is SQL for the first connection, or: `other: SQL` for a second
  # connection to o.db that closes again, `hold: SQL` for one that stays open
  # until `free`, `prepare: SQL`, `run` and `step` for one prepared statement,
  # `reset` for its end.
  def self.outcome(engine : Engine, directory : String, list_of_lines : Array(String)) : Array(String)
    FileUtils.mkdir_p(directory)
    _, database = engine.open(File.join(directory, "main.db"))
    other = File.join(directory, "o.db")
    prepared = nil.as(Engine::PreparedStatement?)
    holder = nil.as(Engine::Database?)
    answers = list_of_lines.map do |line|
      verb, _, sql = line.partition(": ")
      case verb
      when "other"
        _, second = engine.open(other)
        answer = run(second, sql)
        second.close
        answer
      when "hold"
        _, second = engine.open(other)
        holder = second
        run(second, sql)
      when "free"
        holder.try(&.close)
        holder = nil
        "free"
      when "prepare"
        code, statement = database.prepare(sql)
        prepared = statement
        code == Engine::OK_CODE ? "prepared" : "#{code} #{database.error_message}"
      when "run"   then prepared.try { |statement| rows_of(database, statement) } || "none"
      when "step"  then prepared.try { |statement| "#{statement.step} #{row_of(statement)}" } || "none"
      when "reset" then prepared.try(&.reset).to_s
      else              run(database, line.sub("o.db", other))
      end
    end
    holder.try(&.close)
    prepared.try(&.finalize_statement)
    database.close
    _, reader = Engine::LibSQLite3Engine.new.open(other)
    {"PRAGMA integrity_check", "SELECT name, sql FROM sqlite_schema ORDER BY name"}.each { |sql| answers << run(reader, sql) }
    {"t", "other", "log"}.each { |table| answers << "#{table}: #{run(reader, "SELECT * FROM #{table}")}" }
    reader.close
    answers
  end

  private def self.run(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    answer = code == Engine::OK_CODE ? rows_of(database, statement) : "#{code} #{database.error_message}"
    statement.finalize_statement
    answer
  end

  private def self.rows_of(database : Engine::Database, statement : Engine::PreparedStatement) : String
    rows = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      rows << row_of(statement)
    end
    message = code == Engine::DONE_CODE ? "" : database.error_message
    statement.reset
    "#{code} #{message} #{rows}"
  end

  private def self.row_of(statement : Engine::PreparedStatement) : String
    (0...statement.column_count).join('|') { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
  end
end

private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    work = File.join(Dir.tempdir, "grant-attached-#{Random::Secure.hex(6)}")
    begin
      expected = AttachedSchemaChange.outcome(Grant::SQLite3::Engine::LibSQLite3Engine.new, File.join(work, "c"), list_of_lines)
      AttachedSchemaChange.outcome(Grant::SQLite3::Engine::GrantEngine.new, File.join(work, "grant"), list_of_lines).should eq(expected)
    ensure
      FileUtils.rm_rf(work)
    end
  end
end

private SETUP   = ["ATTACH 'o.db' AS aux", "CREATE TABLE main.z(a)", "CREATE TABLE aux.t(a, b)", "INSERT INTO aux.t VALUES (1, 1), (2, 2)"]
private CHANGES = {
  "drops the table"                => ["other: DROP TABLE t"],
  "puts another table on its page" => ["other: DROP TABLE t", "other: CREATE TABLE other(b, c)", "other: INSERT INTO other VALUES ('theirs', 1)"],
  "creates the table again"        => ["other: DROP TABLE t", "other: CREATE TABLE other(b, c)", "other: CREATE TABLE t(b, a, c)", "other: INSERT INTO t VALUES (7, 8, 9)"],
  "adds a unique index"            => ["other: CREATE UNIQUE INDEX i ON t(a)"],
  "adds a column"                  => ["other: ALTER TABLE t ADD COLUMN c DEFAULT 5"],
  "adds a trigger"                 => ["other: CREATE TABLE log(z)", "other: CREATE TRIGGER g AFTER INSERT ON t BEGIN INSERT INTO log VALUES (new.a); END"],
  "adds an unrelated table"        => ["other: CREATE TABLE other(b)"],
  "only writes rows"               => ["other: INSERT INTO t VALUES (3, 3)"],
}
private STATEMENTS = {"INSERT INTO aux.t(a, b) VALUES (1, 'mine')", "UPDATE aux.t SET b = 'mine'", "DELETE FROM aux.t WHERE a = 1", "SELECT * FROM aux.t", "SELECT a FROM t", "INSERT INTO main.z SELECT b FROM aux.t", "INSERT INTO aux.t(a) VALUES (6) RETURNING *"}

describe "SQLite engine: a statement on an attached file after another connection changed its schema" do
  CHANGES.each do |change, lines|
    STATEMENTS.each do |sql|
      {"before" => [] of String, "after" => ["run"]}.each do |moment, first|
        matches_c "#{change}, #{moment} the first run of #{sql}", SETUP + ["prepare: #{sql}"] + first + lines + ["run", "run", "SELECT * FROM main.z"]
      end
      matches_c "#{change}, in a transaction that wrote main: #{sql}", SETUP + ["prepare: #{sql}"] + lines + ["BEGIN", "INSERT INTO main.z VALUES (0)", "run", "run", "COMMIT", "SELECT * FROM main.z"]
      matches_c "#{change}, in WAL mode: #{sql}", SETUP + ["PRAGMA aux.journal_mode = WAL", "prepare: #{sql}", "run"] + lines + ["run", "run", "SELECT * FROM main.z"]
    end
  end

  matches_c "finds a table another connection created when it is prepared", SETUP + ["SELECT * FROM aux.t", "other: CREATE TABLE other(b)", "SELECT * FROM aux.other", "INSERT INTO other VALUES (1)", "SELECT * FROM aux.nosuch"]
  matches_c "reads a file its new plan needs", SETUP + ["CREATE TABLE main.t(a)", "prepare: SELECT * FROM t", "run", "DROP TABLE main.t", "other: ALTER TABLE t ADD COLUMN c DEFAULT 5", "run"]
  matches_c "writes through a TEMP trigger", SETUP + ["CREATE TEMP TRIGGER r AFTER INSERT ON main.z BEGIN INSERT INTO t(a) VALUES (new.a); END", "prepare: INSERT INTO main.z VALUES (4)", "run", "other: CREATE UNIQUE INDEX i ON t(a)", "run", "SELECT * FROM main.z"]
end

describe "SQLite engine: the lock of an attached file a statement reads" do
  rows = SETUP + ["prepare: SELECT a FROM aux.t", "step"]
  matches_c "is held between two rows and given back at the end", rows + ["other: INSERT INTO t VALUES (3, 3)", "step", "other: INSERT INTO t VALUES (3, 3)", "step", "other: INSERT INTO t VALUES (3, 3)", "reset"]
  matches_c "is given back by a reset", rows + ["reset", "other: INSERT INTO t VALUES (3, 3)", "run"]
  matches_c "is given back after an error", SETUP + ["prepare: SELECT abs(-9223372036854775807 - a) FROM aux.t", "run", "other: INSERT INTO t VALUES (3, 3)"]
  matches_c "keeps the file attached", rows + ["DETACH aux", "reset", "DETACH aux"]
  matches_c "lets the same connection write", rows + ["INSERT INTO aux.t VALUES (3, 3)", "reset", "other: INSERT INTO t VALUES (4, 4)", "run"]

  describe "at the boundary: a file another connection holds" do
    {"BEGIN EXCLUSIVE", "BEGIN IMMEDIATE"}.each do |hold|
      matches_c "under #{hold}, refuses only a reader of it", SETUP + ["INSERT INTO main.z VALUES (1)", "prepare: SELECT a FROM aux.t", "hold: #{hold}", "run", "SELECT * FROM main.z", "free", "run"]
    end
  end
end
