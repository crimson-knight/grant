require "spec"
require "../../../../src/grant/sqlite_engine"

private alias ChildSQL = Grant::SQLiteEngine::SQL

# The names of the columns *node* and every node below it refer to.
private def list_of_columns_below(node : ChildSQL::Node) : Array(String)
  found = node.is_a?(ChildSQL::ColumnReference) ? [node.column.value] : [] of String
  node.child_nodes.each { |child| found.concat(list_of_columns_below(child)) }
  found
end

describe Grant::SQLiteEngine::SQL::Node do
  # collar: none, a field holds no node, one node, a list, or a list of lists
  describe "#child_nodes" do
    it "enters every clause of a SELECT, in the order it is written" do
      statement = ChildSQL::Parser.parse_schema(<<-SQL) || fail "no statement"
        CREATE VIEW v AS WITH c AS (SELECT a1 FROM t) SELECT f(a2 ORDER BY a3) FILTER (WHERE a4), sum(a5) OVER (PARTITION BY a6 ORDER BY a7)
        FROM j(a8) JOIN (SELECT a9 FROM t) ON b1 WHERE b2 IN j(b3) GROUP BY b4 HAVING b5 WINDOW w AS (ORDER BY b6)
        UNION VALUES (b7, 1), (b8, 2) UNION SELECT b9, 1 ORDER BY c1 LIMIT c2 OFFSET c3
        SQL
      list_of_columns_below(statement).should eq(%w[a1 a2 a3 a4 a5 a6 a7 a8 a9 b1 b2 b3 b4 b5 b6 b7 b8 b9 c1 c2 c3])
    end

    it "enters every clause of an upsert" do
      statement = ChildSQL::Parser.parse_schema(<<-SQL) || fail "no statement"
        CREATE TRIGGER x AFTER INSERT ON t WHEN a1 BEGIN INSERT INTO t VALUES (a2) ON CONFLICT (a3) WHERE a4 DO UPDATE SET b = a5 WHERE a6; END
        SQL
      list_of_columns_below(statement).should eq(%w[a1 a2 a3 a4 a5 a6])
    end

    it "is empty for a node without nodes" do
      ChildSQL::AllColumns.new(nil).child_nodes.should be_empty
    end
  end
end
