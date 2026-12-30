require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# INDEXED BY a partial index whose WHERE the statement does not prove (#424):
# C SQLite refuses the statement with "no query solution".
private module PartialIndexHintFixture
  REFUSED = "no query solution"
  RUNS    = nil

  ISSUE_ROWS = "INSERT INTO t VALUES (1, 1), (9, 2)"
  ABOVE_FIVE = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE k > 5", ISSUE_ROWS]
  NOT_EMPTY  = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE k IS NOT NULL", ISSUE_ROWS]

  # SELECT, UPDATE and DELETE with *clause* after the hinted table.
  def self.three_statements(clause : String) : Array(String)
    ["SELECT k, b FROM t INDEXED BY i #{clause}", "UPDATE t INDEXED BY i SET b = 99 #{clause}", "DELETE FROM t INDEXED BY i #{clause}"]
  end

  # Runs each of *statements* on both engines, on a fresh pair of files, and
  # compares C's error with *expected_error* and Grant's result, changes()
  # and table with C's.
  def self.check(setup : Array(String), statements : Array(String), expected_error : String?) : Nil
    statements.each do |sql|
      directory = File.tempname("partial-index-hint")
      pair = SQLiteWriteOracle::Pair.new(directory)
      begin
        setup.each { |statement| pair.step(statement).should be_nil }
        expected = pair.c_step(sql)
        {sql, expected.outcome.error}.should eq({sql, expected_error})
        {sql, SQLiteWriteOracle::Pair.difference(expected, pair.engine_step(sql), ordered: false)}.should eq({sql, nil})
        pair.file_difference.should be_nil
      ensure
        pair.close
        FileUtils.rm_rf(directory)
      end
    end
  end
end

private alias Fixture = PartialIndexHintFixture

