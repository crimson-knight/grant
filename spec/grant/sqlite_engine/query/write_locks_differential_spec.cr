require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# Which files a write statement locks, and what it does to a file its
# transaction read before another connection changed it (#506). C SQLite
# 3.51.0 starts a write on the files the statement changes and on no other
# (sqlite3BeginWriteOperation), and refuses one the transaction holds an
# older snapshot of (SQLITE_BUSY_SNAPSHOT). Each scenario runs on both
# engines, each on files of its own, a main file and an attached one.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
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

# The snapshot of an open read is older than the other connection's schema.
describe "SQLite engine: a write to a file whose schema another connection changed under an open read" do
  changes = ["aux: CREATE UNIQUE INDEX i9 ON t(q)", "aux: CREATE TABLE more(b, c)", "aux: ALTER TABLE t ADD COLUMN c DEFAULT 5", "aux: PRAGMA user_version = 7"]
  JOURNAL_MODES.each do |mode, set_mode|
    {"INSERT INTO aux.t(q) VALUES (7)", "DELETE FROM aux.t WHERE id = 1", "INSERT INTO aux.t(q) VALUES (7) RETURNING *", "UPDATE main.t SET q = 7"}.each do |write|
      after = ["SELECT * FROM aux.t", "aux: SELECT * FROM t"]
      matches_c "#{mode}, read in the transaction: #{write}", SETUP + set_mode + ["BEGIN", "SELECT * FROM aux.t"] + changes + [write, "COMMIT", "ROLLBACK", write] + after
      matches_c "#{mode}, read by a statement between two rows: #{write}", SETUP + set_mode + ["step: SELECT * FROM aux.t"] + changes + [write, "reset", write] + after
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

# ATTACH reads the schema of the file, so later statements need no lock for it.
describe "SQLite engine: ATTACH and a file another connection has locked" do
  uses = ["INSERT INTO t VALUES (2, 20)", "SELECT * FROM t", "SELECT * FROM aux.t", "UPDATE aux.t SET q = 11"]
  JOURNAL_MODES.each do |mode, set_mode|
    {"BEGIN IMMEDIATE", "BEGIN EXCLUSIVE"}.each do |lock|
      matches_c "#{mode}, #{lock} before ATTACH", SETUP + set_mode + ["DETACH aux", "hold aux: #{lock}", "attach: aux"] + uses + ["free", "attach: aux"] + uses
      matches_c "#{mode}, #{lock} after ATTACH", SETUP + set_mode + ["DETACH aux", "attach: aux", "hold aux: #{lock}"] + uses + ["free"] + uses
      matches_c "#{mode}, #{lock} after ATTACH in a transaction", SETUP + set_mode + ["DETACH aux", "BEGIN", "attach: aux", "hold aux: #{lock}"] + uses + ["free"] + uses + ["COMMIT"] + uses
    end
  end
end

