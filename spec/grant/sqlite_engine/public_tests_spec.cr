require "spec"
require "../../support/sqlite_engine/public_tests"
require "../../support/sqlite_engine/reference_library"

# The comparison SQLite's own tests run under (issue #371): each helper is
# handed two databases that differ in one thing, and must report it.
module PublicTestsSpecFixture
  alias Kind = SQLitePublicTests::DifferenceKind

  # Runs *shared* on both sides, then *c_only* and *engine_only* on one, and
  # returns what the comparison finds.
  def self.state_differences(shared : Array(String), c_only : Array(String) = [] of String, engine_only : Array(String) = [] of String) : Array({Kind, String})
    with_engines do |engines|
      shared.each do |sql|
        engines.c_step(sql).outcome.error.should be_nil
        engines.engine_step(sql).outcome.error.should be_nil
      end
      engines.state_differences.should be_empty
      c_only.each { |sql| engines.c_step(sql).outcome.error.should be_nil }
      engine_only.each { |sql| engines.engine_step(sql).outcome.error.should be_nil }
      engines.state_differences
    end
  end

  def self.with_engines(&)
    with_directory do |directory|
      engines = SQLitePublicTests::Engines.new(directory, "test.db")
      begin
        yield engines
      ensure
        engines.close
      end
    end
  end

  def self.with_directory(&)
    directory = File.tempname("grant-public-tests-spec")
    Dir.mkdir_p(directory)
    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # The report of records written as the extraction writes them.
  def self.report(*lines : String, fatal_positions : Array(String) = [] of String) : SQLitePublicTests::Report
    report = SQLitePublicTests::Report.new
    records = lines.map { |line| SQLitePublicTests::Record.from_json(line) }.to_a
    with_directory { |directory| SQLitePublicTests::FileRun.new(File.join(directory, "run"), report, fatal_positions).run(records) }
    report
  end

  def self.sql_line(sql : String, mode : String = "exec", expected_rows : Array(String)? = nil, expected_error : String? = nil) : String
    {file: "x.test", test: "x-1", kind: "sql", sql: sql, mode: mode, expected_rows: expected_rows, expected_error: expected_error}.to_json
  end

  def self.difference(detail : String) : SQLitePublicTests::Difference
    SQLitePublicTests::Difference.new("x.test/x-1#1.1", Kind::Rows, "INSERT", detail, [] of String)
  end

  def self.known(keys : Array(String), refused : Hash(String, Array(String)) = {} of String => Array(String)) : SQLitePublicTests::KnownDifferences
    cause = SQLitePublicTests::KnownDifferences::Cause.new(352_u32, "a cause", keys)
    SQLitePublicTests::KnownDifferences.new([cause], refused)
  end
end

