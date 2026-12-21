require "spec"
require "../../../../src/grant/sqlite_engine"

# When the engine reads a FROM subquery again for the next row of a
# statement that writes (issue #379): as a co-routine or merged subquery of
# C is, unlike one C keeps for the whole statement.
private module FromSubqueryFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  FIRST  = "SELECT total FROM (SELECT sum(v) AS total FROM t)"
  JOINED = "SELECT total FROM one, (SELECT sum(v) AS total FROM t)"

  def self.with_session(& : Query::Session -> T) : T forall T
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE t (id INTEGER PRIMARY KEY, v)", "INSERT INTO t VALUES (1, 1), (2, 2)",
     "CREATE TABLE one (a)", "INSERT INTO one VALUES (1)", "CREATE VIEW first_term AS #{FIRST}", "CREATE VIEW joined_term AS #{JOINED}",
     "CREATE TABLE k (a, b COLLATE NOCASE, v, PRIMARY KEY (b, a)) WITHOUT ROWID"].each { |statement| session.prepare(statement).step }
    yield session
  ensure
    session.database.close if session
  end

  def self.query_of(sql : String) : SQL::SelectStatement
    SQL::Parser.parse(sql).as?(SQL::SelectStatement) || raise "expected SELECT: #{sql}"
  end

  # The totals *producer* gives before a write, after it for the same row,
  # and after it for the next row.
  def self.totals(session : Query::Session, producer : Query::Producer, slots : Int32, aggregates : Int32) : Array(Grant::SQLiteEngine::Value)
    frame = Query::Frame.new(slots, aggregates, [] of Grant::SQLiteEngine::Value, session)
    read = -> do
      producer.open(frame)
      value = (producer.next_row(frame) || raise "no row")[0]
      producer.next_row(frame).should be_nil
      value
    end
    first = read.call
    session.prepare("UPDATE t SET v = v + 10").step
    same_row = read.call
    frame.start_row
    [first, same_row, read.call]
  end

  def self.compiled(sql : String) : Array(Grant::SQLiteEngine::Value)
    with_session do |session|
      plan = Query::Compiler.new(session).compile(query_of(sql))
      totals(session, plan.producer, plan.slot_count, plan.aggregate_count)
    end
  end

  def self.planned(sql : String) : Array(Grant::SQLiteEngine::Value)
    with_session do |session|
      plan, slots, aggregates = Query::Compiler.new(session).compile_plan(query_of(sql))
      totals(session, plan.producer, slots, aggregates)
    end
  end

  # A view's plan has no frame size of its own, so the frame is roomy.
  def self.viewed(name : String) : Array(Grant::SQLiteEngine::Value)
    with_session do |session|
      view = session.view(name) || raise "missing #{name}"
      totals(session, Query::Compiler.new(session).view_plan(view).producer, 16, 16)
    end
  end

  # What a source over the sum of t gives for a row, and for the next one.
  def self.source_rows(reading : Query::FromSubqueryReading, common_table : Query::CteDefinition? = nil) : Array(Grant::SQLiteEngine::Value)
    with_session do |session|
      plan = Query::Compiler.new(session).compile(query_of("SELECT sum(v) FROM t"))
      frame = Query::Frame.new(plan.slot_count + 1, plan.aggregate_count, [] of Grant::SQLiteEngine::Value, session)
      source = Query::MaterializedSource.new(plan.slot_count, plan.producer, false, reading, common_table)
      Array(Grant::SQLiteEngine::Value).new(2) do
        source.open(frame)
        source.advance(frame).should be_true
        value = frame.list_of_rows[plan.slot_count][0]
        source.advance(frame).should be_false
        session.prepare("UPDATE t SET v = v + 10").step
        frame.start_row
        value
      end
    end
  end

  def self.common_table(materialization : SQL::Materialization, uses : Int32) : Query::CteDefinition
    definition = Query::CteDefinition.new("s", nil, query_of("SELECT 1"), false, nil, materialization)
    uses.times { definition.count_use }
    definition
  end
end

private alias Fixture = FromSubqueryFixture
private alias Reading = Grant::SQLiteEngine::Query::FromSubqueryReading