describe "SQLite engine: savepoints of a transaction whose files join one by one" do
  orders = [["main", "aux", "temp"], ["aux", "main", "temp"], ["temp", "aux", "main"]]
  orders.each do |order|
    writes = order.map { |file| file == "temp" ? "INSERT INTO temp.scratch VALUES (1)" : "UPDATE #{file}.t SET q = q + 1" }
    reads = ["SELECT * FROM main.t", "SELECT * FROM aux.t", "SELECT * FROM temp.scratch"]
    matches_c "#{order.join(", ")}: ROLLBACK TO each savepoint", SETUP + ["SAVEPOINT a", writes[0], "SAVEPOINT b", writes[1], "SAVEPOINT c", writes[2]] + reads + ["ROLLBACK TO c"] + reads + ["ROLLBACK TO b"] + reads + ["ROLLBACK TO a"] + reads + [writes[2], writes[1], "RELEASE a"] + reads
    theirs = ["main: UPDATE t SET q = 100", "aux: UPDATE t SET q = 100"]
    JOURNAL_MODES.each do |mode, set_mode|
      matches_c "#{mode}, #{order.join(", ")}: the locks after ROLLBACK TO and RELEASE", SETUP + set_mode + ["SAVEPOINT a", "SAVEPOINT b", writes[0], "SAVEPOINT c", writes[1], "ROLLBACK TO b"] + theirs + reads + ["RELEASE b"] + theirs + ["ROLLBACK TO a", writes[2], "ROLLBACK TO a"] + theirs + ["RELEASE a"] + theirs + reads
    end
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
      other = file == "main" ? "aux" : "main"
      matches_c "#{mode}, #{file} read by it: COMMIT, then COMMIT again", SETUP + set_mode + reader + ["BEGIN"] + both + ["COMMIT"] + seen + ["free", "COMMIT"] + seen
      matches_c "#{mode}, #{file} read by it: COMMIT, then ROLLBACK", SETUP + set_mode + reader + ["BEGIN"] + both + ["COMMIT", "ROLLBACK"] + seen
      matches_c "#{mode}, #{file} read by it: COMMIT that changed no row", SETUP + set_mode + reader + ["BEGIN IMMEDIATE", "COMMIT"] + seen + ["ROLLBACK", "UPDATE #{file}.t SET q = 1 WHERE 0", "UPDATE #{other}.t SET q = 1"] + seen
      matches_c "#{mode}, #{file} read by it: one statement that writes both", SETUP + set_mode + reader + ["INSERT INTO aux.fires VALUES (3)", "free", "SELECT * FROM aux.fires", "SELECT * FROM main.fired"]
    end
  end
end

# Foreign keys within each file, and TEMP triggers that carry a write from
# one file to the other. Row 5 has a parent in both files, 98 and 99 in none.
private KEYS = [
  "CREATE TABLE main.elder(id INTEGER PRIMARY KEY)", "INSERT INTO main.elder VALUES (5)", "INSERT INTO aux.parent VALUES (5)",
  "CREATE TABLE main.waits_in_main(a REFERENCES elder DEFERRABLE INITIALLY DEFERRED)",
  "CREATE TABLE aux.waits_in_aux(a REFERENCES parent DEFERRABLE INITIALLY DEFERRED)",
  "CREATE TABLE main.now(a)", "CREATE TEMP TRIGGER now_in_aux AFTER INSERT ON main.now BEGIN INSERT INTO child VALUES (new.a); END",
  "CREATE TABLE main.later(a)", "CREATE TEMP TRIGGER later_in_both AFTER INSERT ON main.later BEGIN INSERT INTO waits_in_aux VALUES (new.a); INSERT INTO waits_in_main VALUES (new.a); END",
  "PRAGMA foreign_keys = ON",
]
private ROWS = ["now", "child", "later", "waits_in_aux", "waits_in_main", "fired", "elder", "parent"].map { |table| "SELECT * FROM #{table}" }

