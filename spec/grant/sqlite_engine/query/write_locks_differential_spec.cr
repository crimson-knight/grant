require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../support/sqlite_engine/reference_library"

# Which files a write statement locks, and what it does to a file its
# transaction read before another connection changed it (#506). C SQLite
# 3.51.0 starts a write on the files the statement changes and on no other
# (sqlite3BeginWriteOperation), and refuses one the transaction holds an
# older snapshot of (SQLITE_BUSY_SNAPSHOT). Each scenario runs on both
# engines, each on files of its own, a main file and an attached one.
private module WriteLocks
  alias Engine = Grant::SQLite3::Engine

  # SQLITE_BUSY_SNAPSHOT.
  BUSY_SNAPSHOT = 517

  # A line is SQL for the first connection, or, with FILE `main` or `aux`:
  # `FILE: SQL` for a second connection to that file that closes again,
  # `hold FILE: SQL` for one that stays open until `free`, for the
  # next `hold` too. `step: SQL`
  # reads one row of a statement that stays open until `reset`.
  def self.outcome(engine : Engine, directory : String, list_of_lines : Array(String)) : Array(String)
    FileUtils.mkdir_p(directory)
    files = {"main" => File.join(directory, "main.db"), "aux" => File.join(directory, "aux.db")}
    _, database = engine.open(files["main"])
    run(database, "ATTACH '#{files["aux"]}' AS aux")
    open_read = nil.as(Engine::PreparedStatement?)
    holder = nil.as(Engine::Database?)
    answers = list_of_lines.map do |line|
      verb, _, sql = line.partition(": ")
      case verb
      when "main", "aux"
        _, second = engine.open(files[verb])
        answer = run(second, sql)
        second.close
        "#{line} -> #{answer}"
      when "hold main", "hold aux"
        second = holder ||= engine.open(files[verb.lchop("hold ")])[1]
        "#{line} -> #{run(second, sql)}"
      when "free"
        holder.try(&.close)
        holder = nil
        line
      when "step"
        _, statement = database.prepare(sql)
        open_read = statement
        "#{line} -> #{statement.step}"
      when "reset" then "#{line} -> #{open_read.try(&.reset)}"
      else              "#{line} -> #{run(database, line)}"
      end
    end
    open_read.try(&.finalize_statement)
    holder.try(&.close)
    database.close
    answers + files.values.flat_map { |file| contents_of(file) }
  end

  # What C reads from *file* once every connection is closed.
  private def self.contents_of(file : String) : Array(String)
    _, reader = Engine::LibSQLite3Engine.new.open(file)
    contents = {"PRAGMA integrity_check", "SELECT name FROM sqlite_schema ORDER BY name", "SELECT * FROM t"}.map { |sql| "#{File.basename(file)}: #{sql} -> #{run(reader, sql)}" }
    reader.close
    contents.to_a
  end

  private def self.run(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    rows = [] of String
    if code == Engine::OK_CODE
      while (code = statement.step) == Engine::ROW_CODE
        rows << (0...statement.column_count).join('|') { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
      end
    end
    message = code == Engine::DONE_CODE ? "" : "#{database.error_message}#{" (snapshot)" if database.extended_error_code == BUSY_SNAPSHOT}"
    statement.finalize_statement
    "#{code} #{message} #{rows}"
  end
end

private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    work = File.join(Dir.tempdir, "grant-write-locks-#{Random::Secure.hex(6)}")
    begin
      expected = WriteLocks.outcome(Grant::SQLite3::Engine::LibSQLite3Engine.new, File.join(work, "c"), list_of_lines)
      WriteLocks.outcome(Grant::SQLite3::Engine::GrantEngine.new, File.join(work, "grant"), list_of_lines).should eq(expected)
    ensure
      FileUtils.rm_rf(work)
    end
  end
end

# A table t with one row in each file, a TEMP table, and TEMP triggers that
# write the other file.
private SETUP = [
  "CREATE TABLE main.t(id INTEGER PRIMARY KEY, q)", "INSERT INTO main.t VALUES (1, 10)", "CREATE TABLE main.fired(a)",
  "CREATE TABLE aux.t(id INTEGER PRIMARY KEY, q)", "INSERT INTO aux.t VALUES (1, 10)", "CREATE TABLE aux.fires(a)",
  "CREATE TABLE aux.parent(id INTEGER PRIMARY KEY)", "CREATE TABLE aux.child(a REFERENCES parent ON DELETE CASCADE)",
  "CREATE TEMP TABLE scratch(a)",
  "main: CREATE VIEW shown AS SELECT * FROM t", "main: CREATE TRIGGER instead INSTEAD OF INSERT ON shown BEGIN INSERT INTO t VALUES (new.id, new.q); END",
  "CREATE TEMP TRIGGER across AFTER INSERT ON aux.fires BEGIN INSERT INTO main.fired VALUES (new.a); END",
]
private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
# Written with FILE for the file under test.
private WRITES = [
  "UPDATE FILE.t SET q = 11", "INSERT INTO FILE.t VALUES (2, 20)", "DELETE FROM FILE.t", "UPDATE FILE.t SET q = 11 WHERE id = 5",
  "CREATE TABLE FILE.made(a)", "ALTER TABLE FILE.t ADD COLUMN r", "CREATE INDEX FILE.i ON t(q)", "DROP TABLE FILE.t", "REINDEX FILE.t", "ANALYZE FILE.t",
  "INSERT INTO FILE.t SELECT id + 5, q FROM main.t UNION ALL SELECT id + 6, q FROM aux.t",
]
private WRITES_ELSEWHERE = [
  "INSERT INTO temp.scratch VALUES (1)", "CREATE TEMP TABLE made(a)", "INSERT INTO aux.fires VALUES (3)", "INSERT INTO main.shown VALUES (4, 40)",
  "DELETE FROM aux.parent", "ANALYZE", "REINDEX", "SAVEPOINT s", "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "PRAGMA main.user_version = 3",
]

describe "SQLite engine: a write to a file its transaction read before another connection changed it" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"main", "aux"}.each do |file|
      read = "SELECT * FROM #{file}.t"
      theirs = "#{file}: UPDATE t SET q = 100"
      (WRITES.flat_map { |sql| [sql.gsub("FILE", "main"), sql.gsub("FILE", "aux")] } + WRITES_ELSEWHERE).each do |sql|
        next if sql.starts_with?("BEGIN")
        matches_c "#{mode}, #{file} read in a transaction: #{sql}", SETUP + set_mode + ["BEGIN", read, theirs, sql, read, "COMMIT", "ROLLBACK", read]
      end
      {"main", "aux"}.each do |written|
        write = "UPDATE #{written}.t SET q = 11"
        matches_c "#{mode}, #{file} read by an open statement: #{write}", SETUP + set_mode + ["step: #{read}", theirs, write, "reset", write, read]
        matches_c "#{mode}, #{file} not read yet: #{write}", SETUP + set_mode + ["BEGIN", "SELECT * FROM temp.scratch", theirs, write, "COMMIT", read]
        matches_c "#{mode}, #{file} read after BEGIN IMMEDIATE: #{write}", SETUP + set_mode + ["BEGIN IMMEDIATE", read, theirs, write, "COMMIT", read]
        matches_c "#{mode}, #{file} read, refused, and tried again after ROLLBACK: #{write}", SETUP + set_mode + ["BEGIN", read, theirs, write, "ROLLBACK", "BEGIN", read, write, "COMMIT", read]
      end
    end
  end
end

describe "SQLite engine: the files a write statement locks" do
  JOURNAL_MODES.each do |mode, set_mode|
    (WRITES.flat_map { |sql| [sql.gsub("FILE", "main"), sql.gsub("FILE", "aux")] } + WRITES_ELSEWHERE).each do |sql|
      {"main", "aux"}.each do |file|
        matches_c "#{mode}, #{file} locked by another connection: #{sql}", SETUP + set_mode + ["hold #{file}: BEGIN IMMEDIATE", sql, "free", "ROLLBACK"]
      end
      begin_first = sql.starts_with?("BEGIN") ? [] of String : ["BEGIN"]
      matches_c "#{mode}, other connections write after it: #{sql}", SETUP + set_mode + begin_first + [sql, "main: UPDATE t SET q = 100", "aux: UPDATE t SET q = 100", "COMMIT"]
    end
  end
end

describe "SQLite engine: which files count as read by a transaction or by an open statement" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"main" => "aux", "aux" => "main"}.each do |file, other|
      theirs = "#{file}: UPDATE t SET q = 100"
      write = "UPDATE #{file}.t SET q = q + 1"
      # Each runs before the other connection's write. Some of them read *file*
      # and some do not.
      {
        "the other file"                       => "SELECT * FROM #{other}.t",
        "no table"                             => "SELECT 1",
        "a table-valued function"              => "SELECT value FROM json_each('[1]')",
        "a PRAGMA function"                    => "SELECT name FROM pragma_table_info('t')",
        "a PRAGMA of a table"                  => "PRAGMA table_info(t)",
        "the schema table"                     => "SELECT count(*) > 0 FROM #{file}.sqlite_schema",
        "an INSERT that reads it"              => "INSERT INTO #{other}.t SELECT id + 5, q FROM #{file}.t",
        "an INSERT that fails after it"        => "INSERT INTO #{other}.t SELECT id, q FROM #{file}.t",
        "a TEMP trigger that reads it"         => "INSERT INTO #{file == "aux" ? "main.fired" : "aux.fires"} VALUES (5)",
        "a TEMP trigger that does not fire"    => "DELETE FROM #{file == "aux" ? "main.fired" : "aux.fires"}",
        "an INSERT into TEMP that reads it"    => "INSERT INTO temp.scratch SELECT q FROM #{file}.t",
        "an UPDATE of it that changes nothing" => "UPDATE #{file}.t SET q = 1 WHERE 0",
      }.each do |what, first|
        triggers = ["CREATE TEMP TRIGGER reads_aux AFTER INSERT ON main.fired BEGIN INSERT INTO scratch SELECT count(*) FROM aux.t; END",
                    "CREATE TEMP TRIGGER reads_main AFTER INSERT ON aux.fires BEGIN INSERT INTO scratch SELECT count(*) FROM main.t; END"]
        matches_c "#{mode}, #{file} written after #{what}", SETUP + triggers + set_mode + ["BEGIN", first, theirs, write, "SELECT * FROM #{file}.t", "COMMIT"]
      end
      matches_c "#{mode}, #{file} written while a statement reads the other file", SETUP + set_mode + ["step: SELECT * FROM #{other}.t", theirs, write, "reset"]
      matches_c "#{mode}, #{file} written while a statement reads no table", SETUP + set_mode + ["step: VALUES (1), (2)", theirs, write, "reset"]
      {"BEGIN IMMEDIATE", "BEGIN EXCLUSIVE"}.each do |begin_theirs|
        hold = ["hold #{file}: #{begin_theirs}"]
        matches_c "#{mode}, #{begin_theirs} of #{file} elsewhere while only the other file is used", SETUP + set_mode + hold + ["SELECT * FROM #{other}.t", "UPDATE #{other}.t SET q = 5", "BEGIN", "SELECT * FROM #{other}.t", "INSERT INTO #{other}.t VALUES (9, 9)", "COMMIT", "free"]
        matches_c "#{mode}, #{begin_theirs} of #{file} elsewhere refuses a write that reads the other file, which is written later", SETUP + set_mode + ["BEGIN"] + hold + ["INSERT INTO #{file}.t SELECT id + 5, q FROM #{other}.t", "#{other}: UPDATE t SET q = 100", "UPDATE #{other}.t SET q = q + 1", "free", write, "COMMIT"]
      end
      matches_c "#{mode}, #{file} locked elsewhere: BEGIN IMMEDIATE leaves no lock behind", SETUP + set_mode + ["hold #{file}: BEGIN IMMEDIATE", "BEGIN IMMEDIATE", "#{other}: UPDATE t SET q = 100", "free", "BEGIN EXCLUSIVE", "#{file}: UPDATE t SET q = 100", "#{file}: SELECT * FROM t", "COMMIT"]
    end
  end
