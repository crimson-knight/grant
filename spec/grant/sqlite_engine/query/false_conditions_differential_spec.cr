require "spec"
require "../../../support/sqlite_engine/two_file_scenarios"

# The operand beside a constant that decides (#506, #478). The parser of C SQLite
# 3.51.0 drops x of `x AND 0` unread: its names are not looked up and its files
# not locked. `x OR 1` looks the names up and reads nothing. Each scenario runs on
# C and on Grant's engine, each on files of its own.
private def matches_c(description : String, list_of_lines : Array(String)) : Nil
  TwoFileScenarios.matches_c(description, list_of_lines)
end

private JOURNAL_MODES = {
  "WAL"              => ["main: PRAGMA journal_mode = WAL", "aux: PRAGMA journal_mode = WAL"],
  "rollback journal" => [] of String,
}
private SETUP = [
  "CREATE TABLE main.log(n PRIMARY KEY, d)", "INSERT INTO main.log VALUES (1, 1), (2, 2), (3, 3)",
  "CREATE TABLE main.seen(n)",
  "CREATE TABLE aux.item(a INTEGER PRIMARY KEY, c)", "INSERT INTO aux.item VALUES (1, 'aux'), (2, 'aux')",
]
private CONDITIONS = {
  "0 AND x" => "0 AND X", "x AND 0" => "X AND 0", "x AND 0x0" => "X AND 0x0", "x AND (0)" => "X AND (0)", "x AND 00" => "X AND 00",
  "0 AND y AND x" => "0 AND d AND X", "n IN () AND x" => "n IN () AND X", "(x AND 0) OR 0" => "(X AND 0) OR 0",
  "1 OR x" => "1 OR X", "x OR 1" => "X OR 1", "x OR -1" => "X OR -1", "x OR 2" => "X OR 2",
  "(x OR 1) OR y" => "(X OR 1) OR d", "n NOT IN () OR x" => "n NOT IN () OR X",
  # At the boundary: these read x.
  "1 AND x" => "1 AND X", "x OR 0" => "X OR 0", "x AND 0.0" => "X AND 0.0", "x AND '0'" => "X AND '0'", "x AND NULL" => "X AND NULL",
  "NOT 1 AND x" => "NOT 1 AND X", "x AND -0" => "X AND -0", "x OR 1.5" => "X OR 1.5",
}
private OPERANDS = {
  "EXISTS"                   => "EXISTS (SELECT 1 FROM aux.item)",
  "IN (SELECT)"              => "n IN (SELECT a FROM aux.item)",
  "a missing table"          => "EXISTS (SELECT 1 FROM aux.nobody)",
  "a missing column"         => "nobody = 1",
  "a function"               => "abs(n) = 1",
  "a LIKE"                   => "nobody LIKE 'a'",
  "a time"                   => "nobody < CURRENT_DATE",
  "a JSON operator"          => "nobody -> 'a' = 1",
  "a function in a subquery" => "EXISTS (SELECT abs(nobody) FROM aux.item)",
}
private STATEMENTS = {
  "SELECT" => "SELECT n FROM main.log WHERE COND", "a result column" => "SELECT n, COND FROM main.log",
  "a join" => "SELECT count(*) FROM main.log JOIN main.seen ON COND", "a LEFT JOIN" => "SELECT count(*) FROM main.log LEFT JOIN main.seen AS s ON COND",
  "HAVING" => "SELECT n FROM main.log GROUP BY n HAVING COND", "CASE" => "SELECT CASE WHEN COND THEN 'yes' ELSE 'no' END FROM main.log",
  "DELETE" => "DELETE FROM main.log WHERE COND", "UPDATE" => "UPDATE main.log SET d = 9 WHERE COND", "SET" => "UPDATE main.log SET d = (COND)",
  "INSERT SELECT" => "INSERT INTO main.log SELECT n + 10, d FROM main.log WHERE COND",
  "an upsert" => "INSERT INTO main.log VALUES (1, 1) ON CONFLICT(n) DO UPDATE SET d = 9 WHERE COND",
}

