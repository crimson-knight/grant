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

  # Registers one example: whether *statement* has a statement journal in
  # Grant, and in C (*in_c*).
  def self.check(description : String, expected : Bool, list_of_statements : Array(String), statement : String, in_c : Bool = expected) : Nil
    it "#{expected ? "a journal" : "no journal"}: #{description}" do
      answer(JournalFlags::Engine, list_of_statements, statement).should eq(expected)
      answer(JournalFlags::Reference, list_of_statements, statement).should eq(in_c) if SQLiteEngineReferenceLibrary.linked?
    end
  end

  # The same for a statement that selects *value* for each row of s.
  def self.check_value(value : String, expected : Bool, in_c : Bool = expected) : Nil
    check("SELECT #{value}", expected, PLAIN, "INSERT INTO t(a, v) SELECT #{value}, #{LONG} FROM s", in_c)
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
    {"row_number() OVER ()", "sum(a) OVER ()", "ntile(2) OVER ()", "lag(a) OVER ()"}.each { |value| Rules.check_value(value, true) }
    # C leaves these out; a journal too many loses no row.
    Rules.check_value("first_value(a) OVER ()", true, in_c: false)
    Rules.check_value("min(a) OVER (ORDER BY a ROWS CURRENT ROW)", true, in_c: false)
  end

  describe "an EXISTS, whose result columns and ORDER BY C drops" do
    Rules.check_value("EXISTS (SELECT a FROM s)", false)
    Rules.check_value("EXISTS (SELECT abs(a) FROM s)", true, in_c: false)
    Rules.check_value("EXISTS (SELECT a FROM s ORDER BY abs(a))", true, in_c: false)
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

  describe "RAISE (sqlite3ExprCodeTarget)" do
    {"RAISE(ABORT, 'no')" => true, "RAISE(FAIL, 'no')" => false, "RAISE(ROLLBACK, 'no')" => false, "RAISE(IGNORE)" => false}.each do |raise_call, expected|
      Rules.check(raise_call, expected, plain + ["CREATE TRIGGER t_after AFTER INSERT ON t WHEN new.a > 100 BEGIN SELECT #{raise_call}; END"],
        "INSERT INTO t(a, v) VALUES (7, #{long})")
    end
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
end
