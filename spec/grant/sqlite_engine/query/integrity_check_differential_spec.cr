require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# PRAGMA integrity_check and quick_check against C SQLite 3.51.0 (#384), on
# files C itself builds. A damaged one is written under one schema and then
# given another through PRAGMA writable_schema, so its rows break the new one.
module IntegrityCheckDifferential
  PRAGMAS = ["PRAGMA integrity_check", "PRAGMA quick_check"]

  # What C and the engine answer to each of *list_of_queries* on the file
  # *list_of_statements* builds, after each has run *list_of_settings* on its
  # own connection. C builds a second file from *list_of_attached_statements*
  # and both attach it as aux. An error is the last line of an answer.
  def self.answers(list_of_statements : Array(String), list_of_settings : Array(String) = [] of String,
                   list_of_attached_statements : Array(String) = [] of String,
                   list_of_queries : Array(String) = PRAGMAS) : {Array(Array(String)), Array(Array(String))}
    directory = File.join(Dir.tempdir, "grant-integrity-#{Random::Secure.hex(6)}")
    FileUtils.mkdir_p(directory)
    begin
      path = build(File.join(directory, "checked.db"), list_of_statements)
      engine_path = File.join(directory, "engine.db")
      FileUtils.cp(path, engine_path)
      unless list_of_attached_statements.empty?
        attached = build(File.join(directory, "attached.db"), list_of_attached_statements)
        list_of_settings = ["ATTACH '#{attached}' AS aux"] + list_of_settings
      end
      expected = with_c(path) do |connection|
        list_of_settings.each { |sql| refuse_error(sql, connection.query(sql).error) }
        list_of_queries.map do |sql|
          outcome = connection.query(sql)
          lines(outcome.list_of_rows, outcome.error)
        end
      end
      session = SQLiteWriteOracle::Pair.open_session(engine_path)
      begin
        list_of_settings.each { |sql| engine_lines(session, sql) }
        {expected, list_of_queries.map { |sql| engine_lines(session, sql) }}
      ensure
        session.database.close
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Builds the file at *path* with C.
  private def self.build(path : String, list_of_statements : Array(String)) : String
    with_c(path) do |connection|
      list_of_statements.each { |sql| refuse_error(sql, connection.query(sql).error) }
    end
    path
  end

  private def self.refuse_error(sql : String, error : String?) : Nil
    raise "C refused #{sql}: #{error}" if error
  end

  private def self.lines(rows : Array(Array(Grant::SQLiteEngine::Value)), error : String?) : Array(String)
    list = rows.map(&.join('|'))
    list << "Error: #{error}" if error
    list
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

  # Registers one example that compares the answers as `answers` gives them;
  # *faults* are C's.
  def self.check_connection(description : String, list_of_statements : Array(String), faults : Array(Array(String)),
                            settings : Array(String) = [] of String, attached : Array(String) = [] of String,
                            queries : Array(String) = PRAGMAS) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      expected, actual = answers(list_of_statements, settings, attached, queries)
      expected.map(&.sort).should eq(faults.map(&.sort))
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

  private def self.engine_lines(session : Grant::SQLiteEngine::Query::Session, sql : String) : Array(String)
    rows = [] of Array(Grant::SQLiteEngine::Value)
    query = session.prepare(sql)
    while query.step
      rows << query.row.dup
    end
    lines(rows, nil)
  rescue error : Grant::SQLiteEngine::SQLError
    lines(rows || [] of Array(Grant::SQLiteEngine::Value), error.message)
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

  describe "the same table name in two databases (#467)" do
    healthy = ["CREATE TABLE m(x, y)", "CREATE INDEX i ON m(y)", "INSERT INTO m VALUES (1, 1), (2, 2)"]
    damaged = ["CREATE TABLE m(x, y)", "CREATE INDEX i ON m(y) WHERE y <> 2", "INSERT INTO m VALUES (1, 1), (2, 2)"] +
              IntegrityCheckDifferential.rewrite("i", "CREATE INDEX i ON m(y)")
    faults = [["row 2 missing from index i", "wrong # of entries in index i"], ["wrong # of entries in index i"]]
    ok = [["ok"], ["ok"]]
    temp = ["CREATE TEMP TABLE m(x, y)", "CREATE INDEX temp.j ON m(x)", "INSERT INTO temp.m VALUES (7, 7)"]
    in_schema = ->(schema : String) { ["PRAGMA #{schema}.integrity_check", "PRAGMA #{schema}.quick_check"] }

    IntegrityCheckDifferential.check_connection("a TEMP table adds no fault to a sound one", healthy, ok, temp)
    IntegrityCheckDifferential.check_connection("a TEMP table hides no fault", damaged, faults, temp)
    IntegrityCheckDifferential.check_connection("a TEMP table hides no fault from the check of main", damaged, faults, temp, queries: in_schema.call("main"))
    IntegrityCheckDifferential.check_connection("the check of temp leaves main out", damaged, ok, temp, queries: in_schema.call("temp"))
    IntegrityCheckDifferential.check_connection("the check of temp passes without a TEMP table", damaged, ok, queries: in_schema.call("temp"))
    IntegrityCheckDifferential.check_connection("an attached sound table adds no fault", healthy, ok, attached: ["CREATE TABLE m(x, y)", "CREATE INDEX j ON m(x)", "INSERT INTO m VALUES (7, 7)"])
    IntegrityCheckDifferential.check_connection("an attached damaged table is reported beside a sound one", healthy, faults, attached: damaged)
    IntegrityCheckDifferential.check_connection("an attached sound table hides no fault of main", damaged, faults, attached: healthy)
    IntegrityCheckDifferential.check_connection("the check of an attached database reports its fault alone", healthy, faults, attached: damaged, queries: in_schema.call("aux"))
    IntegrityCheckDifferential.check_connection("the check of main leaves an attached one out", healthy, ok, attached: damaged, queries: in_schema.call("main"))
  end

  describe "text in UTF-16" do
    {"UTF-16le" => {"Łukasz", "Zoe"}, "UTF-16be" => {"\u{1F600}", "\u{FF21}"}}.each do |encoding, (middle, last)|
      ["", " WITHOUT ROWID"].each do |suffix|
        table = ["PRAGMA encoding = '#{encoding}'", "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b)#{suffix}", "CREATE INDEX i ON t(a)"]
        unique = IntegrityCheckDifferential.rewrite("i", "CREATE UNIQUE INDEX i ON t(a)")
        IntegrityCheckDifferential.check("passes a sound #{encoding} table#{suffix}", table + ["INSERT INTO t VALUES (1, 'Adam', 1), (2, '#{middle}', 2), (3, '#{last}', 3)"] + unique, [] of String)
        IntegrityCheckDifferential.check("reports two rows with one key in #{encoding}#{suffix}", table + ["INSERT INTO t VALUES (1, 'Adam', 1), (2, '#{middle}', 2), (3, '#{last}', 3), (4, '#{last}', 4)"] + unique,
          ["non-unique entry in index i"], [] of String)
      end
      IntegrityCheckDifferential.check("passes text keys of a WITHOUT ROWID table in #{encoding}", ["PRAGMA encoding = '#{encoding}'", "CREATE TABLE t(k TEXT PRIMARY KEY, v TEXT UNIQUE) WITHOUT ROWID",
                                                                                                    "INSERT INTO t VALUES ('Adam', '#{last}'), ('#{middle}', '#{middle}'), ('#{last}', 'Adam')"], [] of String)
    end
    ["\u{FE}", "\u{FF}", "\u{100}", "\u{101}"].each_cons_pair do |left, right|
      IntegrityCheckDifferential.check("passes #{left.inspect} beside #{right.inspect} in UTF-16le", ["PRAGMA encoding = 'UTF-16le'", "CREATE TABLE t(a TEXT UNIQUE)", "INSERT INTO t VALUES ('A'), ('#{left}'), ('#{right}'), ('Z')"], [] of String)
    end
  end

  describe "the number of a row" do
    IntegrityCheckDifferential.check_connection("is its place in the table, not its rowid", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT)", "CREATE INDEX i ON t(b COLLATE NOCASE)", "INSERT INTO t VALUES (10, 'x', 'X'), (20, 'y', 'z')",
    ] + IntegrityCheckDifferential.rewrite("i", "CREATE INDEX i ON t(a COLLATE NOCASE)"),
      [["row 1 values differ from index i", "row 2 missing from index i"], ["ok"]])
    IntegrityCheckDifferential.check_connection("is there for a WITHOUT ROWID table", [
      "CREATE TABLE t(id PRIMARY KEY, a, b) WITHOUT ROWID", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (10, 1, 1), (20, 2, 3)",
    ] + IntegrityCheckDifferential.rewrite("i", "CREATE INDEX i ON t(b)"),
      [["row 2 missing from index i"], ["ok"]])
    IntegrityCheckDifferential.check_connection("is named when an entry has a value after its rowid", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT)", "CREATE TABLE w(a TEXT, r INT, z, PRIMARY KEY(a, r)) WITHOUT ROWID", "CREATE INDEX i ON t(a)",
      "INSERT INTO t VALUES (1, 'x'), (2, 'y')", "INSERT INTO w VALUES ('x', 1, 99), ('y', 2, 98)", "PRAGMA writable_schema = ON",
      "CREATE TEMP TABLE roots AS SELECT name, rootpage FROM main.sqlite_schema WHERE name IN ('i', 'w')",
      "UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM roots WHERE roots.name <> sqlite_schema.name) WHERE name IN ('i', 'w')",
    ], [["rowid not at end-of-record for row 1 of index i", "rowid not at end-of-record for row 2 of index i"], ["ok"]])
  end

  describe "a CHECK" do
    table = ->(checks : String) { ["CREATE TABLE t(id INTEGER PRIMARY KEY, a, #{checks})", "PRAGMA ignore_check_constraints = ON"] }
    failed = "CHECK constraint failed in t"
    IntegrityCheckDifferential.check_connection("that raises an error ends the check after the faults before it", table.call("CHECK (abs(a) > 0)") + ["INSERT INTO t VALUES (1, 0), (2, -9223372036854775808), (3, 0)"],
      [[failed, "Error: integer overflow"], [failed, "Error: integer overflow"]])
    IntegrityCheckDifferential.check_connection("declared last is read first, before one that raises", table.call("CHECK (abs(a) > 0), CHECK (a <> -9223372036854775808)") + ["INSERT INTO t VALUES (1, -9223372036854775808)"],
      [[failed], [failed]])
    IntegrityCheckDifferential.check_connection("declared first is read after one that raises", table.call("CHECK (a <> -9223372036854775808), CHECK (abs(a) > 0)") + ["INSERT INTO t VALUES (1, -9223372036854775808)"],
      [["Error: integer overflow"], ["Error: integer overflow"]])
    IntegrityCheckDifferential.check_connection("with an unknown function fails for a table without a row, before any other fault", [
      "CREATE TABLE u(a)", "INSERT INTO u VALUES (NULL)", "CREATE TABLE t(a)",
    ] + IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(a CHECK (nosuch(a)))") + IntegrityCheckDifferential.rewrite("u", "CREATE TABLE u(a NOT NULL)"),
      [["Error: unknown function: nosuch()"], ["Error: unknown function: nosuch()"]])
    IntegrityCheckDifferential.check_connection("is left out while ignore_check_constraints is on, and read again after it", table.call("CHECK (a > 0)") + ["INSERT INTO t VALUES (1, -1)"],
      [["0"], [] of String, ["1"], ["ok"], [] of String, [failed]],
      queries: ["PRAGMA ignore_check_constraints", "PRAGMA ignore_check_constraints = ON", "PRAGMA ignore_check_constraints", "PRAGMA integrity_check", "PRAGMA ignore_check_constraints = OFF", "PRAGMA integrity_check"])
    IntegrityCheckDifferential.check_connection("is left out of writes while ignore_check_constraints is on", ["CREATE TABLE t(id INTEGER PRIMARY KEY, a CHECK (a > 0))"],
      [["Error: CHECK constraint failed: a > 0"], [] of String, [] of String, [] of String, [] of String, ["1|-2", "2|5"], ["Error: CHECK constraint failed: a > 0"]],
      queries: ["INSERT INTO t VALUES (1, -1)", "PRAGMA ignore_check_constraints = ON", "INSERT INTO t VALUES (1, -1), (2, 5)", "UPDATE t SET a = -2 WHERE id = 1", "PRAGMA ignore_check_constraints = OFF", "SELECT * FROM t",
                "UPDATE t SET a = -3 WHERE id = 2"])
  end

  describe "a CHECK that calls unistr()" do
    escape = ->(text : String) { "unistr('#{text}')" }
    table = ->(check : String) { ["CREATE TABLE t(id INTEGER PRIMARY KEY, a CHECK (#{check}))", "PRAGMA ignore_check_constraints = ON", "INSERT INTO t VALUES (1, 'a')"] }
    IntegrityCheckDifferential.check_connection("finds a sound row sound", table.call("#{escape.call("\\0061")} = a"), [["ok"], ["ok"]])
    IntegrityCheckDifferential.check_connection("finds a row it refuses", table.call("#{escape.call("\\0062")} = a"), [["CHECK constraint failed in t"]] * 2)
    IntegrityCheckDifferential.check_connection("fails for an unknown function beside it", ["CREATE TABLE t(a)"] + IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(a CHECK (#{escape.call("a")} = nosuch(a)))"),
      [["Error: unknown function: nosuch()"]] * 2)
    IntegrityCheckDifferential.check_connection("gives C's text for every kind of escape", ["CREATE TABLE t(a)"], [
      ["61|C3BF|C480"], ["ED9FBF|EE8080|EFBFBF"], ["F0908080|F48FBFBF"], ["5C|6162C3A963|"], ["ED9FBF"], [""], ["F4908080"], ["66003030"],
    ], queries: [
      "SELECT hex(#{escape.call("\\0061")}), hex(#{escape.call("\\u00fF")}), hex(#{escape.call("\\0100")})",
      "SELECT hex(#{escape.call("\\uD7FF")}), hex(#{escape.call("\\E000")}), hex(#{escape.call("\\FFFF")})",
      "SELECT hex(#{escape.call("\\+010000")}), hex(#{escape.call("\\U0010FFFF")})",
      "SELECT hex(#{escape.call("\\\\")}), hex(#{escape.call("ab\\00e9c")}), hex(#{escape.call("")})",
      "SELECT hex(#{escape.call("\\+00D7FF")})",
      "SELECT unistr(NULL)",
      "SELECT hex(#{escape.call("\\+110000")})",
      "SELECT hex(unistr(CAST(x'66003030' AS TEXT)))",
    ])
    IntegrityCheckDifferential.check_connection("refuses what is no escape", ["CREATE TABLE t(a)"], [["Error: invalid Unicode escape"]] * 7,
      queries: ["\\", "\\00e", "\\u12G4", "\\+12345", "\\U0010FFF", "\\x41", "a\\ "].map { |text| "SELECT #{escape.call(text)}" })
  end

  # A number is the most faults to report; anything else names one table.
  describe "the argument" do
    faults = ->(count : UInt8) { [["NULL value in t.a"] * count] * 2 }
    damaged = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a)", "CREATE TABLE u(a)", "CREATE VIEW v AS SELECT 1", "INSERT INTO t VALUES (1, NULL), (2, NULL), (3, NULL)", "INSERT INTO u VALUES (1)"] +
              IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(id INTEGER PRIMARY KEY, a NOT NULL)")
    ask = ->(argument : String) { ["PRAGMA integrity_check(#{argument})", "PRAGMA quick_check = #{argument}"] }
    {"1" => 1_u8, "2" => 2_u8, "3" => 3_u8, "4" => 3_u8, "0" => 3_u8, "-0" => 3_u8, "-1" => 1_u8, "-2" => 2_u8, "+2" => 2_u8, "1.5" => 1_u8, "0x2" => 2_u8, "2147483647" => 3_u8, "t" => 3_u8, "T" => 3_u8, "'t'" => 3_u8}.each do |argument, count|
      IntegrityCheckDifferential.check_connection("#{argument} gives #{count} of 3 faults", damaged, faults.call(count), queries: ask.call(argument))
    end
    {"u", "v", "sqlite_schema"}.each do |name|
      IntegrityCheckDifferential.check_connection("#{name} leaves out the faults of another table", damaged, [["ok"]] * 2, queries: ask.call(name))
    end
    {"nosuch", "2147483648", "-2147483648"}.each do |name|
      IntegrityCheckDifferential.check_connection("#{name} names no table", damaged, [["Error: no such table: #{name}"]] * 2, queries: ask.call(name))
    end
    IntegrityCheckDifferential.check_connection("in quotes is a name, a number too", damaged, [["Error: no such table: 1"]] * 2, queries: ask.call("'1'"))
    IntegrityCheckDifferential.check_connection("of pragma_integrity_check is a name", damaged, [["NULL value in t.a"] * 3, ["ok"]],
      queries: ["SELECT integrity_check FROM pragma_integrity_check('t')", "SELECT quick_check FROM pragma_quick_check('u')"])
    IntegrityCheckDifferential.check_connection("names a table of the named database, or of the first that has it", damaged,
      [["ok"], ["NULL value in t.a"] * 3, ["ok"], ["Error: no such table: aux.v"], ["NULL value in w.a"], ["Error: no such table: main.w"]],
      attached: ["CREATE TABLE t(a)", "INSERT INTO t VALUES (NULL)", "CREATE TABLE u(a)", "CREATE TABLE w(a)", "INSERT INTO w VALUES (NULL)"] + IntegrityCheckDifferential.rewrite("w", "CREATE TABLE w(a NOT NULL)"),
      queries: ["PRAGMA aux.integrity_check(t)", "PRAGMA integrity_check(t)", "PRAGMA aux.integrity_check(u)", "PRAGMA aux.integrity_check(v)", "PRAGMA integrity_check(w)", "PRAGMA main.integrity_check(w)"])
  end

  # The check reads the named file and leaves the faults of the others out.
  describe "the schema given to the function" do
    {"a rollback journal" => [] of String, "WAL mode" => ["PRAGMA journal_mode = WAL"]}.each do |mode, set_mode|
      main = set_mode + ["CREATE TABLE t(a)", "CREATE TABLE u(a)", "INSERT INTO t VALUES (NULL), (NULL)"] + IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(a NOT NULL)")
      attached = set_mode + ["CREATE TABLE t(a)", "CREATE TABLE w(a)", "INSERT INTO t VALUES (NULL)", "INSERT INTO w VALUES (NULL)"] + IntegrityCheckDifferential.rewrite("w", "CREATE TABLE w(a NOT NULL)")
      answers_of = {
        "'t', 'aux'"   => ["ok"],
        "'t', 'AUX'"   => ["ok"],
        "'t', 'main'"  => ["NULL value in t.a"] * 2,
        "'t'"          => ["NULL value in t.a"] * 2,
        "'t', NULL"    => ["NULL value in t.a"] * 2,
        "NULL, 'aux'"  => ["NULL value in w.a"],
        "NULL, 'main'" => ["NULL value in t.a"] * 2,
        "'w', 'aux'"   => ["NULL value in w.a"],
        "'w', 'main'"  => ["Error: no such table: main.w"],
        "'u', 'aux'"   => ["Error: no such table: aux.u"],
        "'t', 'none'"  => ["Error: unknown database 'none'"],
      }
      ["integrity_check", "quick_check"].each do |name|
        IntegrityCheckDifferential.check_connection("#{mode}: pragma_#{name}", main, answers_of.values, attached: attached,
          queries: answers_of.keys.map { |arguments| "SELECT * FROM pragma_#{name}(#{arguments})" })
        IntegrityCheckDifferential.check_connection("#{mode}: pragma_#{name} with the schema of a row", main, [["ok"], ["NULL value in t.a"] * 2], attached: attached,
          queries: ["aux", "main"].map { |schema| "SELECT p.#{name} FROM (SELECT '#{schema}' AS s) AS x, pragma_#{name}('t', x.s) AS p" })
      end
    end
  end

  describe "pragma_integrity_check read as a table" do
    read = ["SELECT integrity_check FROM pragma_integrity_check", "SELECT count(*) FROM pragma_integrity_check"]
    IntegrityCheckDifferential.check_connection("gives ok for a sound database", ["CREATE TABLE t(a UNIQUE)", "INSERT INTO t VALUES (1)"], [["ok"], ["1"]], queries: read)
    IntegrityCheckDifferential.check_connection("gives one row for each fault", ["CREATE TABLE t(a)", "INSERT INTO t VALUES (NULL), (1), (NULL)"] + IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(a NOT NULL)"),
      [["NULL value in t.a", "NULL value in t.a"], ["2"]], queries: read)
    IntegrityCheckDifferential.check_connection("raises the error of a CHECK", ["CREATE TABLE t(a CHECK (abs(a) > 0))", "PRAGMA ignore_check_constraints = ON", "INSERT INTO t VALUES (-9223372036854775808)"],
      [["Error: SQL logic error"], ["Error: SQL logic error"]], queries: read)
    IntegrityCheckDifferential.check_connection("names a function that is not there", ["CREATE TABLE t(a)"] + IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(a CHECK (nosuch(a)))"),
      [["Error: unknown function: nosuch()"], ["Error: unknown function: nosuch()"]], queries: read)
  end

  describe "the number of faults reported" do
    {99, 100, 101}.each do |faults|
      IntegrityCheckDifferential.check_connection("stops at 100: #{faults} faults", [
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a)", "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < #{faults}) INSERT INTO t SELECT i, NULL FROM n",
      ] + IntegrityCheckDifferential.rewrite("t", "CREATE TABLE t(id INTEGER PRIMARY KEY, a NOT NULL)"),
        [["NULL value in t.a"] * Math.min(faults, 100)] * 2)
    end
    IntegrityCheckDifferential.check_connection("stops at 100 over two databases, before an error in a later row", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a CHECK (abs(a) > 0))", "PRAGMA ignore_check_constraints = ON",
      "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 60) INSERT INTO t SELECT i, 0 FROM n",
    ], [["CHECK constraint failed in t"] * 100] * 2, attached: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a CHECK (abs(a) > 0))", "PRAGMA ignore_check_constraints = ON",
      "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 40) INSERT INTO t SELECT i, 0 FROM n", "INSERT INTO t VALUES (41, -9223372036854775808)",
    ])
  end
end
