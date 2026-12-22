require "spec"
require "log/spec"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Forms are recognized by name in the table `recognized`, so the comparison is
# tested on indexes whose expression is in the CREATE TABLE.
module Grant::SQLiteEngine::Query::EarlierIndexForms
  def self.changed_form?(table : WriteTable, layout : IndexLayout) : Bool
    previous_def || table.name == "recognized"
  end

  def self.may_hold_one?(table_sql : String, index_sql : String?) : Bool
    previous_def || table_sql.includes?("recognized")
  end
end

# Copies a database and its journals when a rebuild is written and not yet
# committed: what a process killed there leaves on the disk.
class CopyWhenRebuilt < Log::Backend
  def initialize(@path : String, @copy : String)
    super(Log::DispatchMode::Sync)
  end

  def write(entry : Log::Entry) : Nil
    return unless entry.message.starts_with?("Rebuilt")
    {"", "-journal", "-wal"}.each { |suffix| File.copy(@path + suffix, @copy + suffix) if File.exists?(@path + suffix) }
  end
end

# Files whose index on `(email COLLATE NOCASE)` or `'email'` holds what Grant
# 0.27.0 through 0.32.1 wrote there (#455). Each is made by filling the index
# under a term those releases' reading amounts to, then changing its SQL.
module EarlierIndexFile
  alias GrantDatabase = Grant::SQLite3::Engine::GrantEngine::Database

  TABLE  = "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT, active INT)"
  NOCASE = "CREATE UNIQUE INDEX idx_email ON users((email COLLATE NOCASE))"
  BINARY = "CREATE UNIQUE INDEX idx_email ON users((email COLLATE BINARY))"
  MIXED  = "INSERT INTO users(email) VALUES ('b@x'), ('A@x'), ('C@x'), ('d@x'), (NULL), (NULL)"
  PAIR   = "INSERT INTO users(email) VALUES ('b@x'), ('A@x'), ('C@x'), ('a@x')"

  def self.open(path : String) : GrantDatabase
    code, database = Grant::SQLite3::Engine::GrantEngine.new.open(path)
    raise "open failed: #{code}" unless code == 0 && database.is_a?(GrantDatabase)
    database
  end

  # The rows of *sql*, each value as text, or its error.
  def self.run(database : GrantDatabase, sql : String) : Array(String) | String
    code, statement = database.prepare(sql)
    return database.error_message unless code == 0
    rows = [] of String
    loop do
      case statement.step
      when 100 then rows << (0...statement.column_count).join("|") { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
      when 101 then return rows
      else          return database.error_message
      end
    end
  ensure
    statement.try(&.finalize_statement)
  end

  # Makes the file at *path*: *list_of_statements*, then the SQL of
  # *object_name* becomes *new_sql*.
  def self.make(path : String, list_of_statements : Array(String), new_sql : String, object_name : String) : Nil
    database = open(path)
    (list_of_statements + ["BEGIN IMMEDIATE"]).each { |sql| run(database, sql).should be_a(Array(String)) }
    database.engine_database.rewrite_schema_rows do |row|
      next unless row[1] == object_name
      row[0, 4] + [new_sql.as(Grant::SQLiteEngine::Value)]
    end
    run(database, "COMMIT").should eq([] of String)
    database.close
  end

  def self.with_file(list_of_statements : Array(String), new_sql : String, object_name : String = "idx_email", & : String ->) : Nil
    directory = File.tempname("earlier-index")
    Dir.mkdir(directory)
    path = File.join(directory, "old.db")
    make(path, list_of_statements, new_sql, object_name)
    yield path
  ensure
    FileUtils.rm_rf(directory) if directory
  end

  # C's integrity_check of the file, nil without the pinned C library.
  def self.integrity_in_c(path : String) : String?
    return unless SQLiteEngineReferenceLibrary.linked?
    connection = SQLiteQueryOracle::Connection.new(path)
    connection.query("PRAGMA integrity_check").list_of_rows.join(",", &.join('|'))
  ensure
    connection.try(&.close)
  end
end

describe Grant::SQLiteEngine::Query::ComparedIndexes do
  key = {2_u32, "CREATE INDEX i ON t('a')".as(String?), "CREATE TABLE t(a)".as(String?)}
  right = Grant::SQLiteEngine::Query::ComparedIndexes::Outcome::Right

  # collar: none, a lookup without bounds
  describe ".for_connection_to" do
    it "gives the connections to one file the same knowledge until the last leaves" do
      path = File.tempname("compared")
      File.write(path, "")
      first = Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path)
      second = Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path)
      second.should be(first)
      first.leave
      Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path).should be(second)
      2.times { second.leave }
      Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path).tap(&.leave).should_not be(first)
    ensure
      File.delete?(path) if path
    end

    it "starts anew for another file at the same path" do
      path = File.tempname("compared")
      File.write(path, "")
      first = Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path)
      File.write("#{path}.new", "")
      File.rename("#{path}.new", path)
      second = Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path)
      second.should_not be(first)
      first.leave
      Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(path).should be(second)
      2.times { second.leave }
    ensure
      File.delete?(path) if path
    end

    it "shares nothing for a database in memory" do
      Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to("").should_not be(Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to(""))
    end
  end

  # collar: none, a lookup without bounds
  describe "#outcome_of" do
    it "is nil until #record_outcome gives one, and again after #forget, which moves the epoch" do
      compared = Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to("")
      compared.outcome_of(key).should be_nil
      compared.record_outcome(key, right)
      compared.outcome_of(key).should eq(right)
      compared.outcome_of({3_u32, key[1], key[2]}).should be_nil
      compared.forget
      compared.outcome_of(key).should be_nil
      compared.epoch.should eq(1)
    end
  end

  # collar: none, it stores one value
  describe "#record_outcome" do
    it "replaces an earlier outcome" do
      compared = Grant::SQLiteEngine::Query::ComparedIndexes.for_connection_to("")
      compared.record_outcome(key, Grant::SQLiteEngine::Query::ComparedIndexes::Outcome::Conflicting)
      compared.record_outcome(key, right)
      compared.outcome_of(key).should eq(right)
    end
  end