describe SQLitePublicTests::Engines do
  describe "#state_differences" do
    it "reports a row only one side holds, in the tables and in the file" do
      found = PublicTestsSpecFixture.state_differences(["CREATE TABLE t(a UNIQUE)", "INSERT INTO t VALUES (1)"], engine_only: ["INSERT INTO t VALUES (2)"])
      found.map(&.first).should eq [SQLitePublicTests::DifferenceKind::Rows, SQLitePublicTests::DifferenceKind::File]
      found.first.last.should contain "i:2"
    end

    context "at the boundary, with nothing different" do
      it "finds nothing where both sides ran the same statements, inside a transaction too" do
        PublicTestsSpecFixture.state_differences(["CREATE TABLE t(a UNIQUE)", "INSERT INTO t VALUES (1), (NULL)"]).should be_empty
        PublicTestsSpecFixture.state_differences(["CREATE TABLE t(a)", "BEGIN", "INSERT INTO t VALUES (1)"]).should be_empty
      end
    end

    context "just past the boundary, with one thing different" do
      it "reports one value that differs, and the same value under another rowid" do
        shared = ["CREATE TABLE t(a)", "INSERT INTO t VALUES (1), (2)"]
        PublicTestsSpecFixture.state_differences(shared, c_only: ["UPDATE t SET a = 3 WHERE a = 2"]).should_not be_empty
        PublicTestsSpecFixture.state_differences(shared, engine_only: ["UPDATE t SET rowid = 9 WHERE a = 2"]).should_not be_empty
      end

      it "reports an uncommitted row inside a transaction" do
        found = PublicTestsSpecFixture.state_differences(["CREATE TABLE t(a)", "BEGIN"], c_only: ["INSERT INTO t VALUES (1)"])
        found.map(&.first).should eq [SQLitePublicTests::DifferenceKind::Rows]
      end

      it "reports a row of a TEMP table, of a table without rowid and of an attached database" do
        ["CREATE TEMP TABLE t(a)", "CREATE TABLE t(a PRIMARY KEY) WITHOUT ROWID", "ATTACH 'other.db' AS other; "].each do |sql|
          shared = sql.starts_with?("ATTACH") ? [sql, "CREATE TABLE other.t(a)"] : [sql]
          found = PublicTestsSpecFixture.state_differences(shared, c_only: ["INSERT INTO t VALUES (1)"])
          found.map(&.first).should contain SQLitePublicTests::DifferenceKind::Rows
        end
      end

      it "reports a transaction only one side has open" do
        found = PublicTestsSpecFixture.state_differences(["CREATE TABLE t(a)"], engine_only: ["BEGIN"])
        found.map(&.first).should eq [SQLitePublicTests::DifferenceKind::Transaction]
      end

      it "keeps PRAGMA defer_foreign_keys on through its own reads" do
        PublicTestsSpecFixture.with_engines do |engines|
          ["CREATE TABLE t(a)", "PRAGMA defer_foreign_keys = ON"].each do |sql|
            engines.c_step(sql)
            engines.engine_step(sql)
          end
          engines.state_differences.should be_empty
          engines.c_step("PRAGMA defer_foreign_keys").outcome.list_of_rows.should eq [[1_i64]]
          engines.engine_step("PRAGMA defer_foreign_keys").outcome.list_of_rows.should eq [[1_i64]]
        end
      end
    end
  end

  describe "#file_differences" do
    it "reports index entries that do not match their rows, and a broken foreign key" do
      PublicTestsSpecFixture.with_engines do |engines|
        ["CREATE TABLE t(a, b)", "CREATE INDEX i ON t(a)", "INSERT INTO t VALUES (1, 2)"].each do |sql|
          engines.c_step(sql)
          engines.engine_step(sql)
        end
        engines.file_differences.should be_empty
        # C rewrites the engine's file so that the index names the other column.
        writer = SQLiteQueryOracle::Connection.new(engines.file_of("engine"))
        writer.exec("PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = 'CREATE INDEX i ON t(b)' WHERE name = 'i';").should be_nil
        writer.close
        engines.file_differences.map(&.first).should contain SQLitePublicTests::DifferenceKind::Integrity
      end
      found = PublicTestsSpecFixture.state_differences(["CREATE TABLE p(a PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(a))"], engine_only: ["INSERT INTO c VALUES (1)"])
      found.map(&.first).should contain SQLitePublicTests::DifferenceKind::ForeignKeys
    end

    context "at the boundary, with nothing different" do
      it "finds nothing in two equal files, read again after each write" do
        PublicTestsSpecFixture.with_engines do |engines|
          ["CREATE TABLE t(a UNIQUE)", "INSERT INTO t VALUES (1)", "DELETE FROM t"].each do |sql|
            engines.c_step(sql)
            engines.engine_step(sql)
            engines.file_differences.should be_empty
          end
        end
      end
    end

    context "just past the boundary, with one thing different" do
      it "reports one row that only the engine's file holds" do
        PublicTestsSpecFixture.with_engines do |engines|
          engines.c_step("CREATE TABLE t(a)")
          engines.engine_step("CREATE TABLE t(a)")
          engines.engine_step("INSERT INTO t VALUES (1)")
          found = engines.file_differences
          found.should_not be_empty
          found.map(&.first).should eq [SQLitePublicTests::DifferenceKind::File]
        end
      end
    end
  end

  describe "#result_difference" do
    it "reports one error, one row and one count that differ" do
      PublicTestsSpecFixture.with_engines do |engines|
        engines.c_step("CREATE TABLE t(a)")
        engines.engine_step("CREATE TABLE t(a)")
        engines.result_difference("SELECT 1", engines.c_step("SELECT 1"), engines.engine_step("SELECT 1")).should be_nil
        engines.result_difference("SELECT 1", engines.c_step("SELECT 1"), engines.engine_step("SELECT 2")).should_not be_nil
        engines.result_difference("SELECT 1", engines.c_step("SELECT 1"), engines.engine_step("SELECT nosuch")).should_not be_nil
        expected = engines.c_step("INSERT INTO t VALUES (1), (2)")
        actual = engines.engine_step("INSERT INTO t VALUES (1)")
        engines.result_difference("INSERT INTO t", expected, actual).to_s.should contain "changes()"
      end
    end

    context "at the boundary, with nothing different" do
      it "finds nothing in two equal results or two equal errors" do
        PublicTestsSpecFixture.with_engines do |engines|
          ["SELECT 1, 'a'", "SELECT nosuch"].each do |sql|
            engines.result_difference(sql, engines.c_step(sql), engines.engine_step(sql)).should be_nil
          end
        end
      end
    end

    context "just past the boundary, with one thing different" do
      it "reports one column name, and two rows in another order than ORDER BY asks for" do
        PublicTestsSpecFixture.with_engines do |engines|
          engines.result_difference("SELECT 1", engines.c_step("SELECT 1 AS a"), engines.engine_step("SELECT 1 AS b")).should_not be_nil
          ordered = "SELECT 1 AS n UNION ALL SELECT 2 ORDER BY 1"
          reverse = "SELECT 1 AS n UNION ALL SELECT 2 ORDER BY 1 DESC"
          engines.result_difference(ordered, engines.c_step(ordered), engines.engine_step(reverse)).should_not be_nil
        end
      end
    end
  end

  describe ".outcome_difference" do
    it "reports two reads that fail alike, and a row held twice on one side" do
      failed = SQLiteQueryOracle::Outcome.new([] of String, [] of Array(Grant::SQLiteEngine::Value), "no such table: t", [] of Bool)
      SQLitePublicTests::Engines.outcome_difference("rows of t", failed, failed).should_not be_nil
      once = failed.copy_with(error: nil, list_of_rows: [[1_i64.as(Grant::SQLiteEngine::Value)]])
      twice = once.copy_with(list_of_rows: once.list_of_rows * 2)
      SQLitePublicTests::Engines.outcome_difference("rows of t", once, once).should be_nil
      SQLitePublicTests::Engines.outcome_difference("rows of t", once, twice).to_s.should contain "C has 1 rows, engine 2"
    end

    context "at the boundary, with nothing different" do
      it "finds nothing in the same rows in another order" do
        PublicTestsSpecFixture.with_engines do |engines|
          up = engines.c_step("SELECT 1 UNION ALL SELECT 2").outcome
          down = engines.c_step("SELECT 2 UNION ALL SELECT 1").outcome
          SQLitePublicTests::Engines.outcome_difference("rows of t", up, down).should be_nil
        end
      end
    end

    context "just past the boundary, with one thing different" do
      it "tells an integer from an equal real, a text from an equal blob and NULL from an empty text" do
        PublicTestsSpecFixture.with_engines do |engines|
          rows = ->(sql : String) { engines.c_step(sql).outcome }
          [{"SELECT 1", "SELECT 1.0"}, {"SELECT 'a'", "SELECT x'61'"}, {"SELECT NULL", "SELECT ''"}].each do |left, right|
            SQLitePublicTests::Engines.outcome_difference(left, rows.call(left), rows.call(left)).should be_nil
            SQLitePublicTests::Engines.outcome_difference(left, rows.call(left), rows.call(right)).should_not be_nil
          end
        end
      end
    end
  end

  describe "#copy_c_to_engine" do
    it "gives the engine C's rows, TEMP objects, attached files and settings" do
      PublicTestsSpecFixture.with_engines do |engines|
        ["PRAGMA foreign_keys = ON", "CREATE TABLE t(a)", "INSERT INTO t VALUES (1)", "CREATE TEMP TABLE s(b)", "INSERT INTO s(rowid, b) VALUES (7, 'x')",
         "CREATE TEMP TABLE w(k PRIMARY KEY, v) WITHOUT ROWID", "INSERT INTO w VALUES ('k', 4)",
         "ATTACH 'other.db' AS other", "CREATE TABLE other.o(c)", "INSERT INTO o VALUES (3)"].each do |sql|
          engines.c_step(sql).outcome.error.should be_nil
        end
        engines.copy_c_to_engine.should be_nil
        engines.state_differences.should be_empty
        engines.engine_step("PRAGMA foreign_keys").outcome.list_of_rows.should eq [[1_i64]]
      end
    end

    context "at the boundary, with nothing different" do
      it "changes nothing that can be seen where both sides were equal" do
        PublicTestsSpecFixture.with_engines do |engines|
          engines.c_step("CREATE TABLE t(a)")
          engines.engine_step("CREATE TABLE t(a)")
          engines.copy_c_to_engine.should be_nil
          engines.state_differences.should be_empty
        end
      end
    end

    context "just past the boundary, with one thing different" do
      it "drops the one row only the engine held" do
        PublicTestsSpecFixture.with_engines do |engines|
          engines.c_step("CREATE TABLE t(a)")
          engines.engine_step("CREATE TABLE t(a)")
          engines.engine_step("INSERT INTO t VALUES (1)")
          engines.copy_c_to_engine.should be_nil
          engines.engine_step("SELECT * FROM t").outcome.list_of_rows.should be_empty
        end
      end
    end
  end