end

describe "SQLite engine: savepoints of a transaction whose files join one by one" do
  orders = [["main", "aux", "temp"], ["aux", "main", "temp"], ["temp", "aux", "main"]]
  orders.each do |order|
    writes = order.map { |file| file == "temp" ? "INSERT INTO temp.scratch VALUES (1)" : "UPDATE #{file}.t SET q = q + 1" }
    reads = ["SELECT * FROM main.t", "SELECT * FROM aux.t", "SELECT * FROM temp.scratch"]
    matches_c "#{order.join(", ")}: ROLLBACK TO each savepoint", SETUP + ["SAVEPOINT a", writes[0], "SAVEPOINT b", writes[1], "SAVEPOINT c", writes[2]] + reads + ["ROLLBACK TO c"] + reads + ["ROLLBACK TO b"] + reads + ["ROLLBACK TO a"] + reads + [writes[2], writes[1], "RELEASE a"] + reads
    matches_c "#{order.join(", ")}: RELEASE, then ROLLBACK TO the first", SETUP + ["BEGIN", "SAVEPOINT a", writes[0], "SAVEPOINT b", writes[1], writes[2], "RELEASE b"] + reads + ["ROLLBACK TO a"] + reads + [writes[1], "COMMIT"] + reads
    matches_c "#{order.join(", ")}: a failed statement is undone alone", SETUP + ["BEGIN", writes[0], "INSERT INTO aux.t VALUES (7, 7), (1, 1)", writes[1], "INSERT INTO main.t VALUES (7, 7), (1, 1)"] + reads + ["ROLLBACK"] + reads
  end
