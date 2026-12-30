require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Compares each step, then has C reopen the file and check its indexes and rows.
private def check_table_change(setup : Array(String), change : String, stored : Array(String), read : String, row : String) : String?
  directory = File.tempname("table-change")
  pair = SQLiteWriteOracle::Pair.new(directory)
  begin
    (setup + [change]).each do |sql|
      pair.c_step(sql).outcome.error.should be_nil
      pair.engine_step(sql).outcome.error.should be_nil
    end
    schema = "SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY rowid"
    {schema => stored.map { |sql| [sql].inspect }, read => [row]}.each do |sql, expected|
      [pair.c_step(sql), pair.engine_step(sql)].each do |step|
        step.outcome.error.should be_nil
        step.outcome.list_of_rows.map(&.inspect).should eq(expected)
      end
    end
    pair.file_difference
  ensure
    pair.close
    FileUtils.rm_rf(directory)
  end
end

describe "ALTER TABLE beside another use of the name" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("table change names")
    next
  end

  first = "CREATE TABLE t1(a, b)"
  second = "CREATE TABLE t2(b)"
  renamed = %(CREATE TABLE "t3"(a, b))
  one = "INSERT INTO t1 VALUES(1, 'one')"
  two = "INSERT INTO t2 VALUES('two')"
  rename = "ALTER TABLE t1 RENAME TO t3"

  it "keeps another table's alias equal to the old name" do
    view = "CREATE VIEW v AS SELECT t1.b FROM t2 AS t1"
    check_table_change([first, second, view, one, two], rename, [renamed, second, view], "SELECT * FROM v", %(["two"])).should be_nil
  end

  it "renames the outer source and keeps the alias inside a subquery" do
    view = "CREATE VIEW v AS SELECT a, (SELECT t1.b FROM t2 AS t1) AS other FROM "
    check_table_change([first, second, view + "t1", one, two], rename,
      [renamed, second, view + %("t3")], "SELECT * FROM v", %([1, "two"])).should be_nil
  end

  it "keeps the old alias when the new name is an alias too" do
    fourth = "CREATE TABLE t4(b)"
    view = "CREATE VIEW v AS SELECT t1.b FROM t2 AS t1 JOIN t4 AS t3"
    check_table_change(["CREATE TABLE t1(b)", second, fourth, view, two, "INSERT INTO t4 VALUES('four')"], rename,
      [%(CREATE TABLE "t3"(b)), second, fourth, view], "SELECT * FROM v", %(["two"])).should be_nil
  end

  table = "CREATE TABLE t(id INTEGER PRIMARY KEY, email TEXT, channel TEXT"
  after = "CREATE TABLE t(id INTEGER PRIMARY KEY, channel TEXT"
  insert = "INSERT INTO t VALUES (1, 'a@x', 'email')"
  drop = "ALTER TABLE t DROP COLUMN email"

  it "drops email beside the text in a table CHECK" do
    check = ", CHECK(channel IN ('email', 'sms')))"
    check_table_change([table + check, insert], drop, [after + check], "SELECT * FROM t", %([1, "email"])).should be_nil
  end

  it "drops email beside the text in an index WHERE" do
    index = "CREATE INDEX i ON t(channel) WHERE channel = 'email'"
    check_table_change([table + ")", index, insert], drop, [after + ")", index], "SELECT * FROM t", %([1, "email"])).should be_nil
  end

  it "drops email beside the text in a view" do
    view = "CREATE VIEW v AS SELECT id FROM t WHERE channel = 'email'"
    check_table_change([table + ")", view, insert], drop, [after + ")", view], "SELECT * FROM v", "[1]").should be_nil
  end
end
