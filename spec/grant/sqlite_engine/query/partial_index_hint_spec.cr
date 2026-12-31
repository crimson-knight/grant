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

  # Runs each of *statements* on both engines, on a fresh pair of files.
  # Returns what differs from *expected_error* in C, and between C's and
  # Grant's results, changes() and tables.
  def self.differences(setup : Array(String), statements : Array(String), expected_error : String?) : Array(String)
    statements.flat_map do |sql|
      directory = File.tempname("partial-index-hint")
      pair = SQLiteWriteOracle::Pair.new(directory)
      begin
        found = setup.map { |statement| pair.step(statement) }
        expected = pair.c_step(sql)
        found << "C answers #{expected.outcome.error.inspect}" unless expected.outcome.error == expected_error
        found << SQLiteWriteOracle::Pair.difference(expected, pair.engine_step(sql), ordered: false) << pair.file_difference
        found.compact.map { |difference| "#{sql}: #{difference}" }
      ensure
        pair.close
        FileUtils.rm_rf(directory)
      end
    end
  end

  # What the rowid read from *slot* is in *table*, whose entry has slot 2.
  def self.column_of_rowid(table : Grant::SQLiteEngine::Query::TableInfo, slot : Int32) : Int32?
    entry = Grant::SQLiteEngine::Query::FromEntry.new("t", 2, table.list_of_source_columns, table)
    Grant::SQLiteEngine::Query::ExpressionWalk.column_of(Grant::SQLiteEngine::Query::RowidExpr.new(slot), entry)
  end

  # Whether the rowid read from *slot* is the column `k` that index `i` of
  # *table* names; the entry of the table has slot 2.
  def self.rowid_is_k?(table : Grant::SQLiteEngine::Query::TableInfo, slot : Int32) : Bool
    entry = Grant::SQLiteEngine::Query::FromEntry.new("t", 2, table.list_of_source_columns, table)
    layout = table.index_named("i") || raise "no index i"
    part = Grant::SQLiteEngine::Query::PartialIndexUse.where_of(layout) || raise "no WHERE"
    Grant::SQLiteEngine::Query::PartialIndexUse.same?(Grant::SQLiteEngine::Query::RowidExpr.new(slot), part, entry, table)
  end

  # Whether `rowid IS NOT NULL`, or `rowid IS NULL`, on *slot* drops the
  # NULL row of a LEFT JOIN whose table has slot 2.
  def self.drops_null_row?(slot : Int32, negated : Bool = true) : Bool
    term = Grant::SQLiteEngine::Query::NullTestExpr.new(Grant::SQLiteEngine::Query::RowidExpr.new(slot), negated: negated)
    Grant::SQLiteEngine::Query::ExpressionWalk.implies_non_null_row?(term, 2)
  end

  def self.first_row(session : Grant::SQLiteEngine::Query::Session, sql : String) : Array(Grant::SQLiteEngine::Value)
    query = session.prepare(sql)
    query.step ? query.row.dup : [] of Grant::SQLiteEngine::Value
  end

  # The table `t` of *setup* on Grant's engine, in memory.
  def self.with_table(setup : Array(String), & : Grant::SQLiteEngine::Query::TableInfo, Grant::SQLiteEngine::Query::Session ->) : Nil
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    begin
      setup.each { |sql| session.prepare(sql).step }
      yield (session.table("t") || raise "no table t"), session
    ensure
      session.database.close
    end
  end
end

private alias Fixture = PartialIndexHintFixture

