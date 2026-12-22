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

  def self.run(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    answer = code == Engine::OK_CODE ? rows_of(database, statement) : "#{code} #{database.error_message} []"
    statement.finalize_statement
    answer
  end

  private def self.rows_of(database : Engine::Database, statement : Engine::PreparedStatement) : String
    rows = [] of String
    while (code = statement.step) == Engine::ROW_CODE
      rows << row_of(statement)
    end
    message = code == Engine::DONE_CODE ? "" : database.error_message
    # C lists the tables of a schema in the order of its hash table.
    rows.sort! if statement.column_count == 6 && statement.column_name(0) == "schema"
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
  "adds an index"                  => ["other: CREATE INDEX i ON t(a, b)"],
  "drops an index"                 => ["CREATE INDEX aux.i ON t(a)", "SELECT * FROM aux.t", "other: DROP INDEX i"],
  "adds an unrelated table"        => ["other: CREATE TABLE other(b)"],
  "only writes rows"               => ["other: INSERT INTO t VALUES (3, 3)"],
}
private STATEMENTS = {"INSERT INTO aux.t(a, b) VALUES (1, 'mine')", "UPDATE aux.t SET b = 'mine'", "DELETE FROM aux.t WHERE a = 1", "SELECT * FROM aux.t", "SELECT a FROM t", "INSERT INTO main.z SELECT b FROM aux.t", "INSERT INTO aux.t(a) VALUES (6) RETURNING *", "INSERT INTO aux.t VALUES (9, 'mine')"}

