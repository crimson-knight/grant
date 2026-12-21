require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# PRAGMA integrity_check and quick_check against C SQLite 3.51.0 (#384), on
# files C itself builds. A damaged one is written under one schema and then
# given another through PRAGMA writable_schema, so its rows break the new one.
module IntegrityCheckDifferential
  # What C and the engine answer for both PRAGMAs on the file
  # *list_of_statements* builds.
  def self.answers(list_of_statements : Array(String)) : {Array(Array(String)), Array(Array(String))}
    directory = File.join(Dir.tempdir, "grant-integrity-#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(directory)
    path = File.join(directory, "checked.db")
    begin
      with_c(path) do |connection|
        list_of_statements.each do |sql|
          error = connection.query(sql).error
          raise "C refused #{sql}: #{error}" if error
        end
      end
      pragmas = ["PRAGMA integrity_check", "PRAGMA quick_check"]
      expected = with_c(path) do |connection|
        pragmas.map { |pragma| connection.query(pragma).list_of_rows.map { |row| row[0].to_s } }
      end
      session = SQLiteWriteOracle::Pair.open_session(path)
      begin
        {expected, pragmas.map { |pragma| engine_rows(session, pragma) }}
      ensure
        session.database.close
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Registers one example: C names each fault of *faults* (none: the file is
  # sound), and the engine gives the same lines. Lines of several faults are
  # compared sorted, since their order is #285.
  def self.check(description : String, list_of_statements : Array(String), faults : Array(String), quick_faults : Array(String) = faults) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      expected, actual = answers(list_of_statements)
      expected.map(&.sort).should eq([faults, quick_faults].map { |lines| lines.empty? ? ["ok"] : lines.sort })
      actual.map(&.sort).should eq(expected.map(&.sort))
    end
  end

  # The statements that give *object_name* the schema text *sql*.
  def self.rewrite(object_name : String, sql : String) : Array(String)
    ["PRAGMA writable_schema = ON", "UPDATE sqlite_schema SET sql = '#{sql.gsub("'", "''")}' WHERE name = '#{object_name}'"]
  end

  private def self.with_c(path : String, & : SQLiteQueryOracle::Connection -> T) : T forall T
    connection = SQLiteQueryOracle::Connection.new(path)
    begin
      yield connection
    ensure
      connection.close
    end
  end

  private def self.engine_rows(session : Grant::SQLiteEngine::Query::Session, sql : String) : Array(String)
    rows = [] of String
    query = session.prepare(sql)
    while query.step
      rows << query.row[0].to_s
    end
    rows
  end
end

describe "PRAGMA integrity_check and quick_check against C SQLite 3.51.0 (#384)" do
  {
    "a rowid table"         => {"CREATE TABLE t(id INTEGER PRIMARY KEY, a, b)", "INTEGER PRIMARY KEY", ""},
    "a WITHOUT ROWID table" => {"CREATE TABLE t(id PRIMARY KEY, a, b) WITHOUT ROWID", "PRIMARY KEY", " WITHOUT ROWID"},
  }.each do |kind, (table, key, suffix)|
    describe "on #{kind}" do
      index = ->(text : String) { IntegrityCheckDifferential.rewrite("i", "CREATE UNIQUE INDEX i ON t(#{text}") }
      plain = [table, "CREATE INDEX i ON t(a)"]
      IntegrityCheckDifferential.check("reports two rows with one key", plain + ["INSERT INTO t VALUES (1, 7, 1), (2, 7, 2)"] + index.call("a)"),
        ["non-unique entry in index i"], [] of String)
      IntegrityCheckDifferential.check("reports each row but the last of one key", plain + ["INSERT INTO t VALUES (1, 7, 1), (2, 7, 2), (3, 8, 3), (4, 7, 4)"] + index.call("a)"),
        ["non-unique entry in index i", "non-unique entry in index i"], [] of String)
      IntegrityCheckDifferential.check("passes two NULLs in a UNIQUE index", plain + ["INSERT INTO t VALUES (1, NULL, 1), (2, NULL, 2)"] + index.call("a)"), [] of String)
      IntegrityCheckDifferential.check("passes a NULL in one term of a UNIQUE index", [table, "CREATE INDEX i ON t(a, b)", "INSERT INTO t VALUES (1, 7, NULL), (2, 7, NULL)"] + index.call("a, b)"), [] of String)
      IntegrityCheckDifferential.check("reports one key under a collation", [table, "CREATE INDEX i ON t(a COLLATE NOCASE)", "INSERT INTO t VALUES (1, 'x', 1), (2, 'X', 2)"] + index.call("a COLLATE NOCASE)"),
        ["non-unique entry in index i"], [] of String)
      IntegrityCheckDifferential.check("reports one key of a partial index", [table, "CREATE INDEX i ON t(a) WHERE b > 1", "INSERT INTO t VALUES (1, 7, 1), (2, 7, 2), (3, 7, 3)"] + index.call("a) WHERE b > 1"),
        ["non-unique entry in index i"], [] of String)
      IntegrityCheckDifferential.check("reports one key of an expression index", [table, "CREATE INDEX i ON t(a + b)", "INSERT INTO t VALUES (1, 1, 6), (2, 6, 1)"] + index.call("a + b)"),
        ["non-unique entry in index i"], [] of String)
      IntegrityCheckDifferential.check("reports one key of a descending index", [table, "CREATE INDEX i ON t(a DESC)", "INSERT INTO t VALUES (1, 7, 1), (2, 7, 2), (3, 9, 3)"] + index.call("a DESC)"),
        ["non-unique entry in index i"], [] of String)

      rewritten = ->(columns : String) { IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(id #{key}, #{columns})#{suffix}") }
      IntegrityCheckDifferential.check("reports a NULL in a NOT NULL column", [table, "INSERT INTO t VALUES (1, NULL, 1), (2, 2, 2)"] + rewritten.call("a NOT NULL, b"), ["NULL value in t.a"])
      IntegrityCheckDifferential.check("reports two NULLs of a NOT NULL column in a UNIQUE index",
        plain + ["INSERT INTO t VALUES (1, NULL, 1), (2, NULL, 2)"] + index.call("a)") + rewritten.call("a NOT NULL, b"),
        ["NULL value in t.a", "NULL value in t.a", "non-unique entry in index i"], ["NULL value in t.a", "NULL value in t.a"])
      IntegrityCheckDifferential.check("reports a row its CHECK refuses once", [table, "INSERT INTO t VALUES (1, -1, -1), (2, 2, 2)"] + rewritten.call("a CHECK (a > 0), b, CHECK (b > 0)"), ["CHECK constraint failed in t"])
      IntegrityCheckDifferential.check("passes a CHECK that gives NULL", [table, "INSERT INTO t VALUES (1, NULL, 1)"] + rewritten.call("a CHECK (a > 0), b"), [] of String)
      IntegrityCheckDifferential.check("reports a number in a TEXT column", [table, "INSERT INTO t VALUES (1, 5, 1.5), (2, 'x', x'00')"] + rewritten.call("a TEXT, b TEXT"), ["NUMERIC value in t.a", "NUMERIC value in t.b"])
      IntegrityCheckDifferential.check("reports text that converts to a number in a numeric column", [table, "INSERT INTO t VALUES (1, '5', ' 1.5 '), (2, 'x', '5x')"] + rewritten.call("a INT, b REAL"), ["TEXT value in t.a", "TEXT value in t.b"])

      strict = suffix.empty? ? " STRICT" : "#{suffix}, STRICT"
      key_type = suffix.empty? ? key : "INT #{key}"
      [{"INT", "1", "'x'"}, {"INTEGER", "1", "1.5"}, {"REAL", "1", "'1'"}, {"TEXT", "'x'", "1"}, {"BLOB", "x'00'", "'x'"}].each do |type, held, refused|
        to_strict = IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(id #{key_type}, a #{type}, b ANY)#{strict}")
        IntegrityCheckDifferential.check("reports #{refused} in a STRICT #{type} column", plain + ["INSERT INTO t VALUES (1, #{refused}, 1), (2, #{held}, 2), (3, NULL, 'x')"] + to_strict, ["non-#{type} value in t.a"])
      end
    end
  end

  describe "the entries of an index" do
    table = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b)"
    whole = IntegrityCheckDifferential.rewrite("i", "CREATE INDEX i ON t(a)")
    IntegrityCheckDifferential.check("reports a missing entry and the wrong count", [table, "CREATE INDEX i ON t(a) WHERE a <> 2", "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)"] + whole,
      ["wrong # of entries in index i", "row 2 missing from index i"], ["wrong # of entries in index i"])
    IntegrityCheckDifferential.check("reports an entry with another value", [table, "CREATE INDEX i ON t(b)", "INSERT INTO t VALUES (1, 1, 1), (2, 2, 9), (3, 3, 3)"] + whole,
      ["row 2 missing from index i"], [] of String)
    IntegrityCheckDifferential.check("reports an entry equal only under its collation", [table, "CREATE INDEX i ON t(b COLLATE NOCASE)", "INSERT INTO t VALUES (1, 'x', 'x'), (2, 'y', 'Y')"] +
                                                                                        IntegrityCheckDifferential.rewrite("i", "CREATE INDEX i ON t(a COLLATE NOCASE)"),
      ["row 2 values differ from index i"], [] of String)
  end

  describe "a WITHOUT ROWID table's key" do
    IntegrityCheckDifferential.check("is reported out of order", ["CREATE TABLE t(id PRIMARY KEY, a) WITHOUT ROWID", "INSERT INTO t VALUES (1, 1), (2, 2), (3, 3)"] +
                                                                 IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(id, a, PRIMARY KEY(id DESC)) WITHOUT ROWID"),
      ["row not in PRIMARY KEY order for t", "row not in PRIMARY KEY order for t"], [] of String)
  end

  describe "sound files" do
    IntegrityCheckDifferential.check("with every kind of constraint and index", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT NOT NULL UNIQUE, b REAL CHECK (b > 0), c INT DEFAULT 5, g AS (b * 2) VIRTUAL, s AS (a || 'x') STORED)",
      "CREATE UNIQUE INDEX i ON t(b, a) WHERE b > 1", "CREATE INDEX e ON t(b + c, g)", "CREATE INDEX n ON t(a COLLATE NOCASE DESC)",
      "INSERT INTO t(id, a, b) VALUES (1, 'x', 1), (2, 'X', 2.5), (3, 'y', 3)",
      "ALTER TABLE t ADD COLUMN later TEXT NOT NULL DEFAULT 'old'",
      "CREATE TABLE w(k TEXT COLLATE NOCASE, n, PRIMARY KEY(k, n DESC)) WITHOUT ROWID", "INSERT INTO w VALUES ('a', 1), ('A', 2), ('b', NULL IS NULL)",
      "CREATE TABLE s(id INTEGER PRIMARY KEY, i INT, r REAL, t TEXT, b BLOB, y ANY) STRICT", "INSERT INTO s VALUES (1, 1, 2, 'x', x'00', 1.5), (2, NULL, NULL, NULL, NULL, NULL)",
    ], [] of String)
    IntegrityCheckDifferential.check("with rows enough for several pages", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b)", "CREATE INDEX i ON t(b)",
      "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 3000) INSERT INTO t SELECT i, i * 7 % 3001, i % 5 FROM n",
    ], [] of String)
  end
end
