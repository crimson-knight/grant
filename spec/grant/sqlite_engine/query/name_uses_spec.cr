require "spec"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"

# Where a statement names the table t(id, a, b), or its column a. The specs
# alter_view_names_differential_spec.cr and
# alter_column_names_differential_spec.cr compare what ALTER TABLE makes of
# it with C SQLite.
module NameUsesFixture
  alias Query = Grant::SQLiteEngine::Query

  def self.session : Query::Session
    code, database = Grant::SQLite3::Engine::GrantEngine.new.open(":memory:")
    raise "open failed: #{code}" unless code == 0 && database.is_a?(Grant::SQLite3::Engine::GrantEngine::Database)
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT)", "CREATE TABLE u(id INTEGER PRIMARY KEY, a TEXT)"].each do |sql|
      _, statement = database.prepare(sql)
      statement.step.should eq(101)
      statement.finalize_statement
    end
    Query::Session.new(database.engine_database)
  end

  # *sql* with a mark before each name the block's notes hold.
  def self.marked(sql : String, column : Int32?, texts : Bool = false, & : Query::NameUses, Query::Compiler, Grant::SQLiteEngine::SQL::Statement ->) : String
    session = NameUsesFixture.session
    uses = Query::NameUses.new(session.table("t") || raise("no table t"), column)
    yield uses, Query::Compiler.new(session), Grant::SQLiteEngine::SQL::Parser.parse_schema(sql) || raise("no statement in #{sql}")
    mark(sql, texts ? uses.list_of_text_starts : uses.list_of_starts)
  end

  def self.mark(sql : String, starts : Set(UInt32)) : String
    Query::SchemaAlteration.edit_at(sql, starts) { |token| "^#{token.text}" }
  end

  def self.in_view(body : String, column : Int32?, texts : Bool = false) : String
    marked("CREATE VIEW v AS #{body}", column, texts) do |uses, compiler, statement|
      compiler.note_names(statement.as(Grant::SQLiteEngine::SQL::CreateView).query, uses)
    end.lchop("CREATE VIEW v AS ")
  end
end

describe Grant::SQLiteEngine::Query::NameUses do
  # collar: none, a statement has no bounds
  describe "#note_create_table" do
    it "finds the column in the table's own rules, and the table in a REFERENCES" do
      sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT CHECK(a <> 'a'), b TEXT, UNIQUE (b, a), FOREIGN KEY (a) REFERENCES t(a), CHECK(b <> t.a))"
      NameUsesFixture.marked(sql, 1) { |uses, compiler, statement| uses.note_create_table(statement.as(Grant::SQLiteEngine::SQL::CreateTable), true, compiler) }.should eq(
        "CREATE TABLE t(id INTEGER PRIMARY KEY, ^a TEXT CHECK(^a <> 'a'), b TEXT, UNIQUE (b, ^a), FOREIGN KEY (^a) REFERENCES t(^a), CHECK(b <> t.^a))")
      other = "CREATE TABLE o(a TEXT REFERENCES t(a), b REFERENCES u(a), CHECK(a <> b))"
      NameUsesFixture.marked(other, 1) { |uses, compiler, statement| uses.note_create_table(statement.as(Grant::SQLiteEngine::SQL::CreateTable), false, compiler) }.should eq(
        "CREATE TABLE o(a TEXT REFERENCES t(^a), b REFERENCES u(a), CHECK(a <> b))")
    end
  end

  # collar: none, a statement has no bounds
  describe "#note_create_index" do
    it "finds the column in the key terms and the condition" do
      NameUsesFixture.marked("CREATE INDEX a ON t(a, lower(a) DESC, a(b)) WHERE b <> 'a' AND t.a > 0", 1) do |uses, compiler, statement|
        uses.note_create_index(statement.as(Grant::SQLiteEngine::SQL::CreateIndex), compiler)
      end.should eq("CREATE INDEX a ON t(^a, lower(^a) DESC, a(b)) WHERE b <> 'a' AND t.^a > 0")
    end
  end

  # collar: none, a query has no bounds
  describe "#note_table" do
    it "finds the table where the FROM clause means it" do
      NameUsesFixture.in_view("SELECT 1 FROM t JOIN u AS t2 WHERE 't' IN (SELECT b FROM t AS x)", nil).should eq(
        "SELECT 1 FROM ^t JOIN u AS t2 WHERE 't' IN (SELECT b FROM ^t AS x)")
      NameUsesFixture.in_view("WITH t AS (SELECT a FROM u) SELECT a FROM t", nil).should eq("WITH t AS (SELECT a FROM u) SELECT a FROM t")
    end
  end

  # collar: none, a query has no bounds
  describe "#note_column" do
    it "finds the column by its table, not by its name" do
      NameUsesFixture.in_view("SELECT t.a, u.a, x.a FROM t JOIN u ON u.id = t.id JOIN (SELECT b AS a FROM t) AS x", 1).should eq(
        "SELECT t.^a, u.a, x.a FROM t JOIN u ON u.id = t.id JOIN (SELECT b AS a FROM t) AS x")
    end
  end

  # collar: none, a query has no bounds
  describe "#note_qualifier" do
    it "finds the table's name before a dot unless it is an alias" do
      NameUsesFixture.in_view("SELECT t.*, t.b FROM t", nil).should eq("SELECT ^t.*, ^t.b FROM ^t")
      NameUsesFixture.in_view("SELECT t.a FROM t AS t", nil).should eq("SELECT t.a FROM ^t AS t")
    end
  end

  # collar: none, a query has no bounds
  describe "#note_text" do
    it "finds a name in double quotes that is no column" do
      NameUsesFixture.in_view(%(SELECT "a", "zz", 'zz' FROM t WHERE b <> "z z"), 1, texts: true).should eq(%(SELECT "a", ^"zz", 'zz' FROM t WHERE b <> ^"z z"))
    end
  end
end

describe Grant::SQLiteEngine::Query::Compiler do
  # collar: none, a query has no bounds
  describe "#note_names" do
    it "leaves the names inside a view that the query reads" do
      NameUsesFixture.in_view("SELECT a, b FROM t UNION SELECT a, 'a' FROM u ORDER BY a", 1).should eq("SELECT ^a, b FROM t UNION SELECT a, 'a' FROM u ORDER BY ^a")
    end
  end
end

describe Grant::SQLiteEngine::Query::SchemaAlteration do
  # collar: none, SQL text has no bounds
  describe ".edit_at" do
    it "replaces the tokens at the given places and keeps every other byte" do
      Grant::SQLiteEngine::Query::SchemaAlteration.edit_at("a /* a */  a", Set{0_u32, 11_u32}, &.text.upcase).should eq("A /* a */  A")
      Grant::SQLiteEngine::Query::SchemaAlteration.edit_at("a b", Set(UInt32).new, &.text.upcase).should eq("a b")
    end
  end
end
