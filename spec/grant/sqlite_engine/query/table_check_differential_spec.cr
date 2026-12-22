require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Which CHECKs, generated columns and defaults CREATE TABLE and ALTER TABLE
# take (#473), against C SQLite 3.51.0. Both sides run every statement; rows,
# errors and the stored SQL are compared, then the files as C reads them, with
# C's integrity_check of the engine's file.
module TableCheckFixture
  AFTER = ["SELECT type, name, sql FROM sqlite_schema ORDER BY rowid", "INSERT INTO t(id, b) VALUES (4, 'z')", "SELECT * FROM t ORDER BY id"]

  def self.differences(list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("table-check")
    pair = SQLiteWriteOracle::Pair.new(directory)
    found = [] of String
    begin
      list_of_statements.each do |sql|
        expected, actual = pair.c_step(sql), pair.engine_step(sql)
        # C names a column after its own quick_check once ADD COLUMN is done.
        next if sql.starts_with?("ALTER") && expected.outcome.error.nil? && actual.outcome.error.nil?
        difference = SQLiteWriteOracle::Pair.difference(expected, actual, true, true, true)
        found << "#{sql}: #{difference}" if difference
      end
      pair.file_difference.try { |difference| found << difference }
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
    found
  end

  # The same script on an empty table and on one with rows.
  def self.drop_differences(columns : String) : Array(String)
    create = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, #{columns})"
    rows = "INSERT INTO t(id, a, b) VALUES (1, 1, 2), (2, 1, 3)"
    drop = "ALTER TABLE t DROP COLUMN a"
    differences([create, drop] + AFTER) + differences([create, rows, drop] + AFTER)
  end
end

describe "The CHECKs CREATE TABLE and ALTER TABLE take, against C SQLite 3.51.0" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  [
    "b INT CHECK(b > a)",
    %(b INT CHECK(b > "a")),
    %(b INT CHECK("a" <> 'a' OR 1)),
    %(b INT CHECK(b <> "zzz")),
    %(b INT CHECK(b <> "it's" AND b <> "say ""a"""), CHECK("zzz" <> b)),
    %(b INT CHECK(b <> "zzz"), g AS (b || "zzz")),
    %(b INT CHECK(b <> "zzz" AND b > a)),
    %(b INT CHECK("rowid" > 0 AND b <> "b")),
    "b INT CHECK(b > `a`)",
    "b INT CHECK(b > [a])",
    "b INT CHECK(b > t.a)",
    %(b INT CHECK(b > "t"."a")),
    "b INT CHECK(b > A)",
    "b INT CHECK(b > a) CHECK(b > 0)",
    "b INT CHECK(b > 0), CHECK(b > a)",
    "b INT CHECK(b > 0), CHECK(b > a OR nothing_here(a))",
    "b INT CHECK(b > a), CHECK(b < t.a)",
    "b INT CHECK(b <> 'a')",
    "b INT CHECK(b > rowid)",
    "b INT CHECK(b IS NOT TRUE)",
    "b INT CHECK(lower(b) <> 'a')",
    "b INT CHECK(CASE WHEN b THEN a ELSE 1 END)",
    "b INT, g AS (a)",
    %(b INT, g AS ("a" COLLATE 'nocase')),
    %(b INT, g TEXT AS (b || "a") STORED),
    "b INT CHECK(b > a), g AS (a + 1)",
    "b INT CHECK(b > a), g AS (t.a + 1)",
    "b INT CHECK(b > g), g AS (b - 1)",
    "b INT DEFAULT ('a')",
    "b INT DEFAULT 'a'",
    "b INT, FOREIGN KEY(a) REFERENCES t(id), CHECK(b > a)",
    "b INT CHECK(b > a), FOREIGN KEY(a) REFERENCES t(id)",
  ].each do |columns|
    it "DROP COLUMN a agrees on #{columns}" do
      TableCheckFixture.drop_differences(columns).should eq([] of String)
    end
  end

  it "DROP COLUMN agrees where an index, a view and a CHECK name the column" do
    create = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b INT CHECK(b > a))"
    drop = "ALTER TABLE t DROP COLUMN a"
    found = TableCheckFixture.differences([create, "CREATE INDEX i ON t(a)", drop] + TableCheckFixture::AFTER)
    found += TableCheckFixture.differences(["CREATE VIEW v AS SELECT 1 AS a", create, "CREATE VIEW w AS SELECT a FROM t", drop] + TableCheckFixture::AFTER)
    # An index and another table that hold a text in double quotes.
    found += TableCheckFixture.differences(["CREATE TABLE t(id INTEGER PRIMARY KEY, a, b INT)", %(CREATE TABLE u(c CHECK(c <> "zzz"))),
                                            %(CREATE INDEX i ON t(b, b || "zzz") WHERE b <> "zzz"), drop] + TableCheckFixture::AFTER)
    # The reviewer's table: names in double quotes, brackets and a text.
    found += TableCheckFixture.differences([
      "CREATE TABLE a(id INTEGER PRIMARY KEY, email TEXT CHECK(lower OR 1), [LOWER] key(3) CHECK(email OR 1) UNIQUE, g TEXT AS ('a') STORED, CHECK('email' OR 1))",
      "INSERT INTO a(id, email, lower) VALUES (1, 'x', 'y')", "ALTER TABLE a DROP COLUMN email", "SELECT * FROM a", "SELECT sql FROM sqlite_schema",
    ])
    found.should eq([] of String)
  end

  [
    "CHECK(c > 1)",
    "CHECK(t.c > 1)",
    "CHECK(u.a > 1)",
    "CHECK(main.t.a > 1)",
    %(CHECK("c" <> 'c')),
    %(CHECK("c" <> 'x')),
    "CHECK(rowid > 0 AND oid > 0 AND _rowid_ > 0)",
    "CHECK(true AND a)",
    "CHECK(random() IS NOT NULL)",
    "CHECK(nothing_here(a))",
    "CHECK(lower(a, b))",
    "CHECK(count(a) > 0)",
    "CHECK(a IN (SELECT 1))",
    "CHECK(EXISTS (SELECT 1))",
    "CHECK((SELECT 1))",
    "CHECK(a > ?1)",
    "CHECK(a > 0), CHECK(c), CHECK(d)",
    "CHECK(c), g AS (a)",
    "CHECK(d), g AS (abs(c))",
    "CHECK(d), g AS (t.a)",
    "CHECK(d), g AS (t.c)",
    "CHECK(d), g AS (c + 1)",
    "CHECK(d), g AS (c + 1), h AS (random())",
    "CHECK(a), g AS (1 + t.a)",
    "CHECK(a COLLATE nocase <> 'x')",
  ].each do |check|
    it "CREATE TABLE and ADD COLUMN agree on #{check}" do
      after = ["SELECT sql FROM sqlite_schema", "INSERT INTO t(id, a, b) VALUES (4, 1, 2)", "SELECT id, a, b FROM t"]
      found = [] of String
      unless check.includes?("), ")
        found += TableCheckFixture.differences(["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT #{check}, b INT)"] + after)
        found += TableCheckFixture.differences(["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b INT)", "ALTER TABLE t ADD COLUMN n INT #{check}"] + after)
      end
      found += TableCheckFixture.differences(["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b INT, #{check.partition(", g AS").first})"] + after)
      if generated = check.partition(", g AS")[2].presence
        found += TableCheckFixture.differences(["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT #{check.split(", ").first}, b INT, g AS#{generated})"] + after)
      end
      found += TableCheckFixture.differences(["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT #{check.split(", ").first}, b INT, g AS (c))"] + after)
      found.should eq([] of String)
    end
  end
