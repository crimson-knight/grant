require "spec"
require "../../../../src/grant/sqlite_engine"

# Which tables a prepared statement can write, itself or through triggers:
# the question ALTER TABLE ADD COLUMN and CREATE INDEX ask of a statement
# that is still open. own_schema_change_differential_spec.cr compares the
# refusals with C SQLite; here every set of insert triggers over three
# tables is walked in memory.
module WrittenTablesFixture
  alias Query = Grant::SQLiteEngine::Query

  TABLES = %w[a b c]
  # Each pair of tables, a table to itself included: a trigger can lead
  # from the first to the second.
  EDGES = TABLES.cartesian_product(TABLES)

  def self.session(edges : Array({String, String}) = [] of {String, String}) : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    TABLES.each { |table| run(session, "CREATE TABLE #{table}(x)") }
    # The first table of temp has the root page that a has in main.
    run(session, "CREATE TEMP TABLE t(x)")
    edges.each do |from, to|
      run(session, "CREATE TRIGGER #{from}_#{to} AFTER INSERT ON #{from} BEGIN INSERT INTO #{to} VALUES (1); END")
    end
    session
  end

  def self.run(session : Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  def self.table(session : Query::Session, name : String) : Query::TableInfo
    session.table(name) || raise "no table #{name}"
  end

  def self.plan(session : Query::Session, sql : String) : Query::StatementPlan
    statement = Grant::SQLiteEngine::SQL::Parser.parse(sql) || raise "no statement in #{sql}"
    Query::StatementCompiler.compile(session, statement, sql)
  end

  # The names of the tables that *query* says it can write.
  def self.written(session : Query::Session, query : Query::PreparedQuery) : Array(String)
    (TABLES + ["t"]).select { |name| query.writer_of?(table(session, name)) }
  end

  # The tables an insert into *start* reaches: *start*, then the end of
  # each trigger that begins at a reached table, until nothing is added.
  def self.reached(start : String, edges : Array({String, String})) : Array(String)
    names = [start]
    TABLES.size.times do
      edges.each { |from, to| names << to if names.includes?(from) && !names.includes?(to) }
    end
    names.sort
  end
end

describe Grant::SQLiteEngine::Query::PreparedQuery do
  describe "#writer_of?" do
    it "names the target and every table its triggers reach, for each of the 512 sets of insert triggers" do
      questions = 0
      (0...(1 << WrittenTablesFixture::EDGES.size)).each do |set|
        edges = WrittenTablesFixture::EDGES.each_with_index.select { |_, bit| set.bit(bit) == 1 }.map(&.first).to_a
        session = WrittenTablesFixture.session(edges)
        WrittenTablesFixture::TABLES.each do |target|
          {
            "INSERT INTO #{target} VALUES (1)" => WrittenTablesFixture.reached(target, edges),
            "UPDATE #{target} SET x = 2"       => [target],
            "DELETE FROM #{target}"            => [target],
          }.each do |sql, expected|
            written = WrittenTablesFixture.written(session, session.prepare(sql))
            fail "#{sql} with triggers #{edges}: #{written}, expected #{expected}" unless written == expected
            questions += WrittenTablesFixture::TABLES.size + 1
          end
        end
      end
      questions.should eq(18_432)
    end

    it "follows a trigger step that updates and one that deletes" do
      session = WrittenTablesFixture.session
      WrittenTablesFixture.run(session, "CREATE TRIGGER two AFTER INSERT ON a BEGIN UPDATE b SET x = 1; DELETE FROM c; END")
      WrittenTablesFixture.written(session, session.prepare("INSERT INTO a VALUES (1)")).should eq(%w[a b c])
    end

    context "at the boundary: a table of temp with the same root page" do
      it "tells the two apart by their database" do
        session = WrittenTablesFixture.session
        WrittenTablesFixture.table(session, "t").entry.root_page.should eq(WrittenTablesFixture.table(session, "a").entry.root_page)
        WrittenTablesFixture.written(session, session.prepare("INSERT INTO t VALUES (1)")).should eq(%w[t])
      end
    end

    context "just past the boundary: a table that is only read" do
      it "is false for a SELECT, for the source of an INSERT and for a trigger step that selects" do
        session = WrittenTablesFixture.session
        WrittenTablesFixture.run(session, "CREATE TRIGGER reads AFTER INSERT ON a BEGIN SELECT x FROM c; END")
        WrittenTablesFixture.written(session, session.prepare("SELECT x FROM a")).should be_empty
        WrittenTablesFixture.written(session, session.prepare("INSERT INTO a SELECT x FROM b")).should eq(%w[a])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WrittenTables do
  # Asks the plan of "INSERT INTO a", whose trigger inserts into b.
  asked = ->(name : String) do
    session = WrittenTablesFixture.session([{"a", "b"}])
    plan = WrittenTablesFixture.plan(session, "INSERT INTO a VALUES (1)")
    table = WrittenTablesFixture.table(session, name)
    {plan.writes_rows_of?(table), plan.writer_of?(table)}
  end

  describe "#writes_rows_of?" do
    it "is true for the target" do
      asked.call("a")[0].should be_true
    end

    context "at the boundary: a table that only a trigger writes" do
      it "is false" do
        asked.call("b")[0].should be_false
      end
    end

    context "just past the boundary: a table that nothing writes" do
      it "is false" do
        asked.call("c")[0].should be_false
      end
    end
  end

  describe "#writer_of?" do
    it "is true for the target" do
      asked.call("a")[1].should be_true
    end

    context "at the boundary: a table that only a trigger writes" do
      it "is true" do
        asked.call("b")[1].should be_true
      end
    end

    context "just past the boundary: a table that nothing writes" do
      it "is false" do
        asked.call("c")[1].should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementPlan do
  # Asks the plan of *sql*, which has rows to read and none to write.
  asked = ->(sql : String) do
    session = WrittenTablesFixture.session([{"a", "b"}])
    plan = WrittenTablesFixture.plan(session, sql)
    table = WrittenTablesFixture.table(session, "a")
    {plan.writes_rows_of?(table), plan.writer_of?(table)}
  end

  {"#writes_rows_of?", "#writer_of?"}.each_with_index do |method, position|
    describe method do
      it "is false for a plan that reads the table's schema" do
        asked.call("PRAGMA table_info(a)").to_a[position].should be_false
      end

      context "at the boundary: a plan that names the table and rewrites its indexes only" do
        it "is false" do
          asked.call("REINDEX a").to_a[position].should be_false
        end
      end

      context "just past the boundary: the plan that explains a write" do
        it "is false, as the write does not run" do
          asked.call("EXPLAIN QUERY PLAN INSERT INTO a VALUES (1)").to_a[position].should be_false
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#check_no_other_writer" do
    it "refuses a table that an open statement writes through a trigger, with SQLITE_LOCKED" do
      session = WrittenTablesFixture.session([{"a", "b"}])
      session.add_open_read(session.prepare("INSERT INTO a VALUES (1)"))
      error = expect_raises(Grant::SQLiteEngine::Query::SQLError, "database table is locked") do
        session.check_no_other_writer(WrittenTablesFixture.table(session, "b"))
      end
      error.result_code.should eq(6)
    end

    context "at the boundary: the open statement writes another table" do
      it "lets the change through" do
        session = WrittenTablesFixture.session([{"a", "b"}])
        session.add_open_read(session.prepare("INSERT INTO a VALUES (1)"))
        session.check_no_other_writer(WrittenTablesFixture.table(session, "c")).should be_nil
      end
    end

    context "just past the boundary: the writer has ended" do
      it "lets the change through" do
        session = WrittenTablesFixture.session
        writer = session.prepare("INSERT INTO a VALUES (1)")
        session.add_open_read(writer)
        session.forget_open_read(writer)
        session.check_no_other_writer(WrittenTablesFixture.table(session, "a")).should be_nil
      end
    end
  end
end
