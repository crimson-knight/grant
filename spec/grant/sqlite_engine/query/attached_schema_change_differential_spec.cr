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
  # until `free`, `prepare: SQL`, `bind: TEXT`, `run` and `step` for one prepared
  # statement, `reset` for its end.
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
        prepared = code == Engine::OK_CODE ? statement : nil
        code == Engine::OK_CODE ? "prepared" : "#{code} #{database.error_message}"
      when "bind"  then prepared.try(&.bind_text(1, sql)).to_s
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

# With *known_issue* the engine is known to answer otherwise, and the example
# waits for that issue.
private def matches_c(description : String, list_of_lines : Array(String), known_issue : UInt32? = nil) : Nil
  if known_issue
    pending "#{description} (##{known_issue})"
    return
  end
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
  # The planner's statistics and PRAGMA optimize read files that the statement
  # does not name. The file is attached anew, so nothing of it is cached.
  analyzed = ["CREATE INDEX aux.i ON t(a)", "CREATE INDEX main.j ON z(a)", "INSERT INTO main.z VALUES ('t'), ('nosuch')", "ANALYZE"]
  statistics_readers = [
    "SELECT * FROM main.z WHERE a = 't'", "SELECT * FROM aux.t WHERE a = 1", "SELECT * FROM main.z, aux.t WHERE z.a = t.b", "UPDATE main.z SET a = 5 WHERE a = 't'", "UPDATE aux.t SET b = 5 WHERE a = 1",
    "INSERT INTO main.z SELECT b FROM aux.t WHERE a > 1", "ANALYZE", "ANALYZE aux.t", "ANALYZE main.z", "REINDEX", "PRAGMA optimize", "PRAGMA aux.optimize", "PRAGMA main.optimize", "PRAGMA optimize(-1)", "PRAGMA optimize(0x10003)", "PRAGMA optimize(1)",
    "SELECT * FROM pragma_optimize", "SELECT * FROM pragma_optimize('1')", "SELECT * FROM pragma_optimize('2')", "SELECT z.a, f.* FROM main.z, pragma_foreign_key_check(z.a) AS f WHERE z.a = 't'", "SELECT f.* FROM pragma_foreign_key_check('t') AS f", "SELECT z.a, i.* FROM main.z, pragma_table_info(z.a) AS i", "VACUUM aux",
  ]
  {"a rollback journal" => SETUP, "WAL mode" => SETUP + ["other: PRAGMA journal_mode = WAL"]}.each do |mode, setup|
    statistics_readers.each do |sql|
      grown = "other: INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 3 UNION ALL SELECT i + 1 FROM n WHERE i < 99) SELECT i, i FROM n"
      anew = ["DETACH aux", "ATTACH 'o.db' AS aux"]
      after = ["SELECT * FROM aux.sqlite_stat1", "SELECT * FROM main.sqlite_stat1"]
      matches_c "#{mode}, statistics in each file: #{sql}", setup + analyzed + anew + [sql, grown, sql] + after
      # VACUUM has nothing to do here and is not refused, and C locks a file
      # for writing just to list what to analyze.
      next if sql.starts_with?(/VACUUM|PRAGMA optimize\((-1|0x10003)/)
      matches_c "#{mode}, statistics in each file, in a transaction: #{sql}", setup + analyzed + anew + ["BEGIN", sql, grown, sql, "COMMIT"] + after
      matches_c "#{mode}, statistics in each file, another connection has it locked: #{sql}", setup + analyzed + ["SELECT * FROM aux.t WHERE a = 1", "hold: BEGIN EXCLUSIVE", sql, "free", sql] + after
    end
    broken = ["CREATE TABLE aux.child(a REFERENCES t(a))", "INSERT INTO aux.child VALUES (77)", "CREATE UNIQUE INDEX aux.k ON t(a)", "INSERT INTO main.z VALUES ('child')", "DETACH aux", "ATTACH 'o.db' AS aux"]
    matches_c "#{mode}, checks the foreign keys of a table that a column names", setup + broken + ["SELECT z.a, f.* FROM main.z, pragma_foreign_key_check(z.a) AS f", "other: INSERT INTO child VALUES (78)", "SELECT z.a, f.* FROM main.z, pragma_foreign_key_check(z.a) AS f"]
    # An argument that only the run knows, with and without the schema.
    {"a column" => "z.a", "an expression" => "z.a || ''", "a constant expression" => "'ch' || 'ild'", "a bound value" => "?"}.each do |kind, argument|
      {"" => argument, " and a schema" => "#{argument}, 'aux'"}.each do |with_schema, arguments|
        reader = ["prepare: SELECT z.a, f.* FROM main.z, pragma_foreign_key_check(#{arguments}) AS f WHERE z.a = 'child'", "bind: child", "run"]
        changes = ["other: INSERT INTO child VALUES (78)", "run", "other: CREATE TABLE later(b)", "other: INSERT INTO child VALUES (79)", "run"] +
                  ["other: DROP TABLE child", "other: CREATE TABLE on_its_page(b)", "other: CREATE TABLE child(b, a REFERENCES t(a))", "other: INSERT INTO child VALUES (1, 80)", "run"]
        matches_c "#{mode}, checks the foreign keys of a table named by #{kind}#{with_schema}", setup + broken + reader + changes
        matches_c "#{mode}, checks them in a transaction, named by #{kind}#{with_schema}", setup + broken + ["BEGIN"] + reader + ["other: INSERT INTO child VALUES (78)", "COMMIT"] + changes
      end
    end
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

# Every kind of statement that reads a table, or compiles a query only when it
# runs, with the table in the file FROM and everything it writes in TO.
private READERS_SETUP = [
  "CREATE TABLE TO.k(a INTEGER PRIMARY KEY, b)", "INSERT INTO TO.k VALUES (1, 1), (2, 2)", "CREATE TABLE TO.log(a)", "CREATE TABLE TO.fires(a)", "CREATE TABLE TO.when_fires(a)",
  "CREATE INDEX FROM.old ON t(a)", "CREATE TABLE TO.elder(id INTEGER PRIMARY KEY)", "CREATE TABLE TO.younger(a REFERENCES elder ON DELETE CASCADE)", "INSERT INTO TO.elder VALUES (1)", "INSERT INTO TO.younger VALUES (1)",
  "CREATE TEMP TRIGGER copies AFTER INSERT ON TO.fires BEGIN INSERT INTO log SELECT b FROM FROM.t; END",
  "CREATE TEMP TRIGGER asks AFTER INSERT ON TO.when_fires WHEN (SELECT count(*) FROM FROM.t) > 1 BEGIN INSERT INTO log VALUES (new.a); END",
  "CREATE TEMP TRIGGER cascades AFTER DELETE ON TO.younger BEGIN INSERT INTO log SELECT a FROM FROM.t; END",
  "CREATE TEMP TRIGGER replaces AFTER DELETE ON TO.k BEGIN INSERT INTO log SELECT max(a) FROM FROM.t; END",
  "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON",
]
private READERS = [
  "CREATE TABLE TO.copy AS SELECT * FROM FROM.t", "CREATE TABLE IF NOT EXISTS TO.copy AS SELECT * FROM FROM.t",
  "CREATE TABLE TO.copy AS WITH w AS (SELECT * FROM FROM.t) SELECT max(b) AS m FROM w", "CREATE TABLE TO.copy AS SELECT (SELECT max(b) FROM FROM.t) AS m",
  "WITH w AS (SELECT * FROM FROM.t) SELECT * FROM w, w AS x", "SELECT * FROM FROM.t WHERE a > 0 ORDER BY a",
  "INSERT INTO TO.k VALUES (1, 5) ON CONFLICT(a) DO UPDATE SET b = (SELECT max(b) FROM FROM.t)",
  "INSERT INTO TO.k VALUES (1, 5) ON CONFLICT(a) DO UPDATE SET b = excluded.b WHERE EXISTS (SELECT 1 FROM FROM.t)",
  # No row conflicts, and C still locks the file DO UPDATE names.
  "INSERT INTO TO.k VALUES (77, 5) ON CONFLICT(a) DO UPDATE SET b = (SELECT max(b) FROM FROM.t)",
  "INSERT INTO TO.k VALUES (5, 5) RETURNING (SELECT max(b) FROM FROM.t)", "UPDATE TO.k SET b = 6 RETURNING (SELECT max(b) FROM FROM.t)", "DELETE FROM TO.k RETURNING (SELECT max(b) FROM FROM.t)",
  "INSERT INTO TO.log SELECT b FROM FROM.t", "UPDATE TO.k SET b = (SELECT max(b) FROM FROM.t)", "UPDATE TO.k SET b = t.b FROM FROM.t WHERE t.a = k.a", "DELETE FROM TO.k WHERE a IN (SELECT a FROM FROM.t)",
  "INSERT INTO TO.fires VALUES (1)", "INSERT INTO TO.when_fires VALUES (1)", "DELETE FROM TO.elder", "REPLACE INTO TO.k VALUES (1, 9)", "DROP TABLE TO.elder",
  "CREATE INDEX FROM.i ON t(a, b)", "ALTER TABLE FROM.t ADD COLUMN c INT NOT NULL DEFAULT 1 CHECK (c > 0)", "ALTER TABLE FROM.t RENAME COLUMN b TO d", "ALTER TABLE FROM.t RENAME TO renamed",
  "ATTACH (SELECT ':memory:' FROM FROM.t) AS third",
]

# Those for which C names a missing table when they are prepared and the engine
# when they run (#271).
private TOLD_AT_THE_RUN = /\A(CREATE INDEX|ALTER|DROP|REPLACE)|DO UPDATE|elder/

describe "SQLite engine: a statement that reads a table of another file than it writes" do
  # The main file read by a statement that writes TEMP tables needs no
  # attached file; there the other connection never changes it.
  {"an attached file" => {"aux", "main"}, "main" => {"main", "temp"}, "main with nothing attached" => {"main", "temp"}, "main into an attached file" => {"main", "aux"}, "an attached file into TEMP" => {"aux", "temp"}}.each do |source, (from, to)|
    placed = ->(lines : Array(String)) { lines.map(&.gsub("FROM.", "#{from}.").gsub("TO.", "#{to}.")) }
    base = from == "aux" ? SETUP : ["CREATE TABLE main.t(a, b)", "INSERT INTO main.t VALUES (1, 1), (2, 2)"]
    base = ["ATTACH 'o.db' AS aux"] + base if source.starts_with?("main") && !source.ends_with?("nothing attached")
    # The engine has no views in an attached file (#542).
    view = "CREATE VIEW main.shown AS SELECT a FROM t"
    views = from == "aux" ? [] of String : ["CREATE TABLE TO.copy AS SELECT * FROM shown", "SELECT * FROM shown"]
    {"a rollback journal" => [] of String, "WAL mode" => [from == "aux" ? "other: PRAGMA journal_mode = WAL" : "PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
      anew = from == "aux" ? ["DETACH aux", "ATTACH 'o.db' AS aux"] : [] of String
      # The triggers are made last: they name the file.
      setup = base + (from == "aux" ? [] of String : [view]) + set_mode + anew + placed.call(READERS_SETUP)
      after = placed.call(["SELECT * FROM TO.log", "SELECT * FROM TO.k", "SELECT * FROM TO.copy", "SELECT * FROM FROM.t"])
      placed.call(READERS + views).each do |sql|
        matches_c "#{source}, #{mode}, nothing else going on: #{sql}", setup + [sql] + after
        # C names the schema in the error of a second run (#271).
        once = sql.matches?(/DROP TABLE|RENAME TO/)
        matches_c "#{source}, #{mode}, run #{once ? "when it was prepared before" : "twice"}: #{sql}", setup + ["prepare: #{sql}", "run"] + (once ? [] of String : ["run"]) + after
        # The connection's own changes, before and after they are undone.
        {"makes the table again" => ["DROP TABLE FROM.t", "CREATE TABLE FROM.on_its_page(b)", "CREATE TABLE FROM.t(b, a)", "INSERT INTO FROM.t VALUES (7, 8)"], "drops the table" => ["DROP TABLE FROM.t"], "adds an index" => ["CREATE UNIQUE INDEX FROM.own ON t(a)"], "drops an index" => ["DROP INDEX FROM.old"], "adds a column" => ["ALTER TABLE FROM.t ADD COLUMN extra DEFAULT 5"]}.each do |change, lines|
          # The engine names the missing table without its schema, and leaves a
          # DO UPDATE that does not compile until a row conflicts (#271).
          next if change == "drops the table" && sql.matches?(/\AALTER|VALUES \(77, 5\)/)
          own = placed.call(lines)
          matches_c "#{source}, #{mode}, after it #{change} itself: #{sql}", setup + ["prepare: #{sql}", "BEGIN"] + own + ["run", "ROLLBACK", "run"] + after
          matches_c "#{source}, #{mode}, after it #{change} itself, then ROLLBACK TO: #{sql}", setup + ["prepare: #{sql}", "BEGIN", "SAVEPOINT s"] + own + ["run", "ROLLBACK TO s", "run", "COMMIT"] + after
          next if change == "drops the table" && sql.matches?(TOLD_AT_THE_RUN)
          matches_c "#{source}, #{mode}, prepared after it #{change} itself, then ROLLBACK TO: #{sql}", setup + ["BEGIN", "SAVEPOINT s"] + own + ["prepare: #{sql}", "ROLLBACK TO s", "run", "COMMIT"] + after
        end
        next unless from == "aux"
        theirs = "other: INSERT INTO t VALUES (3, 3)"
        matches_c "#{source}, #{mode}, in a transaction: #{sql}", setup + ["BEGIN", sql, theirs] + (once ? [] of String : [sql]) + ["UPDATE aux.t SET a = a + 1", "COMMIT", theirs] + after
        matches_c "#{source}, #{mode}, then DETACH in the transaction: #{sql}", setup + ["BEGIN", sql, "DETACH aux", "COMMIT", "DETACH aux"]
        matches_c "#{source}, #{mode}, with its pages read before another connection changed them: #{sql}", setup + ["SELECT * FROM aux.t", "other: UPDATE t SET b = 'theirs'", sql] + after
        matches_c "#{source}, #{mode}, after another connection changed the rows: #{sql}", setup + ["SELECT * FROM aux.t", "prepare: #{sql}", theirs, "run"] + after
        matches_c "#{source}, #{mode}, after another connection changed the schema: #{sql}", setup + ["SELECT * FROM aux.t", "prepare: #{sql}", "other: DROP TABLE t", "other: CREATE TABLE other(b)", "other: CREATE TABLE t(b, a)", theirs, "run"] + after
        matches_c "#{source}, #{mode}, another connection has it locked: #{sql}", setup + ["SELECT * FROM aux.t", "hold: BEGIN EXCLUSIVE", sql, "free"] + (once ? [] of String : [sql]) + after
      end
    end
  end
end

describe "SQLite engine: CREATE TEMP TRIGGER on a table another connection dropped" do
  {"a rollback journal" => [] of String, "WAL mode" => ["other: PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
    # C makes a trigger on the table that is gone (#545).
    it "is refused, leaves nothing in TEMP and locks nothing, #{mode}" do
      directory = File.join(Dir.tempdir, "grant-trigger-#{Random::Secure.hex(6)}")
      lines = SETUP + set_mode + ["DETACH aux", "ATTACH 'o.db' AS aux", "SELECT * FROM aux.t", "other: DROP TABLE t", "CREATE TEMP TRIGGER made AFTER INSERT ON aux.t BEGIN INSERT INTO z VALUES (60); END",
                                  "SELECT count(*) FROM temp.sqlite_schema", "other: CREATE TABLE t(a)", "INSERT INTO aux.t VALUES (1)", "SELECT count(*) FROM main.z"]
      begin
        answers = AttachedSchemaChange.outcome(Grant::SQLite3::Engine::GrantEngine.new, directory, lines)
        answers[lines.index!("other: DROP TABLE t") + 1, 5].should eq(["1 no such table: aux.t []", "101  [\"0\"]", "101  []", "101  []", "101  [\"0\"]"])
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end
end

describe "SQLite engine: counting the schema table of a database that has nothing yet" do
  {"main" => [] of String, "aux" => ["ATTACH 'o.db' AS aux"], "third" => ["ATTACH ':memory:' AS third"], "temp" => ["CREATE TEMP TABLE scratch(a)", "DROP TABLE scratch"]}.each do |schema, lines|
    counts = ["SELECT count(*) FROM #{schema}.sqlite_schema", "SELECT count(*) + 1 FROM #{schema}.sqlite_master", "SELECT name FROM #{schema}.sqlite_schema"]
    matches_c "#{schema}, empty", lines + counts
    matches_c "#{schema}, after a refused statement and its first table", lines + ["CREATE TABLE #{schema}.t(a, a)"] + counts + ["CREATE TABLE #{schema}.t(a)"] + counts
  end
end

# Both look a name up before their own lock on its file, or without one.
describe "SQLite engine: REINDEX and CREATE TRIGGER after another connection changed what they name" do
  {"a rollback journal" => [] of String, "WAL mode" => ["other: PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
    setup = SETUP + ["other: CREATE INDEX named ON t(b)", "other: CREATE TABLE seen(a)"] + set_mode + ["DETACH aux", "ATTACH 'o.db' AS aux", "SELECT * FROM aux.t"]
    after = ["SELECT name FROM temp.sqlite_schema", "SELECT * FROM aux.t", "INSERT INTO aux.t(rowid) VALUES (90)", "SELECT * FROM main.z", "REINDEX aux.t", "PRAGMA aux.integrity_check"]
    {"drops the index"                    => ["other: DROP INDEX named"],
     "drops the table"                    => ["other: DROP TABLE t"],
     "makes the index on another table"   => ["other: DROP INDEX named", "other: CREATE INDEX named ON seen(a)"],
     "puts another table on its page"     => ["other: DROP TABLE t", "other: CREATE TABLE t(z, b)", "other: INSERT INTO t VALUES (7, 8)", "other: CREATE INDEX named ON t(z)"],
     "changes the rows"                   => ["other: INSERT INTO t VALUES (5, 5)"],
     "locks the file"                     => ["hold: BEGIN EXCLUSIVE"],
     "drops the index and locks the file" => ["other: DROP INDEX named", "hold: BEGIN EXCLUSIVE"]}.each do |change, lines|
      ["REINDEX aux.named", "REINDEX named", "REINDEX aux.t", "REINDEX BINARY", "REINDEX",
       "CREATE TEMP TRIGGER made AFTER INSERT ON aux.t BEGIN INSERT INTO z VALUES (60); END",
       "CREATE TEMP TRIGGER IF NOT EXISTS made AFTER INSERT ON aux.t BEGIN INSERT INTO z VALUES (60); END",
       "CREATE TRIGGER aux.made AFTER INSERT ON t BEGIN INSERT INTO seen VALUES (60); END"].each do |sql|
        # No data is wrong there; the issue has C's answers beside ours.
        known = (change == "drops the table" && sql.starts_with?("CREATE TEMP")) || (change == "drops the index and locks the file" && mode == "WAL mode" && sql.starts_with?("REINDEX")) ? 545_u32 : nil
        matches_c "it #{change}, #{mode}, between the preparation and the run: #{sql}", setup + ["prepare: #{sql}"] + lines + ["run", "free"] + after, known
        matches_c "it #{change}, #{mode}, before the statement: #{sql}", setup + lines + [sql, "free"] + after, known
        matches_c "it #{change}, #{mode}, in a transaction: #{sql}", setup + ["BEGIN", "INSERT INTO main.z VALUES (1)"] + lines + [sql, "free", "COMMIT"] + after, known
      end
    end
  end
end

# These two find out which files they read only as they run.
describe "SQLite engine: a foreign key check named by a column, and PRAGMA optimize, lock what they read" do
  {"a rollback journal" => [] of String, "WAL mode" => ["PRAGMA journal_mode = WAL", "other: PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
    setup = SETUP + ["CREATE TABLE main.named(n)", "INSERT INTO main.named VALUES ('child')", "CREATE TABLE aux.child(x REFERENCES parent(a))", "CREATE TABLE aux.parent(a INTEGER PRIMARY KEY)", "CREATE INDEX aux.by_x ON child(x)",
                     "INSERT INTO aux.child VALUES (1), (2)", "INSERT INTO aux.parent VALUES (1)"] + set_mode + ["DETACH aux", "ATTACH 'o.db' AS aux", "SELECT * FROM aux.child WHERE x > 0", "SELECT * FROM aux.parent"]
    after = ["SELECT tbl, idx, stat FROM aux.sqlite_stat1 ORDER BY 1, 2", "SELECT * FROM aux.child"]
    ["SELECT f.rowid, f.parent FROM main.named, pragma_foreign_key_check(n) AS f", "SELECT * FROM pragma_foreign_key_check('child')", "PRAGMA foreign_key_check(child)", "PRAGMA aux.foreign_key_check",
     "PRAGMA optimize", "PRAGMA optimize(0x10002)", "PRAGMA aux.optimize(0x10002)", "SELECT * FROM pragma_optimize(0x10002)", "SELECT * FROM pragma_optimize"].each do |sql|
      matches_c "#{mode}, after another connection changed cached rows: #{sql}", setup + ["other: DELETE FROM parent", "other: INSERT INTO child VALUES (3), (4)", sql] + after
      matches_c "#{mode}, while another connection has the file locked: #{sql}", setup + ["hold: BEGIN EXCLUSIVE", sql, "free", sql] + after
      matches_c "#{mode}, then another connection writes in the open transaction: #{sql}", setup + ["BEGIN", sql, "other: INSERT INTO child VALUES (5)", sql, "COMMIT", "other: INSERT INTO child VALUES (6)"] + after
      matches_c "#{mode}, then DETACH in the transaction: #{sql}", setup + ["BEGIN", sql, "DETACH aux", "COMMIT"] + after
      matches_c "#{mode}, after another connection made the table again: #{sql}", setup + ["prepare: #{sql}", "other: DROP TABLE child", "other: CREATE TABLE other(b)", "other: CREATE TABLE child(z, x REFERENCES parent(a))", "other: INSERT INTO child VALUES (9, 8)", "run"] + after, sql.in?("PRAGMA optimize", "SELECT * FROM pragma_optimize") ? 545_u32 : nil
    end
  end
end

describe "SQLite engine: the table an INSERT names when its columns are wrong" do
  tables = SETUP + ["main", "aux"].flat_map { |schema| ["CREATE TABLE #{schema}.c(a, b)", "CREATE TABLE #{schema}.fires(k)"] } + ["CREATE VIEW main.shown AS SELECT a, b FROM c", "CREATE TRIGGER main.instead INSTEAD OF INSERT ON shown BEGIN SELECT 1; END"]
  {"too few values" => " VALUES (1)", "a column it lacks" => "(nope) VALUES (1)"}.each do |fault, rest|
    ["c", "main.c", "aux.c", "shown", "main.shown"].each do |table|
      matches_c "#{fault}, outside a trigger: #{table}", tables + ["INSERT INTO #{table}#{rest}"]
    end
    {"CREATE TRIGGER main.g AFTER INSERT ON fires" => {"main.fires", ["c", "shown"]}, "CREATE TRIGGER aux.g AFTER INSERT ON fires" => {"aux.fires", ["c"]},
     "CREATE TEMP TRIGGER g AFTER INSERT ON main.fires" => {"main.fires", ["c", "shown"]}, "CREATE TEMP TRIGGER g AFTER INSERT ON aux.fires" => {"aux.fires", ["c"]}}.each do |trigger, (fires, list_of_tables)|
      list_of_tables.each do |table|
        matches_c "#{fault}, in a trigger: #{trigger} BEGIN INSERT INTO #{table}", tables + ["#{trigger} BEGIN INSERT INTO #{table}#{rest}; END", "INSERT INTO #{fires} VALUES (1)", "SELECT * FROM #{fires}"]
      end
    end
  end
end

# What a statement fires follows from two settings, which can change between
# its preparation and its run.
describe "SQLite engine: a setting changed after the statement was prepared" do
  {"a rollback journal" => [] of String, "WAL mode" => ["PRAGMA journal_mode = WAL", "other: PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
    {"writes the attached file" => "INSERT INTO aux.log VALUES (old.a)", "reads the attached file" => "INSERT INTO main.log SELECT b FROM aux.t", "reads main" => "INSERT INTO aux.log SELECT b FROM main.far", "uses only its own file" => "SELECT 1"}.each do |deed, body|
      # A body of a trigger names no schema for the table it writes.
      body = body.gsub(/INTO (aux|main)\.log/) { "INTO #{$1}_log" }
      {"recursive_triggers" => ["CREATE TEMP TRIGGER fires AFTER DELETE ON REPLACED.k BEGIN #{body}; END", "REPLACE INTO REPLACED.k VALUES (1, 'x')"],
       "foreign_keys"       => ["CREATE TEMP TRIGGER fires AFTER DELETE ON REPLACED.younger BEGIN #{body}; END", "DELETE FROM REPLACED.k"]}.each do |setting, (trigger, sql)|
        {"main", "aux"}.each do |place|
          setup = SETUP + ["CREATE TABLE main.far(b)", "INSERT INTO main.far VALUES (100)", "CREATE TABLE main.main_log(a)", "CREATE TABLE aux.aux_log(a)", "CREATE TABLE #{place}.k(a INTEGER PRIMARY KEY, b)", "CREATE TABLE #{place}.younger(a REFERENCES k ON DELETE CASCADE)",
                           "INSERT INTO #{place}.k VALUES (1, 1)", "INSERT INTO #{place}.younger VALUES (1)"] + set_mode + ["DETACH aux", "ATTACH 'o.db' AS aux", trigger.gsub("REPLACED", place)]
          sql_there = sql.gsub("REPLACED", place)
          after = ["SELECT * FROM main_log", "SELECT * FROM aux_log", "SELECT * FROM #{place}.k", "SELECT * FROM #{place}.younger"]
          title = "#{setting}, #{mode}, its trigger #{deed}"
          matches_c "#{title}, turned on: #{sql_there}", setup + ["prepare: #{sql_there}", "PRAGMA #{setting} = ON", "run"] + after
          matches_c "#{title}, turned on after BEGIN: #{sql_there}", setup + ["prepare: #{sql_there}", "BEGIN", "PRAGMA #{setting} = ON", "run", "other: INSERT INTO t VALUES (3, 3)", "COMMIT"] + after
          matches_c "#{title}, turned off: #{sql_there}", setup + ["PRAGMA #{setting} = ON", "prepare: #{sql_there}", "PRAGMA #{setting} = OFF", "BEGIN", "run", "other: INSERT INTO t VALUES (3, 3)", "COMMIT"] + after
        end
      end
    end
  end
end

describe "SQLite engine: a trigger the connection makes in the open transaction" do
  {"a rollback journal" => SETUP, "WAL mode" => SETUP + ["other: PRAGMA journal_mode = WAL"]}.each do |mode, setup|
    trigger = "CREATE TEMP TRIGGER late AFTER INSERT ON main.z BEGIN INSERT INTO seen SELECT a FROM aux.t; END"
    matches_c "#{mode}: a write prepared before it reads the trigger's file", setup + ["CREATE TABLE main.seen(a)", "DETACH aux", "ATTACH 'o.db' AS aux", "prepare: INSERT INTO main.z VALUES (1)", "BEGIN", trigger, "run", "other: INSERT INTO t VALUES (3, 3)", "ROLLBACK", "run", "SELECT * FROM main.seen", trigger, "run", "SELECT * FROM main.seen"]
  end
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

describe "SQLite engine: a foreign key check whose table is found in another file under the lock" do
  it "locks the file that has the table after another connection dropped the first one" do
    setup = ["a", "b"].flat_map { |name| ["CREATE TABLE #{name}.child(x REFERENCES gone)", "INSERT INTO #{name}.child VALUES (1)"] }
    with_two_files(setup + ["CREATE TABLE main.named(n)", "INSERT INTO main.named VALUES ('child')"]) do |database, folder|
      engine = Grant::SQLite3::Engine::GrantEngine.new
      by_another = ->(name : String, sql : String) do
        _, other = engine.open(File.join(folder, "#{name}.db"))
        AttachedSchemaChange.run(other, sql).should start_with("101")
        other.close
      end
      {"a", "b"}.each { |name| by_another.call(name, "PRAGMA journal_mode = WAL") }
      check = "SELECT f.rowid FROM main.named, pragma_foreign_key_check(n) AS f"
      {"SELECT * FROM a.child", "SELECT * FROM b.child", check}.each { |sql| AttachedSchemaChange.run(database, sql).should eq("101  [\"1\"]") }
      by_another.call("a", "DROP TABLE child")
      by_another.call("b", "INSERT INTO child VALUES (2)")
      AttachedSchemaChange.run(database, check).should eq("101  [\"1\", \"2\"]")
    end
  end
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

# The operating system's files, where one read of a page raises what the
# pager's guard against a read without a lock raises.
private class FaultyReads < Grant::SQLiteEngine::PosixFileSystem
  # The reads until the one that raises; nil for none.
  property reads_left : UInt32? = nil

  def open(path : String) : Grant::SQLiteEngine::DatabaseFile
    FileWithFaultyReads.new(path, self)
  end

  def read : Nil
    return unless left = @reads_left
    @reads_left = left > 0 ? left - 1 : nil
    raise Grant::SQLiteEngine::Error.new("internal error. #{Grant::SQLiteEngine::Pager::REPORT_FAULT}") if left == 0
  end
end

private class FileWithFaultyReads < Grant::SQLiteEngine::PosixFile
  def initialize(path : String, @file_system : FaultyReads)
    super(path)
  end

  def read_at(offset : Int64, buffer : Bytes) : Int32
    @file_system.read
    super
  end
end

# The guard's message says that the statement changed no data. Here it is
# raised when a write has changed rows of two files already.
describe "SQLite engine: an internal error in the middle of a write to several files" do
  {"a rollback journal" => "DELETE", "WAL mode" => "WAL"}.each do |mode, journal|
    {"in autocommit" => false, "in a transaction" => true}.each do |moment, in_transaction|
      ["INSERT INTO a.t VALUES (1), (2), (3), (4), (5), (6)", "INSERT INTO a.t SELECT id FROM temp.six", "UPDATE a.t SET x = x + 100", "DELETE FROM a.t"].each do |sql|
        it "undoes the statement alone, #{mode}, #{moment}: #{sql}" do
          with_two_files([] of String) do |database, folder|
            raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
            path = File.join(folder, "source.db")
            _, maker = Grant::SQLite3::Engine::GrantEngine.new.open(path)
            ["CREATE TABLE big(id INTEGER PRIMARY KEY, x)", "INSERT INTO big WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 700) SELECT i, zeroblob(900) FROM n"].each { |line| AttachedSchemaChange.run(maker, line).should start_with("101") }
            maker.close
            file_system = FaultyReads.new
            source = Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(file_system, path), path)
            database.session.list_of_attached << {"source", source}
            database.session.reset_schema
            fired = 0
            database.create_function("fired", 0) { |_| (fired += 1).to_i64.as(Grant::SQLite3::Engine::Value) }
            programs = {"INSERT" => "new.x", "UPDATE" => "old.x", "DELETE" => "old.x"}.map do |event, value|
              "CREATE TEMP TRIGGER on_#{event} AFTER #{event} ON a.t BEGIN INSERT INTO seen SELECT id FROM source.big WHERE id = #{value} * 100; UPDATE counted SET x = fired(); END"
            end
            {"a", "b", "main"}.each do |name|
              _, other = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(folder, "#{name}.db"))
              AttachedSchemaChange.run(other, "PRAGMA journal_mode = #{journal}").should eq("101  [\"#{journal.downcase}\"]")
              other.close
            end
            setup = ["CREATE TABLE b.seen(x)", "CREATE TABLE main.counted(x)", "INSERT INTO main.counted VALUES (0)", "CREATE TEMP TABLE six(id)", "INSERT INTO six VALUES (1), (2), (3), (4), (5), (6)"]
            setup << "INSERT INTO a.t VALUES (1), (2), (3), (4), (5), (6)" unless sql.starts_with?("INSERT")
            (setup + programs).each { |line| AttachedSchemaChange.run(database, line).should start_with("101") }
            {"BEGIN", "INSERT INTO b.seen VALUES ('kept')"}.each { |line| AttachedSchemaChange.run(database, line).should start_with("101") } if in_transaction
            tables = ["SELECT * FROM a.t", "SELECT * FROM b.seen", "SELECT * FROM main.counted"]
            before = tables.map { |line| AttachedSchemaChange.run(database, line) }

            # Each read of a page of the source fails once.
            changed_rows = false
            (0_u32..).each do |reads|
              fired = 0
              file_system.reads_left = reads
              answer = AttachedSchemaChange.run(database, sql)
              break if answer.starts_with?("101")
              answer.should start_with("1 internal error. This statement changed no data.")
              changed_rows ||= fired > 1
              {reads, tables.map { |line| AttachedSchemaChange.run(database, line) }}.should eq({reads, before})
            end
            file_system.reads_left = nil
            # Two rows at least had changed all three files before an error.
            changed_rows.should be_true
            AttachedSchemaChange.run(database, "COMMIT").should eq(in_transaction ? "101  []" : "1 cannot commit - no transaction is active []")
            AttachedSchemaChange.run(database, "SELECT count(*) FROM b.seen").should eq("101  [\"#{in_transaction ? 7 : 6}\"]")
            database.close.should eq(0)
            {"a", "b", "main"}.each do |name|
              _, reader = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(folder, "#{name}.db"))
              AttachedSchemaChange.run(reader, "PRAGMA integrity_check").should eq("101  [\"ok\"]")
              reader.close
            end
          end
        end
      end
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
