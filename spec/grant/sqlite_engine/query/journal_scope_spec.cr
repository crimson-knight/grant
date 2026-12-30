require "spec"
require "../../../../src/grant/sqlite_engine"

# The names a query's FROM puts in reach while `JournalCoding` reads it.
private module JournalScopeFixture
  alias SQL = Grant::SQLiteEngine::SQL
  alias Coding = Grant::SQLiteEngine::Query::JournalCoding

  # A subquery under the name s, with the columns n and total.
  def self.source : Coding::Source
    Coding::Source.new("s", ["n", "total"])
  end

  # A query FROM s and another table with the column m.
  def self.scope : Coding::Scope
    scope = Coding::Scope.new(nil, [] of SQL::WindowDefinition, [] of Array(SQL::CommonTableExpression), false, true)
    scope.list_of_sources << source << Coding::Source.new("u", ["m"])
    scope
  end

  def self.column(sql : String) : SQL::ColumnReference
    SQL::Parser.parse("DELETE FROM t WHERE #{sql}").as?(SQL::Delete).try(&.where).as?(SQL::ColumnReference) || raise "expected a column: #{sql}"
  end
end

private alias Fixture = JournalScopeFixture

describe Grant::SQLiteEngine::Query::JournalCoding::Source do
  describe "#named?" do
    it "is true for its own name" do
      Fixture.source.named?(Fixture.column("s.n").table).should be_true
    end

    context "at the boundary: no name, or another case" do
      it "is true" do
        Fixture.source.named?(nil).should be_true
        Fixture.source.named?(Fixture.column("S.n").table).should be_true
      end
    end

    context "just past the boundary: another name" do
      it "is false" do
        Fixture.source.named?(Fixture.column("s2.n").table).should be_false
      end
    end
  end

  describe "#holds?" do
    it "is true for one of its columns" do
      Fixture.source.holds?(Fixture.column("s.n")).should be_true
    end

    context "at the boundary: its last column, in another case and without its name" do
      it "is true" do
        Fixture.source.holds?(Fixture.column("TOTAL")).should be_true
      end
    end

    context "just past the boundary: another table's column, or the rowid of a subquery" do
      it "is false" do
        Fixture.source.holds?(Fixture.column("s2.n")).should be_false
        Fixture.source.holds?(Fixture.column("s.other")).should be_false
        Fixture.source.holds?(Fixture.column("s.rowid")).should be_false
      end
    end
  end

  describe "#names?" do
    it "is true for one of its columns" do
      Fixture.source.names?("n").should be_true
    end

    context "at the boundary: its last column, in another case" do
      it "is true" do
        Fixture.source.names?("TOTAL").should be_true
      end
    end

    context "just past the boundary: a name it lacks, or the rowid of a subquery" do
      it "is false" do
        Fixture.source.names?("other").should be_false
        Fixture.source.names?("rowid").should be_false
      end
    end
  end

  describe "#position" do
    it "is the column's place" do
      Fixture.source.position("n").should eq(0)
    end

    it "keeps the first ASCII match and distinguishes non-ASCII letters" do
      source = Fixture::Coding::Source.new("s", ["N", "n", "é", "É"])
      source.position("n").should eq(0_u32)
      source.position("é").should eq(2_u32)
      source.renamed("t").position("É").should eq(3_u32)
    end

    it "retains distinct expanded positions on both sides of 65535" do
      columns = Array(String).new(65_535, "a") + ["b", "c"]
      source = Fixture::Coding::Source.new("s", columns)
      source.position("B").should eq(65_535_u32)
      source.position("C").should eq(65_536_u32)
      source.computes?(65_535_u32).should be_true
      source.computes?(65_536_u32).should be_true
      source.renamed("t").computes?(65_535_u32).should be_false
      source.computes?(65_537_u32).should be_false
    end

    context "at the boundary: the last column, in another case" do
      it "is its place" do
        Fixture.source.position("TOTAL").should eq(1)
      end
    end

    context "just past the boundary: a longer name" do
      it "is nil" do
        Fixture.source.position("totals").should be_nil
      end
    end
  end

  describe "#renamed" do
    it "has the new name" do
      Fixture.source.renamed("x").source_name.should eq("x")
    end

    context "at the boundary: a column that is computed already" do
      it "stays computed under the new name" do
        source = Fixture.source
        source.computes?(0)
        source.renamed("x").computes?(0).should be_false
      end
    end

    context "just past the boundary: the old name" do
      it "belongs to the first source alone" do
        source = Fixture.source
        renamed = source.renamed("x")
        renamed.named?(Fixture.column("s.n").table).should be_false
        source.source_name.should eq("s")
      end
    end
  end

  describe "#computes?" do
    it "is true the first time" do
      Fixture.source.computes?(0).should be_true
    end

    context "at the boundary: another column" do
      it "is true" do
        source = Fixture.source
        source.computes?(0)
        source.computes?(1).should be_true
      end
    end

    context "just past the boundary: the same column again" do
      it "is false" do
        source = Fixture.source
        source.computes?(0)
        source.computes?(0).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::JournalCoding::Scope do
  describe "#finds?" do
    it "is true for a column of its FROM" do
      Fixture.scope.finds?(Fixture.column("s.n")).should be_true
    end

    context "at the boundary: a column of its second table, without a name" do
      it "is true" do
        Fixture.scope.finds?(Fixture.column("m")).should be_true
      end
    end

    context "just past the boundary: a column of the query around it" do
      it "is false" do
        inner = Fixture::Coding::Scope.new(Fixture.scope, [] of Fixture::SQL::WindowDefinition, [] of Array(Fixture::SQL::CommonTableExpression), false, true)
        inner.finds?(Fixture.column("s.n")).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::JournalCoding::QueryUse do
  describe "#takes_one_row?" do
    it "is true for a scalar subquery" do
      Fixture::Coding::QueryUse::OneRow.takes_one_row?.should be_true
    end

    context "at the boundary: an EXISTS" do
      it "is true" do
        Fixture::Coding::QueryUse::Exists.takes_one_row?.should be_true
      end
    end

    context "just past the boundary: a trigger's SELECT, or one that is read in full" do
      it "is false" do
        Fixture::Coding::QueryUse::Discarded.takes_one_row?.should be_false
        Fixture::Coding::QueryUse::Rows.takes_one_row?.should be_false
      end
    end
  end
end
