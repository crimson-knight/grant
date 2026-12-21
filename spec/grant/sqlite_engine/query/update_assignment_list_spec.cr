require "spec"
require "../../../../src/grant/sqlite_engine"

private module AssignmentFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  # Whether the values of `UPDATE t SET` *list* depend on earlier writes.
  def self.depends?(list : String) : Bool
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    session.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY, a, b)").step
    statement = SQL::Parser.parse("UPDATE t SET #{list}")
    table = session.table("t")
    raise "expected UPDATE" unless statement.is_a?(SQL::Update) && table
    Query::AssignmentList.compile(table, statement.assignments, Set(Int32).new).depends_on_earlier_writes?
  ensure
    session.database.close if session
  end
end

describe Grant::SQLiteEngine::Query::AssignmentList do
  describe "#depends_on_earlier_writes?" do
    it "is true for a subquery that can read rows written before" do
      AssignmentFixture.depends?("a = (SELECT max(b) FROM t)").should be_true
    end

    context "at the boundary: a call or subquery inside another expression" do
      it "is true" do
        ["a = 1 + abs(b)", "b = 1, a = CASE WHEN b THEN lower(b) END", "a = b LIKE 'x'", "a = b -> 'x'",
         "a = b IN (SELECT 1)", "a = NOT EXISTS (SELECT 1)"].each { |list| AssignmentFixture.depends?(list).should be_true }
      end
    end

    context "just past the boundary: columns, constants and operators only" do
      it "is false, so the scan keeps computing the values" do
        ["a = 2", "a = b", "a = b + 1, b = -a", "a = CASE WHEN b > 1 THEN a ELSE ? END", "a = b || 'x'", "a = b IN (1, 2)"].each do |list|
          AssignmentFixture.depends?(list).should be_false
        end
      end
    end
  end
end
