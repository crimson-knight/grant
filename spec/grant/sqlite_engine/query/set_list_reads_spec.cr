require "spec"
require "../../../../src/grant/sqlite_engine"

# When an UPDATE's values are computed. update_current_row_differential_spec.cr
# compares the values themselves with C.
private module SetListFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL
  alias Kind = Query::SetListReads::Kind

  SCHEMA = ["CREATE TABLE t (id INTEGER PRIMARY KEY, a, b, g AS (abs(b)), h AS (g + 1), plain AS (b + 1), kept AS (abs(b)) STORED)", "CREATE TABLE other (k, x)", "CREATE VIEW seen AS SELECT id, a FROM t"]

  # The kind of the SET list of `UPDATE t SET` *list*.
  def self.kind(list : String, with_clause : String = "") : Kind
    with_statement("#{with_clause}UPDATE t SET #{list}") { |session, table, statement| Query::SetListReads.of(session, table, statement) }
  end

  # The kind of the one value *value*.
  def self.kind_of(value : String) : Kind
    with_statement("UPDATE t SET a = #{value}") do |session, table, statement|
      Query::SetListReads.new(session, table, "t", nil).kind_of(statement.assignments[0].value)
    end
  end

  private def self.with_statement(sql : String, & : Query::Session, Query::WriteTable, SQL::Update -> Kind) : Kind
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    SCHEMA.each { |statement| session.prepare(statement).step }
    statement = SQL::Parser.parse(sql)
    table = session.write_table("t")
    raise "expected UPDATE: #{sql}" unless statement.is_a?(SQL::Update) && table
    yield session, table, statement
  ensure
    session.database.close if session
  end
end

private alias Fixture = SetListFixture

describe Grant::SQLiteEngine::Query::SetListReads do
  describe ".of" do
    it "is Live for a subquery over the written table" do
      Fixture.kind("a = (SELECT o.a FROM t AS o WHERE o.id = t.id - 1)").should eq(Fixture::Kind::Live)
      Fixture.kind("b = 1, a = EXISTS (SELECT 1 FROM t AS o WHERE o.a = t.b)").should eq(Fixture::Kind::Live)
      Fixture.kind("a = id IN (SELECT a FROM t)").should eq(Fixture::Kind::Live)
    end

    it "is Live for a virtual column that calls a function, at any depth" do
      Fixture.kind("a = g").should eq(Fixture::Kind::Live)
      Fixture.kind("a = h + 1").should eq(Fixture::Kind::Live)
    end

    context "at the boundary: a generated column without a call to make" do
      it "is Settled" do
        Fixture.kind("a = plain").should eq(Fixture::Kind::Settled)
        Fixture.kind("a = kept").should eq(Fixture::Kind::Settled)
      end
    end

    context "at the boundary: columns, constants and operators only" do
      it "is Settled, so the scan keeps computing the values" do
        ["a = 2", "a = b + 1, b = -a", "a = CASE WHEN b > 1 THEN a ELSE ? END", "a = b IN (1, 2)"].each do |list|
          Fixture.kind(list).should eq(Fixture::Kind::Settled)
        end
      end
    end

    context "just past the boundary: a source C may read another way" do
      it "is Unproven, whatever the other values are" do
        Fixture.kind("a = (SELECT o.a FROM seen AS o WHERE o.id = t.id)").should eq(Fixture::Kind::Unproven)
        Fixture.kind("b = abs(b), a = (SELECT max(o.a) FROM t AS o JOIN other ON k = o.a WHERE x = t.id)").should eq(Fixture::Kind::Unproven)
        Fixture.kind("a = (SELECT max(a) FROM t)", "WITH s AS (SELECT 1) ").should eq(Fixture::Kind::Unproven)
        Fixture.kind("a = (SELECT o.a FROM seen AS o WHERE o.id = t.id)").should_not eq(Fixture::Kind::Live)
      end
    end
  end

  describe "#kind_of" do
    it "is Live for a function, which can fail" do
      ["1 + abs(b)", "CASE WHEN b THEN lower(b) END", "b LIKE 'x'", "b -> 'x'"].each do |value|
        Fixture.kind_of(value).should eq(Fixture::Kind::Live)
      end
    end

    context "at the boundary: a join of tables the statement leaves alone, and a subquery inside a subquery" do
      it "is Live" do
        ["(SELECT max(p.x) FROM other AS p JOIN other AS q ON q.k = p.x WHERE p.k = t.id)",
         "(SELECT count(*) FROM t AS o WHERE o.a > (SELECT min(i.a) FROM t AS i WHERE i.id > o.id) AND o.id < t.id)",
         "(SELECT count(*) FROM t AS o WHERE EXISTS (SELECT 1 FROM other WHERE k = o.a) AND o.id < t.id)",
         "(SELECT t.a + 1)"].each { |value| Fixture.kind_of(value).should eq(Fixture::Kind::Live) }
      end
    end

    context "just past the boundary: an inner EXISTS or IN over the written table, or a subquery in FROM" do
      it "is Unproven" do
        ["(SELECT count(*) FROM other WHERE EXISTS (SELECT 1 FROM t AS o WHERE o.a = k) AND k < t.id)",
         "(SELECT count(*) FROM other WHERE x IN (SELECT a FROM t) AND k < t.id)",
         "(SELECT o.a FROM (SELECT id, a FROM t) AS o WHERE o.id = t.id)",
         "(SELECT a FROM t AS o WHERE o.id = t.id UNION SELECT 1)"].each { |value| Fixture.kind_of(value).should eq(Fixture::Kind::Unproven) }
        Fixture.kind_of("(SELECT o.a FROM (SELECT id, a FROM t) AS o WHERE o.id = t.id)").should_not eq(Fixture::Kind::Live)
      end
    end
  end
end