describe "SQLite engine: rows without a parent in a write to several files" do
  JOURNAL_MODES.each do |mode, set_mode|
    setup = SETUP + KEYS + set_mode
    {"now", "later"}.each do |table|
      writes = ["INSERT INTO #{table} VALUES (5)", "INSERT INTO #{table} VALUES (5), (99)"]
      matches_c "#{mode}, #{table}: refused in autocommit", setup + writes + ROWS
      matches_c "#{mode}, #{table}: refused in a transaction, then repaired", setup + ["BEGIN"] + writes + ROWS + ["COMMIT", "INSERT INTO elder VALUES (99)", "COMMIT", "INSERT INTO parent VALUES (99)", "COMMIT"] + ROWS
      matches_c "#{mode}, #{table}: refused in a transaction, then ROLLBACK", setup + ["BEGIN"] + writes + ["COMMIT", "ROLLBACK"] + ROWS + writes + ROWS
    end
    {"waits_in_main" => "waits_in_aux", "waits_in_aux" => "waits_in_main"}.each do |first, second|
      waiting = ["BEGIN", "SAVEPOINT a", "INSERT INTO #{first} VALUES (99)", "SAVEPOINT b", "INSERT INTO #{second} VALUES (98)"]
      matches_c "#{mode}, #{first} waits before #{second}: ROLLBACK TO each savepoint", setup + waiting + ["COMMIT", "ROLLBACK TO b", "COMMIT", "ROLLBACK TO a", "COMMIT"] + ROWS
      matches_c "#{mode}, #{first} waits before #{second}: ROLLBACK TO, then the parent of the other", setup + waiting + ["ROLLBACK TO b", "INSERT INTO elder VALUES (99)", "INSERT INTO parent VALUES (99)", "COMMIT"] + ROWS
      matches_c "#{mode}, #{first} waits before #{second}: RELEASE keeps the row", setup + waiting + ["RELEASE b", "COMMIT", "ROLLBACK TO a", "COMMIT"] + ROWS
      matches_c "#{mode}, #{first} waits before #{second}: ROLLBACK TO takes the repair back", setup + ["BEGIN", "INSERT INTO #{first} VALUES (99)", "SAVEPOINT a", "INSERT INTO elder VALUES (99)", "INSERT INTO parent VALUES (99)", "INSERT INTO #{second} VALUES (99)", "ROLLBACK TO a", "COMMIT", "DELETE FROM #{first}", "COMMIT"] + ROWS
    end
    {"waits_in_main" => "elder", "waits_in_aux" => "parent"}.each do |child, parent|
      matches_c "#{mode}, only the file of #{child} is written: COMMIT refused, then repaired", setup + ["BEGIN", "INSERT INTO #{child} VALUES (99)", "COMMIT", "INSERT INTO #{parent} VALUES (99)", "COMMIT"] + ROWS
    end
    {"main", "aux"}.each do |file|
      reader = ["hold #{file}: BEGIN", "hold #{file}: SELECT * FROM t"]
      writes = ["BEGIN", "UPDATE main.t SET q = 11", "UPDATE aux.t SET q = 11", "INSERT INTO later VALUES (99)", "COMMIT"]
      parents = ["INSERT INTO elder VALUES (99)", "INSERT INTO parent VALUES (99)", "COMMIT"]
      # The rows are judged before the files are locked, at each COMMIT anew.
      next matches_c("#{mode}, #{file} read by another connection: COMMIT stores the repaired rows", setup + reader + writes + parents + ROWS) if mode == "WAL"
      matches_c "#{mode}, #{file} read by another connection: COMMIT refused, then COMMIT again", setup + reader + writes + parents + ["free", "COMMIT"] + ROWS
      matches_c "#{mode}, #{file} read by another connection: COMMIT refused, then the parent goes", setup + reader + writes + parents + ["DELETE FROM parent WHERE id = 99", "free", "COMMIT", "INSERT INTO parent VALUES (99)", "COMMIT"] + ROWS
    end
    # DROP TABLE fires the triggers of the rows its foreign key actions delete.
    gone = "CREATE TEMP TRIGGER gone AFTER DELETE ON aux.child BEGIN INSERT INTO fired VALUES (old.a); END"
    refuses = "CREATE TEMP TRIGGER refuses AFTER DELETE ON aux.child BEGIN INSERT INTO fired VALUES (old.a); SELECT RAISE(ABORT, 'kept'); END"
    dropped = setup + ["INSERT INTO aux.child VALUES (5)"]
    matches_c "#{mode}: DROP TABLE of a parent writes the file of a child's trigger", dropped + [gone, "DROP TABLE aux.parent"] + ROWS
    matches_c "#{mode}: DROP TABLE of a parent waits for the file of a child's trigger", dropped + [gone, "hold main: BEGIN IMMEDIATE", "DROP TABLE aux.parent", "free"] + ROWS + ["DROP TABLE aux.parent"] + ROWS
    matches_c "#{mode}: DROP TABLE of a parent in a transaction, then ROLLBACK", dropped + [gone, "BEGIN", "DROP TABLE aux.parent"] + ROWS + ["ROLLBACK"] + ROWS
    matches_c "#{mode}: DROP TABLE of a parent refused by a child's trigger", dropped + [refuses, "DROP TABLE aux.parent"] + ROWS + ["BEGIN", "INSERT INTO fired VALUES (1)", "DROP TABLE aux.parent", "COMMIT"] + ROWS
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
    context "at the boundary" do
      it "is one file for a statement whose TEMP trigger stays in its table's file" do
        list_of_files.call(["CREATE TEMP TRIGGER near AFTER INSERT ON main.t BEGIN INSERT INTO u VALUES (new.id); END"], "INSERT INTO t VALUES (1, 2)").should eq(["main"])
      end
    end
    context "just past the boundary" do
      it "is two files once the TEMP trigger names another one" do
        list_of_files.call(["CREATE TEMP TRIGGER far AFTER INSERT ON main.t BEGIN INSERT INTO log VALUES (new.id); END"], "INSERT INTO t VALUES (1, 2)").should eq(["main", "aux"])
      end
      it "names no file for a statement that does not compile" do
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: nosuch") { list_of_files.call([] of String, "INSERT INTO nosuch VALUES (1)") }
      end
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
    it "follows the foreign key actions of a DROP TABLE only while they are enforced" do
      more = ["CREATE TEMP TRIGGER gone AFTER DELETE ON aux.child BEGIN INSERT INTO u VALUES (old.a); END"]
      list_of_files.call(more, "DROP TABLE aux.t").should eq(["temp", "aux"])
      list_of_files.call(["PRAGMA foreign_keys = ON"] + more, "DROP TABLE aux.t").should eq(["main", "temp", "aux"])
      list_of_files.call(["PRAGMA foreign_keys = ON"] + more, "DROP TABLE aux.child").should eq(["temp", "aux"])
    end
    it "follows an UPDATE OF trigger only for its columns" do
      more = ["CREATE TEMP TRIGGER moved AFTER UPDATE OF q ON main.t BEGIN INSERT INTO log VALUES (new.id); END"]
      list_of_files.call(more, "UPDATE t SET q = 1").should eq(["main", "aux"])
      list_of_files.call(more, "UPDATE t SET id = 1").should eq(["main"])
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#end_statement_read" do
    with_session = ->(block : Proc(Grant::SQLiteEngine::Query::Session, Grant::SQLiteEngine::Query::PreparedQuery, Nil)) do
      path = File.join(Dir.tempdir, "grant-statement-read-#{Random::Secure.hex(6)}.db")
      _, maker = Grant::SQLite3::Engine::GrantEngine.new.open(path)
      ["PRAGMA journal_mode = WAL", "CREATE TABLE t(q)", "INSERT INTO t VALUES (1)"].each { |sql| TwoFileScenarios.run(maker, sql).should start_with("101") }
      maker.close
      # A new connection has no page of t in its cache.
      _, database = Grant::SQLite3::Engine::GrantEngine.new.open(path)
      begin
        raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
        session = database.session
        query = session.database.pager.with_read_lock { session.prepare("SELECT * FROM t").as(Grant::SQLiteEngine::Query::PreparedQuery) }
        block.call(session, query)
      ensure
        database.close
        {"", "-wal", "-shm"}.each { |suffix| File.delete?(path + suffix) }
      end
    end

    it "gives back the lock of the statement that ends" do
      with_session.call(->(session : Grant::SQLiteEngine::Query::Session, query : Grant::SQLiteEngine::Query::PreparedQuery) do
        session.begin_statement_read(query)
        session.database.pager.reading?.should be_true
        session.end_statement_read(query)
        session.database.pager.reading?.should be_false
      end)
    end

    context "at the boundary: another statement still reads" do
      it "keeps the lock until the last one ends" do
        with_session.call(->(session : Grant::SQLiteEngine::Query::Session, query : Grant::SQLiteEngine::Query::PreparedQuery) do
          other = session.prepare("SELECT q FROM t")
          {query, other}.each { |reader| session.begin_statement_read(reader) }
          session.end_statement_read(query)
          session.database.pager.reading?.should be_true
          session.end_statement_read(other)
          session.database.pager.reading?.should be_false
        end)
      end
    end

    context "just past the boundary: a page read after the end" do
      it "is refused in WAL mode" do
        with_session.call(->(session : Grant::SQLiteEngine::Query::Session, query : Grant::SQLiteEngine::Query::PreparedQuery) do
          session.begin_statement_read(query)
          session.end_statement_read(query)
          # What an app has, without the stricter check of the specs.
          session.database.pager.requires_a_lock = false
          expect_raises(Grant::SQLiteEngine::Error, "read in WAL mode outside a read") { session.database.pager.read_page(2_u32) }
        end)
      end
    end
  end
