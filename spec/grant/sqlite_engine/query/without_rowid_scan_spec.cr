require "spec"
require "../../../../src/grant/sqlite_engine"

private module WithoutRowidScanFixture
  alias Query = Grant::SQLiteEngine::Query
  alias Value = Grant::SQLiteEngine::Value

  # The keys and values left of *list_of_matches*, {k, the value to store},
  # for a table whose PRIMARY KEY is k in the collation NOCASE.
  def self.last_of_each_key(list_of_matches : Array({String, Int64})) : Array({Value, Value})
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    session.prepare("CREATE TABLE t (v, k TEXT COLLATE NOCASE PRIMARY KEY) WITHOUT ROWID").step
    table = session.write_table("t") || raise "no table t"
    targets = list_of_matches.map do |key, value|
      {nil.as(Int64?), [nil, key] of Value, [value] of Value}
    end
    Query::WithoutRowidScan.last_of_each_key(table, targets).map { |target| {target[1][1], target[2][0]} }
  end
end

describe Grant::SQLiteEngine::Query::WithoutRowidScan do
  describe ".last_of_each_key" do
    it "gives the targets in primary key order" do
      WithoutRowidScanFixture.last_of_each_key([{"c", 1_i64}, {"a", 2_i64}, {"b", 3_i64}])
        .should eq([{"a", 2_i64}, {"b", 3_i64}, {"c", 1_i64}])
    end

    context "at the boundary: a key matched again, in the key's collation" do
      it "keeps its last match" do
        WithoutRowidScanFixture.last_of_each_key([{"b", 1_i64}, {"a", 2_i64}, {"B", 3_i64}, {"a", 4_i64}])
          .should eq([{"a", 4_i64}, {"B", 3_i64}])
      end
    end

    context "just past the boundary: no match" do
      it "gives no target" do
        WithoutRowidScanFixture.last_of_each_key([] of {String, Int64}).should be_empty
      end
    end
  end
end