describe "INDEXED BY a partial index, next to C" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  ["k = 1", "k = 9", "b = 1", "k IS 1", "k IS NULL", "k IS NOT NULL", "k = 1 OR b = 2"].each do |condition|
    it "refuses an index WHERE k > 5 for #{condition}" do
      Fixture.check(Fixture::ABOVE_FIVE, Fixture.three_statements("WHERE #{condition}"), Fixture::REFUSED)
    end
  end

  ["k > 5", "k > 5 AND b = 2", "5 < k", "k > 5 OR k > 5", "(k > 5 AND b = 1) OR (k > 5 AND b = 2)"].each do |condition|
    it "runs with an index WHERE k > 5 for #{condition}" do
      Fixture.check(Fixture::ABOVE_FIVE, Fixture.three_statements("WHERE #{condition}"), Fixture::RUNS)
    end
  end

  ["b = 1", "k IS 1", "k IS NULL", "k = 1 OR b = 2"].each do |condition|
    it "refuses an index WHERE k IS NOT NULL for #{condition}" do
      Fixture.check(Fixture::NOT_EMPTY, Fixture.three_statements("WHERE #{condition}"), Fixture::REFUSED)
    end
  end

  ["k = 1", "k IS NOT NULL", "k BETWEEN 1 AND 5", "k IN (1, 2)", "k = 1 OR k = 9", "k LIKE '1%' AND k > 0"].each do |condition|
    it "runs with an index WHERE k IS NOT NULL for #{condition}" do
      Fixture.check(Fixture::NOT_EMPTY, Fixture.three_statements("WHERE #{condition}"), Fixture::RUNS)
    end
  end

  it "reads nothing through the index for a DELETE or a count of the whole table" do
    Fixture.check(Fixture::ABOVE_FIVE, ["DELETE FROM t INDEXED BY i", "SELECT count(*) FROM t INDEXED BY i",
                                        "SELECT (SELECT count(*) FROM t INDEXED BY i)"], Fixture::RUNS)
    without_rowid = ["CREATE TABLE t(k PRIMARY KEY, b) WITHOUT ROWID", "CREATE INDEX i ON t(b) WHERE b > 5", Fixture::ISSUE_ROWS]
    Fixture.check(without_rowid, ["DELETE FROM t INDEXED BY i"], Fixture::RUNS)
  end

  it "refuses a DELETE that visits every row, and other statements without WHERE" do
    Fixture.check(Fixture::ABOVE_FIVE, ["DELETE FROM t INDEXED BY i RETURNING k", "DELETE FROM t INDEXED BY i WHERE 1",
                                        "UPDATE t INDEXED BY i SET b = 9", "SELECT b FROM t INDEXED BY i",
                                        "SELECT count(k) FROM t INDEXED BY i"], Fixture::REFUSED)
    with_trigger = Fixture::ABOVE_FIVE + ["CREATE TRIGGER r AFTER DELETE ON t BEGIN SELECT 1; END"]
    Fixture.check(with_trigger, ["DELETE FROM t INDEXED BY i"], Fixture::REFUSED)
  end

  it "names an index that does not exist" do
    missing = Fixture.three_statements("").map(&.sub("BY i", "BY nope")) << "SELECT count(*) FROM t INDEXED BY nope"
    Fixture.check(Fixture::ABOVE_FIVE, missing, "no such index: nope")
  end

  it "takes an index on every row with and without a proof" do
    setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k)", Fixture::ISSUE_ROWS]
    Fixture.check(setup, Fixture.three_statements("") + Fixture.three_statements("WHERE b = 1"), Fixture::RUNS)
  end

  it "knows the rowid by the column that is its alias" do
    setup = ["CREATE TABLE t(k INTEGER PRIMARY KEY, b)", "CREATE INDEX i ON t(b) WHERE k > 5",
             "CREATE INDEX by_rowid ON t(b) WHERE rowid > 5", Fixture::ISSUE_ROWS]
    Fixture.check(setup, ["SELECT b FROM t INDEXED BY i WHERE rowid > 5", "SELECT b FROM t INDEXED BY by_rowid WHERE k > 5"], Fixture::RUNS)
    Fixture.check(setup, ["SELECT b FROM t INDEXED BY i WHERE rowid = 9", "SELECT b FROM t INDEXED BY by_rowid WHERE b = 2"], Fixture::REFUSED)
  end

  it "takes a condition that a query around the hinted one hands in" do
    hinted = "SELECT k, b FROM t INDEXED BY i WHERE b = 2"
    setup = Fixture::ABOVE_FIVE + ["CREATE VIEW v AS #{hinted}", "CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.check(setup, [
      "SELECT * FROM (#{hinted}) WHERE k > 5",
      "SELECT * FROM (SELECT * FROM (#{hinted})) WHERE k > 5",
      "WITH c AS (#{hinted}) SELECT * FROM c WHERE k > 5",
      "SELECT * FROM v WHERE k > 5",
      "SELECT * FROM u JOIN (#{hinted}) AS c ON c.k > 5",
      "SELECT k FROM t INDEXED BY i WHERE b = 2 GROUP BY k HAVING k > 5",
    ], Fixture::RUNS)
    not_empty = Fixture::NOT_EMPTY + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.check(not_empty, ["SELECT * FROM u JOIN (#{hinted}) AS c USING (k)", "SELECT * FROM u NATURAL JOIN (#{hinted}) AS c"], Fixture::RUNS)
  end

  it "refuses where no query around the hinted one has a condition" do
    hinted = "SELECT k, b FROM t INDEXED BY i WHERE b = 2"
    setup = Fixture::ABOVE_FIVE + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.check(setup, [
      "SELECT * FROM (#{hinted})",
      "WITH c AS (#{hinted}) SELECT * FROM c",
      "SELECT * FROM u, (#{hinted})",
      "SELECT k FROM u WHERE k > 5 AND k IN (SELECT k FROM t INDEXED BY i WHERE b = 2)",
      "INSERT INTO u SELECT k FROM t INDEXED BY i WHERE b = 2",
    ], Fixture::REFUSED)
  end

  it "counts the ON of the LEFT JOIN that adds the table, and WHERE once it drops the empty rows" do
    setup = Fixture::ABOVE_FIVE + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.check(setup, ["SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON t.k > 5", "SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON 1 WHERE t.k > 5"], Fixture::RUNS)
    Fixture.check(setup, ["SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON t.b = 2", "SELECT t.b FROM t INDEXED BY i LEFT JOIN u ON t.k > 5"], Fixture::REFUSED)
  end

  # Terms whose proof Grant leaves to C keep running.
  {
    "length(k) > 1"         => "length(k) > 1",
    "k IN (1, 9)"           => "k IN (1, 9)",
    "k BETWEEN 1 AND 9"     => "k BETWEEN 1 AND 9",
    "length(k) IS NOT NULL" => "length(k) IS NOT NULL",
    "k = 0x9"               => "k = 9",
    "k > -5"                => "k > -5",
    "k = TRUE"              => "k = TRUE",
    "k > b"                 => "k > b",
    "k = 1 OR k = 9"        => "k = 1 OR k = 9",
    "k = 'a'"               => "k = 'a'",
    "k > 1.5"               => "k > 1.5",
    "k = 9"                 => "(k, b) = (9, 2)",
    "k > 1"                 => "EXISTS (SELECT 1 FROM t AS o WHERE t.k > 1)",
    "k >= 5"                => "k = 5 OR k > 5",
  }.each do |index_where, condition|
    it "runs with an index WHERE #{index_where} for #{condition}" do
      setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE #{index_where}", Fixture::ISSUE_ROWS]
      Fixture.check(setup, ["SELECT k, b FROM t INDEXED BY i WHERE #{condition}"], Fixture::RUNS)
    end
  end

  {
    "k IN (1, 9)"     => "b = 1",
    "k > -5"          => "b = 1",
    "b = TRUE"        => "k = 9",
    "k"               => "k = 9",
    "k IS NULL"       => "k = 9",
    "k = 'a'"         => "k = 'b'",
    "k > 1.5"         => "k > 1",
    "k = 9"           => "k IN (9)",
    "k = 1 OR b = 1"  => "k = 9",
    "k > 1 AND b = 1" => "k > 1",
  }.each do |index_where, condition|
    it "refuses an index WHERE #{index_where} for #{condition}" do
      setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE #{index_where}", Fixture::ISSUE_ROWS]
      Fixture.check(setup, ["SELECT k, b FROM t INDEXED BY i WHERE #{condition}"], Fixture::REFUSED)
    end
  end
end