end

describe "SQLite engine: locks after a statement that fails" do
  with_files = ->(block : Proc(Grant::SQLite3::Engine::GrantEngine::Database, String, Nil)) do
    directory = File.join(Dir.tempdir, "grant-locks-left-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(directory)
    _, database = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(directory, "main.db"))
    begin
      raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
      block.call(database, directory)
    ensure
      database.close
      FileUtils.rm_rf(directory)
    end
  end
  # Another connection's answer. In one process only Grant's own connections
  # see each other's locks.
  by_another = ->(file : String, sql : String) do
    _, other = Grant::SQLite3::Engine::GrantEngine.new.open(file)
    answer = TwoFileScenarios.run(other, sql)
    other.close
    answer
  end

  it "keeps none when preparing finds a damaged schema" do
    with_files.call(->(database : Grant::SQLite3::Engine::GrantEngine::Database, directory : String) do
      file = File.join(directory, "main.db")
      by_another.call(file, "CREATE TABLE t(q)").should start_with("101")
      whole = File.read(file)
      # The type of page 1 as a b-tree page.
      File.open(file, "r+b") { |io| io.seek(100); io.write_byte(0_u8) }
      TwoFileScenarios.run(database, "SELECT * FROM t").should contain("malformed")
      File.write(file, whole)
      by_another.call(file, "INSERT INTO t VALUES (1)").should start_with("101")
    end)
  end

  it "keeps no write lock when it refuses an auto_vacuum file under an open read" do
    pending!(SQLiteEngineReferenceLibrary.pending_reason("an auto_vacuum file")) unless SQLiteEngineReferenceLibrary.linked?
    with_files.call(->(database : Grant::SQLite3::Engine::GrantEngine::Database, directory : String) do
      file = File.join(directory, "main.db")
      _, maker = Grant::SQLite3::Engine::LibSQLite3Engine.new.open(file)
      ["PRAGMA auto_vacuum = FULL", "CREATE TABLE t(q)", "INSERT INTO t VALUES (1), (2)"].each { |sql| TwoFileScenarios.run(maker, sql).should start_with("101") }
      maker.close
      _, reader = database.prepare("SELECT q FROM t")
      reader.step.should eq(100)
      TwoFileScenarios.run(database, "INSERT INTO t VALUES (3)").should contain("auto_vacuum")
      # It gets the write lock, and is then refused for the same reason.
      by_another.call(file, "BEGIN IMMEDIATE").should contain("auto_vacuum")
      # The open SELECT still has its own lock.
      by_another.call(file, "BEGIN EXCLUSIVE").should start_with("5")
      reader.finalize_statement
      by_another.call(file, "BEGIN EXCLUSIVE").should contain("auto_vacuum")
    end)
  end

  it "gives back every file when one of them cannot stay locked" do
    with_files.call(->(database : Grant::SQLite3::Engine::GrantEngine::Database, directory : String) do
      names = {"a", "b", "c"}
      names.each do |name|
        TwoFileScenarios.run(database, "ATTACH '#{File.join(directory, name)}' AS #{name}").should start_with("101")
        TwoFileScenarios.run(database, "CREATE TABLE #{name}.t(q)").should start_with("101")
        TwoFileScenarios.run(database, "INSERT INTO #{name}.t VALUES (1)").should start_with("101")
      end
      _, reader = database.prepare("SELECT * FROM a.t, b.t, c.t")
      reader.step.should eq(100)
      TwoFileScenarios.run(database, "BEGIN").should start_with("101")
      # A write that waits gives up the SHARED lock of the open reads, and
      # another connection takes the file.
      pager = database.session.list_of_attached[1][1].pager
      pager.yield_read_lock
      _, other = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(directory, "b"))
      TwoFileScenarios.run(other, "BEGIN EXCLUSIVE").should start_with("101")
      reader.step.should eq(5)
      TwoFileScenarios.run(other, "COMMIT").should start_with("101")
      other.close
      reader.finalize_statement
      TwoFileScenarios.run(database, "ROLLBACK").should start_with("101")
      names.each { |name| by_another.call(File.join(directory, name), "INSERT INTO t VALUES (2)").should start_with("101") }
    end)
  end
