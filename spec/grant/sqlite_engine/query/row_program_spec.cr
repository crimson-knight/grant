require "spec"
require "../../../../src/grant/sqlite_engine"

# The expressions of a write that are computed again for each row it
# writes, on Grant's engine alone. update_current_row_differential_spec.cr
# compares the statements with C SQLite 3.51.0.
private module RowProgramFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL
  alias Value = Grant::SQLiteEngine::Value

  def self.session : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    ["CREATE TABLE t (id INTEGER PRIMARY KEY, v)", "CREATE TABLE u (a)", "CREATE VIEW seen AS SELECT * FROM t",
     "INSERT INTO u VALUES (1), (2), (3)"].each { |statement| session.prepare(statement).step }
    session
  end

  def self.select_statement(sql : String) : SQL::SelectStatement
    statement = SQL::Parser.parse(sql)
    raise "expected SELECT" unless statement.is_a?(SQL::SelectStatement)
    statement
  end

  # The program of the result columns of *sql* for the rows of t.
  def self.program(session : Query::Session, sql : String) : Query::RowProgram
    core = select_statement(sql).cores.first
    raise "expected SELECT" unless core.is_a?(SQL::SelectClause)
    table = session.table("t") || raise "no table t"
    Query::RowProgram.new(session, core.columns, [Query::PseudoTable.new("t", table, outermost_only: true)])
  end

  # The values of *sql* for the row {7, 'a'} of t.
  def self.evaluated(sql : String, lends_rows : Bool = false) : Array(Value)?
    program = self.program(session, sql)
    program.lend_rows if lends_rows
    program.list_of_pseudo_tables[0].rowid = 7_i64
    program.list_of_pseudo_tables[0].row = [nil, "a"] of Value
    program.run_in_frame([] of Value) { |frame| program.evaluate_in(frame).try(&.dup) }
  end

  def self.update_statement(sql : String) : SQL::Update
    statement = SQL::Parser.parse(sql)
    raise "expected UPDATE" unless statement.is_a?(SQL::Update)
    statement
  end

  # The positions of `SET list` in the order they are computed, for the
  # table n that *schema* creates.
  def self.computing_order(schema : String, list : String) : Array(Int32)
    session = self.session
    session.prepare(schema).step
    table = session.table("n") || raise "no table n"
    assignments = Query::AssignmentList.compile(table, update_statement("UPDATE n SET #{list}").assignments, Set(Int32).new)
    assignments.in_computing_order(table).list_of_positions
  end

  # The current values of `UPDATE t SET list`.
  def self.current_values(session : Query::Session, list : String) : Query::CurrentValues
    statement = update_statement("UPDATE t SET #{list}")
    table = session.table("t") || raise "no table t"
    Query::CurrentValues.new(session, statement, table, Query::AssignmentList.compile(table, statement.assignments, Set(Int32).new))
  end

  # Its values for the row {7, 'a'}.
  def self.values_for_row(list : String) : Array(Value)
    result = [] of Value
    current_values(session, list).start_run([] of Value) { |values| result = values.for_row(7_i64, [nil, "a"] of Value).dup }
    result
  end

  # The rows `UPDATE u SET a = value WHERE test` finds in u, which holds 1, 2
  # and 3: each one's rowid and new value.
  def self.collected(value : String, test : String, yields_before_failure : Bool = false, & : Array({Int64?, Value}) ->) : Nil
    session = self.session
    statement = update_statement("UPDATE u SET a = #{value} WHERE #{test}")
    table = session.table("u") || raise "no table u"
    columns = Query::RowProgram.columns(statement.assignments.map(&.value))
    rows = Query::TargetRows.new(session, table, statement.table, nil, false, columns, nil, statement.where, nil)
    rows.collect([] of Value, yields_before_failure) { |list| yield list.map { |row| {row[0], row[2][0]} } }
  end

  # The compiler of *sql*, whose statement writes t.
  def self.compiler(sql : String, written : Bool = true) : Query::Compiler
    session = self.session
    compiler = Query::Compiler.new(session)
    compiler.written_table = session.table("t") if written
    compiler.compile(select_statement(sql))
    compiler
  end
end

private alias Fixture = RowProgramFixture