describe "SQLite engine: a statement on an attached file after another connection changed its schema" do
  CHANGES.each do |change, lines|
    STATEMENTS.each do |sql|
      {"before" => [] of String, "after" => ["run"]}.each do |moment, first|
        matches_c "#{change}, #{moment} the first run of #{sql}", SETUP + ["prepare: #{sql}"] + first + lines + ["run", "run", "SELECT * FROM main.z"]
      end
      matches_c "#{change}, in a transaction that wrote main: #{sql}", SETUP + ["prepare: #{sql}"] + lines + ["BEGIN", "INSERT INTO main.z VALUES (0)", "run", "run", "COMMIT", "SELECT * FROM main.z"]
      matches_c "#{change}, in WAL mode: #{sql}", SETUP + ["other: PRAGMA journal_mode = WAL", "prepare: #{sql}", "run"] + lines + ["run", "run", "SELECT * FROM main.z"]
    end
  end

  # The session remembers the tables from before the change. The statement is
  # prepared after it and starts with those.
  CHANGES.each do |change, lines|
    {"a rollback journal" => SETUP, "WAL mode" => SETUP + ["other: PRAGMA journal_mode = WAL"]}.each do |mode, setup|
      matches_c "#{change}, then each statement is prepared, #{mode}", setup + STATEMENTS.to_a + lines + STATEMENTS.to_a + ["SELECT * FROM main.z"]
      STATEMENTS.each { |sql| matches_c "#{change}, then #{sql} is prepared, #{mode}", setup + [sql] + lines + [sql, sql, "SELECT * FROM main.z"] }
    end
  end

  # The compilation under the locks starts from the schema read under them:
  # the one remembered is older than the statement, and that one is old too.
  STATEMENTS.each do |sql|
    changes = ["other: CREATE INDEX i ON t(a)", "prepare: #{sql}", "other: DROP INDEX i", "other: CREATE TABLE other(b, c)", "other: CREATE INDEX k ON t(b)"]
    {"a rollback journal" => SETUP, "WAL mode" => SETUP + ["other: PRAGMA journal_mode = WAL"]}.each do |mode, setup|
      matches_c "compiles from the current schema after changes before and after #{sql} is prepared, #{mode}", setup + [sql] + changes + ["run", "run", "SELECT * FROM main.z"]
      matches_c "compiles from the current schema when another statement read it since #{sql} was prepared, #{mode}", setup + [sql] + changes + ["PRAGMA aux.index_list(t)", "SELECT count(*) FROM aux.other", "run", "run", "SELECT * FROM main.z"]
    end
  end

  # A PRAGMA reads the schema too.
  pragmas = ["table_info(t)", "table_xinfo(t)", "table_list", "index_list(t)", "index_info(i)", "index_xinfo(i)", "foreign_key_list(t)", "foreign_key_check", "foreign_key_check(t)", "integrity_check", "quick_check"]
  reads = pragmas.flat_map do |pragma|
    name, _, argument = pragma.rchop(")").partition("(")
    ["PRAGMA aux.#{pragma}", "PRAGMA #{pragma}"] + (name.ends_with?("_check") && name != "foreign_key_check" ? [] of String : ["SELECT * FROM pragma_#{name}#{"('#{argument}')" unless argument.empty?}"])
  end
  changes = CHANGES.merge({"adds a foreign key" => ["other: DROP TABLE t", "other: CREATE TABLE t(a REFERENCES t(b))", "other: INSERT INTO t VALUES (NULL)"]})
  changes.each do |change, lines|
    reads.each do |sql|
      if sql.includes?("index_info") || sql.includes?("index_xinfo") || sql.includes?("foreign_key_check")
        # C looks at no file for an index or a foreign key it does not know
        # yet, and answers with no row until another statement reads the file.
        matches_c "#{change}, then #{sql}", SETUP + ["SELECT * FROM aux.t", sql] + lines + ["SELECT count(*) FROM aux.sqlite_schema", sql]
      else
        matches_c "#{change}, then #{sql}, prepared again and before", SETUP + ["SELECT * FROM aux.t", sql, "prepare: #{sql}"] + lines + [sql, "run", "run"]
        # The same holds for the first foreign key of a table.
        first_key = change == "adds a foreign key" && sql.includes?("foreign_key_list")
        matches_c "#{change}, then #{sql} for the first time", SETUP + ["SELECT * FROM aux.t"] + lines + (first_key ? ["SELECT count(*) FROM aux.sqlite_schema"] : [] of String) + [sql, sql]
      end
    end
  end
  reads.each do |sql|
    matches_c "gives the index another key, then #{sql}, prepared again and before", SETUP + ["CREATE INDEX aux.i ON t(a)", sql, "prepare: #{sql}", "other: DROP INDEX i", "other: CREATE INDEX i ON t(b, a)", sql, "run", "run"]
  end
  # The whole check reads one state of every file.
  {"PRAGMA integrity_check", "PRAGMA quick_check", "PRAGMA aux.integrity_check", "PRAGMA aux.quick_check"}.each do |sql|
    matches_c "#{sql} holds the file from its first row to its end", SETUP + ["prepare: #{sql}", "step", "other: INSERT INTO t VALUES (3, 3)", "step", "other: INSERT INTO t VALUES (3, 3)", "reset", "run"]
    matches_c "#{sql} waits for a file another connection writes", SETUP + ["prepare: #{sql}", "hold: BEGIN EXCLUSIVE", "run", "free", "run"]
  end
  # In a transaction the lock stays until COMMIT, where C took one.
  {
    "no foreign key" => ["CREATE INDEX aux.i ON t(a)"],
    "a foreign key"  => ["DROP TABLE aux.t", "CREATE TABLE aux.p(a INTEGER PRIMARY KEY, b)", "CREATE TABLE aux.t(a REFERENCES p, b)", "CREATE INDEX aux.i ON t(a)", "INSERT INTO aux.t VALUES (NULL, 1)"],
  }.each do |keys, lines|
    (reads + ["PRAGMA aux.table_info(nosuch)", "PRAGMA aux.index_list(nosuch)", "PRAGMA aux.index_info(nosuch)", "PRAGMA aux.foreign_key_list(nosuch)", "PRAGMA aux.foreign_key_check(nosuch)"]).each do |sql|
      matches_c "#{sql} in a transaction, #{keys}", SETUP + lines + ["SELECT count(*) FROM aux.t", "BEGIN", sql, "other: UPDATE t SET a = a", "COMMIT", "other: UPDATE t SET a = a"]
    end
  end

  matches_c "finds a table another connection created when it is prepared", SETUP + ["SELECT * FROM aux.t", "other: CREATE TABLE other(b)", "SELECT * FROM aux.other", "INSERT INTO other VALUES (1)", "SELECT * FROM aux.nosuch"]
  matches_c "reads a file its new plan needs", SETUP + ["CREATE TABLE main.t(a)", "prepare: SELECT * FROM t", "run", "DROP TABLE main.t", "other: ALTER TABLE t ADD COLUMN c DEFAULT 5", "run"]
  written = ["aux.T", "t", "t AS x", "aux.t AS x", "main.Z", "main.V", "v"]
  matches_c "names the table as it is written when an INSERT does not fit it", SETUP + ["CREATE VIEW v AS SELECT * FROM z", "CREATE TRIGGER g INSTEAD OF INSERT ON v BEGIN SELECT 1; END"] +
                                                                               written.flat_map { |table| ["INSERT INTO #{table} VALUES (1, 2, 3)", "INSERT INTO #{table}(nosuch) VALUES (1)"] }
  # #505: the file has the same schema cookie when it is attached again.
  STATEMENTS.each do |sql|
    matches_c "runs #{sql} after the file was detached and attached again", SETUP + ["prepare: #{sql}", "run", "DETACH aux", "run", "ATTACH 'o.db' AS aux", "run", "run", "SELECT * FROM main.z"]
    matches_c "runs #{sql} after another file took the name", SETUP + ["CREATE TABLE main.t(a, b)", "prepare: #{sql}", "DETACH aux", "ATTACH ':memory:' AS aux", "CREATE TABLE aux.t(a, b)", "run", "SELECT * FROM aux.t", "SELECT * FROM main.t"]
  end
  matches_c "writes through a TEMP trigger", SETUP + ["CREATE TEMP TRIGGER r AFTER INSERT ON main.z BEGIN INSERT INTO t(a) VALUES (new.a); END", "prepare: INSERT INTO main.z VALUES (4)", "run", "other: CREATE UNIQUE INDEX i ON t(a)", "run", "SELECT * FROM main.z"]