end

describe "SQLite engine: a table looked up while a statement runs" do
  answer = ->(sql : String) do
    _, database = Grant::SQLite3::Engine::GrantEngine.new.open(":memory:")
    raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
    begin
      ["ATTACH ':memory:' AS a", "ATTACH ':memory:' AS b", "CREATE TABLE a.t(q)", "CREATE TABLE b.t(q)", "CREATE TABLE main.m(q)"].each { |line| TwoFileScenarios.run(database, line).should start_with("101") }
      ["a.t", "b.t", "main.m"].each { |table| TwoFileScenarios.run(database, "INSERT INTO #{table} VALUES (1)").should start_with("101") }
      session = database.session
      # Stands for a part of a statement that is compiled only when it runs.
      database.create_function("looks_up", 2) do |arguments|
        session.table(arguments[1].to_s, arguments[0].to_s)
        "found".as(Grant::SQLite3::Engine::Value)
      end
      TwoFileScenarios.run(database, sql)
    ensure
      database.close
    end
  end

  it "is found in a file that the statement has locked" do
    answer.call("SELECT looks_up('a', 't') FROM a.t").should contain("found")
    answer.call("SELECT looks_up('main', 'm') FROM main.m").should contain("found")
  end

  context "just past the boundary: a file the statement has not locked" do
    it "is refused, in an attached file and in main" do
      answer.call("SELECT looks_up('b', 't') FROM a.t").should contain("table t read in a file its statement has not locked")
      answer.call("SELECT looks_up('main', 'm') FROM a.t").should contain("table m read in a file its statement has not locked")
    end

    it "leaves a write that had stored rows with none of them, alone and in a transaction" do
      _, database = Grant::SQLite3::Engine::GrantEngine.new.open(":memory:")
      raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
      ["ATTACH ':memory:' AS a", "CREATE TABLE a.t(q)", "CREATE TABLE main.m(q)", "CREATE TABLE main.source(q)", "INSERT INTO main.source VALUES (1), (2), (3)"].each { |line| TwoFileScenarios.run(database, line).should start_with("101") }
      session = database.session
      calls = 0
      database.create_function("looks_up", 0) do |_|
        session.table("t", "a") if (calls += 1) == 3
        "found".as(Grant::SQLite3::Engine::Value)
      end
      write = "INSERT INTO main.m SELECT looks_up() FROM main.source"
      TwoFileScenarios.run(database, write).should eq("1 internal error: table t read in a file its statement has not locked. #{Grant::SQLiteEngine::Pager::REPORT_FAULT} []")
      TwoFileScenarios.run(database, "SELECT count(*) FROM m").should contain("[\"0\"]")
      ["BEGIN", "INSERT INTO main.m VALUES ('kept')"].each { |line| TwoFileScenarios.run(database, line).should start_with("101") }
      calls = 0
      TwoFileScenarios.run(database, write).should start_with("1 internal error")
      TwoFileScenarios.run(database, "COMMIT").should start_with("101")
      TwoFileScenarios.run(database, "SELECT * FROM m").should contain("[\"kept\"]")
      database.close
    end

    it "is refused although another open SELECT has that file locked" do
      _, database = Grant::SQLite3::Engine::GrantEngine.new.open(":memory:")
      raise "expected Grant's engine" unless database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
      ["ATTACH ':memory:' AS a", "CREATE TABLE a.t(q)", "INSERT INTO a.t VALUES (1), (2)", "CREATE TABLE main.m(q)", "INSERT INTO main.m VALUES (1)"].each { |line| TwoFileScenarios.run(database, line).should start_with("101") }
      session = database.session
      database.create_function("looks_up", 0) do |_|
        session.table("t", "a")
        "found".as(Grant::SQLite3::Engine::Value)
      end
      _, reader = database.prepare("SELECT q FROM a.t")
      reader.step.should eq(100)
      TwoFileScenarios.run(database, "SELECT looks_up() FROM main.m").should contain("table t read in a file its statement has not locked")
      reader.finalize_statement
      database.close
    end
  end