end

describe "A file whose CHECK names a missing column (#473)" do
  it "is read and written, and ADD COLUMN repairs it one column at a time" do
    path = File.tempname("missing-column", ".db")
    database = Grant::SQLiteEngine::Database.open(path, read_write: true)
    # The storage layer keeps the text as an earlier release stored it.
    database.create_table("CREATE TABLE t(id INTEGER PRIMARY KEY, b INT CHECK(b > a), CHECK(b < c))")
    session = Grant::SQLiteEngine::Query::Session.new(database)
    run = ->(sql : String) do
      outcome = SQLiteQueryOracle.engine_query(session, sql, [] of Grant::SQLiteEngine::Value)
      outcome.error || outcome.list_of_rows
    end
    begin
      run.call("SELECT count(*) FROM t").should eq([[0_i64]])
      run.call("INSERT INTO t(id, b) VALUES (1, 5)").to_s.should contain("no such column: a")
      run.call("ALTER TABLE t ADD COLUMN a INT DEFAULT 1").should eq([] of Array(Grant::SQLiteEngine::Value))
      run.call("INSERT INTO t(id, b) VALUES (1, 5)").to_s.should contain("no such column: c")
      run.call("ALTER TABLE t ADD COLUMN c INT CHECK(d > 1)").to_s.should contain("error in table t after add column: no such column: d")
      run.call("ALTER TABLE t ADD COLUMN c INT DEFAULT 9").should eq([] of Array(Grant::SQLiteEngine::Value))
      run.call("INSERT INTO t(id, b) VALUES (1, 5)")
      run.call("SELECT * FROM t").should eq([[1_i64, 5_i64, 1_i64, 9_i64]])
    ensure
      session.database.close
      File.delete?(path)
    end
  end
end

