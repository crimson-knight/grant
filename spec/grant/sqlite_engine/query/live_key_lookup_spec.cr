require "spec"
require "../../../../src/grant/sqlite_engine"

# The values x IN (SELECT column FROM table) compares with while a write
# changes the table: what each lookup finds, and which one C uses
# (sqlite3FindInIndex). update_current_row_differential_spec.cr compares the
# statements with C SQLite 3.51.0.
private module LiveKeyLookupFixture
  alias Query = Grant::SQLiteEngine::Query
  alias Value = Grant::SQLiteEngine::Value

  def self.session(list_of_statements : Array(String)) : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_statements.each { |statement| session.prepare(statement).step }
    session
  end

  def self.table(session : Query::Session, name : String = "t") : Query::TableInfo
    session.table(name) || raise "no table #{name}"
  end

  # The lookup of the rowids of t, which holds *list_of_rowids*; nil lets
  # the table choose one.
  def self.rowids(list_of_rowids : Array(Int64) | Array(Nil)) : Query::RowidLookup
    session = session(["CREATE TABLE t (id INTEGER PRIMARY KEY)"] + list_of_rowids.map { |rowid| "INSERT INTO t VALUES (#{rowid || "NULL"})" })
    Query::RowidLookup.new(table(session))
  end

  # The lookup of v, which holds *list_of_values* (as SQL), through an index
  # on it that is *descending* or not.
  def self.keys(list_of_values : Array(String), descending : Bool = false,
                affinity : Query::ExpressionAffinity = Query::ExpressionAffinity::Blob) : Query::IndexKeyLookup
    session = session(["CREATE TABLE t (id INTEGER PRIMARY KEY, v)", "CREATE INDEX tv ON t (v#{descending ? " DESC" : ""})"] +
                      list_of_values.map { |value| "INSERT INTO t (v) VALUES (#{value})" })
    keys_in(session, descending, affinity)
  end

  # The lookup of the values the index of t holds in *session*.
  def self.keys_in(session : Query::Session, descending : Bool = false,
                   affinity : Query::ExpressionAffinity = Query::ExpressionAffinity::Blob) : Query::IndexKeyLookup
    root = table(session).list_of_indexes.first.entry.root_page
    order = Query::IndexOrder.new([Grant::SQLiteEngine::Collation::Binary], [descending])
    Query::IndexKeyLookup.new(session.database, root, order, affinity)
  end

  # What an UPDATE finds that writes 11, 12, 13 and 14 into v, row by row,
  # and asks for each row whether the value before its own is there: "live"
  # reads it, a set collected at the first row does not hold it.
  def self.reading_of(list_of_statements : Array(String), subquery : String) : String
    session = session(["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)"] + list_of_statements +
                      ["INSERT INTO t VALUES (1, 1, 0), (2, 2, 0), (3, 3, 0)", "UPDATE t SET v = id + 10, w = (id + 9) IN (#{subquery})"])
    query = session.prepare("SELECT group_concat(w, '') FROM t")
    query.step
    query.row.first == "011" ? "live" : "collected"
  end
end

private alias Fixture = LiveKeyLookupFixture
private alias Affinity = Grant::SQLiteEngine::Query::ExpressionAffinity

