require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# C SQLite 3.51.0 reads a DEFAULT without parentheses that is a name as
# text, quoted or not; only a bare TRUE or FALSE is a number (#404).
private def matches_c(description : String, statements : Array(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    report = TriggerReport.new
    work = File.join(Dir.tempdir, "grant-default-name-#{Random::Secure.hex(6)}")
    begin
      TriggerDifferential.new(report, work).run(TriggerScenario.new(description, statements))
    ensure
      FileUtils.rm_rf(work)
    end
    report.list_of_differences.should eq([] of String)
    report.list_of_unexpressed.should eq([] of String)
  end
end

private READ = ["SELECT a, s, typeof(s) FROM t", "PRAGMA table_info(t)"]

describe "SQLite engine: a DEFAULT that is a name" do
  # A keyword usable as a name, the name of another column and of the rowid,
  # and quotes inside a quoted name are names like any other.
  names = {"active", "Active", %("active"), "[active]", "`act``ive`", %("it's"), %("a""b"), "key", "action", "indexed", "abort", "a", "rowid", %("true"), "[true]", "`null`", %("5"), "[current_date]"}
  names.each do |name|
    matches_c "stores the text of DEFAULT #{name}", ["CREATE TABLE t(a INTEGER PRIMARY KEY, s DEFAULT #{name})", "INSERT INTO t(a) VALUES (1)", "INSERT INTO t DEFAULT VALUES"] + READ
    matches_c "reads the text of DEFAULT #{name} for a row stored before ADD COLUMN", ["CREATE TABLE t(a INTEGER PRIMARY KEY)", "INSERT INTO t VALUES (1)", "ALTER TABLE t ADD COLUMN s NOT NULL DEFAULT #{name}"] + READ + ["UPDATE t SET a = 2"] + READ
  end

  {"TEXT", "INTEGER", "REAL", "BLOB"}.each do |type|
    {"active", %("5")}.each do |name|
      matches_c "gives DEFAULT #{name} the affinity #{type}", ["CREATE TABLE t(a INTEGER PRIMARY KEY)", "INSERT INTO t VALUES (1)", "ALTER TABLE t ADD COLUMN s #{type} DEFAULT #{name}", "INSERT INTO t(a) VALUES (2)"] + READ
    end
  end
  matches_c "refuses the text in an INTEGER column of a STRICT table", ["CREATE TABLE t(a INTEGER PRIMARY KEY, s INTEGER DEFAULT active) STRICT", "INSERT INTO t(a) VALUES (1)", "INSERT INTO t VALUES (1, 1)"] + READ

  table = ["CREATE TABLE t(a INTEGER PRIMARY KEY, s TEXT NOT NULL DEFAULT active)"]
  {"REPLACE INTO t(a, s) VALUES (5, 'x')", "INSERT OR REPLACE INTO t(a, s) VALUES (5, NULL)", "INSERT INTO t(a) SELECT 9 WHERE 0", "INSERT INTO t(a) SELECT 9"}.each { |write| matches_c "runs #{write}", table + [write] + READ }
  matches_c "takes the place of a NULL by NOT NULL ON CONFLICT REPLACE", ["CREATE TABLE t(a INTEGER PRIMARY KEY, s NOT NULL ON CONFLICT REPLACE DEFAULT [active])", "INSERT INTO t VALUES (1, NULL), (2, 'x')", "UPDATE t SET s = NULL"] + READ
  matches_c "is stored by ON DELETE SET DEFAULT", ["PRAGMA foreign_keys = ON", "CREATE TABLE p(k PRIMARY KEY)", "INSERT INTO p VALUES ('active'), ('x'), ('free')", "CREATE TABLE t(a INTEGER PRIMARY KEY, s DEFAULT active REFERENCES p ON DELETE SET DEFAULT)", "INSERT INTO t VALUES (1, 'x')", "DELETE FROM p WHERE k = 'free'", "DELETE FROM p WHERE k = 'x'"] + READ

  describe "at the boundary: a bare keyword with a value of its own" do
    {"true", "FALSE", "null"}.each do |word|
      matches_c "stores the value of DEFAULT #{word}", ["CREATE TABLE t(a INTEGER PRIMARY KEY)", "INSERT INTO t VALUES (1)", "ALTER TABLE t ADD COLUMN s DEFAULT #{word}", "INSERT INTO t(a) VALUES (2)"] + READ
    end
    matches_c "stores a date for DEFAULT current_date", ["CREATE TABLE t(a INTEGER PRIMARY KEY, s DEFAULT current_date)", "INSERT INTO t(a) VALUES (1)", "SELECT length(s), typeof(s) FROM t"]
  end

  describe "just past the boundary: no name" do
    {"-active", "(active)", "select", "cross"}.each { |text| matches_c "refuses DEFAULT #{text}", ["CREATE TABLE z(a)", "CREATE TABLE t(a INTEGER PRIMARY KEY, s DEFAULT #{text})", "SELECT count(*) FROM sqlite_schema"] }
  end
end