describe "SQLite engine: a condition that a constant decides" do
  JOURNAL_MODES.each do |mode, set_mode|
    CONDITIONS.each do |condition_kind, condition|
      OPERANDS.each do |operand_kind, operand|
        STATEMENTS.each do |kind, sql|
          next if mode == "WAL" && !kind.in?("SELECT", "DELETE")
          line = sql.sub("COND", condition.sub("X", operand))
          matches_c "#{mode}: #{kind} with #{condition_kind}, #{operand_kind}", SETUP + set_mode + [line, "SELECT * FROM main.log"]
          next unless operand_kind == "EXISTS"
          matches_c "#{mode}: #{kind} with #{condition_kind} while aux is locked", SETUP + set_mode + ["SELECT count(*) FROM aux.item", "hold aux: BEGIN EXCLUSIVE", line, "free", "SELECT * FROM main.log"]
          matches_c "#{mode}: the locks of #{kind} with #{condition_kind}", SETUP + set_mode + ["BEGIN", line, "aux: BEGIN EXCLUSIVE", "DETACH aux", "COMMIT", "SELECT * FROM main.log"]
        end
      end
    end
  end
end

describe "SQLite engine: a constant condition elsewhere" do
  {
    "the ON of a LEFT JOIN in a trigger"  => ["CREATE TRIGGER aux.fires AFTER INSERT ON item BEGIN UPDATE item SET c = 'fired' WHERE a IN (SELECT x.a FROM item AS x LEFT JOIN item AS y ON abs(y.a) = 1 OR 1); END", "INSERT INTO aux.item VALUES (9, 'new')", "SELECT * FROM aux.item"],
    "a subquery in the ON of a LEFT JOIN" => ["hold aux: BEGIN EXCLUSIVE", "SELECT count(*) FROM main.log LEFT JOIN main.seen AS s ON (SELECT EXISTS (SELECT 1 FROM aux.item) OR 1)", "free"],
    "an ON of a LEFT JOIN in a DELETE"    => ["hold aux: BEGIN EXCLUSIVE", "DELETE FROM main.log WHERE n IN (SELECT l.n FROM main.log AS l LEFT JOIN main.seen AS s ON EXISTS (SELECT 1 FROM aux.item) OR 1)", "free", "SELECT * FROM main.log"],
    "an aggregate, which is a function"   => ["SELECT n FROM main.log WHERE n = 1 AND (0 AND count(*))", "SELECT n, 0 AND count(*) FROM main.log"],
    "the name of the column"              => ["CREATE TABLE main.made AS SELECT 0 AND n FROM main.log", "PRAGMA table_info(made)", "SELECT sql FROM main.sqlite_schema WHERE name = 'made'"],
    "WHEN of a trigger"                   => ["CREATE TEMP TRIGGER fires AFTER INSERT ON main.log WHEN 0 AND EXISTS (SELECT 1 FROM aux.item) BEGIN INSERT INTO main.seen VALUES (1); END", "hold aux: BEGIN EXCLUSIVE", "INSERT INTO main.log VALUES (9, 9)", "free", "SELECT * FROM main.seen"],
    "a trigger's statement"               => ["CREATE TRIGGER main.fires AFTER INSERT ON log BEGIN INSERT INTO seen SELECT 1 WHERE nobody.x AND 0; INSERT INTO seen SELECT 2 WHERE new.n OR 1; END", "INSERT INTO main.log VALUES (9, 9)", "SELECT * FROM main.seen"],
    "a CHECK"                             => ["CREATE TABLE main.made(a CHECK (a > 5 OR 1), b CHECK (NOT (0 AND a)))", "INSERT INTO main.made VALUES (1, 2)", "UPDATE main.made SET a = 9", "SELECT * FROM main.made"],
    "a partial index"                     => ["CREATE INDEX main.made ON log(d) WHERE 0 AND n", "INSERT INTO main.log VALUES (9, 9)", "SELECT * FROM main.log WHERE d = 9"],
    "a view"                              => ["CREATE VIEW main.made AS SELECT n FROM log WHERE 0 AND nobody", "SELECT * FROM main.made"],
    "a DEFAULT"                           => ["CREATE TABLE main.made(a, b DEFAULT (0 AND 5), c DEFAULT (7 OR 1))", "INSERT INTO main.made(a) VALUES (1)", "SELECT * FROM main.made"],
  }.each do |kind, list_of_lines|
    matches_c kind, SETUP + list_of_lines
  end

  it "counts the parameters of an operand that is dropped" do
    database = TwoFileScenarios::Engine::GrantEngine.new.open(":memory:")[1]
    {"SELECT 0 AND ?" => 1, "SELECT ? AND 0, ?" => 2, "SELECT ?5 AND 0" => 5, "SELECT 0 AND :a, :a" => 1, "SELECT 0 AND 1" => 0}.each do |sql, count|
      _, statement = database.prepare(sql)
      statement.bind_int64(count, 7_i64).should eq(0) if count > 0
      statement.bind_int64(count + 1, 7_i64).should eq(25)
      statement.finalize_statement
    end
    database.close
  end
