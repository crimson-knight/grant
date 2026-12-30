require "spec"
require "../../../../src/grant/sqlite_engine"

# When C copies the records of one table to another without reading them.
# journal_rule_differential_spec.cr asks C about the statements themselves.
private module RowTransferFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  COLUMNS = "(id INTEGER PRIMARY KEY, a NOT NULL, b CHECK (b <> 7))"

  # Whether *insert* into t, which has COLUMNS, is a copy when the table n
  # has *source_columns*.
  def self.copies?(source_columns : String = COLUMNS, insert : String = "INSERT INTO t SELECT * FROM n", extra : Array(String) = [] of String) : Bool
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    (["CREATE TABLE t #{COLUMNS}", "CREATE TABLE n #{source_columns}"] + extra).each { |sql| session.prepare(sql).step }
    statement = SQL::Parser.parse(insert)
    raise "expected INSERT: #{insert}" unless statement.is_a?(SQL::Insert)
    table = session.write_table("t") || raise "missing t"
    Query::RowTransfer.copies?(session, table, statement, Query::ConflictAction.from(statement.conflict))
  ensure
    session.database.close if session
  end
end

private alias Fixture = RowTransferFixture

describe Grant::SQLiteEngine::Query::RowTransfer do
  describe ".copies?" do
    it "is true for a table of the same shape" do
      Fixture.copies?.should be_true
    end

    context "at the boundary: only what a record does not hold differs" do
      it "is true" do
        Fixture.copies?("(num INTEGER PRIMARY KEY, x NOT NULL, y CHECK (y <> 7))").should be_true
        Fixture.copies?(insert: "INSERT OR ROLLBACK INTO t SELECT * FROM main.n AS other").should be_true
        Fixture.copies?(extra: ["CREATE INDEX t_a ON t(a)", "CREATE INDEX n_a ON n(a)"]).should be_true
      end
    end

    context "just past the boundary: a record of one is not one of the other" do
      it "is false" do
        ["(id INTEGER PRIMARY KEY, a, b CHECK (b <> 7))", "(id INTEGER PRIMARY KEY, a NOT NULL, b CHECK (b <> 8))", "(id INTEGER PRIMARY KEY, a NOT NULL, b)",
         "(id INTEGER PRIMARY KEY, a INT NOT NULL, b CHECK (b <> 7))", "(id INTEGER PRIMARY KEY, a COLLATE NOCASE NOT NULL, b CHECK (b <> 7))",
         "(id INTEGER PRIMARY KEY, a NOT NULL, b DEFAULT 1 CHECK (b <> 7))", "(id INT PRIMARY KEY, a NOT NULL, b CHECK (b <> 7))"].each do |columns|
          Fixture.copies?(columns).should be_false, columns
        end
      end

      it "is false when the rows are chosen or given a policy of their own" do
        ["INSERT OR IGNORE INTO t SELECT * FROM n", "INSERT INTO t(id, a, b) SELECT * FROM n", "INSERT INTO t SELECT id, a, b FROM n", "INSERT INTO t SELECT * FROM n WHERE 1",
         "INSERT INTO t SELECT * FROM n LIMIT 1", "INSERT INTO t SELECT * FROM n ORDER BY 1", "INSERT INTO t SELECT DISTINCT * FROM n", "INSERT INTO t SELECT * FROM t"].each do |insert|
          Fixture.copies?(insert: insert).should be_false, insert
        end
      end

      it "is false when an index is UNIQUE or has no match in the source" do
        Fixture.copies?(extra: ["CREATE INDEX t_a ON t(a)"]).should be_false
        Fixture.copies?(extra: ["CREATE UNIQUE INDEX t_a ON t(a)", "CREATE UNIQUE INDEX n_a ON n(a)"]).should be_false
      end
    end
  end
end
