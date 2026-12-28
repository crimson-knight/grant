require "spec"
require "../../../support/sqlite_engine/foreign_key_differential"
require "../../../support/sqlite_engine/prepared_statement_scenarios"

# `x IN (one constant)` is `x = +constant` in C SQLite 3.51.0 (parse.y), so
# the constant's COLLATE decides how the two compare, and `x IN (SELECT ...)`
# compares with the collation of the index C seeks for it (#423). Results,
# errors, change counts and stored rows are compared.

private ROWS  = "INSERT INTO t VALUES ('a', 1), ('A', 2), ('b ', 3)"
private INDEX = "CREATE INDEX i ON t(k)"
private SET   = "k IN (SELECT 'a' COLLATE NOCASE)"

# The statements that read, change and delete the rows of t *where* keeps.
private def rows_through(where : String) : Array(String)
  ["SELECT k, n FROM t WHERE #{where}", "SELECT count(*) FROM t WHERE #{where}", "UPDATE t SET n = n + 10 WHERE #{where}",
   "SELECT * FROM t", "DELETE FROM t WHERE #{where}", "SELECT * FROM t"]
end

# One example: each condition of *list_of_conditions* on a table of its own
# for each schema of *list_of_schemas*.
private def conditions_match_c(description : String, list_of_schemas : Array(Array(String)), list_of_conditions : Array(String)) : Nil
  scripts = list_of_schemas.flat_map do |schema|
    list_of_conditions.map { |where| schema + rows_through(where) }
  end
  ForeignKeyDifferential.check_each(description, scripts)
end

# t with *key* as its first column: without an index, with one on it, and
# with a UNIQUE one.
private def with_and_without_an_index(key : String) : Array(Array(String))
  table = "CREATE TABLE t(#{key}, n)"
  [[table, ROWS], [table, INDEX, ROWS], [table, "CREATE UNIQUE INDEX i ON t(k)", ROWS]]
end

private TABLE   = ["CREATE TABLE t(k TEXT, n)", ROWS]
private INDEXED = ["CREATE TABLE t(k TEXT, n)", INDEX, ROWS]
private OTHER   = ["CREATE TABLE u(c TEXT, m)", "INSERT INTO u VALUES ('A', 2), ('a', 1), ('b', 7)"]

# t and u with an index on t(k), and after each of *list_of_additions*.
private def indexed(list_of_additions : Array(String)) : Array(Array(String))
  list_of_additions.map { |addition| INDEXED + OTHER + addition.split(';').map(&.strip).reject(&.empty?) }
end

