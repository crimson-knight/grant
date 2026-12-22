require "spec"
require "../../../../src/grant/sqlite_engine"

private module PartialIndexUseFixture
  alias Query = Grant::SQLiteEngine::Query

  # The column of the test that the WHERE of a partial index is, or nil when it
  # is no `IS NOT NULL` test.
  def self.not_null_column(where : String) : String?
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE c(x, y)", "CREATE INDEX i ON c(x) WHERE #{where}"].each do |sql|
      query = session.prepare(sql)
      while query.step
      end
    end
    table = session.write_table("c") || raise "no table c"
    expression = Query::PartialIndexUse.where_of(table.table_info.list_of_indexes.first) || raise "no WHERE"
    operand = Query::PartialIndexUse.not_null_operand(expression)
    operand.column.value if operand.is_a?(Grant::SQLiteEngine::SQL::ColumnReference)
  end
end

describe Grant::SQLiteEngine::Query::PartialIndexUse do
  describe ".not_null_operand" do
    it "is the operand of IS NOT NULL" do
      PartialIndexUseFixture.not_null_column("x IS NOT NULL").should eq("x")
      PartialIndexUseFixture.not_null_column("y NOTNULL").should eq("y")
    end

    context "at the boundary: another spelling of the same test" do
      it "is the operand too" do
        PartialIndexUseFixture.not_null_column("x IS DISTINCT FROM NULL").should eq("x")
      end
    end

    context "just past the boundary: a test NULL passes, or another value" do
      it "is none" do
        {"x IS NULL", "x IS NOT 5", "x > 5"}.each { |where| PartialIndexUseFixture.not_null_column(where).should be_nil }
      end
    end
  end
end