describe "ALTER TABLE in a file that holds what Grant or C reads otherwise" do
  # A file whose tables are stored as given, without a look at their CHECKs.
  with_tables = ->(list_of_sql : Array(String), block : (String -> Array(Array(Grant::SQLiteEngine::Value)) | String) -> Nil) do
    path = File.tempname("stored-text", ".db")
    database = Grant::SQLiteEngine::Database.open(path, read_write: true)
    list_of_sql.each { |sql| database.create_table(sql) }
    session = Grant::SQLiteEngine::Query::Session.new(database)
    begin
      block.call(->(sql : String) do
        outcome = SQLiteQueryOracle.engine_query(session, sql, [] of Grant::SQLiteEngine::Value)
        (outcome.error || outcome.list_of_rows).as(Array(Array(Grant::SQLiteEngine::Value)) | String)
      end)
    ensure
      session.database.close
      File.delete?(path)
    end
  end

  # Releases through 0.32.1 took the table's name in a generated column.
  it "adds and drops another column beside a generated column with the table's name in it" do
    with_tables.call(["CREATE TABLE t(id INTEGER PRIMARY KEY, n INT, a INT, g AS (t.n + 1), h AS (t.n * 2) STORED)"], ->(run : String -> Array(Array(Grant::SQLiteEngine::Value)) | String) do
      run.call("INSERT INTO t(id, n, a) VALUES (1, 5, 7)").should be_a(Array(Array(Grant::SQLiteEngine::Value)))
      run.call("ALTER TABLE t ADD COLUMN b INT DEFAULT 3").should be_a(Array(Array(Grant::SQLiteEngine::Value)))
      run.call("ALTER TABLE t DROP COLUMN a").should be_a(Array(Array(Grant::SQLiteEngine::Value)))
      run.call("SELECT * FROM t").should eq([[1_i64, 5_i64, 6_i64, 10_i64, 3_i64]])
      # What the change itself breaks still stops it.
      run.call("ALTER TABLE t ADD COLUMN c AS (t.n)").to_s.should contain("operator prohibited in generated columns")
      run.call("ALTER TABLE t DROP COLUMN n").to_s.should contain("no such column: t.n")
      nil
    end)
  end

  # The table an earlier release left, the change, and the error it causes; nil
  # when all errors were there before.
  [
    {"id INTEGER PRIMARY KEY, email, a, CHECK(nope > 0), CHECK(email > 0)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, CHECK(email > 0), CHECK(nope > 0)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, CHECK(nope > email)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, CHECK(nope > 0), CHECK(a > 0)", "DROP COLUMN email", nil},
    {"id INTEGER PRIMARY KEY, email, a, g AS (t.a + 1), h AS (email)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, h AS (email), g AS (t.a + 1)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, g AS (t.a + email)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, g AS (t.a + t.email)", "DROP COLUMN email", "no such column: t.email"},
    {"id INTEGER PRIMARY KEY, email, a, g AS (t.a + 1), CHECK(email > 0)", "DROP COLUMN email", "no such column: email"},
    {"id INTEGER PRIMARY KEY, email, a, CHECK(nope > 0 OR a <> \"email\" OR a <> \"text\")", "DROP COLUMN email", "no such column: \"email\""},
    {"id INTEGER PRIMARY KEY, email, a, CHECK(nope > 0 OR a <> \"text\")", "DROP COLUMN email", nil},
    {"id INTEGER PRIMARY KEY, email, a, CHECK(t.\"nope\" > 0)", "DROP COLUMN email", nil},
    {"id INTEGER PRIMARY KEY, a, CHECK(nope > 0)", "ADD COLUMN z INT CHECK(nope > 0)", "no such column: nope"},
    {"id INTEGER PRIMARY KEY, a, CHECK(nope > 0)", "ADD COLUMN z INT CHECK(a > 0)", nil},
    {"id INTEGER PRIMARY KEY, a, g AS (t.a + 1)", "ADD COLUMN z AS (t.a + 1)", "operator prohibited in generated columns"},
    {"id INTEGER PRIMARY KEY, a, g AS (t.a + 1)", "ADD COLUMN z AS (a + 1)", nil},
    {"id INTEGER PRIMARY KEY, a, g AS (t.a + 1)", "ADD COLUMN z INT CHECK(nope > 0)", "no such column: nope"},
  ].each do |columns, change, message|
    it "#{change} of a table with #{columns} #{message ? "stops" : "works"}" do
      with_tables.call(["CREATE TABLE t(#{columns})"], ->(run : String -> Array(Array(Grant::SQLiteEngine::Value)) | String) do
        before = run.call("SELECT sql FROM sqlite_schema")
        result = run.call("ALTER TABLE t #{change}")
        if message
          result.to_s.should contain(message)
          run.call("SELECT sql FROM sqlite_schema").should eq(before)
        else
          result.should be_a(Array(Array(Grant::SQLiteEngine::Value)))
          run.call("SELECT sql FROM sqlite_schema").should_not eq(before)
        end
        nil
      end)
    end
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "drops a column beside a virtual table whose text has a double quote" do
      path = File.tempname("virtual-table", ".db")
      connection = SQLiteQueryOracle::Connection.new(path)
      virtual = %(CREATE VIRTUAL TABLE r USING rtree("id", a, b))
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, a, b CHECK (b <> \"x\"))", "INSERT INTO t VALUES (1, 2, 3)", "PRAGMA writable_schema = ON",
       "INSERT INTO sqlite_schema VALUES ('table', 'r', 'r', 0, '#{virtual}')"].each { |sql| connection.exec(sql).should be_nil }
      connection.close
      database = Grant::SQLiteEngine::Database.open(path, read_write: true)
      session = Grant::SQLiteEngine::Query::Session.new(database)
      begin
        ["ALTER TABLE t DROP COLUMN a", "ALTER TABLE t ADD COLUMN c"].each { |sql| {sql, SQLiteQueryOracle.engine_query(session, sql, [] of Grant::SQLiteEngine::Value).error}.should eq({sql, nil}) }
        rows = SQLiteQueryOracle.engine_query(session, "SELECT sql FROM sqlite_schema", [] of Grant::SQLiteEngine::Value).list_of_rows
        rows.should eq([["CREATE TABLE t(id INTEGER PRIMARY KEY, b CHECK (b <> 'x'), c)"], [virtual]])
      ensure
        session.database.close
        File.delete?(path)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("drops a column beside a virtual table whose text has a double quote")
  end