end

describe "SQLite engine: the lock of an attached file a statement reads" do
  rows = SETUP + ["prepare: SELECT a FROM aux.t", "step"]
  matches_c "is held between two rows and given back at the end", rows + ["other: INSERT INTO t VALUES (3, 3)", "step", "other: INSERT INTO t VALUES (3, 3)", "step", "other: INSERT INTO t VALUES (3, 3)", "reset"]
  {["step", "step"], ["reset"]}.each do |rest|
    matches_c "is kept by a transaction that begins between two rows, then #{rest.join(", ")}", rows + ["BEGIN"] + rest + ["other: INSERT INTO t VALUES (3, 3)", "COMMIT", "other: INSERT INTO t VALUES (3, 3)"]
  end
  matches_c "is given back by a reset", rows + ["reset", "other: INSERT INTO t VALUES (3, 3)", "run"]
  matches_c "is given back after an error", SETUP + ["prepare: SELECT abs(-9223372036854775807 - a) FROM aux.t", "run", "other: INSERT INTO t VALUES (3, 3)"]
  matches_c "keeps the file attached", rows + ["DETACH aux", "reset", "DETACH aux"]
  matches_c "lets the same connection write", rows + ["INSERT INTO aux.t VALUES (3, 3)", "reset", "other: INSERT INTO t VALUES (4, 4)", "run"]

  describe "at the boundary: a file another connection holds" do
    schema_readers = {"INSERT INTO aux.t VALUES (3, 3)", "SELECT * FROM aux.t", "SELECT * FROM t", "PRAGMA aux.table_info(t)", "UPDATE aux.t SET a = 1"}
    schema_readers.each do |sql|
      matches_c "refuses to prepare #{sql} while the schema of the file cannot be read", ["CREATE TABLE main.z(a)", "other: CREATE TABLE t(a, b)", "ATTACH 'o.db' AS aux", "hold: BEGIN EXCLUSIVE", sql, "free", sql]
    end
    it "waits for busy_timeout to read the schema" do
      with_two_files([] of String) do |database, folder|
        database.close
        engine = Grant::SQLite3::Engine::GrantEngine.new
        _, reader = engine.open(File.join(folder, "main.db"))
        ["ATTACH '#{folder}/a.db' AS a", "PRAGMA busy_timeout = 60"].each { |sql| AttachedSchemaChange.run(reader, sql).should start_with("101") }
        _, holder = engine.open(File.join(folder, "a.db"))
        AttachedSchemaChange.run(holder, "BEGIN EXCLUSIVE")
        elapsed = Time.measure { AttachedSchemaChange.run(reader, "SELECT * FROM a.t").should eq("5 database is locked []") }
        elapsed.should be >= 60.milliseconds
        holder.close
        AttachedSchemaChange.run(reader, "SELECT * FROM a.t").should eq("101  []")
        reader.close
      end
    end

    {"BEGIN EXCLUSIVE", "BEGIN IMMEDIATE"}.each do |hold|
      matches_c "under #{hold}, refuses only a reader of it", SETUP + ["INSERT INTO main.z VALUES (1)", "prepare: SELECT a FROM aux.t", "hold: #{hold}", "run", "SELECT * FROM main.z", "free", "run"]
    end
  end
end