end

describe SQLitePublicTests::FileRun do
  it "matches C on plain statements and checks the result the test gives" do
    report = PublicTestsSpecFixture.report(
      PublicTestsSpecFixture.sql_line("CREATE TABLE t(a UNIQUE); INSERT INTO t VALUES (1), (2.5); SELECT * FROM t", expected_rows: ["1", "2.5"]),
      PublicTestsSpecFixture.sql_line("INSERT INTO t VALUES (1); SELECT 1", mode: "catch", expected_error: "UNIQUE constraint failed: t.a"))
    report.list_of_differences.should be_empty
    report.counts["statements matching C"].should eq 4
    report.counts["expected results that both return"].should eq 2
    report.counts["statements after an error in their block, not run"].should eq 1
  end

  it "counts an expected result that C does not return" do
    report = PublicTestsSpecFixture.report(PublicTestsSpecFixture.sql_line("SELECT 1", expected_rows: ["2"]))
    report.list_of_unreproduced_results.size.should eq 1
    report.list_of_differences.should be_empty
  end

  it "gives both sides the same random values, in a trigger too" do
    report = PublicTestsSpecFixture.report(
      PublicTestsSpecFixture.sql_line("CREATE TABLE t(a, b, c); CREATE TABLE log(d); CREATE TRIGGER g AFTER INSERT ON t BEGIN INSERT INTO log VALUES (random()); END"),
      PublicTestsSpecFixture.sql_line("INSERT INTO t VALUES (random(), randomblob(9), randstr(3, 30)), (random(), randomblob(2), randstr(4, 4)); SELECT count(DISTINCT a) FROM t", expected_rows: ["2"]))
    report.list_of_differences.should be_empty
    report.counts["expected results that both return"].should eq 1
  end

  it "leaves out only the row of PRAGMA count_changes, and compares the rest" do
    setup = "CREATE TABLE t(a UNIQUE ON CONFLICT IGNORE); PRAGMA count_changes = ON"
    report = PublicTestsSpecFixture.report(
      PublicTestsSpecFixture.sql_line(setup),
      PublicTestsSpecFixture.sql_line("INSERT INTO t VALUES (1), (2); DELETE FROM t WHERE a = 1", expected_rows: ["2", "1"]))
    report.list_of_differences.should be_empty
    report.counts["writes where only C returns the row of PRAGMA count_changes (#406)"].should eq 2
    report.counts["expected results that both return"].should eq 1
  end

  it "goes on without a statement the engine refuses inside a transaction" do
    report = PublicTestsSpecFixture.report(
      PublicTestsSpecFixture.sql_line("CREATE TABLE t(a); BEGIN; EXPLAIN SELECT 1; INSERT INTO t VALUES (1); COMMIT; SELECT a FROM t"))
    report.list_of_refusals.size.should eq 1
    report.list_of_refusals.first.c_error.should eq "not run"
    report.counts["statements matching C"].should eq 5
  end

  it "leaves out only the column name of ALTER TABLE's own check, and compares the rest" do
    report = PublicTestsSpecFixture.report(
      PublicTestsSpecFixture.sql_line("CREATE TABLE t(a); INSERT INTO t VALUES (1); ALTER TABLE t ADD COLUMN b CHECK (b > 0); SELECT * FROM t", expected_rows: ["1", ""]))
    report.list_of_differences.should be_empty
    report.counts["ALTER TABLE ADD COLUMN where only C names a result column of its own check"].should eq 1
    report.counts["statements matching C"].should eq 4
  end

  it "reports a statement that ended the process, and compares what follows it" do
    report = PublicTestsSpecFixture.report(
      PublicTestsSpecFixture.sql_line("CREATE TABLE t(a); INSERT INTO t VALUES (1); SELECT a FROM t"), fatal_positions: ["x.test/x-1#1.2"])
    report.list_of_differences.map(&.detail).should eq ["C ok, the engine ended the process"]
    report.counts["statements compared"].should eq 3
    report.counts["statements matching C"].should eq 2
  end

  it "keeps the rows when a test closes its database and loses them when it deletes the file" do
    close = %({"file":"x.test","test":"x-1","kind":"close"})
    open = %({"file":"x.test","test":"x-1","kind":"open","path":"test.db"})
    delete = %({"file":"x.test","test":"x-1","kind":"delete","path":"test.db"})
    create = PublicTestsSpecFixture.sql_line("CREATE TABLE t(a)")
    kept = PublicTestsSpecFixture.report(create, close, open, PublicTestsSpecFixture.sql_line("SELECT * FROM t"))
    kept.counts["statements that fail in C"]?.should be_nil
    lost = PublicTestsSpecFixture.report(create, close, delete, open, PublicTestsSpecFixture.sql_line("SELECT * FROM t"))
    lost.counts["statements that fail in C"].should eq 1
  end