end

describe "SQLite engine: ORDER BY of a SELECT that gives one row (#546)" do
  {
    "no FROM"           => "SELECT 1 ORDER BY (SELECT q FROM %s.t LIMIT 1)",
    "no FROM, DISTINCT" => "SELECT DISTINCT 1 ORDER BY (SELECT q FROM %s.t LIMIT 1) DESC",
    "an aggregate"      => "SELECT count(*) FROM temp.scratch ORDER BY (SELECT q FROM %s.t LIMIT 1)",
    "two terms"         => "SELECT 1 ORDER BY 1, (SELECT q FROM %s.t LIMIT 1)",
    "an alias"          => "SELECT (SELECT q FROM %s.t LIMIT 1) AS x ORDER BY x",
    "one row of a file" => "SELECT a FROM temp.scratch ORDER BY (SELECT q FROM %s.t LIMIT 1)",
    "GROUP BY"          => "SELECT count(*) FROM temp.scratch GROUP BY a ORDER BY (SELECT q FROM %s.t LIMIT 1)",
    "a missing table"   => "SELECT 1 ORDER BY (SELECT q FROM %s.gone)",
    "a missing column"  => "SELECT 1 ORDER BY (SELECT gone FROM %s.t)",
  }.each do |name, sql|
    # C resolves such a term and never runs it, so it opens no file for it.
    # Grant locks the file as if it were read.
    if name.in?("no FROM", "no FROM, DISTINCT", "an aggregate", "two terms")
      pending "#{name}: takes no lock on the file of its ORDER BY (#546)"
      next
    end
    {"main", "aux"}.each do |file|
      select_it = sql % file
      matches_c "#{name}, #{file}: another connection writes in the transaction", SETUP + ["BEGIN", select_it, "#{file}: UPDATE t SET q = 100", "SELECT * FROM #{file}.t", "COMMIT"]
      matches_c "#{name}, #{file}: locked by another connection", SETUP + ["hold #{file}: BEGIN EXCLUSIVE", select_it, "free", select_it]
    end
    matches_c "#{name}: DETACH in the transaction", SETUP + ["BEGIN", sql % "aux", "DETACH aux", "COMMIT", "DETACH aux"]
  end

  # An aggregate there is computed with the others, in C too: its files count.
  ["max((SELECT max(q) FROM aux.t))", "sum(q + (SELECT max(q) FROM aux.t))"].each do |term|
    sql = "SELECT max(q) FROM main.t ORDER BY #{term}"
    theirs = "aux: UPDATE t SET q = 100"
    JOURNAL_MODES.each do |mode, set_mode|
      matches_c "#{mode}, ORDER BY #{term}", SETUP + set_mode + ["SELECT * FROM aux.t", theirs, sql, "BEGIN", sql, theirs, "UPDATE aux.t SET q = 7", "COMMIT", sql]
      matches_c "#{mode}, ORDER BY #{term}, its file locked", SETUP + set_mode + ["hold aux: BEGIN EXCLUSIVE", sql, "free", sql]
    end
  end