end

# collar: none, it answers with a message or nil
describe Grant::SQLiteEngine::Query::CheckTableDefinition do
  statement = ->(sql : String) { Grant::SQLiteEngine::SQL::Parser.parse_schema(sql).as(Grant::SQLiteEngine::SQL::CreateTable) }
  check = ->(columns : String) do
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")))
    Grant::SQLiteEngine::Query::CheckTableDefinition.for_new_table(session, "CREATE TABLE t(#{columns})", session.database)
  end

  # collar: none, a constructor
  describe ".for_new_table" do
    it "reads a CREATE TABLE of a table that does not exist yet" do
      check.call("a, CHECK (a > 0)").error.should be_nil
      check.call("a, CHECK (b > 0)").error.should eq("no such column: b")
    end
  end

  # collar: none, a list without bounds
  describe ".checks_of" do
    it "gives the CHECKs of the columns, then those of the table" do
      Grant::SQLiteEngine::Query::CheckTableDefinition.checks_of(statement.call("CREATE TABLE t(a CHECK (1) CHECK (2), b CHECK (3), CHECK (4))"))
        .map(&.to_sql).should eq(["1", "2", "3", "4"])
      Grant::SQLiteEngine::Query::CheckTableDefinition.checks_of(statement.call("CREATE TABLE t(a)")).should be_empty
    end
  end

  # collar: none, a message or nil
  describe "#error_of_check" do
    it "names what the table lacks" do
      expression = Grant::SQLiteEngine::Query::CheckTableDefinition.checks_of(statement.call("CREATE TABLE t(b CHECK (b > a))")).first
      check.call("a, b").error_of_check(expression).should be_nil
      check.call("b").error_of_check(expression).should eq("no such column: a")
    end
  end

  # collar: none, a message or nil
  describe "#allow_errors_of" do
    it "leaves out what was wrong before, and reports what the change brings" do
      check.call("a, g AS (t.a + 1), h AS (t.a + 1)").allow_errors_of(check.call("a, g AS (t.a + 1)")).error.should eq(%(the "." operator prohibited in generated columns))
      check.call("a, g AS (t.a + b)").allow_errors_of(check.call("a, b, g AS (t.a + b)")).error.should eq("no such column: b")
      check.call("n, g AS (t.n + 1)").allow_errors_of(check.call("a, n, g AS (t.n + 1)")).error.should be_nil
      check.call("n, g AS (t.n + 1), a").allow_errors_of(check.call("n, g AS (t.n + 1)")).error.should be_nil
      check.call("a, CHECK (c)").allow_errors_of(check.call("a, b, CHECK (c)")).error.should be_nil
      check.call("a, CHECK (c), CHECK (d)").allow_errors_of(check.call("a, d, CHECK (c), CHECK (d)")).error.should eq("no such column: d")
    end
  end

  # collar: none, a message or nil
  describe "#generated_error" do
    it "keeps an error that came before, but for one at the first node of the expression" do
      check.call("a, g AS (b + 1)").generated_error.should eq("no such column: b")
      check.call("a, g AS (b + 1)").generated_error("before").should eq("before")
      check.call("a, g AS (abs(b))").generated_error("before").should eq("no such column: b")
      check.call("a").generated_error("before").should eq("before")
    end
  end
end