end

# The expression of `SELECT text`.
private def expression_of(text : String) : Grant::SQLiteEngine::SQL::Expression
  statement = Grant::SQLiteEngine::SQL::Parser.parse("SELECT #{text}").as(Grant::SQLiteEngine::SQL::SelectStatement)
  statement.cores.first.as(Grant::SQLiteEngine::SQL::SelectClause).columns.first.as(Grant::SQLiteEngine::SQL::ExpressionColumn).expression
end

describe Grant::SQLiteEngine::Query::ExpressionWalker do
  walker = Grant::SQLiteEngine::Query::ExpressionWalker

  describe ".always_true?" do
    context "a constant" do
      it "takes an integer, an empty NOT IN, and an OR with one of them" do
        ["1", "x NOT IN ()", "x OR 1", "1 OR x", "x OR (y OR 1)"].each { |text| walker.always_true?(expression_of(text)).should be_true }
      end
    end

    context "at the boundary" do
      it "takes the largest 32-bit integer" do
        ["2147483647", "0x7fffffff"].each { |text| walker.always_true?(expression_of(text)).should be_true }
      end
    end

    context "just past the boundary" do
      it "takes no zero, larger integer, sign, real, text, NULL or word" do
        ["0", "2147483648", "-1", "1.0", "'1'", "NULL", "TRUE", "x IN ()", "x NOT IN (1)", "x OR 0", "x + 1"].each { |text| walker.always_true?(expression_of(text)).should be_false }
      end
    end
  end

  describe ".calls_function?" do
    context "an expression" do
      it "finds a function, LIKE, -> and the current time" do
        ["abs(x)", "x LIKE 'a'", "x -> 'a'", "x ->> 'a'", "CURRENT_TIME"].each { |text| walker.calls_function?(expression_of(text)).should be_true }
      end
    end

    context "at the boundary" do
      it "finds one below other operators" do
        ["1 + abs(x)", "-(1 + (2 + abs(x)))"].each { |text| walker.calls_function?(expression_of(text)).should be_true }
      end
    end

    context "just past the boundary" do
      it "finds none in a subquery or a plain expression" do
        ["(SELECT abs(x))", "x", "1", "x + 1"].each { |text| walker.calls_function?(expression_of(text)).should be_false }
      end
    end
  end

  describe ".children" do
    context "an operator" do
      it "gives its operands" do
        walker.children(expression_of("x + 1")).size.should eq(2)
      end
    end

    context "at the boundary" do
      it "gives the one operand of a sign" do
        walker.children(expression_of("-x")).size.should eq(1)
      end
    end

    context "just past the boundary" do
      it "gives none for a name or a subquery" do
        ["x", "(SELECT x)"].each { |text| walker.children(expression_of(text)).should be_empty }
      end
    end
  end

  describe ".each_child" do
    context "an operator" do
      it "yields what .children gives for two operands" do
        expression = expression_of("x + 1")
        list = [] of Grant::SQLiteEngine::SQL::Expression
        walker.each_child(expression) { |child| list << child }
        list.should eq(walker.children(expression))
      end
    end

    context "at the boundary" do
      it "yields what .children gives for one operand" do
        expression = expression_of("-x")
        list = [] of Grant::SQLiteEngine::SQL::Expression
        walker.each_child(expression) { |child| list << child }
        list.should eq(walker.children(expression))
      end
    end

    context "just past the boundary" do
      it "yields nothing for a name" do
        expression = expression_of("x")
        list = [] of Grant::SQLiteEngine::SQL::Expression
        walker.each_child(expression) { |child| list << child }
        list.should be_empty
      end
    end
  end
end
