require "spec"
require "../../../../src/grant/sqlite_engine"

describe Grant::SQLiteEngine::SQL::Name do
  name = Grant::SQLiteEngine::SQL::Name

  # collar: none, a yes or no without bounds
  describe ".same?" do
    it "ignores the case of A to Z alone, as SQLite does" do
      name.same?("Email", "eMAIL").should be_true
      name.same?("éA", "éa").should be_true
      name.same?("é", "É").should be_false
      name.same?("Ünï", "ünï").should be_false
      # U+212A, the sign for kelvin, is no K.
      name.same?("key", "\u212Aey").should be_false
      name.same?("a", "ab").should be_false
    end
  end

  # collar: none, a yes or no without bounds
  describe "#same?" do
    it "compares the name without its quotes" do
      name.new("É", %("É")).same?("É").should be_true
      name.new("É", %("É")).same?("é").should be_false
    end
  end

  # collar: none, a name has no bounds
  describe ".key" do
    it "is one text for the names SQLite takes for one" do
      name.key("EMail").should eq("email")
      name.key("ÉA").should eq("Éa")
    end
  end

  it "decides which columns of a CREATE TABLE are one" do
    parser = Grant::SQLiteEngine::SQL::Parser
    parser.parse_schema("CREATE TABLE t(é, É, k, \u212A)").as(Grant::SQLiteEngine::SQL::CreateTable).columns.size.should eq(4)
    expect_raises(Grant::SQLiteEngine::SQL::ParseError, "duplicate column name: A") { parser.parse_schema("CREATE TABLE t(a, A)") }
  end
end