end

describe "SQLite engine: PRAGMA journal_mode while a SELECT is open (#546)" do
  {"main.t", "aux.t", "temp.scratch", "main.t, aux.t"}.each do |tables|
    ["wal", "delete"].each do |mode|
      start = mode == "wal" ? "PRAGMA journal_mode = delete" : "PRAGMA journal_mode = wal"
      change = "PRAGMA journal_mode = #{mode}"
      rows = "INSERT INTO temp.scratch VALUES (1), (2)"
      matches_c "#{tables} open: #{change}", SETUP + [start, rows, "step: SELECT * FROM #{tables}", change, start, "reset", change, "PRAGMA journal_mode"]
    end
  end
  matches_c "no table open", SETUP + ["step: VALUES (1), (2)", "PRAGMA journal_mode = wal", "reset", "PRAGMA journal_mode"]
end

describe "SQLite engine: ALTER TABLE beside a stored view or trigger that names an attached table" do
  changes = ["RENAME TO renamed", "RENAME COLUMN q TO r", "DROP COLUMN q", "ADD COLUMN r"]
  # A stored definition of its own column would refuse the change.
  definitions = {
    "a view made in the attached file"  => ["CREATE VIEW aux.far AS SELECT id FROM fires, parent"],
    "a view over a view of that file"   => ["CREATE VIEW aux.far AS SELECT id FROM parent", "CREATE VIEW aux.farther AS SELECT id FROM far WHERE id IN (SELECT a FROM fires)"],
    "a TEMP trigger on that file"       => ["CREATE TEMP TRIGGER far AFTER INSERT ON aux.parent BEGIN INSERT INTO fires VALUES (new.id); END"],
    "a trigger of that file"            => ["CREATE TRIGGER aux.far AFTER INSERT ON parent BEGIN INSERT INTO fires VALUES (new.id); END"],
    "a TEMP trigger on main"            => ["CREATE TEMP TRIGGER far AFTER INSERT ON main.fired BEGIN INSERT INTO parent VALUES (new.a); END"],
    "a view of main"                    => ["CREATE VIEW main.near AS SELECT a FROM fired"],
    "a view of main on a missing table" => ["CREATE TABLE main.lost(a)", "CREATE VIEW main.near AS SELECT a FROM lost", "DROP TABLE main.lost"],
  }
  # The view of SETUP names main.t itself.
  plain = SETUP + ["DROP VIEW main.shown"]
  JOURNAL_MODES.each do |mode, set_mode|
    definitions.each do |name, lines|
      changes.each do |change|
        sql = "ALTER TABLE main.t #{change}"
        # Grant keeps a view made in the attached file in main (#356).
        drops = lines.select(&.starts_with?("CREATE VIEW aux.")).map { |line| "DROP VIEW #{line.split(/[. ]/)[3]}" }.reverse!
        rows = ["SELECT * FROM main.t", "SELECT * FROM main.renamed", "INSERT INTO main.fired VALUES (9)", "SELECT * FROM aux.parent"] + drops
        matches_c "#{mode}, #{name}: #{sql}", plain + set_mode + lines + [sql] + rows
        matches_c "#{mode}, #{name}, in a transaction: #{sql}", plain + set_mode + lines + ["BEGIN", sql, "aux: UPDATE t SET q = 5", "COMMIT"] + rows
        matches_c "#{mode}, #{name}, the attached file locked: #{sql}", plain + set_mode + lines + ["hold aux: BEGIN IMMEDIATE", sql, "free"] + rows
      end
    end
  end

  # With it C leaves the views unchecked for RENAME TO, not for a change of a
  # column.
  JOURNAL_MODES.each do |mode, set_mode|
    ["RENAME TO renamed", "ADD COLUMN r"].each do |change|
      sql = "ALTER TABLE main.t #{change}"
      view = "CREATE VIEW main.far AS SELECT id FROM parent"
      matches_c "#{mode}, legacy_alter_table and a view of main on a table of that file: #{sql}", plain + set_mode + [view, "PRAGMA legacy_alter_table = ON", sql, "SELECT * FROM main.t", "SELECT * FROM main.renamed"]
    end
  end

  # C refuses these. Grant cannot tell the view from one made as `aux.far`,
  # which it stores in main too (#356), and lets the change through as 0.32.2.
  changes.each do |change|
    it "carries out ALTER TABLE #{change} beside a view of main that names a table only the attached file has" do
      directory = File.tempname("alter_beside_view")
      begin
        lines = plain + ["CREATE VIEW main.far AS SELECT id FROM parent", "ALTER TABLE main.t #{change}", "PRAGMA integrity_check"]
        answers = TwoFileScenarios.outcome(TwoFileScenarios::Engine::GrantEngine.new, directory, lines).first(lines.size)
        answers.last(2).map(&.partition(" -> ").last).should eq([%(101  []), %(101  ["ok"])])
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end
end