describe "SQLite engine: IN with one value" do
  {"k TEXT" => "k TEXT", "k without a type" => "k"}.each do |name, key|
    describe "one constant, #{name}" do
      conditions_match_c "IN compares with the constant's NOCASE, #{name}", with_and_without_an_index(key),
        ["k IN ('a' COLLATE NOCASE)", "k IN (('a' COLLATE NOCASE))", "(k IN (('a') COLLATE NOCASE))"]
      conditions_match_c "NOT IN compares with the constant's NOCASE, #{name}", with_and_without_an_index(key),
        ["k NOT IN ('a' COLLATE NOCASE)", "NOT k IN ('a' COLLATE NOCASE)", "NOT (k NOT IN ('a' COLLATE NOCASE))"]
      conditions_match_c "IN compares with the constant's RTRIM, #{name}", with_and_without_an_index(key), ["k IN ('b' COLLATE RTRIM)"]
      conditions_match_c "IN compares with the constant's BINARY where k is NOCASE, #{name}",
        [["CREATE TABLE t(#{key} COLLATE NOCASE, n)", ROWS], ["CREATE TABLE t(#{key} COLLATE NOCASE, n)", INDEX, ROWS],
         ["CREATE TABLE t(#{key} COLLATE NOCASE, n)", "CREATE UNIQUE INDEX i ON t(k COLLATE BINARY)", ROWS]],
        ["k IN ('a' COLLATE BINARY)", "k NOT IN ('a' COLLATE BINARY)", "k IN ('a')"]
      conditions_match_c "the forms that agreed before still do, #{name}", with_and_without_an_index(key),
        ["k IN ('a', 'zz' COLLATE NOCASE)", "k NOT IN ('a' COLLATE NOCASE, 'zz')", "k COLLATE NOCASE IN ('a')", "k = 'a' COLLATE NOCASE",
         "k COLLATE BINARY IN ('a' COLLATE NOCASE)", "k IN ('a')", "k IN ()", "k NOT IN ()"]
    end

    describe "one subquery, #{name}" do
      conditions_match_c "an index on k looks the subquery's value up, #{name}",
        [["CREATE TABLE t(#{key} UNIQUE, n)", ROWS], ["CREATE TABLE t(#{key} PRIMARY KEY, n) WITHOUT ROWID", ROWS],
         ["CREATE TABLE t(#{key} PRIMARY KEY, n)", ROWS], ["CREATE TABLE t(#{key}, n)", INDEX, ROWS]],
        [SET, "k IN ((SELECT 'a' COLLATE NOCASE))", "k IN (SELECT 'B ' COLLATE NOCASE)"]
      conditions_match_c "without an index on k each row is tested, #{name}", [["CREATE TABLE t(#{key}, n)", ROWS]],
        [SET, "k NOT IN (SELECT 'a' COLLATE NOCASE)", "k IN (SELECT 'b' COLLATE RTRIM)"]
    end
  end

  describe "what counts as a constant" do
    {"IN", "NOT IN"}.each do |operator|
      list_of_values = [
        "(1, 2)", "+(1, 2)", "+(+(1, 2))", "((1, 2))", "CAST((1, 2) AS TEXT)",
        "lower((1, 2))", "CASE WHEN 1 THEN (1, 2) END", "(SELECT 1, 2)", "+(SELECT 1, 2)",
        "((1, 2) = (1, 2))", "(SELECT 'a')", "(SELECT missing)", "(SELECT 'a' COLLATE nosuch)",
        "'a' COLLATE nosuch", "+('a' COLLATE nosuch)", "+(+((+('a' COLLATE nosuch))))",
        "CAST(+('a' COLLATE nosuch) AS TEXT)", "CASE WHEN 1 THEN +('a' COLLATE nosuch) END",
        "lower(+('A' COLLATE nosuch))", "CASE WHEN 1 THEN 'a' COLLATE nosuch WHEN 'z' COLLATE BINARY THEN 'z' END",
        "CASE WHEN 1 THEN 'a' COLLATE BINARY WHEN 'z' COLLATE nosuch THEN 'z' END",
        "CASE WHEN 0 THEN (1, 2) ELSE 1 END", "CAST((SELECT 1, 2) AS TEXT)", "lower((SELECT 1, 2))",
        "coalesce(NULL, +('a' COLLATE nosuch))", "likely(+('a' COLLATE nosuch))", "+(?1 COLLATE nosuch)", "+(?1 COLLATE NOCASE)",
        "nosuch('a')", "abs(1, 2)", "missing", "lower('A' COLLATE NOCASE)", "('a' COLLATE nosuch) COLLATE BINARY",
      ]
      list_of_lines = [TABLE.first]
      {"empty", "filled"}.each do |state|
        list_of_lines << ROWS if state == "filled"
        list_of_values.each_with_index do |value, index|
          sql = "SELECT k FROM t WHERE k #{operator} (#{value}) ORDER BY n"
          list_of_lines << "keep #{state}#{index}: #{sql}" << sql
        end
      end
      PreparedStatementScenarios.matches_c "#{operator} checks scalar values at prepare and on empty and filled tables", list_of_lines
      conditions_match_c "#{operator} refuses rows and unknown names before a write", [[TABLE.first], TABLE],
        ["(1, 2)", "+(1, 2)", "(SELECT 1, 2)", "+(+('a' COLLATE nosuch))", "CAST('a' COLLATE nosuch AS TEXT)", "nosuch('a')"].map { |value| "k #{operator} (#{value})" }
    end

    # The generated equality and unary plus both count toward SQLITE_LIMIT_EXPR_DEPTH.
    list_of_depths = [TABLE.first]
    {"IN", "NOT IN"}.each do |operator|
      {996_u16, 997_u16, 998_u16, 999_u16}.each do |depth|
        list_of_depths << "keep sum#{operator.delete(' ')}#{depth}: SELECT k FROM t WHERE k #{operator} (#{"1+" * depth}1)"
        list_of_depths << "keep #{operator.delete(' ')}#{depth}: SELECT k FROM t WHERE k #{operator} (#{"+" * depth}1)"
      end
    end
    list_of_depths << "SELECT +++1, ++(-1), 'A' IN (+++('a' COLLATE NOCASE))"
    PreparedStatementScenarios.matches_c "the parser counts the implicit plus at the depth limit", list_of_depths

    it "trim keeps its built-in meaning until the scenario opts in" do
      lines = ["SELECT trim(' a ') AS v", "keep unknown: SELECT same_text('a')", "register-text-functions", "SELECT trim(' a ') AS v"]
      answers = PreparedStatementScenarios.answers(PreparedStatementScenarios::Engine::GrantEngine.new, lines, "DELETE")
      answers.first(4).should eq([
        %(SELECT trim(' a ') AS v -> 101 [v] ["T:a"]),
        "keep unknown: SELECT same_text('a') -> 1/1 no such function: same_text",
        "register-text-functions -> registered",
        %(SELECT trim(' a ') AS v -> 101 [v] ["T: a "]),
      ])
    end

    PreparedStatementScenarios.matches_c "schema and LIKE changes together recompile the saved statement",
      TABLE + ["keep read: SELECT k FROM t WHERE k IN (char(97 + 0 * ('a' LIKE 'A')) COLLATE NOCASE) ORDER BY n",
               "run read", INDEX, "PRAGMA case_sensitive_like = OFF", "run read", "DROP INDEX i", "run read"]

    PreparedStatementScenarios.matches_c "repeated LIKE settings keep registration and respect the latest flag",
      TABLE + ["keep read: SELECT k, 'a' LIKE 'A' AS flag FROM t WHERE k IN (char(97 + 0 * ('a' LIKE 'A')) COLLATE NOCASE) ORDER BY n",
               "run read", "PRAGMA case_sensitive_like = OFF", "run read", "PRAGMA case_sensitive_like = ON", "run read", "PRAGMA case_sensitive_like = OFF", "run read"]

    {"untouched", "ON", "OFF"}.each do |setting|
      list_of_settings = setting == "untouched" ? [] of String : ["PRAGMA case_sensitive_like = #{setting}"]
      list_of_patterns = ["'a' LIKE 'A'", "'a' NOT LIKE 'A'", "'a' LIKE 'A' ESCAPE '!'", "'a' NOT LIKE 'A' ESCAPE '!'", "like('A', 'a')", "like('A', 'a', '!')", "'a' GLOB 'a'"]
      list_of_conditions = list_of_patterns.map { |pattern| "k IN (char(97 + 0 * (#{pattern})) COLLATE NOCASE)" }
      conditions_match_c "case_sensitive_like #{setting} before prepare", [TABLE + list_of_settings, INDEXED + list_of_settings], list_of_conditions
      list_of_lines = TABLE.dup
      list_of_patterns.each_with_index do |pattern, index|
        list_of_lines << "keep p#{index}: SELECT k, #{pattern} AS flag FROM t WHERE k IN (char(?1 + 0 * (#{pattern})) COLLATE NOCASE) ORDER BY n"
        list_of_lines << "bind p#{index}: 97" << "run p#{index}"
      end
      list_of_lines << "keep first: SELECT k FROM t WHERE #{list_of_conditions.first} ORDER BY n"
      list_of_lines << "keep change: UPDATE t SET n = n + 10 WHERE #{list_of_conditions.first}"
      list_of_lines << "keep remove: DELETE FROM t WHERE #{list_of_conditions.first}"
      list_of_lines.concat(list_of_settings) << "run first"
      list_of_patterns.each_with_index { |_, index| list_of_lines << "run p#{index}" }
      list_of_lines.concat(["run change", "SELECT * FROM t", "run remove", "SELECT * FROM t"])
      PreparedStatementScenarios.matches_c "case_sensitive_like #{setting} after prepare preserves bindings", list_of_lines
    end

    arguments = "NULL, " * 999 + "'a'"
    ForeignKeyDifferential.check "zero, maximum and excessive function arities",
      TABLE + ["SELECT k FROM t WHERE k IN (char() COLLATE NOCASE)", "SELECT k FROM t WHERE k IN (coalesce(#{arguments}) COLLATE NOCASE)",
               "SELECT k FROM t WHERE k IN (coalesce(NULL, #{arguments}) COLLATE NOCASE)"]
    columns = (1..1999).map { |number| "c#{number}" }.join(",")
    PreparedStatementScenarios.matches_c "the last column can be sought and the next is refused",
      ["CREATE TABLE t(#{columns}, k TEXT)", INDEX, "INSERT INTO t(k) VALUES ('a'), ('A')", "SELECT k FROM t WHERE #{SET}",
       "CREATE TABLE excess(#{columns}, k TEXT, n)", "SELECT k FROM t WHERE rowid IN (SELECT 1)"]

    conditions_match_c "functions, casts and operators over constants do", [TABLE, INDEXED],
      ["k IN (lower('A') COLLATE NOCASE)", "k IN (coalesce(NULL, 'a') COLLATE NOCASE)", "k IN (ifnull(NULL, 'a') COLLATE NOCASE)", "k IN (iif(1, 'a', 'b') COLLATE NOCASE)",
       "k IN (likely('a') COLLATE NOCASE)", "k IN (CAST('a' AS TEXT) COLLATE NOCASE)", "k IN ('' || 'a' COLLATE NOCASE)", "k IN (CASE WHEN 1 THEN 'a' END COLLATE NOCASE)",
       "k IN (('a' COLLATE NOCASE) COLLATE BINARY)", "k IN (nullif('a', 'b') COLLATE NOCASE)", "k IN (+('a' COLLATE NOCASE))", "k IN (date('now') COLLATE NOCASE)",
       "k IN (char(97 + ('a' LIKE 'b')) COLLATE NOCASE)", "k IN (char(97 + (1 IN ())) COLLATE NOCASE)", "k IN (char(97 + (n IN ())) COLLATE NOCASE)", "k IN (char(96 + (1 IN (1, 2))) COLLATE NOCASE)"]
    conditions_match_c "columns, subqueries and functions whose value changes do not", [TABLE, INDEXED],
      ["k IN (k COLLATE NOCASE)", "k IN (lower(k) COLLATE NOCASE)", "k IN (upper(k) COLLATE NOCASE)", "k IN (coalesce(NULL, lower(k)) COLLATE NOCASE)",
       "k IN (substr('a', 1, 1 + abs(random() % 5)) COLLATE NOCASE)", "k IN (char(97 + 0 * changes()) COLLATE NOCASE)", "k IN (char(97 + 0 * last_insert_rowid()) COLLATE NOCASE)",
       "k IN ((SELECT 'a') COLLATE NOCASE)", "k IN (char(96 + EXISTS (SELECT 1)) COLLATE NOCASE)", "k IN (char(96 + (1 IN (SELECT 1))) COLLATE NOCASE)"]
    ForeignKeyDifferential.check "TRUE and FALSE are numbers beside columns of those names",
      ["CREATE TABLE t(k, true, false)", "INSERT INTO t VALUES (1, 5, 0), (5, 5, 1), (0, 1, 1)", "SELECT k FROM t WHERE k IN (true)", "SELECT k FROM t WHERE k IN (FALSE)",
       "SELECT k FROM t WHERE k NOT IN (true)", "SELECT k FROM t WHERE k IN (\"true\")", "SELECT k FROM t WHERE k IN (t.true)", "SELECT k FROM t WHERE k IN (true, 9)",
       "SELECT k FROM t WHERE k = true"]
    ForeignKeyDifferential.check "a wrong constant is refused",
      TABLE + ["SELECT k FROM t WHERE k IN ('a' COLLATE nosuch)", "SELECT k FROM t WHERE k IN (nosuch('a') COLLATE NOCASE)", "SELECT k FROM t WHERE k IN (abs(1, 2) COLLATE NOCASE)",
               "SELECT k FROM t WHERE k IN ((1, 2))", "SELECT k FROM t WHERE (SELECT k, n) IN ((1, 2))", "SELECT k FROM t WHERE k IN (count(1) COLLATE NOCASE)", "SELECT k FROM t WHERE k IN (nosuch COLLATE NOCASE)",
               "SELECT k FROM t WHERE nosuch IN ('a' COLLATE NOCASE)", "DELETE FROM t WHERE k IN ('a' COLLATE nosuch)", "SELECT * FROM t"]
    PreparedStatementScenarios.matches_c "a function the application adds does not",
      TABLE + ["register-text-functions", "SELECT trim(' a ')", "SELECT k FROM t WHERE k IN (same_text('a') COLLATE NOCASE)", "SELECT k FROM t WHERE k = same_text('a') COLLATE NOCASE ORDER BY n", "SELECT k FROM t WHERE k IN (trim('a') COLLATE NOCASE)", "DELETE FROM t WHERE k NOT IN (same_text('a') COLLATE NOCASE)", "SELECT * FROM t"]
    PreparedStatementScenarios.matches_c "a bound parameter does",
      TABLE + ["keep read: SELECT k, n FROM t WHERE k IN (?1 COLLATE NOCASE) ORDER BY n", "text read: a", "run read", "text read: B ", "run read", "bind read: 1", "run read",
               "keep other: SELECT k, n FROM t WHERE k NOT IN (?1 COLLATE NOCASE) ORDER BY n", "text other: a", "run other",
               "keep change: UPDATE t SET n = n + 10 WHERE k IN (?1 COLLATE NOCASE)", "text change: a", "run change", "SELECT * FROM t",
               "keep remove: DELETE FROM t WHERE k IN (:key COLLATE NOCASE)", "text remove: a", "run remove", "SELECT * FROM t"]
  end

  describe "affinity" do
    conditions_match_c "a number and a text compare as the column's type says",
      [["CREATE TABLE t(k TEXT, n)", "INSERT INTO t VALUES ('1', 1), (1, 2), ('1.0', 3), (x'31', 4)"], ["CREATE TABLE t(k INTEGER, n)", "INSERT INTO t VALUES ('1', 1), (2, 2), ('x', 3)"],
       ["CREATE TABLE t(k, n)", "INSERT INTO t VALUES ('1', 1), (1, 2), (1.0, 3), (x'31', 4)"], ["CREATE TABLE t(k TEXT UNIQUE, n)", "INSERT INTO t VALUES ('1', 1), ('1.0', 3)"]],
      ["k IN (1)", "k IN ('1')", "k IN (1.0)", "k NOT IN (1)", "k IN (CAST(1 AS TEXT))", "k IN (CAST('1' AS INTEGER))", "k IN ('1' COLLATE NOCASE)", "k IN (x'31')", "k IN (-(-1))"]
    ForeignKeyDifferential.check "the constant's own type never converts the left side",
      ["SELECT '1' IN (CAST(1 AS INTEGER)), '1' = CAST(1 AS INTEGER), 1 IN (CAST('1' AS TEXT)), 1 = CAST('1' AS TEXT), '1' IN (1), CAST('1' AS TEXT) IN (1)",
       "SELECT 'A' IN ('a' COLLATE NOCASE), 'A' NOT IN ('a' COLLATE NOCASE), lower('A') IN ('A' COLLATE NOCASE), 'A' COLLATE BINARY IN ('a' COLLATE NOCASE)"]
    conditions_match_c "NULL is never in, nor not in, a list of one", [TABLE + ["INSERT INTO t VALUES (NULL, 4)"], INDEXED + ["INSERT INTO t VALUES (NULL, 4)"]],
      ["k IN (NULL)", "k NOT IN (NULL)", "(k IN (NULL)) IS NULL", "k IN (NULL COLLATE NOCASE)", "(k IN ('a' COLLATE NOCASE)) IS NULL", "(k NOT IN ('a' COLLATE NOCASE)) IS NULL"]
  end

  describe "row values" do
    conditions_match_c "keep the list's rule", [TABLE, INDEXED],
      ["(k, n) IN (('a' COLLATE NOCASE, 1))", "(k, n) IN (VALUES ('a' COLLATE NOCASE, 1))", "(k, n) IN (SELECT 'A' COLLATE NOCASE, 1)", "(k, n) NOT IN (('a' COLLATE NOCASE, 1))",
       "(k, n) IN ('a' COLLATE NOCASE)", "(k) IN ('a' COLLATE NOCASE)", "(SELECT k, n) IN ('a' COLLATE NOCASE)"]
  end

  describe "where else a list of one stands" do
    ForeignKeyDifferential.check_each "a CHECK", [
      ["CREATE TABLE t(k TEXT CHECK (k IN ('a' COLLATE NOCASE)), n)", "INSERT INTO t VALUES ('A', 1)", "INSERT INTO t VALUES ('b', 2)", "UPDATE t SET k = 'a'", "UPDATE t SET k = 'c'", "SELECT * FROM t"],
      ["CREATE TABLE t(k TEXT, n, CHECK (k NOT IN ('a' COLLATE NOCASE)))", "INSERT INTO t VALUES ('A', 1)", "INSERT INTO t VALUES ('b', 2)", "UPDATE t SET k = 'A'", "SELECT * FROM t"],
    ]
    ForeignKeyDifferential.check_each "a partial index", [
      ["CREATE TABLE t(k TEXT, n)", "CREATE UNIQUE INDEX i ON t(n) WHERE k IN ('a' COLLATE NOCASE)", "INSERT INTO t VALUES ('a', 1)", "INSERT INTO t VALUES ('A', 1)", "INSERT INTO t VALUES ('A', 2)",
       "INSERT INTO t VALUES ('b', 1)", "SELECT * FROM t WHERE k IN ('a' COLLATE NOCASE)", "SELECT n FROM t WHERE k IN ('a' COLLATE NOCASE) AND n = 2", "SELECT n FROM t WHERE k = 'a' COLLATE NOCASE AND n > 0",
       "DELETE FROM t WHERE k IN ('a' COLLATE NOCASE) AND n = 2", "PRAGMA integrity_check", "SELECT * FROM t"],
      ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(n) WHERE k = 'a'", ROWS, "SELECT * FROM t WHERE k IN ('a')", "SELECT * FROM t WHERE k IN ('a') AND n = 1", "SELECT * FROM t WHERE k IN ('a' COLLATE NOCASE)"],
    ]
    ForeignKeyDifferential.check_each "a generated column and an index on an expression", [
      ["CREATE TABLE t(k TEXT, n, s AS (k IN ('a' COLLATE NOCASE)) STORED, v AS (k NOT IN ('a' COLLATE NOCASE)))", "INSERT INTO t(k, n) VALUES ('a', 1), ('A', 2), ('b ', 3)", "SELECT * FROM t",
       "UPDATE t SET k = 'A' WHERE n = 3", "SELECT * FROM t", "DELETE FROM t WHERE s", "SELECT * FROM t"],
      ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(k IN ('a' COLLATE NOCASE))", ROWS, "SELECT * FROM t WHERE k IN ('a' COLLATE NOCASE)", "UPDATE t SET k = 'A'", "PRAGMA integrity_check"],
    ]
    ForeignKeyDifferential.check "a trigger's WHEN and body",
      TABLE + ["CREATE TABLE log(k, n)", "CREATE TRIGGER r AFTER UPDATE ON t WHEN old.k IN ('a' COLLATE NOCASE) BEGIN INSERT INTO log SELECT k, n FROM t WHERE k IN ('b' COLLATE RTRIM); DELETE FROM t WHERE k IN ('B ' COLLATE NOCASE); END",
               "UPDATE t SET n = 5 WHERE k = 'A'", "SELECT * FROM log", "SELECT * FROM t"]
    ForeignKeyDifferential.check_each "ON, HAVING, ORDER BY, RETURNING and an upsert", [
      TABLE + OTHER + ["SELECT k, c FROM t JOIN u ON k IN ('a' COLLATE NOCASE) AND m = n", "SELECT k, c FROM t LEFT JOIN u ON c IN ('a' COLLATE NOCASE)", "SELECT k, count(*) FROM t GROUP BY k HAVING k IN ('a' COLLATE NOCASE)",
                       "SELECT k FROM t ORDER BY k IN ('a' COLLATE NOCASE), n", "SELECT k, CASE WHEN k IN ('a' COLLATE NOCASE) THEN 1 ELSE 2 END FROM t", "SELECT sum(n) FILTER (WHERE k IN ('a' COLLATE NOCASE)) FROM t",
                       "UPDATE t SET n = k IN ('a' COLLATE NOCASE) RETURNING k, n, k NOT IN ('a' COLLATE NOCASE)", "SELECT * FROM t"],
      ["CREATE TABLE t(k TEXT PRIMARY KEY, n)", ROWS, "INSERT INTO t VALUES ('A', 9), ('b ', 9) ON CONFLICT(k) DO UPDATE SET n = excluded.n WHERE excluded.k IN ('a' COLLATE NOCASE)", "SELECT * FROM t"],
    ]
    ForeignKeyDifferential.check_each "a one-value list beside an index of either collation", [
      ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(k)", "CREATE INDEX j ON t(k COLLATE NOCASE)", ROWS] + rows_through("k IN ('a' COLLATE NOCASE)"),
      ["CREATE TABLE t(k TEXT COLLATE NOCASE, n)", "CREATE INDEX i ON t(k)", "CREATE INDEX j ON t(k COLLATE BINARY)", ROWS] + rows_through("k IN ('a' COLLATE BINARY)"),
      ["CREATE TABLE t(k TEXT COLLATE NOCASE PRIMARY KEY, n) WITHOUT ROWID", "INSERT INTO t VALUES ('a', 1), ('b', 3)"] + rows_through("k IN ('A' COLLATE BINARY)"),
      ["CREATE TABLE t(k INTEGER PRIMARY KEY, n)", "INSERT INTO t VALUES (1, 1), (2, 2)"] + rows_through("k IN ('1' COLLATE NOCASE)"),
    ]
  end

  describe "the values an index looks up" do
    conditions_match_c "keep the last of those the subquery's collation calls equal", indexed([""]),
      ["k IN (SELECT c COLLATE NOCASE FROM u)", "k IN (SELECT c COLLATE NOCASE FROM u ORDER BY m)", "k IN (SELECT c COLLATE NOCASE FROM u ORDER BY m DESC)", "k IN (SELECT DISTINCT c COLLATE NOCASE FROM u)",
       "k IN (SELECT c COLLATE NOCASE FROM u LIMIT 1)", "k IN (SELECT max(c) COLLATE NOCASE FROM u)", "k IN (SELECT c COLLATE NOCASE FROM u WHERE m < 3)", "k IN (SELECT NULL COLLATE NOCASE)",
       "k IN (SELECT 'a' COLLATE NOCASE WHERE 0)", "k IN (VALUES ('a' COLLATE NOCASE))",
       "k IN (VALUES ('a' COLLATE NOCASE), ('A'))", "k IN (SELECT 'a' COLLATE NOCASE UNION ALL SELECT 'A')"]
    conditions_match_c "come from every kind of index C can use",
      [["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(k DESC)", ROWS], ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(k, n)", ROWS], ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(n, k)", ROWS],
       ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(k COLLATE NOCASE)", ROWS], ["CREATE TABLE t(k TEXT, n)", "CREATE INDEX i ON t(k) WHERE n < 9", ROWS],
       ["CREATE TABLE t(k TEXT, n, PRIMARY KEY (n, k)) WITHOUT ROWID", ROWS], ["CREATE TABLE t(k TEXT, n PRIMARY KEY) WITHOUT ROWID", INDEX, ROWS],
       ["CREATE TABLE t(k TEXT COLLATE NOCASE, n)", INDEX, ROWS]],
      [SET, "#{SET} AND n < 9", "#{SET} AND n = 2", "k IN (SELECT 'a' COLLATE BINARY)"]
    conditions_match_c "are looked up only by a term an index can serve", indexed(["CREATE TABLE w(m INTEGER); INSERT INTO w VALUES ('a')"]),
      ["k IN (SELECT m COLLATE NOCASE FROM w)", "k NOT IN (SELECT 'a' COLLATE NOCASE)", "+#{SET}", "(#{SET}) = 1", "(#{SET}) IS TRUE", "NOT NOT #{SET}", "k COLLATE BINARY IN (SELECT 'a' COLLATE NOCASE)",
       "k IN (SELECT 'a' COLLATE NOCASE WHERE t.n < 9)", "lower(k) IN (SELECT 'A' COLLATE NOCASE)"]
  end

  describe "the set from a compound SELECT or several VALUES rows" do
    list_of_tables = with_and_without_an_index("k TEXT") + [
      ["CREATE TABLE t(k TEXT PRIMARY KEY, n) WITHOUT ROWID", ROWS],
      ["CREATE TABLE t(k TEXT COLLATE NOCASE, n)", ROWS],
      ["CREATE TABLE t(k TEXT COLLATE NOCASE, n)", INDEX, ROWS],
    ]
    {"UNION", "UNION ALL", "INTERSECT", "EXCEPT"}.each do |operator|
      list_of_sources = [
        "SELECT 'a' COLLATE NOCASE #{operator} SELECT 'b'",
        "SELECT 'a' COLLATE NOCASE #{operator} SELECT 'A'",
        "SELECT 'a' #{operator} SELECT 'A' COLLATE NOCASE",
        "SELECT 'a' #{operator} SELECT 'a' COLLATE NOCASE",
        "SELECT 'zz' #{operator} SELECT 'a' COLLATE NOCASE",
        "SELECT 'a' COLLATE NOCASE #{operator} SELECT 'a' COLLATE BINARY",
        "SELECT 'b' #{operator} SELECT 'b ' COLLATE RTRIM",
        "SELECT 'a' COLLATE NOCASE #{operator} SELECT NULL",
      ]
      conditions_match_c "#{operator} compares the surviving keys on scans and seeks", list_of_tables,
        list_of_sources.flat_map { |source| ["k IN (#{source})", "k NOT IN (#{source})"] }
    end

    conditions_match_c "several constant VALUES rows compare as coroutine columns", list_of_tables,
      ["k IN (VALUES ('a' COLLATE NOCASE), ('b'))", "k IN (VALUES ('a' COLLATE NOCASE), ('A'))",
       "k IN (VALUES ('b'), ('a' COLLATE NOCASE))", "k NOT IN (VALUES ('a' COLLATE NOCASE), (NULL))",
       "k IN (VALUES ('a' COLLATE BINARY), ('b'), ('z' COLLATE NOCASE))",
       "k IN (VALUES ('a' COLLATE NOCASE), ('b' COLLATE NOCASE))", "k IN (VALUES ('b'), ('z' COLLATE RTRIM))"]

    conditions_match_c "VALUES with affinity or a reference can retain the final explicit collation", [TABLE, INDEXED],
      ["k IN (VALUES (CAST('z' AS TEXT)), ('a' COLLATE NOCASE))",
       "k IN (VALUES (CAST('a' AS TEXT) COLLATE NOCASE), ('z'))",
       "k IN (VALUES ('zz'), (lower(t.k) COLLATE NOCASE))",
       "k IN (VALUES (t.n), ('a' COLLATE NOCASE))",
       "k IN (WITH w AS (SELECT 1) VALUES ('zz'), ('a' COLLATE NOCASE))"]

    conditions_match_c "VALUES leaves and reenters the coroutine at a nonconstant row", [TABLE, INDEXED],
      ["k IN (VALUES ('z'), ('b'), (lower(t.k) COLLATE NOCASE))",
       "k IN (VALUES ('z'), ('b'), (t.n), ('a' COLLATE NOCASE))",
       "k IN (VALUES ('z'), ('b'), (t.n), ('z'), ('a' COLLATE NOCASE))",
       "k IN (VALUES ('z'), (CAST('b' AS TEXT)), ('a' COLLATE NOCASE))",
       "k IN (VALUES ('z'), ('b'), ('a' COLLATE NOCASE))"]

    conditions_match_c "a recursive CTE keeps the anchor name in a membership query", [TABLE, INDEXED],
      ["k IN (WITH RECURSIVE w(v) AS (SELECT 'a' UNION ALL SELECT 'b' FROM w WHERE v = 'a') SELECT v COLLATE NOCASE FROM w)"]

    conditions_match_c "the last result governs membership after a third core", [TABLE, INDEXED],
      ["k IN (SELECT 'a' COLLATE NOCASE UNION SELECT 'A' UNION ALL SELECT 'z')",
       "k IN (SELECT 'z' UNION ALL SELECT 'b' UNION ALL SELECT 'a' COLLATE NOCASE)",
       "k IN (SELECT 'a' COLLATE NOCASE UNION ALL SELECT 'A' COLLATE NOCASE ORDER BY 1)",
       "k IN (SELECT 'a' COLLATE NOCASE EXCEPT SELECT 'b' LIMIT 1)",
       "k IN (SELECT 'a' UNION ALL SELECT 'A' COLLATE NOCASE LIMIT 1)",
       "k IN (SELECT 'a' UNION ALL SELECT 'z' COLLATE nosuch)",
       "k IN (SELECT 'a' COLLATE nosuch UNION ALL SELECT 'z')",
       "k IN (SELECT 'a' UNION ALL SELECT 'z', 1)", "k IN (VALUES ('a'), ('z', 1))"]
  end

  describe "a cheaper path beside the subquery" do
    conditions_match_c "the rowid", indexed([""]), ["#{SET} AND rowid = 2", "#{SET} AND rowid IN (1, 2)", "#{SET} AND rowid < 3", "#{SET} AND rowid IN (SELECT m FROM u)"]
    conditions_match_c "another index", indexed(["CREATE INDEX j ON t(n)", "CREATE UNIQUE INDEX j ON t(n)", "DROP INDEX i; CREATE INDEX j ON t(n); CREATE INDEX i ON t(k)"]),
      ["#{SET} AND n = 2", "#{SET} AND n IS NULL", "#{SET} AND n IN (1, 2)", "#{SET} AND n > 0", "#{SET} AND n BETWEEN 1 AND 2", "#{SET} AND k = 'A'", "#{SET} AND k > 'A'", "#{SET} AND k LIKE 'a%'"]
    conditions_match_c "an OR and a row value", indexed(["CREATE INDEX j ON t(n)"]),
      ["#{SET} AND (n = 1 OR n = 2)", "#{SET} AND (n = 2 OR rowid = 3)", "#{SET} AND (n = 2 OR n > 0)", "#{SET} AND (n = 1 AND n < 9 OR n = 2)", "#{SET} AND (n, k) IN (SELECT 2, 'A')", "#{SET} AND (n + 0, n) IN (SELECT 2, 2)", "#{SET} AND (n, k) = (2, 'A')"]
    conditions_match_c "a term no index can serve",
      indexed(["CREATE INDEX j ON t(n)", "CREATE INDEX j ON t(n COLLATE NOCASE)", "CREATE INDEX j ON t(n) WHERE n > 5"]),
      ["#{SET} AND n COLLATE NOCASE IN (1, 2)", "#{SET} AND n IN (n, 7)", "#{SET} AND n NOT IN (7, 8)", "#{SET} AND n + 0 = 2", "#{SET} AND lower(k) = 'a'"]
    ForeignKeyDifferential.check_each "a term in likely()",
      [INDEXED + ["SELECT k, n FROM t WHERE likely(#{SET})"], INDEXED + ["CREATE UNIQUE INDEX j ON t(n)", "SELECT k, n FROM t WHERE #{SET} AND likely(n = 2)", "SELECT k, n FROM t WHERE #{SET} AND unlikely(n = 2)", "SELECT k, n FROM t WHERE #{SET} AND likely(rowid = 2)", "SELECT k, n FROM t WHERE #{SET} AND likely(k = 'A')"],
       ["CREATE TABLE t(k TEXT, n INTEGER PRIMARY KEY, m)", "CREATE INDEX i ON t(m, k)", "INSERT INTO t VALUES ('a', 1, 5), ('A', 2, 5), ('b', 3, 6)", "SELECT k, n FROM t WHERE #{SET} AND n > 1 AND likely(m = 5)"]]
    conditions_match_c "an index on an expression", indexed(["CREATE INDEX j ON t(lower(k))"]), [SET, "#{SET} AND lower(k) = 'a'"]
    list_of_hints = indexed(["CREATE INDEX j ON t(n)"]).flat_map do |schema|
      ["INDEXED BY i", "INDEXED BY j", "NOT INDEXED"].map do |hint|
        schema + ["SELECT k FROM t #{hint} WHERE #{SET} AND n > 0", "UPDATE t #{hint} SET n = n + 10 WHERE #{SET} AND n > 0", "SELECT * FROM t", "DELETE FROM t #{hint} WHERE #{SET} AND n > 0", "SELECT * FROM t"]
      end
    end
    ForeignKeyDifferential.check_each "an index the query names or leaves out", list_of_hints + [INDEXED + ["SELECT k FROM t INDEXED BY i WHERE #{SET} AND rowid = 2"], ["CREATE TABLE t(k TEXT PRIMARY KEY, n) WITHOUT ROWID", ROWS, "SELECT k FROM t NOT INDEXED WHERE #{SET}"], ["CREATE TABLE t(k TEXT, n PRIMARY KEY) WITHOUT ROWID", INDEX, ROWS, "SELECT k FROM t NOT INDEXED WHERE #{SET}"]]
    list_of_joins = indexed(["", "CREATE INDEX j ON t(n)"]).map do |schema|
      schema + ["SELECT k, m FROM t, u WHERE #{SET}", "SELECT k, m FROM t, u WHERE #{SET} AND t.n = u.m", "SELECT k, m FROM u JOIN t ON #{SET} AND t.n = u.m", "SELECT k, m FROM t, u WHERE #{SET} AND t.k = u.c",
                "SELECT k, c FROM u LEFT JOIN t ON #{SET}", "SELECT k, c FROM u LEFT JOIN t ON #{SET} AND t.n = u.m", "SELECT k, c FROM u LEFT JOIN t ON t.n = u.m WHERE #{SET}",
                "SELECT k, c FROM t LEFT JOIN u ON t.n = u.m WHERE #{SET}", "DELETE FROM u WHERE EXISTS (SELECT 1 FROM t WHERE #{SET} AND t.n = u.m)", "SELECT * FROM u",
                "UPDATE t SET n = n + 10 FROM u WHERE #{SET} AND u.m = 7", "SELECT * FROM t"]
    end
    ForeignKeyDifferential.check_each "a join", list_of_joins
    list_of_subqueries = indexed([""]).map do |schema|
      schema + ["SELECT c, (SELECT count(*) FROM t WHERE #{SET} AND t.n = u.m) FROM u", "SELECT k FROM t WHERE #{SET} GROUP BY k",
                "SELECT max(k), max(n) FROM t WHERE #{SET}", "SELECT k FROM t WHERE #{SET} ORDER BY k LIMIT 5", "SELECT k FROM t WHERE #{SET} UNION ALL SELECT k FROM t WHERE k IN (SELECT 'A' COLLATE NOCASE)",
                "CREATE TABLE log(k)", "INSERT INTO log SELECT k FROM t WHERE #{SET}", "SELECT * FROM log",
                "CREATE TRIGGER r AFTER DELETE ON u BEGIN DELETE FROM t WHERE k IN (SELECT old.c COLLATE NOCASE); END", "DELETE FROM u WHERE m = 1 RETURNING c", "SELECT * FROM t"]
    end
    ForeignKeyDifferential.check_each "subqueries, triggers and what follows the rows", list_of_subqueries
  end
