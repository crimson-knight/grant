require "spec"
require "../../../../src/grant/sqlite_engine"

# Which subqueries of a WHERE read the row that the WHERE looks for.
# journal_rule_differential_spec.cr asks C about the statements around them.
private module JournalQueriesFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  # Whether *subquery*, in the WHERE of a DELETE from t, reads t's row.
  def self.reads_row?(subquery : String, with_clause : String = "") : Bool
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE t (id INTEGER PRIMARY KEY, a)", "CREATE TABLE u (b)", "CREATE VIEW one AS SELECT 1 AS n"].each { |sql| session.prepare(sql).step }
    statement = SQL::Parser.parse("#{with_clause} DELETE FROM t WHERE #{subquery}").as?(SQL::Delete) || raise "expected DELETE: #{subquery}"
    query = statement.where.as?(SQL::ScalarSubquery) || raise "expected a subquery: #{subquery}"
    table = session.write_table("t") || raise "missing t"
    Query::JournalCoding.new(session, lists_every_reason: true).reads_row?(table, "t", query.query, statement.with_clause)
  ensure
    session.database.close if session
  end
end

private alias Fixture = JournalQueriesFixture

describe Grant::SQLiteEngine::Query::JournalCoding do
  describe "#reads_row?" do
    it "is true for a column of the row" do
      Fixture.reads_row?("(SELECT t.a)").should be_true
    end

    context "at the boundary: the column is read through another query, or is the rowid" do
      it "is true" do
        ["(SELECT a FROM one)", "(SELECT rowid FROM one)", "(SELECT n FROM (SELECT t.a AS n))", "(SELECT 1 WHERE 1 OR t.a)", "(SELECT (SELECT t.a) FROM u)"].each do |subquery|
          Fixture.reads_row?(subquery).should be_true, subquery
        end
        Fixture.reads_row?("(SELECT n FROM c)", "WITH c(n) AS (SELECT 1)").should be_false
      end
    end

    context "just past the boundary: the name belongs to a table of the subquery" do
      it "is false" do
        ["(SELECT 1)", "(SELECT n FROM one)", "(SELECT a FROM t)", "(SELECT t.a FROM t)", "(SELECT a FROM (SELECT 1 AS a))", "(SELECT b FROM u)"].each do |subquery|
          Fixture.reads_row?(subquery).should be_false, subquery
        end
      end
    end
  end
end