end

describe "SQLite engine: COMMIT of several files while another connection reads one" do
  JOURNAL_MODES.each do |mode, set_mode|
    {"main", "aux"}.each do |file|
      reader = ["hold #{file}: BEGIN", "hold #{file}: SELECT * FROM t"]
      both = ["UPDATE main.t SET q = 11", "UPDATE aux.t SET q = 11"]
      seen = ["main: SELECT * FROM t", "aux: SELECT * FROM t"]
      matches_c "#{mode}, #{file} read by it: COMMIT, then COMMIT again", SETUP + set_mode + reader + ["BEGIN"] + both + ["COMMIT"] + seen + ["free", "COMMIT"] + seen
      matches_c "#{mode}, #{file} read by it: COMMIT, then ROLLBACK", SETUP + set_mode + reader + ["BEGIN"] + both + ["COMMIT", "ROLLBACK"] + seen
      matches_c "#{mode}, #{file} read by it: one statement that writes both", SETUP + set_mode + reader + ["INSERT INTO aux.fires VALUES (3)", "free", "SELECT * FROM aux.fires", "SELECT * FROM main.fired"]
    end
  end
end

describe Grant::SQLiteEngine::Query::PreparedQuery do
  describe "#list_of_files_written" do
    setup = [
      "ATTACH ':memory:' AS aux", "CREATE TABLE main.t(id INTEGER PRIMARY KEY, q)", "CREATE TABLE main.u(id)", "CREATE INDEX main.i ON t(q)",
      "CREATE TABLE aux.t(id INTEGER PRIMARY KEY, q UNIQUE)", "CREATE TABLE aux.child(a REFERENCES t ON DELETE CASCADE)", "CREATE TABLE aux.log(a)", "CREATE TEMP TABLE scratch(a)",
    ]
    list_of_files = ->(more : Array(String), sql : String) do
      session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(
        Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")))
      (setup + more).each { |line| session.prepare(line).step }
      session.prepare(sql).list_of_files_written.map { |file| session.schema_name_of(file) }
    end
    {
      "SELECT * FROM aux.t"                                    => [] of String,
      "BEGIN IMMEDIATE"                                        => [] of String,
      "PRAGMA foreign_keys = ON"                               => [] of String,
      "INSERT INTO t VALUES (1, 2)"                            => ["main"],
      "INSERT INTO aux.t SELECT * FROM main.t"                 => ["aux"],
      "UPDATE aux.t SET q = 1 WHERE 0"                         => ["aux"],
      "DELETE FROM scratch"                                    => ["temp"],
      "CREATE TABLE aux.made(a)"                               => ["temp", "aux"],
      "CREATE TEMP TABLE made(a)"                              => ["temp"],
      "CREATE INDEX aux.j ON t(id)"                            => ["temp", "aux"],
      "DROP TABLE log"                                         => ["temp", "aux"],
      "DROP TABLE nosuch"                                      => ["temp"],
      "ALTER TABLE log RENAME TO log2"                         => ["temp", "aux"],
      "CREATE VIEW v AS SELECT 1"                              => ["main", "temp"],
      "CREATE TRIGGER g AFTER INSERT ON t BEGIN SELECT 1; END" => ["main", "temp"],
      "REINDEX aux.t"                                          => ["aux"],
      "REINDEX main.i"                                         => ["main"],
      "REINDEX"                                                => ["main", "aux"],
      "ANALYZE aux.t"                                          => ["aux"],
      "ANALYZE"                                                => ["main", "aux"],
    }.each do |sql, expected|
      it "is #{expected} for #{sql}" { list_of_files.call([] of String, sql).should eq(expected) }
    end
    across = "CREATE TEMP TRIGGER across AFTER INSERT ON main.t BEGIN INSERT INTO log VALUES (new.id); END"
    {
      "INSERT INTO t VALUES (1, 2)" => ["main", "aux"], "UPDATE t SET q = 1" => ["main"], "DELETE FROM t" => ["main"], "INSERT INTO u VALUES (1)" => ["main"],
    }.each do |sql, expected|
      it "is #{expected} for #{sql} with a TEMP trigger that writes aux" { list_of_files.call([across], sql).should eq(expected) }
    end
    it "follows a trigger to the triggers of the tables it writes" do
      more = [across, "CREATE TRIGGER main.first AFTER DELETE ON u BEGIN INSERT INTO t VALUES (old.id, 0); END"]
      list_of_files.call(more, "DELETE FROM u").should eq(["main", "aux"])
    end
    it "follows a foreign key action only while they are enforced" do
      more = ["CREATE TEMP TRIGGER gone AFTER DELETE ON aux.child BEGIN INSERT INTO u VALUES (old.a); END"]
      list_of_files.call(more, "DELETE FROM aux.t").should eq(["aux"])
      list_of_files.call(["PRAGMA foreign_keys = ON"] + more, "DELETE FROM aux.t").should eq(["main", "aux"])
    end
    it "follows an UPDATE OF trigger only for its columns" do
      more = ["CREATE TEMP TRIGGER moved AFTER UPDATE OF q ON main.t BEGIN INSERT INTO log VALUES (new.id); END"]
      list_of_files.call(more, "UPDATE t SET q = 1").should eq(["main", "aux"])
      list_of_files.call(more, "UPDATE t SET id = 1").should eq(["main"])
    end
  end
end
