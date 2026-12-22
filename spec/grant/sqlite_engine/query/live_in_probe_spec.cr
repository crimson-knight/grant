require "spec"
require "../../../../src/grant/sqlite_engine"

# `x IN (SELECT column FROM t)` in a value computed between the writes of one
# statement: looked up in the table's own rowid or index as it is then, or in
# a set built once. update_current_row_differential_spec.cr compares the
# same statements with C.
private module LiveInFixture
  alias Query = Grant::SQLiteEngine::Query

  # Column v of t after *statement*, a write of (1, 10), (2, 20), (3, 30).
  def self.values(statement : String, index : String? = "CREATE INDEX ti ON t (v)", suffix : String = "") : Array(Grant::SQLiteEngine::Value)
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE t (id INTEGER PRIMARY KEY, v)#{suffix}", index, "INSERT INTO t VALUES (1, 10), (2, 20), (3, 30)", statement].each do |sql|
      session.prepare(sql).step if sql
    end
    query = session.prepare("SELECT v FROM t ORDER BY id")
    list = [] of Grant::SQLiteEngine::Value
    while query.step
      list << query.row[0]
    end
    list
  ensure
    session.database.close if session
  end

  # Whether each row's v was found: 1 is written for a value found, else 0.
  def self.found(value : String, index : String? = "CREATE INDEX ti ON t (v)") : Array(Grant::SQLiteEngine::Value)
    values("UPDATE t SET v = #{value} IN (SELECT v FROM t)", index)
  end
end

private alias Fixture = LiveInFixture

describe Grant::SQLiteEngine::Query::LiveInProbe do
  describe "#holds?" do
    it "finds a value the statement wrote before" do
      # Row 1 stores 0, which row 2 finds; row 2 stores 1, which row 3 finds.
      Fixture.found("CASE id WHEN 1 THEN 99 ELSE id - 2 END").should eq([0_i64, 1_i64, 1_i64])
    end

    context "at the boundary: the last row that holds the value moves away" do
      it "finds it for the row itself, and not after" do
        Fixture.found("10").should eq([1_i64, 0_i64, 0_i64])
      end
    end

    context "just past the boundary: no index on the column" do
      it "keeps the set built once, so the value does not go missing" do
        Fixture.found("10", index: nil).should_not eq([1_i64, 0_i64, 0_i64])
        Fixture.found("10", index: nil).should eq([1_i64, 1_i64, 1_i64])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InSelectExpr do
  describe "#evaluate" do
    it "looks values up in the rowids as they are" do
      Fixture.values("UPDATE t SET id = id + 10, v = 1 IN (SELECT id FROM t)").should eq([1_i64, 0_i64, 0_i64])
    end

    context "at the boundary: NULL" do
      it "is unknown on either side of a miss" do
        Fixture.found("NULL").should eq([nil, nil, nil])
        Fixture.values("UPDATE t SET v = 99 NOT IN (SELECT nullif(v, 10) FROM t)").should eq([nil, nil, nil])
      end
    end

    context "just past the boundary: an expression instead of a column" do
      it "keeps the set built once" do
        Fixture.values("UPDATE t SET v = 10 IN (SELECT v + 0 FROM t)").should_not eq([1_i64, 0_i64, 0_i64])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowProgram do
  describe ".new" do
    it "looks an IN up live for a SET list" do
      Fixture.found("20").should eq([1_i64, 1_i64, 0_i64])
    end

    context "at the boundary: a column without an index" do
      it "builds the set once" do
        Fixture.found("20", index: nil).should eq([1_i64, 1_i64, 1_i64])
      end
    end

    context "just past the boundary: an UPDATE ... FROM, computed in the scan" do
      it "keeps the values of the first pass" do
        Fixture.values("UPDATE t SET v = 10 IN (SELECT v FROM t) FROM (SELECT 1) AS one").should_not eq([1_i64, 0_i64, 0_i64])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpsertClause do
  describe "#program" do
    upsert = "INSERT INTO t VALUES (1, 0), (2, 0), (3, 0) ON CONFLICT (id) DO UPDATE SET"

    it "looks an IN up live" do
      Fixture.values("#{upsert} v = 10 IN (SELECT v FROM t)").should eq([1_i64, 0_i64, 0_i64])
    end

    context "at the boundary: a WHERE that leaves the row alone" do
      it "looks the WHERE's IN up live too" do
        Fixture.values("#{upsert} v = 5 WHERE 10 IN (SELECT v FROM t)").should eq([5_i64, 20_i64, 30_i64])
      end
    end

    context "just past the boundary: DO NOTHING, which has no program" do
      it "changes no row" do
        Fixture.values("INSERT INTO t VALUES (1, 0) ON CONFLICT (id) DO NOTHING").should_not contain(0_i64)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WithoutRowidScan do
  describe ".sort_by_primary_key" do
    # Each row stores how many rows are written before it.
    log = "UPDATE t SET v = (SELECT count(*) FROM t AS o WHERE o.v < 5 AND o.id <> t.id) WHERE v > 0"

    it "writes rows found through an index in primary key order" do
      Fixture.values(log, suffix: " WITHOUT ROWID").should eq([0_i64, 1_i64, 2_i64])
    end

    context "at the boundary: one row" do
      it "leaves it where it is" do
        Fixture.values("#{log} AND id = 3", suffix: " WITHOUT ROWID").should eq([10_i64, 20_i64, 0_i64])
      end
    end

    context "just past the boundary: an index whose order runs the other way" do
      it "does not write in the index's order" do
        Fixture.values(log, "CREATE INDEX ti ON t (v DESC)", " WITHOUT ROWID").should_not eq([2_i64, 1_i64, 0_i64])
      end
    end
  end
end