describe Grant::SQLiteEngine::Query::TableInfo do
  describe "#index_named" do
    it "finds an index of the table" do
      Fixture.with_table(Fixture::ABOVE_FIVE) { |table| table.index_named("i").try(&.partial?).should be_true }
    end

    context "at the boundary: a name in other letter case" do
      it "finds the same index" do
        Fixture.with_table(Fixture::ABOVE_FIVE) { |table| table.index_named("I").should eq(table.index_named("i")) }
      end
    end

    context "just past the boundary: a name one letter longer" do
      it "finds none" do
        Fixture.with_table(Fixture::ABOVE_FIVE) { |table| table.index_named("ii").should be_nil }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ExpressionWalk do
  describe ".column_of" do
    with_rowid_alias = ["CREATE TABLE t(b, k INTEGER PRIMARY KEY)"]

    it "names the rowid by the column that is its alias" do
      Fixture.with_table(with_rowid_alias) { |table| Fixture.column_of_rowid(table, slot: 2).should eq(1) }
    end

    context "at the boundary: a table without an alias" do
      it "names no column" do
        Fixture.with_table(["CREATE TABLE t(b, k)"]) { |table| Fixture.column_of_rowid(table, slot: 2).should be_nil }
      end
    end

    context "just past the boundary: the rowid of the next entry" do
      it "names no column" do
        Fixture.with_table(with_rowid_alias) { |table| Fixture.column_of_rowid(table, slot: 3).should be_nil }
      end
    end
  end

  describe ".implies_non_null_row?" do
    it "is true for IS NOT NULL on the joined table" do
      Fixture.drops_null_row?(slot: 2).should be_true
    end

    context "at the boundary: another table" do
      it "is false" do
        Fixture.drops_null_row?(slot: 3).should be_false
      end
    end

    context "just past the boundary: IS NULL" do
      it "is false" do
        Fixture.drops_null_row?(slot: 2, negated: false).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PartialIndexUse do
  describe ".same?" do
    by_alias = ["CREATE TABLE t(k INTEGER PRIMARY KEY, b)", "CREATE INDEX i ON t(b) WHERE k"]

    it "knows the rowid by the column that is its alias" do
      Fixture.with_table(by_alias) { |table| Fixture.rowid_is_k?(table, slot: 2).should be_true }
    end

    context "at the boundary: a column that is no alias" do
      it "is false" do
        Fixture.with_table(["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(b) WHERE k"]) { |table| Fixture.rowid_is_k?(table, slot: 2).should be_false }
      end
    end

    context "just past the boundary: the rowid of the next entry" do
      it "is false" do
        Fixture.with_table(by_alias) { |table| Fixture.rowid_is_k?(table, slot: 3).should be_false }
      end
    end
  end
end