describe Grant::SQLiteEngine::Query::RowidLookup do
  describe "#includes?" do
    it "finds the rows of the table" do
      Fixture.rowids([2_i64, 5_i64]).includes?(5_i64).should be_true
    end

    context "at the boundary: the largest rowid" do
      it "finds its row" do
        Fixture.rowids([Int64::MAX]).includes?(Int64::MAX).should be_true
      end
    end

    context "just past the boundary: the next rowid, and a value that is no integer" do
      it "finds no row" do
        lookup = Fixture.rowids([2_i64])
        lookup.includes?(3_i64).should be_false
        lookup.includes?(2.5).should be_false
      end
    end
  end

  describe "#convert" do
    it "makes a rowid of text and of a whole real" do
      lookup = Fixture.rowids([2_i64])
      lookup.convert("2").should eq(2_i64)
      lookup.convert(2.0).should be_a(Int64)
    end

    context "at the boundary: the largest real below 2^63" do
      it "makes its integer" do
        Fixture.rowids([2_i64]).convert(9223372036854774784.0).should eq(9223372036854774784_i64)
      end
    end

    context "just past the boundary: 2^63, and a real between two integers" do
      it "leaves them reals" do
        lookup = Fixture.rowids([2_i64])
        lookup.convert(9223372036854775808.0).should be_a(Float64)
        lookup.convert(2.5).should eq(2.5)
        lookup.convert(2.5).should_not be_a(Int64)
      end
    end
  end

  describe "#empty?" do
    it "is false over rows" do
      Fixture.rowids([2_i64]).empty?.should be_false
    end

    context "at the boundary: no row" do
      it "is true" do
        Fixture.rowids([] of Int64).empty?.should be_true
      end
    end

    context "just past the boundary: a first row" do
      it "is false" do
        Fixture.rowids([Int64::MIN]).empty?.should be_false
      end
    end
  end

  describe "#holds_null?" do
    it "is false: a rowid is never NULL" do
      Fixture.rowids([2_i64]).holds_null?.should be_false
    end

    context "at the boundary: a row whose key was inserted as NULL" do
      it "is false: the table gave it a rowid" do
        Fixture.rowids([nil]).holds_null?.should be_false
      end
    end

    context "just past the boundary: no row" do
      it "is false" do
        Fixture.rowids([] of Int64).holds_null?.should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::IndexKeyLookup do
  describe "#includes?" do
    it "finds the values of an ascending and a descending index" do
      [false, true].each do |descending|
        lookup = Fixture.keys(["1", "'b'", "3"], descending)
        lookup.includes?(1_i64).should be_true
        lookup.includes?("b").should be_true
        lookup.includes?(2_i64).should be_false
      end
    end

    it "sees what the transaction wrote after the last test, on the page it read then" do
      session = Fixture.session(["CREATE TABLE t (v)", "CREATE INDEX tv ON t (v)", "BEGIN", "INSERT INTO t VALUES (1), (2), (3)"])
      lookup = Fixture.keys_in(session)
      lookup.includes?(1_i64).should be_true
      session.prepare("DELETE FROM t WHERE v > 1").step
      lookup.includes?(3_i64).should be_false
      session.prepare("INSERT INTO t VALUES (0), (4)").step
      lookup.includes?(4_i64).should be_true
      lookup.includes?(0_i64).should be_true
    end

    context "at the boundary: the first and the last entry" do
      it "finds both" do
        lookup = Fixture.keys(["1", "2", "3"])
        lookup.includes?(1_i64).should be_true
        lookup.includes?(3_i64).should be_true
      end
    end

    context "just past the boundary: before the first and after the last entry" do
      it "finds neither" do
        lookup = Fixture.keys(["1", "2", "3"])
        lookup.includes?(0_i64).should be_false
        lookup.includes?(4_i64).should be_false
      end
    end
  end

  describe "#holds_null?" do
    it "is false when every entry has a value" do
      Fixture.keys(["1", "2"]).holds_null?.should be_false
    end

    context "at the boundary: one NULL, first in an ascending and last in a descending index" do
      it "checks the first entry in index order" do
        Fixture.keys(["1", "NULL", "2"]).holds_null?.should be_true
        Fixture.keys(["1", "NULL", "2"], descending: true).holds_null?.should be_false
        Fixture.keys(["NULL"], descending: true).holds_null?.should be_true
      end
    end

    context "just past the boundary: no entry" do
      it "is false" do
        Fixture.keys([] of String).holds_null?.should be_false
      end
    end
  end

  describe "#empty?" do
    it "is false over entries" do
      Fixture.keys(["1"]).empty?.should be_false
    end

    context "at the boundary: no entry" do
      it "is true" do
        Fixture.keys([] of String).empty?.should be_true
        Fixture.keys([] of String, descending: true).empty?.should be_true
      end
    end

    context "just past the boundary: one entry that is NULL" do
      it "is false" do
        Fixture.keys(["NULL"]).empty?.should be_false
      end
    end
  end

  describe "#convert" do
    it "applies the affinity of the comparison" do
      Fixture.keys(["1"], affinity: Affinity::Text).convert(1_i64).should eq("1")
      Fixture.keys(["1"], affinity: Affinity::Numeric).convert("1").should eq(1_i64)
    end

    context "at the boundary: no affinity" do
      it "leaves the value as it is" do
        Fixture.keys(["1"]).convert("1").should eq("1")
      end
    end

    context "just past the boundary: text that is no number, with a numeric affinity" do
      it "stays text" do
        Fixture.keys(["1"], affinity: Affinity::Numeric).convert("1x").should_not eq(1_i64)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Compiler do
  describe "#looks_keys_up_live?" do
    it "is false until a write asks for it: a SELECT collects the values" do
      Grant::SQLiteEngine::Query::Compiler.new(Fixture.session([] of String)).looks_keys_up_live?.should be_false
    end

    it "reads a column an index starts with from the index at every test" do
      Fixture.reading_of(["CREATE INDEX tv ON t (v, w)"], "SELECT v FROM t").should eq("live")
    end

    context "at the boundary: another order, another name, or a word that picks no rows" do
      it "still reads the index" do
        Fixture.reading_of(["CREATE INDEX tv ON t (v DESC)"], "SELECT v FROM t").should eq("live")
        ["SELECT o.v AS k FROM main.t AS o ORDER BY 1", "WITH s AS (SELECT 1) SELECT v FROM t"].each do |subquery|
          Fixture.reading_of(["CREATE INDEX tv ON t (v)"], subquery).should eq("live")
        end
      end
    end

    context "just past the boundary: what no index of the table answers" do
      it "collects the values once" do
        {
          "no index"                 => [] of String,
          "a second column"          => ["CREATE INDEX tv ON t (w, v)"],
          "a partial index"          => ["CREATE INDEX tv ON t (v) WHERE v IS NOT NULL"],
          "an index of another sort" => ["CREATE INDEX tv ON t (v COLLATE NOCASE)"],
        }.each_value { |index| Fixture.reading_of(index, "SELECT v FROM t").should_not eq("live") }
        index = ["CREATE INDEX tv ON t (v)"]
        ["SELECT DISTINCT v FROM t", "SELECT v FROM t WHERE 1", "SELECT v FROM t LIMIT 9", "SELECT +v FROM t",
         "SELECT v FROM t GROUP BY v", "SELECT v FROM t UNION ALL SELECT 0", "WITH T AS (SELECT 1 AS v) SELECT v FROM t"].each do |subquery|
          Fixture.reading_of(index, subquery).should eq("collected")
        end
      end
    end
  end
end