end

describe SQLitePublicTests::ExpectedResult do
  it "refuses one value too few, one too many and one that differs" do
    PublicTestsSpecFixture.with_engines do |engines|
      results = [engines.c_step("SELECT 1 AS n, NULL AS m")]
      matches = ->(mode : String, rows : Array(String)) do
        record = SQLitePublicTests::Record.from_json(PublicTestsSpecFixture.sql_line("", mode: mode, expected_rows: rows))
        SQLitePublicTests::ExpectedResult.difference(record, results).nil?
      end
      matches.call("exec", ["1", ""]).should be_true
      matches.call("names", ["n", "1", "m", ""]).should be_true
      matches.call("one", ["1"]).should be_true
      matches.call("exec", ["1"]).should be_false
      matches.call("exec", ["1", "", ""]).should be_false
      matches.call("exec", ["2", ""]).should be_false
    end
  end
end

describe SQLitePublicTests::KnownDifferences do
  it "passes a listed difference and fails one whose detail changed" do
    listed = PublicTestsSpecFixture.difference("only engine: 1")
    changed = PublicTestsSpecFixture.difference("only engine: 2")
    known = PublicTestsSpecFixture.known([listed.key])
    report = SQLitePublicTests::Report.new
    report.list_of_differences << listed
    known.failures(report).should be_empty
    report.list_of_differences << changed
    known.failures(report).size.should eq 1
    known.failures(report).first.should contain changed.key
    known.list_of_absent_keys(report, ["x.test"]).should be_empty
    known.list_of_absent_keys(SQLitePublicTests::Report.new, ["x.test"]).should eq [{352_u32, listed.key}]
    known.list_of_absent_keys(SQLitePublicTests::Report.new, ["y.test"]).should be_empty
  end

  it "passes as many differences of a listed statement form as the file has, and fails one more" do
    form = SQLitePublicTests::KnownDifferences::StatementForm.new(406_u32, "a cause", "\\A\\s*EXPLAIN\\s+QUERY", "SCAN", {"x.test" => 1_u32})
    known = SQLitePublicTests::KnownDifferences.new([] of SQLitePublicTests::KnownDifferences::Cause, {} of String => Array(String), [form])
    plan = SQLitePublicTests::Difference.new("x.test/x-1#1.1", :result, "explain query plan SELECT 1", "SCAN t1", [] of String)
    row = SQLitePublicTests::Difference.new("x.test/x-1#1.1", :rows, "explain query plan SELECT 1", "SCAN t1", [] of String)
    report = SQLitePublicTests::Report.new
    report.list_of_differences << plan
    known.failures(report).should be_empty
    known.issue_of(plan).should eq 406
    known.issue_of(row).should be_nil
    report.list_of_differences << plan
    known.failures(report).size.should eq 1
    known.failures(report).first.should contain "x.test: 2, listed 1"
    both = SQLitePublicTests::KnownDifferences.new([SQLitePublicTests::KnownDifferences::Cause.new(406_u32, "a cause", [plan.key])], {} of String => Array(String), [form])
    both.failures(report).should be_empty
  end

  it "fails a refusal at a statement it does not list" do
    known = PublicTestsSpecFixture.known([] of String, {"a virtual table" => ["x.test/x-1#1.1"]})
    report = SQLitePublicTests::Report.new
    report.list_of_refusals << SQLitePublicTests::Refusal.new("x.test/x-1#1.1", "a virtual table", "CREATE VIRTUAL TABLE", nil)
    known.failures(report).should be_empty
    report.list_of_refusals << SQLitePublicTests::Refusal.new("x.test/x-1#1.2", "a virtual table", "CREATE VIRTUAL TABLE", nil)
    known.failures(report).size.should eq 1
  end
end