describe Grant::SQLiteEngine::Query::Compiler do
  describe "#compile" do
    it "reads a merged subquery again for the next row" do
      Fixture.compiled("SELECT v FROM (SELECT v FROM t WHERE id = 1)").should eq([1, 1, 11])
    end

    context "at the boundary: an aggregate that is the first term" do
      it "reads it again" do
        Fixture.compiled(Fixture::FIRST).should eq([3, 3, 23])
      end
    end

    context "just past the boundary: the aggregate is the second term" do
      it "keeps its rows" do
        totals = Fixture.compiled(Fixture::JOINED)
        totals.should eq([3, 3, 3])
        totals.includes?(23).should be_false
      end
    end
  end

  describe "#compile_plan" do
    it "reads a merged subquery again for the next row" do
      Fixture.planned("SELECT v FROM (SELECT v FROM t WHERE id = 1)").should eq([1, 1, 11])
    end

    context "at the boundary: a WITH aggregate named once" do
      it "reads it again" do
        Fixture.planned("WITH s AS (SELECT sum(v) AS total FROM t) SELECT total FROM s").should eq([3, 3, 23])
      end
    end

    context "just past the boundary: the WITH table is AS MATERIALIZED" do
      it "keeps its rows" do
        totals = Fixture.planned("WITH s AS MATERIALIZED (SELECT sum(v) AS total FROM t) SELECT total FROM s")
        totals.should eq([3, 3, 3])
        totals.includes?(23).should be_false
      end
    end
  end

  describe "#view_plan" do
    it "compiles the view's own query" do
      Fixture.viewed("first_term").first.should eq(3)
    end

    context "at the boundary: a subquery as the view's first term" do
      it "reads it again for the next row" do
        Fixture.viewed("first_term").should eq([3, 3, 23])
      end
    end

    context "just past the boundary: the subquery is the second term" do
      it "keeps its rows" do
        totals = Fixture.viewed("joined_term")
        totals.should eq([3, 3, 3])
        totals.includes?(23).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CteDefinition do
  describe "#kept_once?" do
    it "is true AS MATERIALIZED, however it is read" do
      definition = Fixture.common_table(Fixture::SQL::Materialization::Materialized, 1)
      definition.kept_once?(Reading::Merged).should be_true
      definition.kept_once?(Reading::Coroutine).should be_true
    end

    context "at the boundary: a co-routine named twice" do
      it "is true" do
        Fixture.common_table(Fixture::SQL::Materialization::Default, 2).kept_once?(Reading::Coroutine).should be_true
      end
    end

    context "just past the boundary: named once, merged, or NOT MATERIALIZED" do
      it "is false" do
        Fixture.common_table(Fixture::SQL::Materialization::Default, 1).kept_once?(Reading::Coroutine).should be_false
        Fixture.common_table(Fixture::SQL::Materialization::Default, 2).kept_once?(Reading::Merged).should be_false
        Fixture.common_table(Fixture::SQL::Materialization::NotMaterialized, 2).kept_once?(Reading::Coroutine).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::MaterializedSource do
  describe "#open" do
    it "computes the rows again for the next row of the statement" do
      Fixture.source_rows(Reading::Merged).should eq([3, 23])
    end

    context "at the boundary: a WITH co-routine named once" do
      it "computes them again" do
        common_table = Fixture.common_table(Fixture::SQL::Materialization::Default, 1)
        Fixture.source_rows(Reading::Coroutine, common_table).should eq([3, 23])
      end
    end

    context "just past the boundary: named twice, or a kept subquery" do
      it "gives the rows it has" do
        common_table = Fixture.common_table(Fixture::SQL::Materialization::Default, 2)
        Fixture.source_rows(Reading::Coroutine, common_table).should eq([3, 3])
        Fixture.source_rows(Reading::Kept).includes?(23).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowProgram do
  describe "#evaluate_in" do
    it "starts a row of the frame for each evaluation" do
      evaluations(nil).should eq({[7, 7], 2})
    end

    context "at the boundary: a WHERE that accepts the row" do
      it "gives its values" do
        evaluations("1").should eq({[7, 7], 2})
      end
    end

    context "just past the boundary: a WHERE that rejects it" do
      it "gives none, and still starts a row" do
        values, row_number = evaluations("0")
        values.should eq([nil, nil])
        values.includes?(7).should be_false
        row_number.should eq(2)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WithoutRowidScan do
  describe ".sort_by_primary_key" do
    it "puts rows read through an index into key order" do
      sorted_keys([{2, "a"}, {1, "b"}, {1, "a"}]).should eq([{1, "a"}, {2, "a"}, {1, "b"}])
    end

    context "at the boundary: keys equal but for a NOCASE column's case" do
      it "goes on to the next key column" do
        sorted_keys([{2, "A"}, {1, "a"}]).should eq([{1, "a"}, {2, "A"}])
      end
    end

    context "just past the boundary: one row, or none" do
      it "gives the list back" do
        sorted_keys([{2, "a"}]).should eq([{2, "a"}])
        sorted_keys([] of {Int32, String}).should be_empty
      end
    end
  end
end

# The first value of two evaluations of 7 under *where*, and the frame's
# row number after them.
private def evaluations(where : String?) : {Array(Grant::SQLiteEngine::Value), UInt32}
  Fixture.with_session do |session|
    core = Fixture.query_of("SELECT 7 #{where ? "WHERE #{where}" : ""}").cores[0].as?(Fixture::SQL::SelectClause) || raise "expected SELECT"
    program = Fixture::Query::RowProgram.new(session, core.columns, [] of Fixture::Query::PseudoTable, core.where)
    frame = program.frame_for_run([] of Grant::SQLiteEngine::Value)
    values = Array(Grant::SQLiteEngine::Value).new(2) { program.evaluate_in(frame).try(&.[0]) }
    {values, frame.row_number}
  end
end

# The keys (a, b) of a table with PRIMARY KEY (b, a), sorted as targets.
private def sorted_keys(keys : Array({Int32, String})) : Array({Int32, String})
  Fixture.with_session do |session|
    table = session.write_table("k") || raise "missing k"
    targets = keys.map do |a, b|
      {nil.as(Int64?), [a.to_i64, b, nil] of Grant::SQLiteEngine::Value, [] of Grant::SQLiteEngine::Value}
    end
    Fixture::Query::WithoutRowidScan.sort_by_primary_key(table, targets).map do |_, row, _|
      a = row[0].as?(Int64) || raise "expected an integer"
      b = row[1].as?(String) || raise "expected text"
      {a.to_i32, b}
    end
  end
end