end

describe Grant::SQLiteEngine::Query::EarlierIndexForms do
  # collar: none, a yes or no without bounds
  describe ".changed_form?" do
    it "names the terms earlier releases read otherwise" do
      session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(
        Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")))
      sql = {
        "CREATE TABLE t(a, b UNIQUE)", "CREATE INDEX nocase ON t(b, (a COLLATE NOCASE))", "CREATE INDEX quoted ON t('a' DESC)",
        "CREATE INDEX twice ON t(a COLLATE BINARY COLLATE NOCASE)", "CREATE INDEX plain ON t((a), b COLLATE NOCASE, \"a\")",
        "CREATE INDEX lowered ON t(lower(a) COLLATE NOCASE, (a || 'a'))",
      }
      sql.each { |statement| session.prepare(statement).step }
      table = session.write_table("t").not_nil!
      names = table.list_of_index_layouts.select { |layout| Grant::SQLiteEngine::Query::EarlierIndexForms.changed_form?(table, layout) }
      names.map(&.entry.object_name).sort!.should eq(["nocase", "quoted", "twice"])
    end
  end

  # collar: none, a text search without bounds
  describe ".may_hold_one?" do
    it "lets through a quote or a COLLATE in any case, and no other index" do
      ask = ->(index_sql : String?) { Grant::SQLiteEngine::Query::EarlierIndexForms.may_hold_one?("CREATE TABLE t(a COLLATE NOCASE)", index_sql) }
      ask.call("CREATE INDEX i ON t((a Collate NOCASE))").should be_true
      ask.call("CREATE INDEX i ON t('a')").should be_true
      ask.call("CREATE INDEX i ON t(a)").should be_false
      ask.call(nil).should be_false
    end
  end
end

describe Grant::SQLiteEngine::Database do
  open_database = -> { Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")) }

  # collar: none, it has two states
  describe "#refuse_index" do
    it "refuses one root page until #take_refused_indexes" do
      database = open_database.call
      database.refuse_index(2_u32, "index i is wrong")
      database.index_refused?(2_u32).should be_true
      database.take_refused_indexes.should eq({2_u32 => "index i is wrong"})
      database.index_refused?(2_u32).should be_false
    end
  end

  # collar: none, it has two states
  describe "#index_refused?" do
    it "is false for another root page" do
      database = open_database.call
      database.refuse_index(2_u32, "index i is wrong")
      database.index_refused?(3_u32).should be_false
    end
  end

  # collar: none, it has two states
  describe "#check_index_usable" do
    it "raises what the index was refused with, as SQLITE_CORRUPT_INDEX" do
      database = open_database.call
      database.check_index_usable(2_u32)
      database.refuse_index(2_u32, "index i is wrong")
      error = expect_raises(Grant::SQLiteEngine::SQLError, "index i is wrong") { database.check_index_usable(2_u32) }
      {error.result_code, error.extended_result_code}.should eq({11, 779})
      database.check_index_usable(3_u32)
    end
  end
end

describe Grant::SQLiteEngine::Query::EarlierIndexEntries do
  run = ->(database : EarlierIndexFile::GrantDatabase, sql : String) { EarlierIndexFile.run(database, sql) }
  find = ->(database : EarlierIndexFile::GrantDatabase, email : String) do
    EarlierIndexFile.run(database, "SELECT id FROM users INDEXED BY idx_email WHERE email = '#{email}' COLLATE NOCASE")
  end

  describe "an index on (email COLLATE NOCASE) sorted by case" do
    it "is rebuilt before the first statement, which then finds every row" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
        EarlierIndexFile.integrity_in_c(path).try(&.should contain("missing from index idx_email"))
        database = EarlierIndexFile.open(path)
        Log.capture("grant.sqlite_engine") do |logs|
          find.call(database, "B@X").should eq(["1"])
          logs.check(:info, /Rebuilding index idx_email of users/)
          logs.next(:info, /Rebuilt index idx_email of users/)
        end
        find.call(database, "a@x").should eq(["2"])
        find.call(database, "c@x").should eq(["3"])
        run.call(database, "UPDATE users SET email = 'E@x' WHERE id = 3").should eq([] of String)
        run.call(database, "DELETE FROM users WHERE id = 2").should eq([] of String)
        find.call(database, "e@x").should eq(["3"])
        run.call(database, "INSERT INTO users(email) VALUES ('B@x')").should eq("UNIQUE constraint failed: users.email")
        run.call(database, "PRAGMA integrity_check").should eq(["ok"])
        database.close
        EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
      end
    end

    it "is compared once per process while a connection is open" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
        first = EarlierIndexFile.open(path)
        second = EarlierIndexFile.open(path)
        Log.capture("grant.sqlite_engine") do |logs|
          find.call(first, "a@x").should eq(["2"])
          find.call(second, "a@x").should eq(["2"])
          logs.check(:info, /Rebuilding/)
          logs.next(:info, /Rebuilt/)
          logs.empty
        end
        compared = first.session.earlier_index_entries.compared
        second.session.earlier_index_entries.compared.should be(compared)
        first.close
        second.close
        third = EarlierIndexFile.open(path)
        third.session.earlier_index_entries.compared.should_not be(compared)
        third.close
      end
    end

    it "is left alone when its entries are right" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::NOCASE, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
        before = File.read(path)
        database = EarlierIndexFile.open(path)
        Log.capture("grant.sqlite_engine") do |logs|
          find.call(database, "a@x").should eq(["2"])
          logs.empty
        end
        database.close
        File.read(path).should eq(before)
      end
    end
  end

  {"the word email in every entry" => "(('ema' || 'il'))", "an entry an UPDATE left behind" => "(email)"}.each do |title, filled_as|
    it "rebuilds an index on 'email' with #{title}" do
      list = [EarlierIndexFile::TABLE, "CREATE INDEX idx_email ON users(#{filled_as[1...-1]})", EarlierIndexFile::MIXED]
      list = [EarlierIndexFile::TABLE, "CREATE INDEX idx_email ON users((CASE id WHEN 1 THEN 'aa@x' ELSE email END))", EarlierIndexFile::MIXED] if filled_as == "(email)"
      EarlierIndexFile.with_file(list, "CREATE INDEX idx_email ON users('email')") do |path|
        database = EarlierIndexFile.open(path)
        run.call(database, "SELECT id FROM users INDEXED BY idx_email WHERE email = 'b@x'").should eq(["1"])
        run.call(database, "DELETE FROM users WHERE id = 1").should eq([] of String)
        run.call(database, "PRAGMA integrity_check").should eq(["ok"])
        database.close
        EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
      end
    end
  end

  {
    "keys an expression now gives another value" => {"'email', lower(email)", "email, upper(email)", ""},
    "rows its WHERE no longer accepts"           => {"'email'", "email", " WHERE active IS NOT NULL"},
    "no row its WHERE now accepts"               => {"'email'", "email", " WHERE active = 7"},
  }.each do |title, (terms, filled_as, filled_where)|
    it "rebuilds an index that holds #{title}" do
      where = filled_where.empty? ? "" : " WHERE active = 1"
      rows = "INSERT INTO users(email, active) VALUES ('a@x', 1), ('b@x', 0), ('c@x', 1)"
      list = [EarlierIndexFile::TABLE, "CREATE INDEX idx_email ON users(#{filled_as})#{filled_where}", rows]
      EarlierIndexFile.with_file(list, "CREATE INDEX idx_email ON users(#{terms})#{where}") do |path|
        database = EarlierIndexFile.open(path)
        Log.capture("grant.sqlite_engine") do |logs|
          run.call(database, "SELECT id FROM users INDEXED BY idx_email WHERE email >= 'a' AND active = 1").should eq(["1", "3"])
          logs.check(:info, /Rebuilt index idx_email/)
        end
        run.call(database, "PRAGMA integrity_check").should eq(["ok"])
        database.close
        EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
      end
    end
  end

  {"an automatic index on a VIRTUAL column" => {"UNIQUE", nil},
   "an index on a VIRTUAL column"           => {"", "CREATE UNIQUE INDEX i ON recognized(k)"}}.each do |title, (suffix, index)|
    describe title do
      old_table = "CREATE TABLE recognized(id INTEGER PRIMARY KEY, doc TEXT, k TEXT AS (doc) #{suffix})"
      new_table = "CREATE TABLE recognized(id INTEGER PRIMARY KEY, doc TEXT, k TEXT AS (replace(doc, 'a', 'z')) #{suffix})"

      it "is rebuilt with the keys computed again" do
        list = [old_table, index, "INSERT INTO recognized(doc) VALUES ('a'), ('b'), ('c')"].compact
        EarlierIndexFile.with_file(list, new_table, "recognized") do |path|
          database = EarlierIndexFile.open(path)
          run.call(database, "SELECT id FROM recognized WHERE k = 'z'").should eq(["1"])
          run.call(database, "INSERT INTO recognized(doc) VALUES ('z')").should eq("UNIQUE constraint failed: recognized.k")
          run.call(database, "PRAGMA integrity_check").should eq(["ok"])
          database.close
          EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
        end
      end

      it "is refused with a way to repair it when rows conflict" do
        list = [old_table, index, "INSERT INTO recognized(doc) VALUES ('a'), ('b'), ('z')"].compact
        EarlierIndexFile.with_file(list, new_table, "recognized") do |path|
          database = EarlierIndexFile.open(path)
          message = run.call(database, "SELECT id FROM recognized WHERE k = 'z'").as(String)
          run.call(database, message[/List them with: (.*); then/, 1]).should eq(["z|2|1,3"])
          message.should contain(index ? %(then DROP INDEX "i") : %(DROP TABLE "recognized" and rename the new one))
          if index
            run.call(database, "DROP INDEX i").should eq([] of String)
            run.call(database, "DELETE FROM recognized WHERE id = 3").should eq([] of String)
            run.call(database, index).should eq([] of String)
          else
            run.call(database, new_table.sub("recognized", "kept")).should eq([] of String)
            run.call(database, "INSERT INTO kept(id, doc) SELECT id, doc FROM recognized NOT INDEXED WHERE id < 3").should eq([] of String)
            run.call(database, "DROP TABLE recognized").should eq([] of String)
            run.call(database, "ALTER TABLE kept RENAME TO recognized").should eq([] of String)
          end
          run.call(database, "SELECT id FROM recognized WHERE k = 'z'").should eq(["1"])
          database.close
          EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
        end
      end
    end
  end

  describe "two rows that conflict under the UNIQUE index" do
    it "fails the statements that use the index, with the query that lists the rows" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::PAIR, "CREATE TABLE other(a)"], EarlierIndexFile::NOCASE) do |path|
        database = EarlierIndexFile.open(path)
        message = find.call(database, "a@x").as(String)
        message.should start_with("index idx_email of users has wrong entries from an earlier Grant release: REINDEX fails")
        query = message[/List them with: (.*); then DROP INDEX "idx_email"/, 1]
        run.call(database, query).should eq(["A@x|2|2,4"])
        database.extended_error_code.should eq(0)
        {"INSERT INTO users(email) VALUES ('z@x')", "UPDATE users SET email = 'z@x' WHERE id = 1", "DELETE FROM users WHERE id = 1"}.each do |sql|
          run.call(database, sql).should eq(message)
          {database.error_code, database.extended_error_code}.should eq({11, 779})
        end
        run.call(database, "REINDEX idx_email").should eq("UNIQUE constraint failed: users.email")
        run.call(database, "INSERT INTO other VALUES (1)").should eq([] of String)
        run.call(database, "SELECT count(*) FROM users").should eq(["4"])
        run.call(database, "SELECT email FROM users NOT INDEXED WHERE id > 2").should eq(["C@x", "a@x"])
        run.call(database, "DROP INDEX idx_email").should eq([] of String)
        run.call(database, "DELETE FROM users WHERE id = 4").should eq([] of String)
        run.call(database, EarlierIndexFile::NOCASE).should eq([] of String)
        find.call(database, "a@x").should eq(["2"])
        database.close
        EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
      end
    end

    it "lists the rows by the index's own WHERE and collations" do
      index = "CREATE UNIQUE INDEX idx_email ON users('email' COLLATE NOCASE DESC, lower(id > 0)) WHERE active = 1"
      filled = "CREATE UNIQUE INDEX idx_email ON users((email || '') DESC, lower(id > 0)) WHERE active = 1"
      rows = "INSERT INTO users(email, active) VALUES ('a@x', 1), ('b@x', 1), ('A@x', 0), ('B@x', 1)"
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, filled, rows], index) do |path|
        database = EarlierIndexFile.open(path)
        message = run.call(database, "INSERT INTO users(email, active) VALUES ('z@x', 1)").as(String)
        run.call(database, message[/List them with: (.*); then/, 1]).should eq(["b@x|1|2|2,4"])
        run.call(database, "INSERT INTO users(email, active) VALUES ('z@x', 0)").should eq([] of String)
        database.close
      end
    end
  end

  describe "#settle" do
    index = "CREATE UNIQUE INDEX idx_email ON users('email')"
    filled = "CREATE UNIQUE INDEX idx_email ON users((email || ''))"
    filled_with_id = "CREATE UNIQUE INDEX idx_email ON users((email || id))"

    context "at the boundary: two NULL keys in a UNIQUE index" do
      it "rebuilds it" do
        EarlierIndexFile.with_file([EarlierIndexFile::TABLE, filled, "INSERT INTO users(email) VALUES (NULL), (NULL), ('a')"], index) do |path|
          database = EarlierIndexFile.open(path)
          run.call(database, "SELECT id FROM users INDEXED BY idx_email WHERE email = 'a'").should eq(["3"])
          database.session.earlier_index_entries.due?.should be_false
          database.close
        end
      end
    end

    context "just past the boundary: two equal keys in a UNIQUE index" do
      it "refuses it" do
        list = [EarlierIndexFile::TABLE, filled_with_id, "INSERT INTO users(email) VALUES (NULL), ('a'), ('a')"]
        EarlierIndexFile.with_file(list, index) do |path|
          database = EarlierIndexFile.open(path)
          run.call(database, "SELECT 1").should eq(["1"])
          expect_raises(Grant::SQLiteEngine::SQLError, /rows conflict under its UNIQUE rule/) do
            database.session.prepare("SELECT id FROM users INDEXED BY idx_email WHERE email = 'a'").step
          end
          database.close
        end
      end
    end

    it "rebuilds an index an earlier release filled" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, filled_with_id, "INSERT INTO users(email) VALUES ('b'), ('a')"], index) do |path|
        database = EarlierIndexFile.open(path)
        run.call(database, "SELECT id FROM users INDEXED BY idx_email WHERE email = 'a'").should eq(["2"])
        database.close
      end
    end

    {"DELETE", "WAL"}.each do |journal_mode|
      it "leaves a sound file when the process dies in the rebuild, which the next one makes again (journal_mode #{journal_mode})" do
        EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
          other = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(
            Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path), File.realpath(path)))
          query = other.prepare("PRAGMA journal_mode = #{journal_mode}")
          while query.step
            query.row.should eq([journal_mode.downcase])
          end
          other.database.close
          backend = CopyWhenRebuilt.new(path, "#{path}.killed")
          Log.builder.bind("grant.sqlite_engine", :info, backend)
          begin
            database = EarlierIndexFile.open(path)
            find.call(database, "a@x").should eq(["2"])
            database.close
          ensure
            Log.builder.unbind("grant.sqlite_engine", :info, backend)
          end
          File.exists?("#{path}.killed-journal").should eq(journal_mode == "DELETE")
          # Before the next start, C finds the file as it was.
          File.copy("#{path}.killed", "#{path}.c")
          File.copy("#{path}.killed-journal", "#{path}.c-journal") if journal_mode == "DELETE"
          File.copy("#{path}.killed-wal", "#{path}.c-wal") if File.exists?("#{path}.killed-wal")
          EarlierIndexFile.integrity_in_c("#{path}.c").try(&.should contain("missing from index idx_email"))
          database = EarlierIndexFile.open("#{path}.killed")
          Log.capture("grant.sqlite_engine") do |logs|
            find.call(database, "a@x").should eq(["2"])
            logs.check(:info, /Rebuilding index idx_email of users/)
            logs.next(:info, /Rebuilt/)
          end
          run.call(database, "PRAGMA integrity_check").should eq(["ok"])
          database.close
          EarlierIndexFile.integrity_in_c("#{path}.killed").try(&.should eq("ok"))
        end
      end
    end
  end

  describe "a transaction" do
    it "is preceded by the rebuild when BEGIN is the first statement" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
        database = EarlierIndexFile.open(path)
        run.call(database, "BEGIN").should eq([] of String)
        find.call(database, "a@x").should eq(["2"])
        run.call(database, "COMMIT").should eq([] of String)
        database.close
      end
    end

    it "opened while another connection held the file fails until it ends, and is then followed by the rebuild" do
      EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
        # On the C side of the lock, so nothing here compares the index.
        other = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(
          Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::FileSystem.native, path), File.realpath(path)))
        other.begin_transaction(exclusive: true, immediate: true)
        database = EarlierIndexFile.open(path)
        run.call(database, "BEGIN").should eq([] of String)
        other.rollback_transaction
        find.call(database, "a@x").as(String).should contain("end this one and try again")
        run.call(database, "REINDEX idx_email").should eq([] of String)
        find.call(database, "a@x").as(String).should contain("end this one and try again")
        run.call(database, "ROLLBACK").should eq([] of String)
        find.call(database, "a@x").should eq(["2"])
        run.call(database, "PRAGMA integrity_check").should eq(["ok"])
        database.close
        other.database.close
      end
    end
  end

  it "refuses the index on a connection that cannot write, until a REINDEX" do
    EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
      database = EarlierIndexFile.open(path)
      database.session.pragma_values["query_only"] = 1_i64
      find.call(database, "a@x").as(String).should contain(%(run REINDEX "idx_email" on a connection that can write))
      run.call(database, "SELECT count(*) FROM users NOT INDEXED").should eq(["6"])
      database.session.pragma_values["query_only"] = 0_i64
      run.call(database, "REINDEX idx_email").should eq([] of String)
      find.call(database, "a@x").should eq(["2"])
      database.close
    end
  end

  it "refuses the index when its rebuild has no room to sort, until a REINDEX" do
    # 18 entries of a megabyte: more than the sorter keeps in memory.
    rows = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 18) " \
           "INSERT INTO users(email) SELECT char(i + CASE i % 2 WHEN 0 THEN 64 ELSE 96 END) || hex(zeroblob(524288)) FROM n"
    EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, rows], EarlierIndexFile::NOCASE) do |path|
      before = ENV["TMPDIR"]?
      database = EarlierIndexFile.open(path)
      begin
        ENV["TMPDIR"] = File.join(Dir.tempdir, "no-such-folder")
        message = run.call(database, "SELECT id FROM users INDEXED BY idx_email WHERE email >= 'c' COLLATE NOCASE LIMIT 1").as(String)
        message.should contain("rebuilding it needs free room for a copy of the index")
        message.should contain(%(then run REINDEX "idx_email"))
        run.call(database, "SELECT count(*) FROM users").should eq(["18"])
      ensure
        ENV["TMPDIR"] = before
      end
      run.call(database, "REINDEX idx_email").should eq([] of String)
      run.call(database, "SELECT id FROM users INDEXED BY idx_email WHERE email >= 'c' COLLATE NOCASE LIMIT 1").should eq(["3"])
      run.call(database, "PRAGMA integrity_check").should eq(["ok"])
      database.close
    end
  end

  it "compares again after a restore put an old file's contents in place" do
    EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
      {":memory:", "#{path}.copy"}.each do |target|
        database = EarlierIndexFile.open(target)
        2.times do
          database.restore_from_file(path).should eq(0)
          find.call(database, "a@x").should eq(["2"])
        end
        database.close
      end
    end
  end

  it "rebuilds the index of an attached file" do
    EarlierIndexFile.with_file([EarlierIndexFile::TABLE, EarlierIndexFile::BINARY, EarlierIndexFile::MIXED], EarlierIndexFile::NOCASE) do |path|
      database = EarlierIndexFile.open(":memory:")
      run.call(database, "ATTACH '#{path}' AS old").should eq([] of String)
      run.call(database, "SELECT id FROM old.users INDEXED BY idx_email WHERE email = 'a@x' COLLATE NOCASE").should eq(["2"])
      database.close
      EarlierIndexFile.integrity_in_c(path).try(&.should eq("ok"))
    end
  end

  it "rebuilds the index of a WITHOUT ROWID table" do
    table = "CREATE TABLE users(id TEXT PRIMARY KEY, email TEXT, active INT) WITHOUT ROWID"
    rows = "INSERT INTO users(id, email) VALUES ('p', 'b@x'), ('q', 'A@x'), ('r', 'C@x'), ('s', 'd@x')"
    EarlierIndexFile.with_file([table, EarlierIndexFile::BINARY, rows], EarlierIndexFile::NOCASE) do |path|
      database = EarlierIndexFile.open(path)
      find.call(database, "a@x").should eq(["q"])
      run.call(database, "PRAGMA integrity_check").should eq(["ok"])
      database.close
    end
  end
end