# #498: the pages of an attached file are dropped when another connection
# has changed them, before a SELECT reads the file.
describe "SQLite engine: a SELECT on an attached file after another connection wrote rows to it" do
  read = "SELECT * FROM aux.t"
  modes = {"a rollback journal" => SETUP, "WAL mode" => SETUP + ["other: PRAGMA journal_mode = WAL"]}
  changes = {"INSERT" => "INSERT INTO t(a) VALUES (7)", "UPDATE" => "UPDATE t SET a = a + 10", "DELETE" => "DELETE FROM t",
             "a table of many pages" => "INSERT INTO t(a) WITH RECURSIVE n(i) AS (SELECT 100 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) SELECT i FROM n"}
  modes.each do |mode, setup|
    changes.each do |change, sql|
      matches_c "#{change}, #{mode}", setup + [read, "other: #{sql}", read, read, "other: #{sql}", read]
      matches_c "#{change}, prepared, #{mode}", setup + ["prepare: #{read}", "run", "other: #{sql}", "run", "run"]
      matches_c "#{change} before BEGIN, #{mode}", setup + [read, "other: #{sql}", "BEGIN", read, "INSERT INTO aux.t(a) VALUES (8)", "COMMIT", read]
      matches_c "#{change} between BEGIN and the first read, #{mode}", setup + [read, "BEGIN", "other: #{sql}", read, "COMMIT", read]
      matches_c "#{change} between two reads of a transaction, #{mode}", setup + ["BEGIN", read, "other: #{sql}", read, "COMMIT", "other: #{sql}", read]
      matches_c "#{change}, read in a join and a subquery, #{mode}", setup + ["INSERT INTO main.z VALUES (1)", read, "other: #{sql}", "SELECT count(*) FROM main.z, aux.t", "other: #{sql}", "SELECT (SELECT count(*) FROM aux.t) FROM main.z"]
    end
  end

  # At the boundary of the lock: it goes with the transaction that read, and
  # a transaction that did not read the file never holds it.
  locked = ["other: INSERT INTO t(a) VALUES (7)", read]
  {"COMMIT", "ROLLBACK"}.each { |finish| matches_c "holds the file until #{finish}", SETUP + ["BEGIN", read] + locked + [finish] + locked }
  matches_c "holds the file until an INSERT OR ROLLBACK", SETUP + ["CREATE TABLE main.u(a UNIQUE)", "INSERT INTO u VALUES (1)", "BEGIN", read] + locked + ["INSERT OR ROLLBACK INTO u VALUES (1)"] + locked
  matches_c "holds no file the transaction left alone", SETUP + ["BEGIN", "SELECT * FROM main.z"] + locked + ["COMMIT"]
  matches_c "keeps the file attached until the transaction ends", SETUP + ["BEGIN", read, "DETACH aux", "COMMIT", "DETACH aux"]
  matches_c "writes over what it read", SETUP + ["BEGIN", read, "UPDATE aux.t SET a = 5", "other: INSERT INTO t(a) VALUES (7)", "COMMIT", read]
end

# Yields a connection with a.db and b.db attached, after *statements*, and
# their folder.
private def with_two_files(statements : Array(String), & : Grant::SQLite3::Engine::Database, String ->) : Nil
  folder = File.join(Dir.tempdir, "grant-close-#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(folder)
  _, database = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(folder, "main.db"))
  (["ATTACH '#{folder}/a.db' AS a", "ATTACH '#{folder}/b.db' AS b", "CREATE TABLE a.t(x)", "CREATE TABLE b.t(x)"] + statements).each { |sql| AttachedSchemaChange.run(database, sql).should start_with("101") }
  yield database, folder
ensure
  FileUtils.rm_rf(folder) if folder
end

# The operating system's files, on a disk that can get full.
private class FullDisk < Grant::SQLiteEngine::PosixFileSystem
  property? full = false

  def open(path : String) : Grant::SQLiteEngine::DatabaseFile
    FileOnFullDisk.new(path, self)
  end
end

private class FileOnFullDisk < Grant::SQLiteEngine::PosixFile
  def initialize(path : String, @disk : FullDisk)
    super(path)
  end

  def write_at(offset : Int64, bytes_to_write : Bytes) : Nil
    raise File::Error.new("the injected fault", file: "broken.db") if @disk.full?
    super
  end

  def write_run_at(offset : Int64, list_of_buffers : Indexable(Bytes)) : Nil
    raise File::Error.new("the injected fault", file: "broken.db") if @disk.full?
    super
  end
