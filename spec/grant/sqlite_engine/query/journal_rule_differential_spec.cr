require "spec"
require "../../../support/sqlite_engine/journal_flags"

# Each place where C SQLite 3.55.0 marks a statement as one that may abort,
# or that writes more than one thing, with an example at its limit and one
# past it. The walk of journal_walk_spec.cr holds what combines: tables,
# triggers, OR clauses and foreign keys. Here every statement does the other
# half already, so its journal shows the one mark under test.
private module JournalRuleFixture
  LONG = JournalFlags::TOO_LONG
  # INSERT ... SELECT writes several rows, and into this table it has nothing
  # to abort for.
  PLAIN = ["CREATE TABLE t (id INTEGER PRIMARY KEY, a, v)", "CREATE TABLE s (a)", "INSERT INTO s VALUES (1), (2)"]
  VIEWS = [
    "CREATE TABLE g (id INTEGER PRIMARY KEY, a, f AS (abs(a)))", "CREATE VIEW w AS SELECT a, abs(a) AS f FROM s",
    "CREATE VIEW u AS SELECT abs(a) AS a FROM s UNION ALL SELECT a FROM s", "CREATE VIEW u_where AS SELECT a FROM s WHERE a > 0 UNION ALL SELECT a FROM s",
  ]

  # Registers one example: whether *statement* has a statement journal, in
  # Grant and in C.
  def self.check(description : String, expected : Bool, list_of_statements : Array(String), statement : String, reference : Bool = expected) : Nil
    it "#{expected ? "a journal" : "no journal"}: #{description}" do
      answer(JournalFlags::Engine, list_of_statements, statement).should eq(expected)
      answer(JournalFlags::Reference, list_of_statements, statement).should eq(reference) if SQLiteEngineReferenceLibrary.linked?
    end
  end

  # The same for a statement that selects *value* for each row of s.
  def self.check_value(value : String, expected : Bool) : Nil
    check("SELECT #{value}", expected, PLAIN, "INSERT INTO t(a, v) SELECT #{value}, #{LONG} FROM s")
  end

  # The same for a value computed in a database that has views and a VIRTUAL
  # column f, which is computed by a function.
  def self.check_view(value : String, expected : Bool) : Nil
    check("SELECT #{value}", expected, PLAIN + VIEWS, "INSERT INTO t(a, v) SELECT #{value}, #{LONG} FROM s")
  end

  private def self.answer(side : JournalFlags::Engine.class | JournalFlags::Reference.class, list_of_statements : Array(String), statement : String) : Bool
    database = side.new(list_of_statements)
    begin
      database.journal?(statement)
    ensure
      database.close
    end
  end
end

private alias Rules = JournalRuleFixture