describe "INDEXED BY a partial index, next to C" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("the comparison")
    next
  end

  ["k", "k = 1", "k = 9", "b = 1", "k IS 1", "k IS NULL", "k IS NOT NULL", "k = 1 OR b = 2",
   "(k = 1 AND b = 1) OR k > 5", "k NOTNULL", "k + 1 > 5"].each do |condition|
    it "refuses an index WHERE k > 5 for #{condition}" do
      Fixture.differences(Fixture::ABOVE_FIVE, Fixture.three_statements("WHERE #{condition}"), Fixture::REFUSED).should be_empty
    end
  end

  ["k > 5", "k > 5 AND b = 2", "5 < k", "k > 5 OR k > 5", "(k > 5 AND b = 1) OR (k > 5 AND b = 2)"].each do |condition|
    it "runs with an index WHERE k > 5 for #{condition}" do
      Fixture.differences(Fixture::ABOVE_FIVE, Fixture.three_statements("WHERE #{condition}"), Fixture::RUNS).should be_empty
    end
  end

  ["b = 1", "k IS 1", "k IS NULL", "k ISNULL", "k = 1 OR b = 2"].each do |condition|
    it "refuses an index WHERE k IS NOT NULL for #{condition}" do
      Fixture.differences(Fixture::NOT_EMPTY, Fixture.three_statements("WHERE #{condition}"), Fixture::REFUSED).should be_empty
    end
  end

  ["k = 1", "k IS NOT NULL", "k BETWEEN 1 AND 5", "k IN (1, 2)", "k = 1 OR k = 9", "k LIKE '1%' AND k > 0"].each do |condition|
    it "runs with an index WHERE k IS NOT NULL for #{condition}" do
      Fixture.differences(Fixture::NOT_EMPTY, Fixture.three_statements("WHERE #{condition}"), Fixture::RUNS).should be_empty
    end
  end

  it "reads nothing through the index for a DELETE or a count of the whole table" do
    Fixture.differences(Fixture::ABOVE_FIVE, ["DELETE FROM t INDEXED BY i", "SELECT count(*) FROM t INDEXED BY i",
                                              "SELECT (SELECT count(*) FROM t INDEXED BY i)"], Fixture::RUNS).should be_empty
    without_rowid = ["CREATE TABLE t(k PRIMARY KEY, b) WITHOUT ROWID", "CREATE INDEX i ON t(b) WHERE b > 5", Fixture::ISSUE_ROWS]
    Fixture.differences(without_rowid, ["DELETE FROM t INDEXED BY i"], Fixture::RUNS).should be_empty
  end

  it "refuses a DELETE that visits every row, and other statements without WHERE" do
    Fixture.differences(Fixture::ABOVE_FIVE, ["DELETE FROM t INDEXED BY i RETURNING k", "DELETE FROM t INDEXED BY i WHERE 1",
                                              "UPDATE t INDEXED BY i SET b = 9", "SELECT b FROM t INDEXED BY i",
                                              "SELECT count(k) FROM t INDEXED BY i"], Fixture::REFUSED).should be_empty
    with_trigger = Fixture::ABOVE_FIVE + ["CREATE TRIGGER r AFTER DELETE ON t BEGIN SELECT 1; END"]
    Fixture.differences(with_trigger, ["DELETE FROM t INDEXED BY i"], Fixture::REFUSED).should be_empty
  end

  it "names an index that does not exist" do
    missing = Fixture.three_statements("").map(&.sub("BY i", "BY nope")) << "SELECT count(*) FROM t INDEXED BY nope"
    Fixture.differences(Fixture::ABOVE_FIVE, missing, "no such index: nope").should be_empty
  end

  it "takes an index on every row with and without a proof" do
    setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k)", Fixture::ISSUE_ROWS]
    Fixture.differences(setup, Fixture.three_statements("") + Fixture.three_statements("WHERE b = 1"), Fixture::RUNS).should be_empty
  end

  it "knows the rowid by the column that is its alias" do
    setup = ["CREATE TABLE t(k INTEGER PRIMARY KEY, b)", "CREATE INDEX i ON t(b) WHERE k > 5",
             "CREATE INDEX by_rowid ON t(b) WHERE rowid > 5", Fixture::ISSUE_ROWS]
    Fixture.differences(setup, ["SELECT b FROM t INDEXED BY i WHERE rowid > 5", "SELECT b FROM t INDEXED BY by_rowid WHERE k > 5"], Fixture::RUNS).should be_empty
    # C knows that the rowid is never NULL and refuses the SELECT for `k IS NOT NULL`. Grant leaves that one open.
    {"k" => 0, "k IS NOT NULL" => 1}.each do |condition, first|
      by_alias = ["CREATE TABLE t(k INTEGER PRIMARY KEY, b)", "CREATE INDEX i ON t(b) WHERE #{condition}", Fixture::ISSUE_ROWS]
      Fixture.differences(by_alias, Fixture.three_statements("WHERE #{condition}")[first..], Fixture::RUNS).should be_empty
    end
    Fixture.differences(setup, ["SELECT b FROM t INDEXED BY i WHERE rowid", "SELECT b FROM t INDEXED BY i WHERE rowid = 9", "SELECT b FROM t INDEXED BY by_rowid WHERE b = 2"], Fixture::REFUSED).should be_empty
  end

  it "takes a condition that a query around the hinted one hands in" do
    hinted = "SELECT k, b FROM t INDEXED BY i WHERE b = 2"
    setup = Fixture::ABOVE_FIVE + ["CREATE VIEW v AS #{hinted}", "CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.differences(setup, [
      "SELECT * FROM (#{hinted}) WHERE k > 5",
      "SELECT * FROM (SELECT * FROM (#{hinted})) WHERE k > 5",
      "WITH c AS (#{hinted}) SELECT * FROM c WHERE k > 5",
      "SELECT * FROM v WHERE k > 5",
      "SELECT * FROM u JOIN (#{hinted}) AS c ON c.k > 5",
      "SELECT k FROM (#{hinted}) GROUP BY k HAVING k > 5",
      "SELECT k FROM t INDEXED BY i WHERE b = 2 GROUP BY k HAVING k > 5",
    ], Fixture::RUNS).should be_empty
    not_empty = Fixture::NOT_EMPTY + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.differences(not_empty, ["SELECT * FROM u JOIN (#{hinted}) AS c USING (k)", "SELECT * FROM u NATURAL JOIN (#{hinted}) AS c"], Fixture::RUNS).should be_empty
  end

  it "refuses where no query around the hinted one has a condition" do
    hinted = "SELECT k, b FROM t INDEXED BY i WHERE b = 2"
    setup = Fixture::ABOVE_FIVE + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.differences(setup, [
      "SELECT * FROM (#{hinted})",
      "SELECT * FROM (SELECT k, b FROM t INDEXED BY i) WHERE b = 2",
      "WITH c AS (#{hinted}) SELECT * FROM c",
      "SELECT * FROM u, (#{hinted})",
      "SELECT k FROM u WHERE k > 5 AND k IN (SELECT k FROM t INDEXED BY i WHERE b = 2)",
      "INSERT INTO u SELECT k FROM t INDEXED BY i WHERE b = 2",
    ], Fixture::REFUSED).should be_empty
  end

  it "counts the ON of the LEFT JOIN that adds the table, and WHERE once it drops the empty rows" do
    setup = Fixture::ABOVE_FIVE + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.differences(setup, ["SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON t.k > 5", "SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON 1 WHERE t.k > 5"], Fixture::RUNS).should be_empty
    Fixture.differences(setup, ["SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON t.b = 2", "SELECT t.b FROM t INDEXED BY i LEFT JOIN u ON t.k > 5"], Fixture::REFUSED).should be_empty
    not_empty = Fixture::NOT_EMPTY + ["CREATE TABLE u(k)", "INSERT INTO u VALUES (9)"]
    Fixture.differences(not_empty, ["SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON 1 WHERE t.k IS NOT NULL", "SELECT t.b FROM u LEFT JOIN t INDEXED BY i ON 1 WHERE t.k NOTNULL",
                                    "SELECT u.k FROM u LEFT JOIN t ON t.k = 2 WHERE t.k IS NOT 5"], Fixture::RUNS).should be_empty
  end

  # Terms whose proof Grant leaves to C keep running.
  {
    "length(k) > 1"           => "length(k) > 1",
    "k IN (1, 9)"             => "k IN (1, 9)",
    "k BETWEEN 1 AND 9"       => "k BETWEEN 1 AND 9",
    "length(k) IS NOT NULL"   => "length(k) IS NOT NULL",
    "k + 1 IS NOT NULL"       => "k + 1 IS NOT NULL",
    "k + 1 IS NULL OR k = 9"  => "k = 9 AND b = 2",
    "k + 1 IS NULL"           => "k + 1 IS NULL",
    "k + 1 > 5"               => "k + 1 > 5",
    "k = X'01'"               => "k = X'01'",
    "rowid > 1"               => "1 < rowid",
    "k = 0x9"                 => "k = 9",
    "k > -5"                  => "k > -5",
    "k = TRUE"                => "k = TRUE",
    "k < 9223372036854775808" => "k < 9223372036854775808",
    "k > b"                   => "k > b",
    "k = 1 OR k = 9"          => "k = 1 OR k = 9",
    "k = 'a'"                 => "k = 'a'",
    "k > 1.5"                 => "k > 1.5",
    "k = 9"                   => "(k, b) = (9, 2)",
    "k > 1"                   => "EXISTS (SELECT 1 FROM t AS o WHERE t.k > 1)",
    "k >= 5"                  => "k = 5 OR k > 5",
  }.each do |index_where, condition|
    it "runs with an index WHERE #{index_where} for #{condition}" do
      setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE #{index_where}", Fixture::ISSUE_ROWS]
      Fixture.differences(setup, ["SELECT k, b FROM t INDEXED BY i WHERE #{condition}"], Fixture::RUNS).should be_empty
    end
  end

  {
    "k IN (1, 9)"             => "b = 1",
    "k > -5"                  => "b = 1",
    "b = TRUE"                => "k = 9",
    "k"                       => "k = 9",
    "k IS NULL"               => "k = 9",
    "k = 'a'"                 => "k = 'b'",
    "k > 1.5"                 => "k > 1",
    "k = 9"                   => "k IN (9)",
    "k > 0"                   => "k > 1",
    "k < 9223372036854775807" => "k < 10",
    "k = 1 OR b = 1"          => "k = 9",
    "k > 1 AND b = 1"         => "k > 1",
  }.each do |index_where, condition|
    it "refuses an index WHERE #{index_where} for #{condition}" do
      setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE #{index_where}", Fixture::ISSUE_ROWS]
      Fixture.differences(setup, ["SELECT k, b FROM t INDEXED BY i WHERE #{condition}"], Fixture::REFUSED).should be_empty
    end
  end
end

describe "INDEXED BY a partial index, left open" do
  # C 3.51.0 refuses these. Grant runs them without the index: later releases
  # run the first, and nothing in the other two tells what a proof could be.
  {
    "k > 5"         => "SELECT b FROM t INDEXED BY i WHERE k > 5 OR 0",
    "length(k) > 5" => "SELECT b FROM t INDEXED BY i WHERE b = 2",
    "k > 6"         => "SELECT b FROM v",
  }.each do |index_where, sql|
    it "runs #{sql} with an index WHERE #{index_where}" do
      setup = ["CREATE TABLE t(k, b)", "CREATE INDEX i ON t(k) WHERE #{index_where}", Fixture::ISSUE_ROWS,
               "CREATE VIEW v AS SELECT b FROM t INDEXED BY i WHERE b = 2"]
      Fixture.with_table(setup) { |table, session| Fixture.first_row(session, sql).should eq([2_i64]) }
    end
  end
end
