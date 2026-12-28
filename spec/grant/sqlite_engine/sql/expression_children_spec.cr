require "../../../spec_helper"
require "../../../../src/grant/sqlite_engine/sql"

private alias SQL = Grant::SQLiteEngine::SQL

private def condition(text : String) : SQL::Expression
  SQL::Parser.parse_schema("CREATE INDEX i ON t(x) WHERE #{text}").as(SQL::CreateIndex).where || raise "no condition"
end

# collar: none, the class is abstract; its methods below take no number
describe SQL::Expression do
  # collar: none, a tree of any shape; each kind of node that holds a name is here
  describe "#column_references" do
    it "lists every column of each kind of expression, in the order written" do
      {
        "a"                                        => "a",
        "NOT -a"                                   => "a",
        "a + b * c || d"                           => "a b c d",
        "a NOT LIKE b ESCAPE c"                    => "a b c",
        "a GLOB b AND c IS NOT NULL OR d ISNULL"   => "a b c d",
        "a BETWEEN b AND c"                        => "a b c",
        "a IN (b, 1, c)"                           => "a b c",
        "(a, b) < (c, 2)"                          => "a b c",
        "CAST(a AS b) COLLATE c"                   => "a",
        "f(a, g(b), 'c')"                          => "a b",
        "CASE a WHEN b THEN c WHEN 1 ELSE d END"   => nil,
        "CASE a WHEN b THEN c ELSE d END"          => "a b c d",
        "CASE WHEN a THEN 1 END"                   => "a",
        "t.a = \"b\" AND [c] = `d` AND 'e' = null" => "a b c d",
        "desc > 0 AND \"not\" IS NOT end"          => "desc not end",
        "1"                                        => "",
      }.each do |text, names|
        if names
          condition(text).column_references.map(&.column.value).join(' ').should eq(names)
        else
          expect_raises(SQL::ParseError, %(near "ELSE": syntax error)) { condition(text) }
        end
      end
    end

    it "tells where each name starts in the statement, in bytes, and its table" do
      sql = %(CREATE INDEX "é" ON t(x) WHERE 'é' < "t".[a b])
      where = SQL::Parser.parse_schema(sql).as(SQL::CreateIndex).where || raise "no condition"
      reference = where.column_references.first
      start = reference.column.start || raise "no place"
      sql.byte_slice(start, reference.column.text.bytesize).should eq("[a b]")
      reference.table.try(&.value).should eq("t")
      reference.table.try(&.start).should eq(start - 4)
    end
  end

  # collar: none, a tree of any shape
  describe "#children" do
    it "is empty for a name, and holds both sides of an operator" do
      condition("a").children.should be_empty
      condition("a < 1").children.map(&.to_sql).should eq(["a", "1"])
    end
  end
end

describe Grant::SQLiteEngine::SQL::Parser do
  describe ".parse_schema" do
    it "keeps separate offsets for identical names" do
      positions = Hash(String, UInt32).new.compare_by_identity
      sql = %(CREATE INDEX i ON t("x") WHERE "x" > 1)
      SQL::Parser.parse_schema(sql, positions)
      positions.values.sort!.should eq([13_u32, 18_u32, 20_u32, 31_u32])
    end

    context "at the boundary with no names" do
      it "returns nil for empty text" do
        SQL::Parser.parse_schema("").should be_nil
      end
    end

    context "just past the boundary with a missing index term" do
      it "reports the closing parenthesis" do
        expect_raises(SQL::ParseError, "near \")\": syntax error") { SQL::Parser.parse_schema("CREATE INDEX i ON t()") }
      end
    end
  end
end