describe "Whether a statement may abort, next to C SQLite 3.55.0" do
  long = Rules::LONG
  plain = Rules::PLAIN

  describe "a function call (sqlite3VdbeAddFunctionCall)" do
    {"coalesce(a, 8)", "likely(a)", "iif(a, 7, 8)", "a + 8", "CAST(a AS TEXT)"}.each { |value| Rules.check_value(value, false) }
    {"abs(a)", "nullif(a, 8)", "a LIKE 8", "a GLOB 8", "'{}' -> 'a'", "current_time"}.each { |value| Rules.check_value(value, true) }
  end

  describe "an aggregate (resetAccumulator)" do
    # A lone count(*) leaves no room for the long value, which v's DEFAULT makes.
    counted = ["CREATE TABLE d (id INTEGER PRIMARY KEY, a, v DEFAULT #{long})", plain[1], plain[2]]
    Rules.check("count(*) alone reads the number of entries", false, counted, "INSERT INTO d(a) SELECT count(*) FROM s")
    {"count(a) FROM s", "count(*) + 0 FROM s", "count(*) FROM s WHERE a > 0", "sum(a) FROM s", "max(a) FROM s"}.each do |query|
      Rules.check(query, true, counted, "INSERT INTO d(a) SELECT #{query}")
    end
  end

  describe "a LIMIT (computeLimitRegisters)" do
    {"LIMIT 1" => false, "LIMIT -1" => false, "LIMIT 2147483647" => false, "LIMIT 2147483648" => true, "LIMIT 1 + 0" => true, "LIMIT '1'" => true,
     "LIMIT 1 OFFSET 0" => true}.each do |limit, expected|
      Rules.check(limit, expected, plain, "INSERT INTO t(a, v) SELECT a, #{long} FROM s #{limit}")
    end

    # sqlite3CodeSubselect: a subquery of one row tests `limit <> 0`, unless
    # the LIMIT is 0 or 1 already.
    {"(SELECT a FROM s LIMIT 0)", "(SELECT a FROM s LIMIT 1)", "a IN (SELECT a FROM s LIMIT 2)"}.each { |value| Rules.check_value(value, false) }
    {"(SELECT a FROM s LIMIT 2)", "(SELECT a FROM s LIMIT -1)", "EXISTS (SELECT a FROM s LIMIT 2)"}.each { |value| Rules.check_value(value, true) }
  end

  describe "a window function (windowAggStep, windowAggFinal, windowCheckValue)" do
    {"row_number() OVER ()", "sum(a) OVER ()", "ntile(2) OVER ()", "lag(a) OVER ()", "last_value(a) OVER ()", "nth_value(a, 1) OVER ()"}.each do |value|
      Rules.check_value(value, true)
    end

    # windowReturnOneRow reads first_value() from the frame's first entry.
    {"()" => false, "(ORDER BY a)" => false, "(ORDER BY a RANGE BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING)" => false,
     "(ORDER BY a ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)" => true, "(ORDER BY a ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)" => true,
     "(ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE NO OTHERS)" => true, "(PARTITION BY abs(a))" => true, "(ORDER BY abs(a))" => true}.each do |window, expected|
      Rules.check_value("first_value(a) OVER #{window}", expected)
    end
    Rules.check_value("first_value(abs(a)) OVER ()", true)

    # windowInitAccum leaves min() and max() to the ordered entries when the
    # frame starts at the current row.
    {"()" => true, "(ORDER BY a)" => true, "(ORDER BY a ROWS CURRENT ROW)" => false, "(ORDER BY a GROUPS CURRENT ROW)" => false,
     "(ORDER BY a RANGE BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING)" => false, "(ORDER BY a ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)" => true,
     "(ORDER BY a ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING EXCLUDE TIES)" => true}.each do |window, expected|
      {"min", "max"}.each { |function| Rules.check_value("#{function}(a) OVER #{window}", expected) }
    end
    Rules.check_value("count(a) OVER (ORDER BY a ROWS CURRENT ROW)", true)
    Rules.check_value("max(a) FILTER (WHERE a > 0) OVER (ORDER BY a ROWS CURRENT ROW)", false)
    Rules.check_value("max(a) FILTER (WHERE abs(a) > 0) OVER (ORDER BY a ROWS CURRENT ROW)", true)

    {"min(a) OVER w FROM s WINDOW w AS (ORDER BY a ROWS CURRENT ROW)" => false, "min(a) OVER w FROM s WINDOW w AS (ORDER BY a)" => true,
     "min(a) OVER (w ROWS CURRENT ROW) FROM s WINDOW w AS (ORDER BY a)" => false, "a FROM s WINDOW w AS (ORDER BY abs(a))" => false}.each do |query, expected|
      Rules.check("SELECT #{query}", expected, plain, "INSERT INTO t(v, a) SELECT #{long}, #{query}")
    end
  end

  # sqlite3Select drops the ORDER BY, and SRT_Exists stores no column.
  describe "an EXISTS, which asks for a row and not for its values" do
    {"a FROM s", "abs(a) FROM s", "a FROM s ORDER BY abs(a)", "DISTINCT abs(a) FROM s", "abs(a) FROM s LIMIT 1", "abs(1) FROM s GROUP BY a", "count(*) FROM s",
     "a FROM s GROUP BY a ORDER BY sum(a)", "(SELECT abs(1)) FROM s", "abs(first_value(a) OVER ()) FROM s", "a FROM s ORDER BY row_number() OVER ()"}.each do |query|
      Rules.check_value("EXISTS (SELECT #{query})", false)
    end
    {"a FROM s WHERE abs(a) > 0", "abs(a) FROM s LIMIT 2", "abs(a) FROM s LIMIT 1 OFFSET 0", "a FROM s GROUP BY abs(a)", "a FROM s GROUP BY a HAVING abs(a) > 0",
     "sum(a) FROM s", "abs(count(*)) FROM s", "row_number() OVER () FROM s", "first_value(abs(a)) OVER () FROM s"}.each do |query|
      Rules.check_value("EXISTS (SELECT #{query})", true)
    end
    # multiSelect: UNION ALL and UNION hand the wish down; the others, and
    # what stands left of them, need the values.
    {"UNION ALL" => false, "UNION" => false, "EXCEPT" => true, "INTERSECT" => true}.each do |operator, expected|
      Rules.check_value("EXISTS (SELECT abs(a) FROM s #{operator} SELECT a FROM s)", expected)
      Rules.check_value("EXISTS (SELECT a FROM s #{operator} SELECT abs(a) FROM s)", expected)
    end
    Rules.check_value("EXISTS (SELECT abs(a) FROM s UNION ALL SELECT a FROM s EXCEPT SELECT 1)", true)
    Rules.check_value("EXISTS (VALUES (abs(1)))", false)
    Rules.check_value("EXISTS (VALUES (abs(1)), (2))", true)
  end

  describe "the ORDER BY of other queries" do
    Rules.check_value("(SELECT a FROM s ORDER BY abs(a))", true)
    # The query around it sorts, so a subquery need not, unless it is an
    # aggregate or MATERIALIZED.
    Rules.check_value("(SELECT a FROM (SELECT a FROM s ORDER BY abs(a)) ORDER BY a)", false)
    Rules.check_value("(SELECT a FROM (SELECT a FROM s GROUP BY a ORDER BY abs(a)) ORDER BY a)", true)
    Rules.check_value("(WITH c AS (SELECT a FROM s ORDER BY abs(a)) SELECT a FROM c ORDER BY a)", false)
    Rules.check_value("(WITH c AS MATERIALIZED (SELECT a FROM s ORDER BY abs(a)) SELECT a FROM c ORDER BY a)", true)
    Rules.check_value("a IN (SELECT a FROM s ORDER BY abs(a))", true)
    # SRT_Discard: a trigger's SELECT returns its rows to nobody.
    {"a FROM s ORDER BY abs(a)" => false, "a FROM s ORDER BY abs(a) LIMIT 1" => false, "a FROM s ORDER BY row_number() OVER ()" => false,
     "abs(a) FROM s" => true, "a FROM s WHERE abs(a) > 0" => true}.each do |query, expected|
      Rules.check("a trigger runs SELECT #{query}", expected, plain + ["CREATE TRIGGER t_after AFTER INSERT ON t BEGIN SELECT #{query}; END"],
        "INSERT INTO t(a, v) VALUES (7, #{long})")
    end
  end

  # sqlite3ExprSimplifiedAndOr, and sqlite3PExprInOp for the empty list.
  describe "a condition the parser settles" do
    {"0 AND abs(a)", "abs(a) AND 0", "1 OR abs(a)", "FALSE AND abs(a)", "TRUE OR abs(a)", "(a AND 0) AND abs(a)", "2147483647 OR abs(a)", "abs(a) IN ()", "1 IN () AND abs(a)", "1 NOT IN () OR abs(a)"}.each do |value|
      Rules.check_value(value, false)
    end
    {"1 AND abs(a)", "0 OR abs(a)", "1 IN () OR abs(a)", "NULL AND abs(a)", "0.0 AND abs(a)", "2147483648 OR abs(a)", "(a AND 0) OR abs(a)", "abs(a) IN (1)", "CASE WHEN 0 THEN abs(a) END", "coalesce(1, abs(a))"}.each do |value|
      Rules.check_value(value, true)
    end
    # sqlite3WhereSplit takes the terms of a WHERE apart before that.
    {"WHERE 0 AND abs(a)" => true, "WHERE 1 OR abs(a)" => false, "WHERE NOT (0 AND abs(a))" => false}.each do |clause, expected|
      Rules.check(clause, expected, plain, "INSERT INTO t(a, v) SELECT a, #{long} FROM s UNION ALL SELECT a, 1 FROM s #{clause}")
    end
  end

  # disableUnusedSubqueryResultColumns and flattenSubquery.
  describe "a column of a view or subquery that nobody reads" do
    {"(SELECT a FROM w)" => false, "(SELECT f FROM w)" => true, "EXISTS (SELECT f FROM w)" => false, "EXISTS (SELECT 1 FROM w WHERE f)" => true,
     "(SELECT a FROM (SELECT a, abs(a) AS f FROM s LIMIT 9))" => false, "(SELECT a FROM (SELECT DISTINCT a, abs(a) AS f FROM s))" => true,
     "(WITH c AS (SELECT a, abs(a) AS f FROM s) SELECT a FROM c)" => false, "(WITH c AS (SELECT a, abs(a) AS f FROM s) SELECT f FROM c)" => true,
     "(WITH c AS MATERIALIZED (SELECT a, abs(a) AS f FROM s) SELECT a FROM c)" => true, "(WITH c AS (SELECT abs(a) FROM s) SELECT 1)" => false,
     "(SELECT a FROM g)" => false, "(SELECT f FROM g)" => true, "EXISTS (SELECT f FROM g)" => false, "(SELECT a FROM g WHERE f = 1)" => true}.each do |value, expected|
      Rules.check_view(value, expected)
    end
  end

  # countOfViewOptimization adds the counts of the arms.
  describe "count(*) of a view" do
    {"u" => false, "w" => false, "s" => false, "(w)" => false, "(SELECT * FROM w)" => false, "(SELECT * FROM u)" => false, "u_where" => true, "s WHERE 1" => true, "s, s" => true,
     "(SELECT a FROM s LIMIT 5)" => true, "(SELECT 1)" => true, "(SELECT DISTINCT a FROM s)" => true, "(SELECT a FROM s GROUP BY a)" => true, "(SELECT count(*) FROM s)" => true,
     "s LIMIT 1 OFFSET 0" => true, "s ORDER BY abs(1)" => false, "s ORDER BY count(*)" => false, "s ORDER BY sum(a)" => true,
     "(SELECT a FROM s ORDER BY a)" => true, "(SELECT a FROM s ORDER BY a) ORDER BY 1" => false, "u ORDER BY 1" => true,
     "(WITH c AS (SELECT a FROM s) SELECT a FROM c)" => false, "(SELECT a FROM s UNION ALL SELECT a FROM s)" => false, "(SELECT a FROM s UNION SELECT a FROM s)" => true,
     "u WHERE a > 0" => true}.each do |source, expected|
      Rules.check_view("(SELECT count(*) FROM #{source})", expected)
    end
    {"c AS (SELECT * FROM w)" => false, "c AS (SELECT * FROM u)" => false, "c AS MATERIALIZED (SELECT * FROM s)" => true,
     "c AS (SELECT a FROM s UNION ALL SELECT a FROM s)" => true}.each do |common_table, expected|
      Rules.check_view("(WITH #{common_table} SELECT count(*) FROM c)", expected)
    end
  end

  # xferOptimization copies the records, and computes and checks nothing.
  describe "INSERT ... SELECT * from a table of the same shape" do
    # The copy computes no long value, but needs a second page.
    row = "INSERT INTO n VALUES #{(1..5).map { |id| "(#{id}, 7, '#{"x" * 1200}')" }.join(", ")}"
    shape = "(id INTEGER PRIMARY KEY, a NOT NULL, v CHECK (abs(length(v)) > 0))"
    tables = ["CREATE TABLE n #{shape}", "CREATE TABLE x #{shape}", row]
    Rules.check("the copy, OR ROLLBACK", false, tables, "INSERT OR ROLLBACK INTO x SELECT * FROM n")
    Rules.check("a rowid that is taken aborts it", true, tables, "INSERT INTO x SELECT * FROM n")
    Rules.check("with a WHERE it is no copy", true, tables, "INSERT OR ROLLBACK INTO x SELECT * FROM n WHERE id > 0")
  end

  describe "the rowid an INSERT gives (OP_MustBeInt in sqlite3Insert)" do
    after = plain + ["CREATE TRIGGER t_after AFTER INSERT ON t BEGIN SELECT 1; END"]
    before = plain + ["CREATE TRIGGER t_before BEFORE INSERT ON t BEGIN SELECT 1; END"]
    Rules.check("a NULL", false, after, "INSERT OR IGNORE INTO t VALUES (NULL, 7, #{long})")
    Rules.check("a number", true, after, "INSERT OR IGNORE INTO t VALUES (7, 7, #{long})")
    Rules.check("a NULL that a query gives", true, plain, "INSERT OR IGNORE INTO t SELECT NULL, 7, #{long}")
    Rules.check("a NULL that a BEFORE trigger reads first", true, before, "INSERT OR IGNORE INTO t VALUES (NULL, 7, #{long})")
    Rules.check("none, with a BEFORE trigger", false, before, "INSERT OR IGNORE INTO t(a, v) VALUES (7, #{long})")
  end

  describe "a VIRTUAL column of a STRICT table (sqlite3ExprCodeGeneratedColumn)" do
    generated = ->(storage : String, options : String) { "CREATE TABLE g (id INTEGER PRIMARY KEY, a ANY, w ANY AS (a) #{storage})#{options}" }
    index = "CREATE INDEX g_w ON g(w)"
    delete = "DELETE FROM g WHERE id > 1 AND #{long} = 'y'"
    Rules.check("a DELETE computes it for its index", true, [generated.call("VIRTUAL", " STRICT"), index], delete)
    Rules.check("it has no index", false, [generated.call("VIRTUAL", " STRICT")], delete)
    Rules.check("the column is STORED", false, [generated.call("STORED", " STRICT"), index], delete)
    Rules.check("the table is not STRICT", false, [generated.call("VIRTUAL", ""), index], delete)
  end

  describe "NOT NULL and CHECK (sqlite3GenerateConstraintChecks)" do
    {"a NOT NULL", "a CHECK (a > 0)"}.each do |column|
      {"" => true, " OR ABORT" => true, " OR REPLACE" => true, " OR IGNORE" => false, " OR FAIL" => false, " OR ROLLBACK" => false}.each do |policy, expected|
        Rules.check("INSERT#{policy} where the column is #{column}", expected, ["CREATE TABLE n (id INTEGER PRIMARY KEY, #{column}, v)"],
          "INSERT#{policy} INTO n(a, v) SELECT 7, #{long}")
      end
    end
  end

  # regTrigCnt: b is checked again with ABORT when some key of the table is
  # ON CONFLICT REPLACE and its delete fires a trigger, although this UPDATE
  # leaves that key alone.
  describe "the recheck of the unique keys (sqlite3GenerateConstraintChecks)" do
    table = "CREATE TABLE k (id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, b UNIQUE ON CONFLICT IGNORE, v)"
    rows = ["INSERT INTO k(a, b) VALUES (1, 10), (2, 20)", "CREATE TRIGGER k_after AFTER DELETE ON k BEGIN SELECT 1; END"]
    {"ON" => true, "OFF" => false}.each do |setting, expected|
      Rules.check("a DELETE trigger exists and recursive_triggers is #{setting}", expected, ["PRAGMA recursive_triggers = #{setting}", table] + rows,
        "UPDATE k SET b = b + 1, v = #{long}")
    end
  end

  describe "an upsert of a WITHOUT ROWID row (sqlite3UpsertDoUpdate)" do
    keyed = ["CREATE TABLE w (id INTEGER PRIMARY KEY, k UNIQUE, v) WITHOUT ROWID", "CREATE TRIGGER w_after AFTER INSERT ON w BEGIN SELECT 1; END"]
    insert = "INSERT OR IGNORE INTO w VALUES (7, 7, #{long}) ON CONFLICT(%s) DO UPDATE SET v = 1"
    Rules.check("the row is found by its PRIMARY KEY", false, keyed, insert % "id")
    Rules.check("the row is found by another key", true, keyed, insert % "k")
  end

  describe "a trigger that fires itself (getRowTrigger)" do
    trigger = "CREATE TRIGGER t_after AFTER INSERT ON t WHEN new.a > 100 BEGIN INSERT INTO %s(a) VALUES (1); END"
    Rules.check("it writes its own table", true, plain + [trigger % "t"], "INSERT INTO t(a, v) VALUES (7, #{long})")
    Rules.check("it writes another table", false, plain + [trigger % "s"], "INSERT INTO t(a, v) VALUES (7, #{long})")
  end

  # lookupName: a query inside the step finds the trigger's row before the
  # table around the query, for the columns that the row has.
  describe "a trigger step that writes a table called old or new" do
    {"old", "new"}.each do |name|
      tables = ["CREATE TABLE r (a, b)", "INSERT INTO r VALUES (1, 2), (2, 3)", "CREATE TABLE #{name} (c, a AS (abs(c)), f AS (abs(c)))", "CREATE VIEW w AS SELECT a FROM r"]
      step = ->(column : String) { "BEGIN DELETE FROM #{name} WHERE EXISTS (SELECT 1 WHERE #{name}.#{column} = 77); END" }
      {"a" => false, "f" => true}.each do |column, expected|
        Rules.check("an UPDATE of a table with the column a reads #{name}.#{column}", expected,
          tables + ["CREATE TRIGGER r_after AFTER UPDATE ON r #{step.call(column)}"], "UPDATE r SET b = #{long}")
        Rules.check("an UPDATE of a view with the column a reads #{name}.#{column}", expected,
          tables + ["CREATE TRIGGER w_instead INSTEAD OF UPDATE ON w #{step.call(column)}"], "UPDATE w SET a = #{long}")
      end
      Rules.check("an INSERT reads #{name}.a, and has no row OLD", name == "old",
        tables + ["CREATE TRIGGER r_after AFTER INSERT ON r #{step.call("a")}"], "INSERT INTO r VALUES (1, 1), (2, #{long})")
      Rules.check("a DELETE reads #{name}.a, and has no row NEW", name == "new",
        tables + ["CREATE TRIGGER r_after AFTER DELETE ON r #{step.call("a")}"], "DELETE FROM r WHERE b <> #{long}")
    end
  end

  describe "RAISE (sqlite3ExprCodeTarget)" do
    {"RAISE(ABORT, 'no')" => true, "RAISE(FAIL, 'no')" => false, "RAISE(ROLLBACK, 'no')" => false, "RAISE(IGNORE)" => false}.each do |raise_call, expected|
      Rules.check(raise_call, expected, plain + ["CREATE TRIGGER t_after AFTER INSERT ON t WHEN new.a > 100 BEGIN SELECT #{raise_call}; END"],
        "INSERT INTO t(a, v) VALUES (7, #{long})")
    end
  end
end

describe "Whether a write of a view may fail, next to C SQLite 3.55.0" do
  tables = Rules::PLAIN + ["CREATE VIEW seen AS SELECT a FROM s",
                           "CREATE TRIGGER seen_update INSTEAD OF UPDATE ON seen BEGIN SELECT 1; END",
                           "CREATE TRIGGER seen_delete INSTEAD OF DELETE ON seen BEGIN SELECT 1; END"]
  {"UPDATE seen SET a = #{Rules::LONG} FROM (SELECT abs(1) AS x)" => false, "UPDATE seen SET a = #{Rules::LONG} FROM (SELECT abs(1) AS x) WHERE x > 0" => true,
   "UPDATE seen SET a = #{Rules::LONG} FROM (SELECT DISTINCT abs(1) AS x)" => true, "UPDATE seen SET a = #{Rules::LONG} WHERE seen.a > 0" => false,
   "UPDATE seen SET a = #{Rules::LONG} WHERE abs(seen.a) > 0" => true,
   "DELETE FROM seen WHERE a <> #{Rules::LONG}" => false, "DELETE FROM seen WHERE a <> #{Rules::LONG} AND abs(a)" => true}.each do |statement, expected|
    Rules.check(statement.gsub(Rules::LONG, "a long value"), expected, tables, statement)
  end
end

describe "Whether a statement writes more than one thing, next to C SQLite 3.55.0" do
  # An index is visited newest first, so the one created before the UNIQUE
  # index is computed after its REPLACE (sqlite3GenerateConstraintChecks).
  describe "an index computed after a REPLACE" do
    unique = "CREATE UNIQUE INDEX r_a ON r(a)"
    {"CREATE INDEX r_b ON r(abs(b))" => true, "CREATE INDEX r_b ON r(b) WHERE abs(b) > 0" => true, "CREATE INDEX r_b ON r(b)" => false}.each do |index, expected|
      table = "CREATE TABLE r (id INTEGER PRIMARY KEY, a, b, v)"
      insert = "INSERT OR REPLACE INTO r(a, b, v) VALUES (7, 7, #{Rules::LONG})"
      Rules.check("#{index}, then the UNIQUE index", expected, [table, index, unique], insert)
      Rules.check("the UNIQUE index, then #{index}", false, [table, unique, index], insert)
    end
  end

  # WHERE_ONEROW: a key set equal to a value that no row of the table decides.
  # abs() lets every statement here fail.
  describe "a WHERE that names one row beside a constant (exprAnalyze)" do
    {"id = 1 OR 0" => false, "false OR id = 1" => false, "(id = 1 AND 0) OR id = 2" => false, "a IN () OR id = 1" => false, "id = 1 AND 1" => false,
     "id = 1 OR 1" => true, "id = 1 OR NULL" => true, "id = 1 OR 0.0" => true}.each do |where, expected|
      Rules.check("WHERE #{where}", expected, Rules::PLAIN + ["INSERT INTO t VALUES (1, 7, 7), (2, 8, 8)"], "UPDATE t SET a = abs(a), v = #{Rules::LONG} WHERE #{where}")
    end
  end

  describe "a WHERE that names one row by a subquery" do
    tables = Rules::PLAIN + ["INSERT INTO t VALUES (1, 1, 1)", "CREATE VIEW one AS SELECT 1 AS n"]
    {"1" => false, "(SELECT max(n) FROM one)" => false, "(SELECT n FROM (SELECT 1 AS n))" => false, "(WITH c(n) AS (SELECT 1) SELECT n FROM c)" => false,
     "(SELECT count(*) OVER () FROM one)" => false, "EXISTS (SELECT 1 FROM one ORDER BY n)" => false, "(WITH c(n) AS (SELECT t.a) SELECT 1)" => false,
     # These read a, of the row the WHERE looks for.
     "(SELECT a FROM one)" => true, "(SELECT n FROM (SELECT t.a AS n))" => true, "(WITH c(n) AS (SELECT t.a) SELECT n FROM c)" => true,
     "(SELECT count(*) OVER (ORDER BY t.a) FROM one)" => true, "EXISTS (SELECT 1 FROM one ORDER BY t.a)" => true, "(SELECT 1 WHERE 1 OR t.a)" => true}.each do |value, expected|
      Rules.check("WHERE id = #{value}", expected, tables, "UPDATE t SET a = abs(a), v = #{Rules::LONG} WHERE id = #{value}")
    end
  end
end

describe "Boolean names from a query source" do
  {"CREATE VIEW w(\"false\") AS SELECT a FROM s", "WITH w(\"false\") AS (SELECT a FROM s)"}.each do |definition|
    view = definition.starts_with?("CREATE")
    setup = view ? Rules::PLAIN + [definition] : Rules::PLAIN
    insert = "#{view ? "" : definition} INSERT INTO t(a, v) SELECT"
    # Grant resolves the source column before folding. In this AND the
    # reference ends the transaction. Its OR keeps the journal too.
    Rules.check("false from #{definition} can reach abs", true, setup,
      "#{insert} false AND abs(false), #{Rules::LONG} FROM w", reference: false)
    Rules.check("false from #{definition} beside OR", true, setup,
      "#{insert} false OR abs(false), #{Rules::LONG} FROM w")
  end
end

private class CountingJournal < JournalFlags::Query::JournalCoding
  getter visits = 0_u32

  # Reads an ordinal through the planner without allocating its columns.
  def ordinal(value : String) : UInt32?
    query = JournalFlags::SQL::Parser.parse("SELECT 1 ORDER BY #{value}").as?(JournalFlags::SQL::SelectStatement) || raise "expected SELECT"
    result_place(query.order_by.first.expression, query.cores.first, by_name: true)
  end

  private def expression(value : JournalFlags::SQL::Expression) : Nil
    @visits += 1
    super
  end
end

describe "journal expression visits" do
  it "recognizes ordinals through the largest signed array size" do
    engine = JournalFlags::Engine.new(Rules::PLAIN)
    begin
      coding = CountingJournal.new(engine.session)
      coding.ordinal("0").should be_nil
      coding.ordinal("1").should eq(0_u32)
      coding.ordinal("2147483647").should eq(2147483646_u32)
      coding.ordinal("2147483648").should be_nil
      coding.ordinal("4294967296").should be_nil
      coding.ordinal("missing").should be_nil
    ensure
      engine.close
    end
  end

  it "visits each operand once through twenty nested simplifications" do
    engine = JournalFlags::Engine.new(Rules::PLAIN)
    begin
      value = "v"
      counts = (1_u8..20_u8).map do
        value = "((#{value} AND 1) + 0)"
        coding = CountingJournal.new(engine.session, lists_every_reason: true)
        engine.reasons("UPDATE t SET v = #{value}", coding)
        coding.visits
      end
      counts.should eq((1_u32..20_u32).map { |depth| 1_u32 + 4_u32 * depth })
      names = CountingJournal.new(engine.session, lists_every_reason: true)
      engine.reasons("UPDATE t SET v = 1 OR #{value}", names)
      names.visits.should eq(83_u32)
    ensure
      engine.close
    end
  end
end