describe Grant::SQLiteEngine::Query::RowProgram do
  describe "#run_in_frame" do
    it "computes a subquery that names no row once for the run" do
      session = Fixture.session
      program = Fixture.program(session, "SELECT t.id, (SELECT count(*) FROM u)")
      program.run_in_frame([] of Fixture::Value) do |frame|
        list = (1..3).map do |id|
          program.list_of_pseudo_tables[0].rowid = id.to_i64
          program.list_of_pseudo_tables[0].row = [nil, nil] of Fixture::Value
          values = program.evaluate_in(frame).try(&.dup)
          session.prepare("INSERT INTO u VALUES (9)").step
          values
        end
        list.should eq([[1_i64, 3_i64], [2_i64, 3_i64], [3_i64, 3_i64]])
      end
    end

    context "at the boundary: the next run" do
      it "computes the subquery again" do
        session = Fixture.session
        program = Fixture.program(session, "SELECT (SELECT count(*) FROM u)")
        program.list_of_pseudo_tables[0].row = [1_i64, nil] of Fixture::Value
        first = program.run_in_frame([] of Fixture::Value) { |frame| program.evaluate_in(frame).try(&.first?) }
        session.prepare("INSERT INTO u VALUES (9)").step
        second = program.run_in_frame([] of Fixture::Value) { |frame| program.evaluate_in(frame).try(&.first?) }
        {first, second}.should eq({3_i64, 4_i64})
      end
    end

    context "just past the boundary: a failure" do
      it "passes it on, and the next run starts anew" do
        session = Fixture.session
        program = Fixture.program(session, "SELECT abs(t.v)")
        pseudo = program.list_of_pseudo_tables[0]
        expect_raises(Grant::SQLiteEngine::SQLError, "integer overflow") do
          pseudo.row = [nil, Int64::MIN] of Fixture::Value
          program.run_in_frame([] of Fixture::Value) { |frame| program.evaluate_in(frame) }
        end
        pseudo.row = [nil, -2_i64] of Fixture::Value
        program.run_in_frame([] of Fixture::Value) { |frame| program.evaluate_in(frame).try(&.first?) }.should eq(2_i64)
      end
    end
  end

  describe "#evaluate_in" do
    it "gives the values of the row the pseudo table holds" do
      Fixture.evaluated("SELECT t.v || 'x', t.id").should eq(["ax", 7_i64])
    end

    context "at the boundary: a NULL value" do
      it "gives it" do
        Fixture.evaluated("SELECT NULL").should eq([nil])
      end
    end

    context "just past the boundary: an expression that fails for the row" do
      it "raises its error" do
        expect_raises(Grant::SQLiteEngine::SQLError, "malformed JSON") { Fixture.evaluated("SELECT json(t.v)") }
      end
    end
  end

  describe "#lend_rows" do
    it "gives the same values, in an array the next evaluation may fill again" do
      session = Fixture.session
      program = Fixture.program(session, "SELECT t.id + 1")
      program.lend_rows
      program.run_in_frame([] of Fixture::Value) do |frame|
        list = [1_i64, 2_i64].map do |id|
          program.list_of_pseudo_tables[0].rowid = id
          program.list_of_pseudo_tables[0].row = [nil, nil] of Fixture::Value
          program.evaluate_in(frame).try(&.first?)
        end
        list.should eq([2_i64, 3_i64])
      end
    end

    context "at the boundary: one evaluation" do
      it "leaves its values in place" do
        Fixture.evaluated("SELECT t.id", lends_rows: true).should eq([7_i64])
      end
    end

    context "just past the boundary: a second evaluation" do
      it "takes the array of the first" do
        program = Fixture.program(Fixture.session, "SELECT t.v")
        program.lend_rows
        program.run_in_frame([] of Fixture::Value) do |frame|
          program.list_of_pseudo_tables[0].row = [nil, 1_i64] of Fixture::Value
          first = program.evaluate_in(frame)
          program.list_of_pseudo_tables[0].row = [nil, 2_i64] of Fixture::Value
          program.evaluate_in(frame)
          first.should_not eq([1_i64])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::TargetRows do
  describe "#collect" do
    it "yields every row once, with its rowid and new value" do
      Fixture.collected("a * 10", "a <> 2") { |list| list.should eq([{1_i64, 10_i64}, {3_i64, 30_i64}]) }
    end

    context "at the boundary: a WHERE that fails for the last row" do
      it "yields the rows before it first when asked to" do
        yielded = [] of {Int64?, Fixture::Value}
        expect_raises(Grant::SQLiteEngine::SQLError, "integer overflow") do
          Fixture.collected("a", "abs(-9223372036854775805 - a) > 0", yields_before_failure: true) { |list| yielded = list }
        end
        yielded.should eq([{1_i64, 1_i64}, {2_i64, 2_i64}])
      end
    end

    context "just past the boundary: the same WHERE, without being asked to" do
      it "fails and yields nothing" do
        yields = 0_u8
        expect_raises(Grant::SQLiteEngine::SQLError, "integer overflow") do
          Fixture.collected("a", "abs(-9223372036854775805 - a) > 0") { yields += 1_u8 }
        end
        yields.should eq(0_u8)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::AssignmentList do
  describe "#in_computing_order" do
    it "puts a new rowid first and the columns as the table declares them" do
      Fixture.computing_order("CREATE TABLE n (a, b, id INTEGER PRIMARY KEY)", "b = 1, a = 2, id = 3").should eq([2, 0, 1])
      Fixture.computing_order("CREATE TABLE n (a, b)", "b = 1, a = 2, rowid = 3").should eq([-1, 0, 1])
    end

    context "at the boundary: one column" do
      it "leaves it" do
        Fixture.computing_order("CREATE TABLE n (a, b)", "b = 1").should eq([1])
      end
    end

    context "just past the boundary: a WITHOUT ROWID table, whose key is a column like the others" do
      it "does not put the key first" do
        list = Fixture.computing_order("CREATE TABLE n (a, b, id PRIMARY KEY) WITHOUT ROWID", "id = 3, b = 1, a = 2")
        list.should eq([0, 1, 2])
        list.first.should_not eq(2)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CurrentValues do
  describe "#start_run" do
    it "computes a subquery that names no row once for the run" do
      session = Fixture.session
      Fixture.current_values(session, "v = (SELECT count(*) FROM u)").start_run([] of Fixture::Value) do |values|
        first = values.for_row(1_i64, [nil, nil] of Fixture::Value).dup
        session.prepare("INSERT INTO u VALUES (9)").step
        {first, values.for_row(2_i64, [nil, nil] of Fixture::Value).dup}.should eq({[3_i64], [3_i64]})
      end
    end

    context "at the boundary: the next run" do
      it "computes it again" do
        session = Fixture.session
        current = Fixture.current_values(session, "v = (SELECT count(*) FROM u)")
        list = [] of Array(Fixture::Value)
        2.times do
          current.start_run([] of Fixture::Value) { |values| list << values.for_row(1_i64, [nil, nil] of Fixture::Value).dup }
          session.prepare("INSERT INTO u VALUES (9)").step
        end
        list.should eq([[3_i64], [4_i64]])
      end
    end

    context "just past the boundary: a name the table does not have" do
      it "is refused before a run, by the first one the SET list gives" do
        expect_raises(Grant::SQLiteEngine::SQLError, "no such column: nowhere") do
          Fixture.current_values(Fixture.session, "v = nowhere, id = missing")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CurrentValues::Run do
  describe "#for_row" do
    it "gives the new rowid first, then the columns" do
      Fixture.values_for_row("v = t.v || 'x', id = t.id + 1").should eq([8_i64, "ax"])
    end

    context "at the boundary: a rowid given as text that is an integer" do
      it "makes it an integer" do
        Fixture.values_for_row("id = '12'").should eq([12_i64])
      end
    end

    context "just past the boundary: a rowid that is no integer" do
      it "is refused before a column is computed" do
        expect_raises(Grant::SQLiteEngine::SQLError, "datatype mismatch") { Fixture.values_for_row("v = json('{'), id = 'x'") }
        expect_raises(Grant::SQLiteEngine::SQLError, "malformed JSON") { Fixture.values_for_row("v = json('{'), id = 5") }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Compiler do
  describe "#reads_written_table?" do
    it "is true for a source that reads the table" do
      Fixture.compiler("SELECT * FROM t").reads_written_table?.should be_true
    end

    context "at the boundary: a view, a WITH, a subquery and another spelling of its name" do
      it "is true" do
        ["SELECT * FROM seen", "WITH s AS (SELECT * FROM t) SELECT * FROM s", "SELECT (SELECT max(v) FROM t)",
         "SELECT * FROM u WHERE a IN (SELECT id FROM t)", "SELECT * FROM main.T AS o"].each do |sql|
          Fixture.compiler(sql).reads_written_table?.should be_true
        end
      end
    end

    context "just past the boundary: another table, a WITH of the same name, or no table written" do
      it "is false" do
        Fixture.compiler("SELECT * FROM u").reads_written_table?.should be_false
        Fixture.compiler("WITH t AS (SELECT * FROM u) SELECT * FROM t").reads_written_table?.should be_false
        Fixture.compiler("SELECT * FROM t", written: false).reads_written_table?.should be_false
      end
    end
  end

  describe "#holds_rows_open?" do
    it "is true for a subquery in FROM, which waits half read between two rows" do
      Fixture.compiler("SELECT a FROM (SELECT a FROM u LIMIT 2)").holds_rows_open?.should be_true
    end

    context "at the boundary: a WITH read once" do
      it "is true as well" do
        Fixture.compiler("WITH s AS (SELECT a FROM u LIMIT 2) SELECT a FROM s").holds_rows_open?.should be_true
      end
    end

    context "just past the boundary: a table read as it is" do
      it "is false" do
        Fixture.compiler("SELECT a FROM u").holds_rows_open?.should be_false
      end
    end
  end
end