end

# A scalar result, or the exact prepare error before the first step.
private def scalar_membership(value : String) : Int64
  pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
  database = Grant::SQLiteEngine::Database.new(pager)
  begin
    session = Grant::SQLiteEngine::Query::Session.new(database)
    query = session.prepare("SELECT 'A' IN (#{value})")
    query.step.should be_true
    result = query.row.first
    query.step.should be_false
    raise "expected integer membership" unless result.is_a?(Int64)
    result
  ensure
    database.close
  end
end

describe Grant::SQLiteEngine::Query::CaseExpr do
  describe "#collation_children" do
    it "compares with the first explicit collation in source order" do
      scalar_membership("CASE WHEN 1 THEN 'a' COLLATE NOCASE WHEN 'z' COLLATE BINARY THEN 'z' END").should eq(1_i64)
    end

    context "at the boundary of the selected collation" do
      it "leaves a later unknown name unused" do
        scalar_membership("CASE WHEN 1 THEN 'a' COLLATE BINARY WHEN 'z' COLLATE nosuch THEN 'z' END").should eq(0_i64)
      end
    end

    context "just past the boundary of a known collation" do
      it "refuses an unknown name on the first THEN" do
        error = expect_raises(Grant::SQLiteEngine::SQLError, "no such collation sequence: nosuch") do
          scalar_membership("CASE WHEN 1 THEN 'a' COLLATE nosuch WHEN 'z' COLLATE BINARY THEN 'z' END")
        end
        error.extended_result_code.should eq(257)
      end
    end
  end
end
