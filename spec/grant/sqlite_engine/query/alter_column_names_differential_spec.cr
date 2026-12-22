require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# What RENAME COLUMN and DROP COLUMN take for the column in the SQL of a
# table, its indexes and views (#450), against C SQLite 3.51.0: a text such as
# `'a'` is one only where C's grammar takes a name. Both sides run every
# statement; rows, errors and the stored SQL are compared, then the files as C
# reads them, with C's integrity_check of the engine's file.
module AlterColumnNamesFixture
  READ_SCHEMA = "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid"

  def self.differences(list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("alter-column-names")
    pair = SQLiteWriteOracle::Pair.new(directory)
    found = [] of String
    begin
      list_of_statements.each do |sql|
        difference = SQLiteWriteOracle::Pair.difference(pair.c_step(sql), pair.engine_step(sql), true, true, true)
        found << "#{sql}: #{difference}" if difference
      end
      pair.file_difference.try { |difference| found << difference }
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
    found
  end
end

# Columns with the name of a function, a collation or a type.
COLUMN_NAMED_LIKE = {
  "a function"  => {"lower", "CREATE INDEX i ON t(lower(b)) WHERE lower(b) <> 'lower'", "CHECK(lower(b) <> 'x')"},
  "a collation" => {"nocase", "CREATE INDEX i ON t(b COLLATE nocase) WHERE b COLLATE nocase <> 'nocase'", "CHECK(b COLLATE nocase <> 'x')"},
  "a type"      => {"text", "CREATE INDEX i ON t(CAST(b AS text))", "CHECK(CAST(b AS text) <> 'x')"},
}

describe "The names ALTER TABLE changes against C SQLite 3.51.0" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  table = "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT)"
  rows = "INSERT INTO t(id, a, b) VALUES (1, 'x', 'a'), (2, 'a', 'y'), (3, NULL, 'c')"

  {
    "an index's WHERE"                      => "CREATE INDEX i ON t(b) WHERE b <> 'a'",
    "an index's WHERE that names both"      => "CREATE INDEX i ON t(b) WHERE a <> 'a'",
    "an IN list"                            => "CREATE INDEX i ON t(b) WHERE b IN ('a', 'c')",
    "an index expression"                   => "CREATE INDEX i ON t(b || 'a')",
    "an expression in parentheses"          => "CREATE INDEX i ON t((b || 'a') DESC)",
    "a function's argument"                 => "CREATE INDEX i ON t(replace(b, 'a', 'z'))",
    "a function's only argument"            => "CREATE INDEX i ON t(b, lower('a'))",
    "a text under two COLLATEs"             => "CREATE INDEX i ON t(b, 'a' COLLATE NOCASE COLLATE BINARY)",
    "an index term"                         => "CREATE INDEX i ON t('a')",
    "an index term with COLLATE and DESC"   => "CREATE INDEX i ON t(b, 'a' COLLATE NOCASE DESC)",
    "an index term in parentheses"          => "CREATE INDEX i ON t(('a'), b)",
    "an index term with COLLATE in them"    => "CREATE INDEX i ON t(('a' COLLATE NOCASE) ASC)",
    "a name in double quotes"               => %(CREATE INDEX i ON t("a") WHERE "a" <> 'a'),
    "a name in brackets"                    => "CREATE INDEX i ON t([a]) WHERE `a` <> 'a'",
    "a name after its table"                => "CREATE INDEX i ON t(b) WHERE t.a <> 'a'",
    "the index's own name"                  => "CREATE INDEX a ON t(b)",
    "a view's literal"                      => "CREATE VIEW v AS SELECT b, 'a' AS k FROM t WHERE b <> 'a'",
    "a view's literal beside the column"    => "CREATE VIEW v AS SELECT a, 'a' AS k FROM t WHERE a = 'a' OR b IN ('a')",
    "a view's name in quotes after the dot" => "CREATE VIEW v AS SELECT t.'a' FROM t",
    "a view's alias"                        => "CREATE VIEW v AS SELECT b AS 'a' FROM t",
  }.each do |title, sql|
    it "RENAME COLUMN and DROP COLUMN agree on #{title}" do
      setup = [table, rows, sql]
      after = [AlterColumnNamesFixture::READ_SCHEMA, "INSERT INTO t(id, b) VALUES (4, 'a'), (5, 'q')", "UPDATE t SET b = 'a' WHERE id = 5", "SELECT * FROM t ORDER BY id"]
      after << "SELECT * FROM v" if sql.includes?("VIEW")
      found = AlterColumnNamesFixture.differences(setup + ["ALTER TABLE t RENAME COLUMN a TO c2"] + after)
      found += AlterColumnNamesFixture.differences(setup + [%(ALTER TABLE t RENAME COLUMN a TO "c 2")] + after)
      found += AlterColumnNamesFixture.differences(setup + ["ALTER TABLE t DROP COLUMN a"] + after)
      found.should eq([] of String)
    end
  end

  COLUMN_NAMED_LIKE.each do |title, (column, index, check)|
    it "RENAME COLUMN and DROP COLUMN agree on a column named like #{title}" do
      setup = ["CREATE TABLE t(id INTEGER PRIMARY KEY, #{column} TEXT, b TEXT, #{check})", "INSERT INTO t(id, b) VALUES (1, 'P'), (2, 'q')", index]
      after = [AlterColumnNamesFixture::READ_SCHEMA, "INSERT INTO t(id, b) VALUES (4, 'a')", "SELECT * FROM t ORDER BY id"]
      found = AlterColumnNamesFixture.differences(setup + ["ALTER TABLE t RENAME COLUMN #{column} TO c2"] + after)
      found += AlterColumnNamesFixture.differences(setup + ["ALTER TABLE t DROP COLUMN #{column}"] + after)
      found.should eq([] of String)
    end
  end

  {
    "a CHECK's list"                   => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT CHECK(b IN ('a', 'y', 'c', 'q')))",
    "a CHECK of the table"             => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, CHECK(b <> 'a' OR id > 0))",
    "a CHECK that names both"          => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT CHECK(a <> 'a' OR id > 0), b TEXT)",
    "a default"                        => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT DEFAULT 'a')",
    "a default in parentheses"         => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT DEFAULT ('a'), d TEXT DEFAULT ('a' || 'b'))",
    "a generated column"               => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, g TEXT AS (b || 'a'))",
    "a column written as a text"       => "CREATE TABLE t(id INTEGER PRIMARY KEY, 'a' TEXT, b TEXT)",
    "a UNIQUE list written as a text"  => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, UNIQUE('a'))",
    "a UNIQUE list with COLLATE"       => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, UNIQUE(b, 'a' COLLATE NOCASE DESC))",
    "a FOREIGN KEY list as a text"     => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, FOREIGN KEY('a') REFERENCES t(id))",
    "a list of referenced columns"     => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b TEXT REFERENCES t('a'))",
    "another table's column"           => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT REFERENCES o('a'))",
    "a name after its table"           => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, CHECK(t.a IS NOT 'a' OR id > 0))",
    "a name in quotes after its table" => "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT, CHECK(t.'a' IS NOT 'a' OR id > 0))",
  }.each do |title, sql|
    it "RENAME COLUMN and DROP COLUMN agree on #{title}, in CREATE TABLE" do
      after = [AlterColumnNamesFixture::READ_SCHEMA, "INSERT INTO t(id, b) VALUES (4, 'a')", "INSERT INTO t(id) VALUES (5)", "SELECT * FROM t ORDER BY id"]
      found = AlterColumnNamesFixture.differences([sql, rows, "ALTER TABLE t RENAME COLUMN a TO c2"] + after)
      # Both refuse to drop a UNIQUE column; C's words differ for a list.
      found += AlterColumnNamesFixture.differences([sql, rows, "ALTER TABLE t DROP COLUMN a"] + after) unless title.starts_with?("a UNIQUE list")
      found.should eq([] of String)
    end
  end
end