end

# #361: a connection that closes closes its attached files too.
describe "SQLite engine: closing a connection with attached files" do
  {"in autocommit" => ["SELECT * FROM a.t"], "in a transaction that read them" => ["BEGIN", "SELECT * FROM a.t, b.t"], "in a transaction that wrote them" => ["BEGIN", "INSERT INTO a.t VALUES (1)", "INSERT INTO b.t VALUES (1)"]}.each do |moment, statements|
    it "leaves no descriptor and no lock #{moment}" do
      before = Dir.children("/dev/fd").size
      with_two_files(statements) do |database, folder|
        database.close.should eq(0)
        Dir.children("/dev/fd").size.should be <= before
        {"a", "b"}.each do |name|
          _, other = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(folder, "#{name}.db"))
          AttachedSchemaChange.run(other, "INSERT INTO t VALUES (2)").should start_with("101")
          AttachedSchemaChange.run(other, "SELECT * FROM t").should eq(%(101  ["2"]))
          other.close
        end
      end
    end
  end

  it "closes the other files and main when one cannot be closed" do
    before = Dir.children("/dev/fd").size
    with_two_files([] of String) do |database, folder|
      broken = FullDisk.new
      path = File.join(folder, "broken.db")
      file = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(broken, path), path)
      raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
      database.session.list_of_attached.unshift({"broken", file})
      AttachedSchemaChange.run(database, "CREATE TABLE broken.t(x)")
      file.pager.enter_wal_mode
      ["INSERT INTO broken.t VALUES (1)", "BEGIN", "SELECT * FROM a.t", "INSERT INTO b.t VALUES (1)"].each { |sql| AttachedSchemaChange.run(database, sql) }
      broken.full = true
      expect_raises(File::Error, "the injected fault") { database.close }
      broken.full = false
      Dir.children("/dev/fd").size.should be <= before
      {"broken" => ["1", "2"], "a" => ["2"], "b" => ["2"], "main" => ["2"]}.each do |name, rows|
        _, other = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(folder, "#{name}.db"))
        AttachedSchemaChange.run(other, "CREATE TABLE IF NOT EXISTS t(x)")
        AttachedSchemaChange.run(other, "INSERT INTO t VALUES (2)").should start_with("101")
        AttachedSchemaChange.run(other, "SELECT * FROM t").should eq("101  #{rows}")
        other.close
      end
    end
  end

  it "keeps the files usable when the close is refused" do
    with_two_files([] of String) do |database|
      _, statement = database.prepare("SELECT * FROM a.t")
      database.close.should eq(5)
      {"a", "b"}.each { |name| AttachedSchemaChange.run(database, "INSERT INTO #{name}.t VALUES (1)").should start_with("101") }
      statement.finalize_statement
      database.close.should eq(0)
    end
  end
end

# Two connections take turns with random rows and indexes on a file one of
# them has attached; what each statement answers and the file at the end
# are compared.
describe "SQLite engine: random turns of two connections on an attached file" do
  {"rollback journal" => [] of String, "WAL mode" => ["other: PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
    60.times do |seed|
      random = Random.new(seed)
      text = -> { "'#{"abcdefgh"[random.rand(8)].to_s * random.rand(1..39)}'" }
      lines = ["ATTACH 'o.db' AS aux"] + set_mode + ["CREATE TABLE aux.t(id INTEGER PRIMARY KEY, a TEXT)", "CREATE INDEX aux.i ON t(a)"]
      (1..39).each { |id| lines << "INSERT INTO aux.t VALUES (#{id}, #{text.call})" }
      24.times do
        id = random.rand(1..59)
        sql = ["INSERT OR REPLACE INTO %s VALUES (#{id}, #{text.call})", "DELETE FROM %s WHERE id = #{id}", "UPDATE %s SET a = #{text.call} WHERE id = #{id}", "SELECT count(*), sum(id) FROM %s"].sample(random)
        lines << if random.rand < 0.2
          "other: #{["CREATE INDEX IF NOT EXISTS k ON t(a, id)", "DROP INDEX IF EXISTS k", "DROP INDEX IF EXISTS i", "CREATE INDEX IF NOT EXISTS i ON t(a)", "REINDEX"].sample(random)}"
        elsif random.rand < 0.4
          "other: #{sql.sub("%s", "t")}"
        else
          sql.sub("%s", "aux.t")
        end
      end
      matches_c "#{mode}, seed #{seed}", lines
    end
  end
end
