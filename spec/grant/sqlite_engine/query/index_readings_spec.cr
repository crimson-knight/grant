require "spec"
require "log/spec"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"
require "../../../support/sqlite_engine/sqlite3_shell"

# Files whose index on `(email COLLATE NOCASE)` or `'email'` holds what Grant
# 0.27.0 through 0.32.1 wrote there (#455). Each is made by filling the index
# under a term that sorts and stores as those releases did, then changing its
# SQL.
module EarlierIndexFile
  alias GrantDatabase = Grant::SQLite3::Engine::GrantEngine::Database
  alias Reading = Grant::SQLiteEngine::IndexReading

  # The times an index was read whole to find its reading, and the entries
  # that cursors on an index went past.
  class_property full_reads = 0_u32
  class_property entries_passed = 0_u32

  TABLE   = "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT, active INT)"
  VIRTUAL = "CREATE TABLE users(id INTEGER PRIMARY KEY, raw TEXT, email TEXT AS (raw) VIRTUAL)"
  NOCASE  = "CREATE UNIQUE INDEX idx_email ON users((email COLLATE NOCASE))"
  BINARY  = "CREATE UNIQUE INDEX idx_email ON users((email COLLATE BINARY))"
  WORD    = "CREATE INDEX idx_email ON users('email')"
  FILLED  = "CREATE INDEX idx_email ON users('email' || '')"
  ROWS    = "INSERT INTO users(email) VALUES ('b@x'), ('A@x'), ('C@x'), ('d@x'), (NULL), (NULL)"
  PAIR    = "INSERT INTO users(email) VALUES ('b@x'), ('A@x'), ('C@x'), ('a@x')"

  def self.open(path : String) : GrantDatabase
    code, database = Grant::SQLite3::Engine::GrantEngine.new.open(path)
    raise "open failed: #{code}" unless code == 0 && database.is_a?(GrantDatabase)
    database
  end

  # The rows left in *statement*, each value as text, or the error.
  def self.rows_of(database : GrantDatabase, statement) : Array(String) | String
    rows = [] of String
    loop do
      case statement.step
      when 100 then rows << (0...statement.column_count).join("|") { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
      when 101 then return rows
      else          return database.error_message
      end
    end
  end

  # The rows of *sql*, each value as text, or its error.
  def self.run(database : GrantDatabase, sql : String) : Array(String) | String
    code, statement = database.prepare(sql)
    return database.error_message unless code == 0
    rows_of(database, statement)
  ensure
    statement.try(&.finalize_statement)
  end

  # Runs each statement, which must succeed.
  def self.run_all(database : GrantDatabase, *list_of_sql : String) : Nil
    list_of_sql.each { |sql| run(database, sql).should be_a(Array(String)) }
  end

  # Gives the index *name* the SQL *new_sql* without touching its entries.
  def self.change_sql(database : GrantDatabase, new_sql : String, name : String = "idx_email") : Nil
    run_all(database, "BEGIN IMMEDIATE")
    database.engine_database.rewrite_schema_rows do |row|
      next unless row[1] == name
      row[0, 4] + [new_sql.as(Grant::SQLiteEngine::Value)]
    end
    run_all(database, "COMMIT")
  end

  # Yields the path of a file made by *list_of_statements*, whose index then
  # got the SQL *new_sql*.
  def self.with_file(list_of_statements : Array(String), new_sql : String, & : String ->) : Nil
    directory = File.tempname("earlier-index")
    Dir.mkdir(directory)
    path = File.join(directory, "old.db")
    database = open(path)
    list_of_statements.each { |sql| run_all(database, sql) }
    change_sql(database, new_sql)
    database.close
    yield path
  ensure
    FileUtils.rm_rf(directory) if directory
  end

  # `with_file`, and one connection to it.
  def self.with_connection(list_of_statements : Array(String), new_sql : String, & : GrantDatabase, String ->) : Nil
    with_file(list_of_statements, new_sql) do |path|
      database = open(path)
      begin
        yield database, path
      ensure
        database.close
      end
    end
  end

  # How the index *name* is read now.
  def self.reading(database : GrantDatabase, name : String = "idx_email") : Reading
    engine = database.engine_database
    entry, table = engine.index_and_table(name) || raise "no index #{name}"
    engine.index_readings.reading_of(entry, table)
  end

  # The first value of each entry of the index, in its order.
  def self.keys(database : GrantDatabase, name : String = "idx_email") : Array(Grant::SQLiteEngine::Value)
    keys = [] of Grant::SQLiteEngine::Value
    database.engine_database.each_index_entry(name) { |values| keys << values.first }
    keys
  end

  # C's integrity_check of the file, "ok" without the pinned C library.
  def self.integrity_in_c(path : String) : String
    return "ok" unless SQLiteEngineReferenceLibrary.linked?
    connection = SQLiteQueryOracle::Connection.new(path)
    connection.query("PRAGMA integrity_check").list_of_rows.join(",", &.join('|'))
  ensure
    connection.try(&.close)
  end
end

# Counts what the checks of an index read.
class Grant::SQLiteEngine::IndexReadings
  private def examine(entry : SchemaEntry, table : TableDefinition) : {IndexReading, Proof?}
    EarlierIndexFile.full_reads += 1
    previous_def
  end
end

class Grant::SQLiteEngine::Query::IndexCursor
  def advance : Bool
    EarlierIndexFile.entries_passed += 1
    previous_def
  end
end

private alias Old = EarlierIndexFile

describe Grant::SQLiteEngine::IndexReadings do
  # collar: none, the forms of a key term have no bounds
  describe ".read_otherwise_before?" do
    table = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a TEXT, b TEXT)")

    it "is true for the forms an earlier release called an expression" do
      ["(a COLLATE NOCASE)", "((a COLLATE NOCASE)) DESC", "'a'", "'a' COLLATE NOCASE", "b, 'a'",
       "('a' COLLATE NOCASE)", "('a' COLLATE BINARY)", "(('a') COLLATE NOCASE)", "('a' COLLATE NOCASE) DESC", "('a' COLLATE NOCASE), b"].each do |terms|
        {terms, Grant::SQLiteEngine::IndexReadings.read_otherwise_before?("CREATE INDEX i ON t(#{terms})", table)}.should eq({terms, true})
      end
    end

    it "is false for the forms every release reads as C does" do
      ["a", "a COLLATE NOCASE", "(a) COLLATE NOCASE", %("a" COLLATE NOCASE DESC), "lower(a)", "a || 'b'", "'c'", "('a' COLLATE NOCASE) COLLATE BINARY", "a) WHERE b <> 'a'"].each do |terms|
        terms += ")" unless terms.includes?("WHERE")
        {terms, Grant::SQLiteEngine::IndexReadings.read_otherwise_before?("CREATE INDEX i ON t(#{terms}", table)}.should eq({terms, false})
      end
    end
  end

  describe ".before?" do
    before = ->(left : Array(Int32), right : Array(Int32)) { Grant::SQLiteEngine::IndexReadings.before?(left, right) }

    context "at the boundary: the cell just before, and a subtree's last place" do
      it "is true" do
        before.call([4], [5]).should be_true
        before.call([1, 9, 9], [1]).should be_true
      end
    end

    context "just past the boundary: the same place, and the cell of the subtree" do
      it "is false" do
        before.call([5], [5]).should be_false
        before.call([1], [1, 9, 9]).should be_false
      end
    end

    it "puts a subtree before the interior cell to its right" do
      before.call([0], [1]).should be_true
      before.call([1], [0]).should be_false
      before.call([1], [1]).should be_false
      before.call([1, 4], [1]).should be_true
      before.call([1], [1, 4]).should be_false
      before.call([1], [2, 0]).should be_true
      before.call([2, 0], [1]).should be_false
    end
  end

  # collar: none, a yes or no without bounds
  describe ".uncertain_text?" do
    it "is true for a zero byte, and for a damaged character in UTF-16 only" do
      utf8 = Grant::SQLiteEngine::TextEncoding::UTF8
      utf16 = Grant::SQLiteEngine::TextEncoding::UTF16LE
      uncertain = ->(text : String, encoding : Grant::SQLiteEngine::TextEncoding) do
        Grant::SQLiteEngine::IndexReadings.uncertain_text?([1_i64, text] of Grant::SQLiteEngine::Value, encoding)
      end
      uncertain.call("a\0b", utf8).should be_true
      uncertain.call("a\uFFFD", utf16).should be_true
      uncertain.call("a\uFFFD", utf8).should be_false
      uncertain.call("ab", utf16).should be_false
    end
  end

  # collar: none, it notes one finding
  describe "#record_current" do
    it "is what the index is read as from then on" do
      Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |database|
        entry, table = database.engine_database.index_and_table("idx_email") || raise "no index"
        readings = database.engine_database.index_readings
        readings.reading_of(entry, table).should eq(Old::Reading::Earlier)
        readings.record_current(entry)
        readings.reading_of(entry, table).should eq(Old::Reading::Current)
      end
    end
  end

  # collar: none, a yes or no without bounds; Session's asks the index's database
  describe "#settled?" do
    it "is false while the entries fit no reading, and true for an index of an earlier release" do
      [{[Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE, true},
       {[Old::TABLE, "CREATE INDEX idx_email ON users('mail' || '')", Old::ROWS], Old::WORD, false}].each do |statements, sql, settled|
        Old.with_connection(statements, sql) do |database|
          engine = database.engine_database
          entry, _ = engine.index_and_table("idx_email") || raise "no index"
          error = Grant::SQLiteEngine::MixedIndexEntries.new(entry)
          engine.index_readings.settled?(error).should eq(settled)
          Grant::SQLiteEngine::Query::Session.new(engine).settled?(error).should eq(settled)
        end
      end
    end
  end

  # collar: none, three answers without bounds
  describe "#reading_of" do
    it "finds an earlier release's index of each form, and an index as C writes it" do
      [
        {[Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE, Old::Reading::Earlier},
        {[Old::TABLE, Old::BINARY, "INSERT INTO users(email) VALUES ('a'), ('A')"], Old::NOCASE, Old::Reading::Earlier},
        {[Old::TABLE, Old::BINARY, "INSERT INTO users(email) VALUES ('a'), ('b')"], Old::NOCASE, Old::Reading::Current},
        {[Old::TABLE, Old::BINARY], Old::NOCASE, Old::Reading::Current},
        {[Old::TABLE, Old::NOCASE, Old::ROWS], Old::NOCASE, Old::Reading::Current},
        {[Old::TABLE, Old::FILLED, Old::ROWS], Old::WORD, Old::Reading::Earlier},
        {[Old::TABLE, Old::FILLED, "INSERT INTO users(email) VALUES ('email')"], Old::WORD, Old::Reading::Current},
        {[Old::TABLE, "CREATE INDEX idx_email ON users(email)", Old::ROWS], Old::WORD, Old::Reading::Current},
        # The word of before a RENAME COLUMN.
        {[Old::TABLE, "CREATE INDEX idx_email ON users('mail' || '')", Old::ROWS], Old::WORD, Old::Reading::Mixed},
        {[Old::VIRTUAL, Old::FILLED, "INSERT INTO users(raw) VALUES ('x')"],
         Old::WORD, Old::Reading::Earlier},
        # The row's own value tells a healthy index on a VIRTUAL column from
        # an earlier release's, also when each entry holds the column's name.
        {[Old::VIRTUAL, "CREATE INDEX idx_email ON users(email)", "INSERT INTO users(raw) VALUES ('email'), ('email')"], Old::WORD, Old::Reading::Current},
        {[Old::VIRTUAL, Old::FILLED, "INSERT INTO users(raw) VALUES ('email'), ('x')"], Old::WORD, Old::Reading::Earlier},
        {[Old::VIRTUAL, Old::FILLED, "INSERT INTO users(raw) VALUES ('email')"], Old::WORD, Old::Reading::Current},
        {[Old::VIRTUAL, "CREATE INDEX idx_email ON users('mail' || '')", "INSERT INTO users(raw) VALUES ('x')"], Old::WORD, Old::Reading::Mixed},
        {["CREATE TABLE users(id TEXT PRIMARY KEY, raw TEXT, email TEXT AS (raw) VIRTUAL) WITHOUT ROWID", Old::FILLED, "INSERT INTO users VALUES ('q', 'b')"],
         Old::WORD, Old::Reading::Earlier},
        {["CREATE TABLE users(id TEXT PRIMARY KEY, raw TEXT, email TEXT AS (raw) VIRTUAL) WITHOUT ROWID", "CREATE INDEX idx_email ON users(email)", "INSERT INTO users VALUES ('q', 'email')"],
         Old::WORD, Old::Reading::Current},
        {["CREATE TABLE users(id TEXT PRIMARY KEY, email TEXT) WITHOUT ROWID", Old::BINARY, "INSERT INTO users VALUES ('q', 'b'), ('p', 'C')"],
         Old::NOCASE, Old::Reading::Earlier},
        {["CREATE TABLE users(id TEXT PRIMARY KEY, email TEXT) WITHOUT ROWID", Old::FILLED, "INSERT INTO users VALUES ('q', 'b')"],
         Old::WORD, Old::Reading::Earlier},
      ].each do |statements, sql, expected|
        Old.with_connection(statements, sql) { |database| {statements, Old.reading(database)}.should eq({statements, expected}) }
      end
    end
  end

  # collar: none, it looks at two entries
  describe "#verify" do
    it "keeps an earlier index in one of many pages, and finds the reading again when a proving entry goes" do
      many = "INSERT INTO users(email) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 4000) " \
             "SELECT CASE i % 2 WHEN 0 THEN 'user' ELSE 'USER' END || (i * 7919 % 4001) || '@example.com' FROM n"
      Old.with_connection([Old::TABLE, Old::BINARY, many], Old::NOCASE) do |database, path|
        Old.reading(database).should eq(Old::Reading::Earlier)
        epoch = database.engine_database.index_readings.epoch
        Old.run_all(database, "INSERT INTO users(email) VALUES ('User1@example.org')", "DELETE FROM users WHERE id = 77")
        database.engine_database.index_readings.epoch.should eq(epoch)
        Old.run_all(database, "DELETE FROM users WHERE email GLOB 'U*'", "INSERT INTO users(email) VALUES ('AAA')")
        Old.reading(database).should eq(Old::Reading::Current)
        Old.run(database, "PRAGMA integrity_check").should eq(["ok"])
        Old.integrity_in_c(path).should eq("ok")
      end
    end
  end
end

describe "An index that an earlier Grant release wrote" do
  it "is used as that release used it until REINDEX" do
    Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |database, path|
      Old.run(database, "SELECT id FROM users WHERE email = 'a@x' COLLATE NOCASE").should eq(["2"])
      Old.run_all(database, "INSERT INTO users(email) VALUES ('B@x')", "UPDATE users SET email = 'c@y' WHERE id = 3", "DELETE FROM users WHERE id = 4")
      Old.keys(database).should eq([nil, nil, "A@x", "B@x", "b@x", "c@y"])
      Old.run(database, "INSERT INTO users(email) VALUES ('b@x')").should eq("UNIQUE constraint failed: index 'idx_email'")
      Old.run(database, "PRAGMA integrity_check").should eq([%(index idx_email is in the order of Grant 0.32.2 or earlier: run REINDEX "idx_email")])

      message = Old.run(database, %(REINDEX "idx_email")).as(String)
      message.should start_with("UNIQUE constraint failed: users.email (rows 1 and 7 have equal keys; ")
      Old.reading(database).should eq(Old::Reading::Earlier)
      Old.run(database, message[/SELECT.*/].rchop).should eq(["b@x|2|1,7"])

      Old.run_all(database, "DELETE FROM users WHERE id = 7", %(REINDEX "idx_email"))
      Old.keys(database).should eq([nil, nil, "A@x", "b@x", "c@y"])
      Old.run(database, "INSERT INTO users(email) VALUES ('B@X')").should eq("UNIQUE constraint failed: users.email")
      Old.run(database, "PRAGMA integrity_check").should eq(["ok"])
      Old.integrity_in_c(path).should eq("ok")
    end
  end

  it "keeps the word of a term in single quotes until REINDEX" do
    Old.with_connection([Old::TABLE, Old::FILLED, Old::ROWS], Old::WORD) do |database, path|
      Old.run_all(database, "INSERT INTO users(email) VALUES ('z')", "UPDATE users SET email = 'y' WHERE id = 1", "DELETE FROM users WHERE id = 2")
      Old.keys(database).uniq.should eq(["email"])
      Old.run(database, "SELECT id FROM users WHERE email = 'y'").should eq(["1"])
      Old.run_all(database, "REINDEX users")
      Old.keys(database).should eq([nil, nil, "C@x", "d@x", "y", "z"])
      Old.integrity_in_c(path).should eq("ok")
    end
  end

  it "keeps the word wherever the term's COLLATE, parentheses and DESC stand" do
    [
      {"'email' || ''", "('email' COLLATE NOCASE)"},
      {"'email' || ''", "('email' COLLATE BINARY)"},
      {"'email' || ''", "(('email') COLLATE NOCASE)"},
      {"('email' || '') DESC", "('email' COLLATE NOCASE) DESC"},
      {"('email' || '') DESC", "(('email') COLLATE BINARY) DESC"},
      {"'email' || '', active", "('email' COLLATE NOCASE), active"},
      {"active, 'email' || ''", "active, (('email' COLLATE BINARY))"},
    ].each do |filled, terms|
      Old.with_connection([Old::TABLE, "CREATE INDEX idx_email ON users(#{filled})", Old::ROWS], "CREATE INDEX idx_email ON users(#{terms})") do |database, path|
        {terms, Old.reading(database)}.should eq({terms, Old::Reading::Earlier})
        Old.run_all(database, "DELETE FROM users WHERE id = 2", "UPDATE users SET email = 'y' WHERE id = 1", "INSERT INTO users(email) VALUES ('z')")
        {terms, Old.reading(database)}.should eq({terms, Old::Reading::Earlier})
        Old.run(database, "SELECT id FROM users WHERE email = 'y'").should eq(["1"])
        Old.run_all(database, "REINDEX idx_email", "DELETE FROM users WHERE id = 3")
        Old.reading(database).should eq(Old::Reading::Current)
        Old.run(database, "PRAGMA integrity_check").should eq(["ok"])
        Old.integrity_in_c(path).should eq("ok")
      end
    end
  end

  it "is read once in all while rows are deleted in its order, not once for each DELETE" do
    # One place alone, between USER and user, shows the earlier order.
    rows = "INSERT INTO users(email) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) " \
           "SELECT CASE WHEN i % 4 = 0 THEN 'USER' ELSE 'user' END || printf('%05d', i * 7919 % 3001) FROM n"
    {"(email COLLATE NOCASE)" => "(email COLLATE BINARY)", "'email'" => "'email' || ''"}.each do |term, filled|
      ["email >= 'user' ORDER BY email", "email < 'user' ORDER BY email DESC", "1 ORDER BY id", "1 ORDER BY id DESC"].each do |order|
        Old.with_connection([Old::TABLE, "CREATE INDEX idx_email ON users(#{filled})", rows], "CREATE INDEX idx_email ON users(#{term})") do |database, path|
          ids = Old.run(database, "SELECT id FROM users NOT INDEXED WHERE #{order} LIMIT 40").as(Array(String))
          Old.reading(database).should eq(Old::Reading::Earlier)
          EarlierIndexFile.full_reads = 0_u32
          EarlierIndexFile.entries_passed = 0_u32
          ids.each { |id| Old.run_all(database, "DELETE FROM users WHERE id = #{id}") }
          {term, order, EarlierIndexFile.full_reads}.should eq({term, order, 0_u32})
          EarlierIndexFile.entries_passed.should be < 3000_u32
          Old.reading(database).should eq(Old::Reading::Earlier)
          Old.run_all(database, "REINDEX idx_email")
          Old.integrity_in_c(path).should eq("ok")
        end
      end
    end
  end

  it "is told from a healthy index on a VIRTUAL column whose values are all the column's name" do
    Old.with_connection([Old::VIRTUAL, "CREATE INDEX idx_email ON users(email)", "INSERT INTO users(raw) VALUES ('email'), ('email')"], Old::WORD) do |database, path|
      Old.run_all(database, "INSERT INTO users(raw) VALUES ('a')", "DELETE FROM users WHERE id = 1")
      Old.keys(database).should eq(["a", "email"])
      Old.run(database, "PRAGMA integrity_check").should eq(["ok"])
      Old.integrity_in_c(path).should eq("ok")
    end
  end

  it "is not written while the values of a VIRTUAL column, which would tell, cannot be computed" do
    table = "CREATE TABLE users(id INTEGER PRIMARY KEY, raw TEXT, email TEXT AS (app_word(raw)) VIRTUAL, active INT)"
    # The healthy index, and an earlier release's.
    ["email", "'email' || ''"].each do |term|
      Old.with_file([Old::TABLE], Old::WORD) do |path|
        path += ".function"
        register = ->(database : Old::GrantDatabase) { database.create_function("app_word", 1) { |arguments| arguments.first.to_s.rchop('!').as(Grant::SQLite3::Engine::Value) } }
        database = Old.open(path)
        register.call(database)
        Old.run_all(database, table, "CREATE INDEX idx_email ON users(#{term})", "INSERT INTO users(raw) VALUES ('#{term == "email" ? "email!" : "x"}')")
        Old.change_sql(database, Old::WORD)
        database.close
        database = Old.open(path)
        Old.reading(database).should eq(Old::Reading::Mixed)
        Old.run(database, "DELETE FROM users WHERE id = 1").should be_a(String)
        # Registered later, the function lets the next statement tell.
        register.call(database)
        Old.run_all(database, "INSERT INTO users(raw) VALUES ('a!')")
        Old.reading(database).should eq(term == "email" ? Old::Reading::Current : Old::Reading::Earlier)
        Old.keys(database).should eq(term == "email" ? ["a", "email"] : ["email", "email"])
        # Through an attached file as well.
        other = Old.open(":memory:")
        register.call(other)
        Old.run_all(other, "ATTACH '#{path}' AS old", "INSERT INTO old.users(raw) VALUES ('b!')")
        other.close
        Old.keys(database).should eq(term == "email" ? ["a", "b", "email"] : ["email", "email", "email"])
        database.close
      end
    end
  end

  it "is reported in the log once" do
    Old.with_file([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |path|
      Log.capture("grant.sqlite_engine") do |logs|
        2.times do
          database = Old.open(path)
          2.times { Old.run_all(database, "UPDATE users SET active = 1") }
          Old.reading(database).should eq(Old::Reading::Earlier)
          database.close
        end
        logs.check(:warn, /Index idx_email of users was written by Grant 0\.32\.2 or earlier.*REINDEX "idx_email"/)
        logs.empty
      end
    end
  end

  it "is earlier again after a REINDEX is rolled back" do
    [{"BEGIN", "ROLLBACK"}, {"SAVEPOINT s", "ROLLBACK TO s"}].each do |start, back|
      Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |database, path|
        Old.run_all(database, start, "INSERT INTO users(email) VALUES ('e@x')", "REINDEX idx_email", "INSERT INTO users(email) VALUES ('Bb@x')")
        Old.keys(database).should eq([nil, nil, "A@x", "b@x", "Bb@x", "C@x", "d@x", "e@x"])
        Old.run_all(database, back, "INSERT INTO users(email) VALUES ('Bb@x')")
        Old.run_all(database, "COMMIT") if start.starts_with?("SAVEPOINT")
        Old.keys(database).should eq([nil, nil, "A@x", "Bb@x", "C@x", "b@x", "d@x"])
        Old.run_all(database, "REINDEX")
        Old.integrity_in_c(path).should eq("ok")
      end
    end
  end

  it "is written as C writes it by a prepared statement once another connection ran REINDEX" do
    ["PRAGMA journal_mode = DELETE", "PRAGMA journal_mode = WAL"].each do |mode|
      Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS, mode], Old::NOCASE) do |database, path|
        code, statement = database.prepare("INSERT INTO users(email) VALUES ('B' || (SELECT max(id) FROM users))")
        code.should eq(0)
        Old.rows_of(database, statement).should eq([] of String)
        Old.keys(database).should eq([nil, nil, "A@x", "B6", "C@x", "b@x", "d@x"])
        other = Old.open(path)
        Old.run_all(other, "REINDEX idx_email")
        statement.reset
        Old.rows_of(database, statement).should eq([] of String)
        statement.finalize_statement
        Old.keys(database).should eq([nil, nil, "A@x", "B6", "B7", "b@x", "C@x", "d@x"])
        Old.run(other, "PRAGMA integrity_check").should eq(["ok"])
        other.close
        Old.integrity_in_c(path).should eq("ok")
      end
    end
  end

  it "stays earlier for a connection that reads an older snapshot" do
    Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS, "PRAGMA journal_mode = WAL"], Old::NOCASE) do |database, path|
      writer = Old.open(path)
      late = Old.open(path)
      Old.run_all(late, "BEGIN", "SELECT count(*) FROM sqlite_master")
      Old.run_all(database, "BEGIN", "SELECT id FROM users")
      Old.run_all(writer, "REINDEX idx_email", "INSERT INTO users(email) VALUES ('Bb@x')")
      # `late` first looks at the index now, in the snapshot of before.
      [database, late].each do |reader|
        Old.run(reader, "SELECT id FROM users WHERE email = 'B@X' COLLATE NOCASE").should eq(["1"])
        Old.reading(reader).should eq(Old::Reading::Earlier)
        Old.run_all(reader, "COMMIT")
        Old.run(reader, "SELECT id FROM users WHERE email = 'BB@X' COLLATE NOCASE").should eq(["7"])
        Old.reading(reader).should eq(Old::Reading::Current)
      end
      writer.close
      late.close
    end
  end

  it "is read by its table alone and refuses a change once it holds entries of both kinds" do
    Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS], "CREATE UNIQUE INDEX idx_email ON users(email COLLATE NOCASE)") do |database, path|
      # An engine that knows C's reading only adds one entry by it.
      Old.run_all(database, "INSERT INTO users(email) VALUES ('B0')", "INSERT INTO users(email) VALUES ('zz')", "INSERT INTO users(email) VALUES ('Zy')")
      Old.change_sql(database, Old::NOCASE)
      Old.reading(database).should eq(Old::Reading::Mixed)
      refusal = "index idx_email of users may hold entries of an earlier Grant release beside others, so its order is not known: run REINDEX \"idx_email\". " \
                "An index created again with the column outside parentheses and single quotes is never in doubt"
      Old.run(database, "SELECT id FROM users WHERE email = 'a@x' COLLATE NOCASE").should eq(["2"])
      ["INSERT INTO users(email) VALUES ('n')", "DELETE FROM users WHERE id = 1", "UPDATE users SET email = 'n' WHERE id = 1", "UPDATE users SET id = 50 WHERE id = 1"].each do |sql|
        {sql, Old.run(database, sql)}.should eq({sql, refusal})
      end
      Old.run(database, "UPDATE users SET active = 5 WHERE id = 1 RETURNING active").should eq(["5"])
      Old.run(database, "PRAGMA integrity_check").as(Array(String)).first.should contain(%(run REINDEX "idx_email"))
      Old.run_all(database, "REINDEX idx_email", "INSERT INTO users(email) VALUES ('n')")
      Old.run(database, "PRAGMA integrity_check").should eq(["ok"])
      Old.integrity_in_c(path).should eq("ok")
    end
  end

  it "is made anew by RENAME COLUMN when it holds the column's name, or the rename fails whole" do
    Old.with_connection([Old::TABLE, Old::FILLED, Old::ROWS], Old::WORD) do |database, path|
      Old.run_all(database, "ALTER TABLE users RENAME COLUMN email TO mail")
      Old.keys(database).should eq([nil, nil, "A@x", "C@x", "b@x", "d@x"])
      Old.integrity_in_c(path).should eq("ok")
    end
    Old.with_connection([Old::TABLE, "CREATE INDEX idx_email ON users('email' || '', active)", "INSERT INTO users(email, active) VALUES ('q', 1), ('Q', 1), ('r', 2)"],
      "CREATE UNIQUE INDEX idx_email ON users('email' COLLATE NOCASE, active)") do |database|
      Old.run(database, "ALTER TABLE users RENAME COLUMN email TO mail").as(String).should contain("rows 1 and 2 have equal keys")
      Old.run(database, "SELECT email FROM users WHERE id = 3").should eq(["r"])
      Old.reading(database).should_not eq(Old::Reading::Current)
    end
  end

  it "keeps its reading through RENAME COLUMN when its entries hold the column's values" do
    Old.with_connection([Old::TABLE, Old::BINARY, Old::PAIR], Old::NOCASE) do |database|
      Old.run_all(database, "ALTER TABLE users RENAME COLUMN email TO mail", "ALTER TABLE users RENAME TO people", "ALTER TABLE people DROP COLUMN active")
      Old.keys(database).should eq(["A@x", "C@x", "a@x", "b@x"])
      Old.reading(database).should eq(Old::Reading::Earlier)
      Old.run_all(database, "DROP INDEX idx_email")
    end
  end

  it "is found in an attached file, and copied as it is by VACUUM INTO" do
    Old.with_file([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |path|
      database = Old.open(":memory:")
      Old.run_all(database, "ATTACH '#{path}' AS old", "INSERT INTO old.users(email) VALUES ('Bb@x')", "VACUUM old INTO '#{path}.copy'")
      copy = Old.open("#{path}.copy")
      Old.keys(copy).should eq([nil, nil, "A@x", "Bb@x", "C@x", "b@x", "d@x"])
      Old.reading(copy).should eq(Old::Reading::Earlier)
      copy.close
      Old.run_all(database, "REINDEX old.idx_email", "INSERT INTO old.users(email) VALUES ('Bc@x')")
      database.close
      Old.integrity_in_c(path).should eq("ok")
    end
  end

  it "names the REINDEX when a row has no entry in it, and other indexes the damage" do
    {Old::NOCASE                                     => /may hold entries of an earlier Grant release beside others.*run REINDEX "idx_email"/,
     "CREATE UNIQUE INDEX idx_email ON users(email)" => /malformed: page \d+: index idx_email has no entry for a row of users/}.each do |index, message|
      Old.with_file([Old::TABLE, Old::BINARY, Old::ROWS], index) do |path|
        # A program that leaves the index out when it stores a row.
        shell = SQLiteEngineShell.new(path, busy_timeout: 2000)
        shell.run(".dbconfig defensive off")
        shell.run("PRAGMA writable_schema = ON; CREATE TABLE kept(sql); INSERT INTO kept SELECT sql FROM sqlite_schema WHERE name = 'idx_email'; " \
                  "UPDATE sqlite_schema SET sql = sql || ' WHERE 0' WHERE name = 'idx_email';").should eq([] of String)
        shell.close
        shell = SQLiteEngineShell.new(path, busy_timeout: 2000)
        shell.run(".dbconfig defensive off")
        shell.run("INSERT INTO users(id, email) VALUES (90, 'n@x'); PRAGMA writable_schema = ON; " \
                  "UPDATE sqlite_schema SET sql = (SELECT sql FROM kept) WHERE name = 'idx_email';").should eq([] of String)
        shell.close
        database = Old.open(path)
        Old.run(database, "DELETE FROM users WHERE id = 90").to_s.should match(message)
        Old.run(database, "SELECT count(*) FROM users WHERE id = 90").should eq(["1"])
        Old.run_all(database, "REINDEX", "DELETE FROM users WHERE id = 90")
        database.close
      end
    end
  end

  it "is written as C writes it in an attached file when a SELECT comes between another connection's REINDEX and the INSERT" do
    ["DELETE", "WAL"].each do |mode|
      ["SELECT id FROM users WHERE email = 'zed' COLLATE NOCASE", "SELECT count(*) FROM users", "BEGIN"].each do |between|
        Old.with_file([Old::TABLE, Old::BINARY, Old::ROWS, "PRAGMA journal_mode = #{mode}"], Old::NOCASE) do |path|
          database = Old.open(":memory:")
          Old.run_all(database, "ATTACH '#{path}' AS old", "INSERT INTO old.users(email) VALUES ('Bb@x')")
          other = Old.open(path)
          Old.run_all(other, "REINDEX idx_email")
          Old.run(database, between).should be_a(Array(String))
          Old.run_all(database, "INSERT INTO old.users(email) VALUES ('Bc@x')")
          Old.run_all(database, "COMMIT") if between == "BEGIN"
          database.close
          {mode, between, Old.keys(other)}.should eq({mode, between, [nil, nil, "A@x", "b@x", "Bb@x", "Bc@x", "C@x", "d@x"]})
          other.close
          Old.integrity_in_c(path).should eq("ok")
        end
      end
    end
  end

  it "is written as C writes it in an attached file once another connection ran REINDEX, Grant's or C's" do
    ["DELETE", "WAL"].each do |mode|
      ["Grant", "C"].each do |engine|
        Old.with_file([Old::TABLE, Old::BINARY, Old::ROWS, "PRAGMA journal_mode = #{mode}"], Old::NOCASE) do |path|
          database = Old.open(":memory:")
          Old.run_all(database, "ATTACH '#{path}' AS old", "INSERT INTO old.users(email) VALUES ('Bb@x')")
          code, statement = database.prepare("INSERT INTO old.users(email) VALUES ('B' || (SELECT max(id) FROM old.users))")
          code.should eq(0)
          Old.rows_of(database, statement).should eq([] of String)
          if engine == "C"
            shell = SQLiteEngineShell.new(path, busy_timeout: 2000)
            shell.run("REINDEX idx_email;").should eq([] of String)
            shell.close
          else
            other = Old.open(path)
            Old.run_all(other, "REINDEX idx_email")
            other.close
          end
          statement.reset
          Old.rows_of(database, statement).should eq([] of String)
          statement.finalize_statement
          Old.run_all(database, "INSERT INTO old.users(email) VALUES ('c')")
          Old.run(database, "SELECT id FROM old.users WHERE email = 'BB@X' COLLATE NOCASE").should eq(["7"])
          Old.run(database, "INSERT INTO old.users(email) VALUES ('B@X')").should eq("UNIQUE constraint failed: users.email")
          database.close
          reader = Old.open(path)
          {mode, engine, Old.keys(reader)}.should eq({mode, engine, [nil, nil, "A@x", "B7", "B8", "b@x", "Bb@x", "c", "C@x", "d@x"]})
          reader.close
          Old.integrity_in_c(path).should eq("ok")
        end
      end
    end
  end

  it "that is damaged fails only the statements that need it" do
    Old.with_file([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |path|
      database = Old.open(path)
      root = Old.run(database, "SELECT rootpage FROM sqlite_master WHERE name = 'idx_email'").as(Array(String)).first.to_i
      size = Old.run(database, "PRAGMA page_size").as(Array(String)).first.to_i
      database.close
      File.open(path, "r+") { |file| file.seek((root - 1) * size); file.write_byte(99_u8) }
      database = Old.open(path)
      # count(*) alone may count the index's entries, as in C.
      Old.run(database, "SELECT count(id + active) FROM users").as(Array(String)).size.should eq(1)
      Old.run(database, "UPDATE users SET active = 3 WHERE id = 1").should eq([] of String)
      ["INSERT INTO users(email) VALUES ('n')", "REINDEX idx_email", "PRAGMA integrity_check"].each do |sql|
        Old.run(database, sql).to_s.should contain("malformed")
      end
      database.close
    end
  end
end

describe Grant::SQLiteEngine::Query::VirtualColumnsOfTable do
  # collar: none, a yes or no without bounds
  describe "#fill" do
    it "computes the VIRTUAL columns of a row, and says when it cannot" do
      {"raw || '!'" => "a!", "nowhere(raw)" => nil}.each do |expression, value|
        definition = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(raw TEXT, email TEXT AS (#{expression}) VIRTUAL)")
        entry = Grant::SQLiteEngine::SchemaEntry.new("table", "t", "t", 2_u32, "CREATE TABLE t(raw TEXT, email TEXT AS (#{expression}) VIRTUAL)")
        database = Old.open(":memory:")
        layout = Grant::SQLiteEngine::TableLayout.new(entry, definition, Array(Grant::SQLiteEngine::IndexLayout).new, Grant::SQLiteEngine::TextEncoding::UTF8)
        row = ["a", nil] of Grant::SQLiteEngine::Value
        Grant::SQLiteEngine::Query::VirtualColumnsOfTable.new(layout, database.engine_database).fill(row, 1_i64).should eq(!value.nil?)
        row.should eq(["a", value])
        database.close
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::IndexCursor do
  describe "#last_before" do
    last_before = ->(count : UInt32, email : String) do
      database = Old.open(":memory:")
      Old.run_all(database, Old::TABLE, "CREATE INDEX idx_email ON users(email)",
        "INSERT INTO users(email) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < #{count}) SELECT printf('%05d', i) FROM n")
      entry, table = database.engine_database.index_and_table("idx_email") || raise "no index"
      columns = database.engine_database.index_layout(entry, table).comparator.list_of_key_columns
      order = Grant::SQLiteEngine::Query::IndexOrder.new(columns.map(&.collation), columns.map(&.descending))
      cursor = Grant::SQLiteEngine::Query::IndexCursor.new(database.engine_database, entry.root_page, order)
      cursor.last_before([email] of Grant::SQLiteEngine::Value).try(&.last).as(Int64?)
  ensure
    database.try(&.close)
    end

    it "is the entry before, on every page of the index" do
      (2..5000).step(137) { |number| last_before.call(5000_u32, "%05d" % number).should eq(number - 1) }
    end

    context "at the boundary: the second entry, and past the last" do
      it "is the first, and the last" do
        last_before.call(5000_u32, "00002").should eq(1)
        last_before.call(5000_u32, "99999").should eq(5000)
      end
    end

    context "just past the boundary: the first entry, and an empty index" do
      it "is nil" do
        last_before.call(5000_u32, "00001").should be_nil
        last_before.call(0_u32, "00001").should be_nil
      end
    end
  end
end

describe Grant::SQLiteEngine::IndexesKnownCurrent do
  key = {1_u32, 2_u32, "CREATE INDEX i ON t(a)", nil.as(String?)}

  # collar: none, a lookup without bounds
  describe ".join" do
    it "gives the connections of one file the same findings, and a database in memory none" do
      Grant::SQLiteEngine::IndexesKnownCurrent.join("").should be_nil
      file = File.tempfile("known-current")
      first = Grant::SQLiteEngine::IndexesKnownCurrent.join(file.path) || raise "no findings"
      second = Grant::SQLiteEngine::IndexesKnownCurrent.join(file.path)
      second.should be(first)
      2.times { first.leave }
      Grant::SQLiteEngine::IndexesKnownCurrent.join(file.path).should_not be(first)
    ensure
      file.try(&.delete)
    end
  end

  describe "#found_before?" do
    known = Grant::SQLiteEngine::IndexesKnownCurrent.new(File.info("."))
    before = Grant::SQLiteEngine::IndexesKnownCurrent.now
    known.add(key)
    after = Grant::SQLiteEngine::IndexesKnownCurrent.now

    it "is false for an index that nothing was found of" do
      known.found_before?({1_u32, 3_u32, "CREATE INDEX j ON t(a)", nil.as(String?)}, after).should be_false
    end

    context "at the boundary: a snapshot begun right after the finding" do
      it "is true" { known.found_before?(key, after).should be_true }
    end

    context "just past the boundary: a snapshot begun right before it" do
      it "is false" { known.found_before?(key, before).should be_false }
    end
  end
end

describe Grant::SQLiteEngine::Database do
  # collar: none, a lookup without bounds
  describe "#index_and_table" do
    it "finds an index with its table" do
      Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |database|
        entry, table = database.engine_database.index_and_table("idx_email") || raise "no index"
        {entry.table_name, table.list_of_columns.size}.should eq({"users", 3})
        database.engine_database.index_and_table("idx_other").should be_nil
      end
    end
  end

  # collar: none, a lookup without bounds
  describe "#create_table_sql" do
    it "is the table's SQL" do
      Old.with_connection([Old::TABLE, Old::BINARY], Old::NOCASE) do |database|
        database.engine_database.create_table_sql("users").should eq(Old::TABLE)
        database.engine_database.create_table_sql("people").should be_nil
      end
    end
  end

  # collar: none, it picks one of three readings
  describe "#index_layout" do
    it "is laid out as the index's entries are" do
      Old.with_connection([Old::TABLE, Old::BINARY, Old::ROWS], Old::NOCASE) do |database|
        engine = database.engine_database
        entry, table = engine.index_and_table("idx_email") || raise "no index"
        engine.index_layout(entry, table).reading.should eq(Old::Reading::Earlier)
        engine.index_readings.record_current(entry)
        engine.index_layout(entry, table).reading.should eq(Old::Reading::Current)
      end
    end
  end
end

describe Grant::SQLiteEngine::IndexLayout do
  # collar: none, one of two errors
  describe "#missing_entry" do
    it "names the REINDEX for an earlier release's index, and else the damaged page" do
      table = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a TEXT)")
      entry = Grant::SQLiteEngine::SchemaEntry.new("index", "i", "t", 3_u32, "CREATE INDEX i ON t((a COLLATE NOCASE))")
      error = ->(reading : Grant::SQLiteEngine::IndexReading) do
        Grant::SQLiteEngine::IndexLayout.build(entry, table, Grant::SQLiteEngine::TextEncoding::UTF8, reading).missing_entry("t")
      end
      error.call(Grant::SQLiteEngine::IndexReading::Earlier).message.to_s.should contain(%(run REINDEX "i"))
      damage = error.call(Grant::SQLiteEngine::IndexReading::Current)
      damage.should be_a(Grant::SQLiteEngine::CorruptDatabase)
      damage.message.to_s.should contain("page 3: index i has no entry for a row of t")
    end
  end
end

describe Grant::SQLiteEngine::ConflictingRows do
  layout = ->(create_table : String, create_index : String) do
    table = Grant::SQLiteEngine::TableDefinition.parse(create_table)
    entry = Grant::SQLiteEngine::SchemaEntry.new("index", "i", "t", 3_u32, create_index)
    Grant::SQLiteEngine::ConflictingRows.new(table, Grant::SQLiteEngine::IndexLayout.build(entry, table, Grant::SQLiteEngine::TextEncoding::UTF8))
  end

  # collar: none, it writes text
  describe "#query" do
    it "groups by each key with its collation, among the rows a partial index holds" do
      layout.call("CREATE TABLE t(a TEXT, b TEXT)", "CREATE UNIQUE INDEX i ON t((a COLLATE NOCASE), lower(b)) WHERE b > 'x'").query.should eq(
        %(SELECT "a", lower(b), count(*), group_concat(rowid) FROM "t" NOT INDEXED WHERE "a" IS NOT NULL AND lower(b) IS NOT NULL AND (b > 'x') ) +
        %(GROUP BY +"a" COLLATE NOCASE, +lower(b) COLLATE BINARY HAVING count(*) > 1))
    end
  end

  # collar: none, it writes text
  describe "#describe" do
    it "names the two rows, which a WITHOUT ROWID table lacks" do
      values = [["x", 4_i64], ["X", 9_i64]].map { |list| list.map(&.as(Grant::SQLiteEngine::Value)) }
      layout.call("CREATE TABLE t(a TEXT)", "CREATE UNIQUE INDEX i ON t(a)").describe(values[0], values[1]).should start_with("(rows 4 and 9 have equal keys; an earlier")
      layout.call("CREATE TABLE t(a TEXT PRIMARY KEY, b TEXT) WITHOUT ROWID", "CREATE UNIQUE INDEX i ON t(b)").describe(values[0], values[1]).should start_with("(an earlier")
    end
  end
end
