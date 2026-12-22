require "spec"
require "../../../../src/grant/sqlite_engine"

# The terms C's planner finds a unique key's row by (whereScanNext).
# statement_journal_spec.cr has the writes they limit to one row.
private module UniqueKeyTermFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL
  alias Term = Query::UniqueKeyTerm

  # {position, takes NULL} of each term of `DELETE FROM t WHERE` *where*.
  def self.terms(where : String) : Array({Int32, Bool})
    list(where).map { |term| {term.position, term.is?} }
  end

  # Whether the one term of *where* serves an index of *collation*.
  def self.serves?(where : String, collation : Grant::SQLiteEngine::Collation) : Bool
    list(where).first.serves?(collation)
  end

  def self.list(where : String) : Array(Term)
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    session.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b COLLATE NOCASE)").step
    statement = SQL::Parser.parse("DELETE FROM t WHERE #{where}")
    raise "expected DELETE: #{where}" unless statement.is_a?(SQL::Delete) && (condition = statement.where)
    table = session.write_table("t") || raise "missing t"
    # A table with an INTEGER PRIMARY KEY, as the trigger's, gives NEW.id its affinity.
    Term.list(session, table, statement.table, condition, table)
  ensure
    session.database.close if session
  end

  # Whether *query*, a scalar subquery in `UPDATE t SET a =`, names the row.
  def self.query_reads_row?(query : String) : Bool
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b)", "CREATE TABLE other (k, a)"].each { |sql| session.prepare(sql).step }
    statement = SQL::Parser.parse("UPDATE t SET a = #{query}").as(SQL::Update)
    value = statement.assignments[0].value.as(SQL::ScalarSubquery)
    Term.query_reads_row?(session, session.write_table("t") || raise("missing t"), "t", value.query, nil)
  ensure
    session.database.close if session
  end

  def self.column(sql : String) : SQL::ColumnReference
    statement = SQL::Parser.parse("DELETE FROM t WHERE #{sql}").as?(SQL::Delete)
    statement.try(&.where).as?(SQL::ColumnReference) || raise "expected a column: #{sql}"
  end
end

private alias Fixture = UniqueKeyTermFixture

describe Grant::SQLiteEngine::Query::UniqueKeyTerm do
  describe ".list" do
    it "reads the columns AND sets equal to a value, on either side" do
      Fixture.terms("id = 1 AND 2 = a AND b IS 'x'").should eq([{-1, false}, {1, false}, {2, true}])
    end

    context "at the boundary: a value that reads no row" do
      it "takes an expression, a parameter, NEW and a query of another table" do
        Fixture.terms("rowid = -1 + 2").should eq([{-1, false}])
        Fixture.terms("a = ?").should eq([{1, false}])
        Fixture.terms("a = new.b").should eq([{1, false}])
        Fixture.terms("id = (SELECT max(id) FROM t AS other)").should eq([{-1, false}])
        Fixture.terms("likely(id = 1)").should eq([{-1, false}])
      end
    end

    context "just past the boundary: a value the row decides" do
      it "gives no term" do
        Fixture.terms("id = a").should be_empty
        Fixture.terms("id = (SELECT t.a FROM t AS other)").should be_empty
        Fixture.terms("id = 1 OR id = 1").should be_empty
        Fixture.terms("id > 1").should be_empty
      end
    end
  end

  describe "#serves?" do
    it "is true for an index of the column's own collation" do
      Fixture.serves?("a = 'x'", Grant::SQLiteEngine::Collation::Binary).should be_true
      Fixture.serves?("b = 'x'", Grant::SQLiteEngine::Collation::NoCase).should be_true
    end

    context "at the boundary: the comparison's collation or affinity is another's" do
      it "follows COLLATE, and the left side of two columns" do
        Fixture.serves?("b = 'x' COLLATE BINARY", Grant::SQLiteEngine::Collation::Binary).should be_true
        Fixture.serves?("a = new.b", Grant::SQLiteEngine::Collation::Binary).should be_true
      end
    end

    context "just past the boundary: the index orders the values another way" do
      it "is false" do
        Fixture.serves?("b = 'x' COLLATE BINARY", Grant::SQLiteEngine::Collation::NoCase).should be_false
        Fixture.serves?("new.b = a", Grant::SQLiteEngine::Collation::Binary).should be_false
        Fixture.serves?("a = new.id", Grant::SQLiteEngine::Collation::Binary).should be_false
        Fixture.serves?("a = CAST('1' AS INTEGER)", Grant::SQLiteEngine::Collation::Binary).should be_false
      end
    end
  end

  describe ".trigger_row?" do
    it "is true for a column of NEW or OLD" do
      Fixture::Term.trigger_row?(Fixture.column("new.a")).should be_true
    end

    context "at the boundary: another case" do
      it "is true" do
        Fixture::Term.trigger_row?(Fixture.column("OLD.a")).should be_true
      end
    end

    context "just past the boundary: no such name" do
      it "is false" do
        Fixture::Term.trigger_row?(Fixture.column("t.a")).should be_false
        Fixture::Term.trigger_row?(Fixture.column("old")).should be_false
      end
    end
  end

  describe ".query_reads_row?" do
    it "is true for a query that names a column of the row" do
      Fixture.query_reads_row?("(SELECT max(o.a) FROM other AS o WHERE o.k = t.id)").should be_true
      Fixture.query_reads_row?("(SELECT max(k) FROM other WHERE k = b)").should be_true
    end

    context "at the boundary: another row of the same table" do
      it "is false, because the query's own table hides the name" do
        Fixture.query_reads_row?("(SELECT max(o.a) FROM t AS o WHERE o.id > 1)").should be_false
        Fixture.query_reads_row?("(SELECT max(a) FROM t)").should be_false
      end
    end

    context "just past the boundary: a query over a source that is no plain table" do
      it "counts as naming the row" do
        Fixture.query_reads_row?("(SELECT max(n) FROM (SELECT 1 AS n))").should_not be_false
      end
    end
  end
end
