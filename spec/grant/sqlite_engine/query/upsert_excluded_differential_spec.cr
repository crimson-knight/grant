require "spec"
require "../../../support/sqlite_engine/upsert_workload"

# `excluded` in DO UPDATE holds the row the upsert refused. Each example
# compares every stored row with C SQLite 3.55.0 after every statement.

private ROWID_TABLE = ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO t VALUES (3, 0, 1)"]
private TYPED_TABLE = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT COLLATE NOCASE, r REAL, n INTEGER, c UNIQUE, o)",
  "INSERT INTO t VALUES (3, 'x', 1, 1, 1, 0)",
]

# Row (3, 0, 1), and '8' as a TEXT value and as a TEXT key.
private CONVERTING_TABLES = ROWID_TABLE + ["CREATE TABLE u(y TEXT)", "CREATE TABLE w(k TEXT PRIMARY KEY) WITHOUT ROWID",
                                           "INSERT INTO u VALUES ('8')", "INSERT INTO w VALUES ('8')"]

private def upsert(description : String, table : Array(String), *statements : String) : Nil
  ReplaceDifferential.check(description, table + statements.to_a)
end

# Compares only the error: the engine reports a wrong name in DO UPDATE at the
# first conflict and C at the prepare, so changes() differs after it.
private def refusal(description : String, table : Array(String), statement : String) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    expected, actual = ReplaceDifferential.last_errors(table + [statement])
    expected.should_not be_nil
    actual.should eq(expected)
  end
end

# What *query* returns on C and on the engine after *list_of_statements*.
private def both_values(list_of_statements : Array(String), query : String) : {ReplaceDifferential::Value, ReplaceDifferential::Value}
  ReplaceDifferential.with_pair do |pair|
    list_of_statements.each do |sql|
      ReplaceDifferential.c_step(pair, sql).first.outcome.error.should be_nil
      ReplaceDifferential.engine_step(pair, sql).first.outcome.error.should be_nil
    end
    {ReplaceDifferential.c_step(pair, query).first.outcome.list_of_rows[0][0], ReplaceDifferential.engine_step(pair, query).first.outcome.list_of_rows[0][0]}
  end
end

describe "SQLite engine: excluded in DO UPDATE" do
  describe "the refused row's rowid" do
    {"a", "rowid", "_rowid_", "oid", "ROWID"}.each do |name|
      upsert "is read as excluded.#{name} when the row gives it", ROWID_TABLE,
        "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.#{name}"
      upsert "is read as excluded.#{name} when it was assigned", ROWID_TABLE,
        "INSERT INTO t(c) VALUES (1) ON CONFLICT(c) DO UPDATE SET b = excluded.#{name}"
    end

    upsert "is assigned for a NULL key", ROWID_TABLE,
      "INSERT INTO t VALUES (NULL, 5, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a"
    upsert "is the next AUTOINCREMENT key", ["CREATE TABLE t(a INTEGER PRIMARY KEY AUTOINCREMENT, b, c UNIQUE)", "INSERT INTO t VALUES (30, 0, 1)", "DELETE FROM t", "INSERT INTO t VALUES (3, 0, 1)"],
      "INSERT INTO t(c) VALUES (1) ON CONFLICT(c) DO UPDATE SET b = excluded.a", "INSERT INTO t(c) VALUES (2)"
    upsert "is read in a table without an INTEGER PRIMARY KEY", ["CREATE TABLE t(b, c UNIQUE)", "INSERT INTO t(rowid, b, c) VALUES (3, 0, 1)"],
      "INSERT INTO t(rowid, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.rowid",
      "INSERT INTO t(c) VALUES (1) ON CONFLICT(c) DO UPDATE SET b = b || excluded.oid"
    upsert "gives way to a column named rowid", ["CREATE TABLE t(rowid TEXT, b, c UNIQUE)", "INSERT INTO t VALUES ('old', 0, 1)"],
      "INSERT INTO t VALUES ('new', 0, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.rowid || excluded.oid"
    upsert "becomes the existing row's key", ROWID_TABLE,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET a = excluded.a, b = t.a",
      "INSERT INTO t(a, c) VALUES (9, 1) ON CONFLICT(c) DO UPDATE SET rowid = excluded.rowid"
    upsert "is the largest and the smallest rowid", ROWID_TABLE,
      "INSERT INTO t(a, c) VALUES (9223372036854775807, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a",
      "INSERT INTO t(a, c) VALUES (-9223372036854775808, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a"
  end

  describe "where it is read" do
    upsert "in the DO UPDATE's WHERE", ROWID_TABLE,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = 'taken' WHERE excluded.a = 8",
      "INSERT INTO t(a, c) VALUES (9, 1) ON CONFLICT(c) DO UPDATE SET b = 'refused' WHERE excluded.a = t.a"
    upsert "in expressions and subqueries", ROWID_TABLE + ["CREATE TABLE u(x INTEGER PRIMARY KEY, y)", "INSERT INTO u VALUES (3, 'old'), (8, 'new')"],
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a * 10 + t.a",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT y FROM u WHERE x = excluded.a)",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT group_concat(v) FROM (SELECT excluded.a AS v UNION ALL SELECT a FROM t))",
      "INSERT INTO t(a, c) VALUES (8, 1), (3, 1) ON CONFLICT(c) DO UPDATE SET b = b || (SELECT (SELECT excluded.a)) WHERE EXISTS (SELECT 1 FROM u WHERE x = excluded.rowid)"
    upsert "from every row of VALUES and of a SELECT, with RETURNING", ROWID_TABLE + ["CREATE TABLE u(x)", "INSERT INTO u VALUES (11), (12), (NULL)"],
      "INSERT INTO t(a, c) VALUES (8, 1), (NULL, 2), (9, 1), (10, 2) ON CONFLICT(c) DO UPDATE SET b = b || ',' || excluded.a RETURNING *, rowid",
      "INSERT INTO t(a, c) SELECT x, 1 FROM u WHERE true ON CONFLICT(c) DO UPDATE SET b = b || ',' || excluded.a RETURNING a, b"
    upsert "in each of several clauses", ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE, d UNIQUE)", "INSERT INTO t VALUES (3, 0, 1, 1), (4, 0, 2, 2)"],
      "INSERT INTO t VALUES (8, 5, 1, 9), (9, 6, 7, 2), (4, 7, 8, 8) ON CONFLICT(c) DO UPDATE SET b = 'c' || excluded.a ON CONFLICT(d) DO UPDATE SET b = 'd' || excluded.a ON CONFLICT DO UPDATE SET b = 'a' || excluded.a || excluded.b"
    upsert "in a trigger's upsert", ROWID_TABLE + ["CREATE TABLE s(x)", "CREATE TRIGGER s_insert AFTER INSERT ON s BEGIN INSERT INTO t(a, c) VALUES (new.x, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a || new.x; END"],
      "INSERT INTO s VALUES (8), (9)"
  end

  # A register is no column of any query, so an aggregate over it belongs to
  # the subquery it is written in.
  describe "in an aggregate" do
    numbers = ROWID_TABLE + ["CREATE TABLE u(x INTEGER PRIMARY KEY)", "INSERT INTO u VALUES (3), (8), (9)"]
    upsert "sums and counts the subquery's rows", numbers,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(excluded.a) FROM u)",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT count(excluded.a) FROM u WHERE x < 9)",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT count(*) FILTER (WHERE excluded.a > x) FROM u)",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum((SELECT excluded.a + 1)) FROM u)",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT (SELECT sum(excluded.a) FROM u v) || sum(excluded.a) FROM u)"
    upsert "in the DO UPDATE's WHERE and in a HAVING", numbers,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = 'w' WHERE (SELECT sum(excluded.a) FROM u) = 24",
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT max(x) FROM u GROUP BY x > 3 HAVING sum(excluded.a) = 16)"
    upsert "of a subquery without a FROM", numbers,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(excluded.a))"
    {"sum(excluded.a)", "count(*)", "(SELECT sum(t.a) FROM u)", "(SELECT sum(excluded.a + t.a) FROM u)", "max(t.a)"}.each do |expression|
      refusal "is refused as the DO UPDATE's own: #{expression}", numbers,
        "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = #{expression}"
    end
  end

  describe "in a subquery's ORDER BY, GROUP BY or LIMIT" do
    {"ORDER BY excluded.a, x LIMIT 1", "GROUP BY excluded.a"}.each do |clause|
      upsert "is read in #{clause}", ROWID_TABLE + ["CREATE TABLE u(x)", "INSERT INTO u VALUES (5), (6)"],
        "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT x FROM u #{clause})"
    end
    {"LIMIT excluded.a", "LIMIT 1 OFFSET excluded.a - 7"}.each do |clause|
      refusal "is refused: #{clause}", ROWID_TABLE + ["CREATE TABLE u(x)", "INSERT INTO u VALUES (5), (6)"],
        "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT x FROM u #{clause})"
    end
  end

  describe "in an aggregate over a target that is itself named excluded" do
    refusal "is the target's column and refused", ROWID_TABLE + ["CREATE TABLE u(x)"],
      "INSERT INTO t AS excluded(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT sum(excluded.a) FROM u)"
  end

  describe "in a CTE" do
    upsert "computes a recursive CTE again in the DO UPDATE's WHERE", ROWID_TABLE + ["INSERT INTO t VALUES (4, 0, 2)"],
      "INSERT INTO t(a, c) VALUES (9, 2), (7, 1) ON CONFLICT(c) DO UPDATE SET b = 'w' WHERE (WITH RECURSIVE q(v) AS (SELECT excluded.a UNION ALL SELECT v + 1 FROM q WHERE v < 9) SELECT count(*) FROM q) = 3"
    upsert "computes a recursive CTE again for each refused row", ROWID_TABLE + ["INSERT INTO t VALUES (4, 0, 2)"],
      "INSERT INTO t(a, c) VALUES (9, 2), (NULL, 1) ON CONFLICT(c) DO UPDATE SET b = (WITH RECURSIVE q(v) AS (SELECT excluded.a UNION ALL SELECT v + 1 FROM q WHERE v < 12) SELECT group_concat(v) FROM q)",
      "INSERT INTO t(a, c) VALUES (9, 2), (7, 1) ON CONFLICT(c) DO UPDATE SET b = (WITH RECURSIVE q(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM q WHERE v < excluded.a) SELECT max(v) FROM q)"
    upsert "computes an ordinary CTE again for each refused row", ROWID_TABLE + ["INSERT INTO t VALUES (4, 0, 2)"],
      "INSERT INTO t(a, c) VALUES (9, 2), (7, 1) ON CONFLICT(c) DO UPDATE SET b = (WITH w(v) AS (SELECT excluded.a UNION SELECT 1) SELECT group_concat(v) FROM w)"
  end

  describe "WITHOUT ROWID" do
    upsert "reads a key of one column", ["CREATE TABLE t(a INTEGER PRIMARY KEY, b, c UNIQUE) WITHOUT ROWID", "INSERT INTO t VALUES (3, 0, 1)"],
      "INSERT INTO t VALUES (8, 0, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a"
    upsert "reads a key of two columns", ["CREATE TABLE t(a, k TEXT, b, c UNIQUE, PRIMARY KEY (k, a)) WITHOUT ROWID", "INSERT INTO t VALUES (3, 4, 0, 1)"],
      "INSERT INTO t VALUES (8, 9, 0, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a || typeof(excluded.k) || excluded.k",
      "INSERT INTO t VALUES (3, '4', 7, 2) ON CONFLICT(a, k) DO UPDATE SET b = excluded.b || typeof(excluded.k)"
    refusal "has no excluded.rowid", ["CREATE TABLE t(a INTEGER PRIMARY KEY, b) WITHOUT ROWID", "INSERT INTO t VALUES (3, 0)"],
      "INSERT INTO t VALUES (3, 1) ON CONFLICT(a) DO UPDATE SET b = excluded.rowid"
  end

  describe "the refused row's values" do
    upsert "have their column's affinity after an index conflict", TYPED_TABLE,
      "INSERT INTO t VALUES (8, 5, '7', '8', 1, 0) ON CONFLICT(c) DO UPDATE SET o = typeof(excluded.b) || typeof(excluded.r) || typeof(excluded.n)"
    upsert "have their column's affinity after a rowid conflict", TYPED_TABLE,
      "INSERT INTO t VALUES (3, 5, '7', '8', 2, 0) ON CONFLICT(a) DO UPDATE SET o = typeof(excluded.b) || typeof(excluded.r) || typeof(excluded.n)",
      "INSERT INTO t VALUES (3, 5, 7, '8', 2, 0) ON CONFLICT(a) DO UPDATE SET o = excluded.b, b = excluded.r WHERE typeof(excluded.r) = 'real'"
    upsert "have their column's affinity after a rowid conflict that waited for an index", TYPED_TABLE,
      "INSERT INTO t VALUES (3, 5, '7', '8', 2, 0) ON CONFLICT(c) DO UPDATE SET o = 'c' ON CONFLICT(a) DO UPDATE SET o = typeof(excluded.b) || typeof(excluded.r) || typeof(excluded.n)"
    upsert "have their column's affinity after a rowid conflict with a CHECK", ["CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, o, CHECK (a > 0))", "INSERT INTO t VALUES (3, 'x', 0)"],
      "INSERT INTO t VALUES (3, 5, 0) ON CONFLICT(a) DO UPDATE SET o = excluded.b"
    upsert "compare with their column's affinity and collation", TYPED_TABLE,
      "INSERT INTO t VALUES (8, 'ABC', 1, 1, 1, 0) ON CONFLICT(c) DO UPDATE SET o = (excluded.a = '8') || (excluded.n = '1') || (excluded.b = 'abc') || ('abc' = excluded.b)",
      "INSERT INTO t VALUES (8, 'X', 1, 1, 1, 0) ON CONFLICT(c) DO UPDATE SET o = (excluded.b = t.b) || (excluded.b COLLATE NOCASE = 'x') || (excluded.a IN ('8'))"
    upsert "hold DEFAULTs, NULLs and generated columns", ["CREATE TABLE t(a INTEGER PRIMARY KEY, b DEFAULT 'none', v AS (a + 100), s AS (b || a) STORED, c UNIQUE, d DEFAULT 4.0, o)", "INSERT INTO t(a, b, c) VALUES (3, 0, 1)"],
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET o = quote(excluded.b) || excluded.v || excluded.s || excluded.d || quote(excluded.o)",
      "INSERT INTO t(b, c) VALUES (NULL, 1) ON CONFLICT(c) DO UPDATE SET o = quote(excluded.b) || excluded.v || quote(excluded.s)"
    upsert "read a REAL column's storage register past a VIRTUAL column", ["CREATE TABLE t(a INTEGER PRIMARY KEY, v AS (1), r REAL, i, c UNIQUE, w AS (2) VIRTUAL, o)", "INSERT INTO t(a, r, i, c) VALUES (3, 1, 5, 1)"],
      "INSERT INTO t(a, r, i, c) VALUES (8, 7, 5, 1) ON CONFLICT(c) DO UPDATE SET o = quote(excluded.i) || quote(excluded.r) || quote(excluded.v) || quote(excluded.w) || quote(excluded.a)"
    upsert "are of a STRICT table's types", ["CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, r REAL, c ANY UNIQUE, o ANY) STRICT", "INSERT INTO t VALUES (3, 'x', 1, 1, 0)"],
      "INSERT INTO t VALUES (8, 5, 7, 1, 0) ON CONFLICT(c) DO UPDATE SET o = quote(excluded.b) || quote(excluded.r) || excluded.a",
      "INSERT INTO t VALUES (3, 5, 7, 2, 0) ON CONFLICT(a) DO UPDATE SET o = quote(excluded.b) || quote(excluded.r)",
      "INSERT INTO t VALUES (3, 'x', 'y', 2, 0) ON CONFLICT(a) DO UPDATE SET o = excluded.r"
  end

  describe "the name excluded" do
    upsert "leaves an unqualified rowid to the existing row", ROWID_TABLE,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = rowid || a || oid"
    upsert "still finds the refused row's rowid when the target has that name", ROWID_TABLE + ["CREATE TABLE h(k, o)", "CREATE UNIQUE INDEX h_k ON h(k)", "INSERT INTO h(rowid, k) VALUES (3, 1)"],
      "INSERT INTO t AS excluded(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.rowid || ':' || excluded.a",
      "INSERT INTO h AS excluded(rowid, k) VALUES (8, 1) ON CONFLICT(k) DO UPDATE SET o = excluded.oid || ':' || rowid"
    upsert "is the target's own when the target has that name", ROWID_TABLE + ["CREATE TABLE excluded(a INTEGER PRIMARY KEY, b, c UNIQUE)", "INSERT INTO excluded VALUES (5, 0, 1)"],
      "INSERT INTO t AS excluded(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a || a",
      "INSERT INTO excluded(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a || rowid"
    refusal "takes no schema", ROWID_TABLE,
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = main.excluded.a"
    upsert "gives way to a FROM entry inside a subquery", ROWID_TABLE + ["CREATE TABLE excluded(a, z)", "INSERT INTO excluded VALUES (50, 60)"],
      "INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = (SELECT excluded.a || z FROM excluded) || excluded.a"
  end

  # C 3.55.0 fixed the in-place OP_Affinity register conversion and the
  # VIRTUAL/REAL register offset; Grant and C now agree on all six.
  if SQLiteEngineReferenceLibrary.linked?
    describe "where Grant and C 3.55.0 agree" do
      {"after IN"                          => "excluded.a IN (SELECT y FROM u)",
       "after a lookup in a TEXT index"    => "(SELECT count(*) FROM w WHERE k = excluded.a) = 1",
       "after EXISTS on a TEXT index"      => "EXISTS (SELECT 1 FROM w WHERE k = excluded.a)",
       "after a join through a TEXT index" => "(SELECT count(*) FROM u JOIN w ON k = excluded.a) = 1",
      }.each do |description, condition|
        it "keeps the value's type #{description}" do
          both_values(CONVERTING_TABLES + ["INSERT INTO t(a, c) VALUES (8, 1) ON CONFLICT(c) DO UPDATE SET b = excluded.a WHERE #{condition}"],
            "SELECT typeof(b) FROM t WHERE c = 1").should eq({"integer", "integer"})
        end
      end

      it "refuses a second row with the value as a key after IN" do
        errors = ReplaceDifferential.last_errors(CONVERTING_TABLES + [
          "INSERT INTO t VALUES (8, 0, 9), (1, 0, 8)",
          "INSERT INTO t(a, c) VALUES (8, 50) ON CONFLICT(a) DO UPDATE SET c = excluded.a WHERE excluded.a IN (SELECT y FROM u)",
        ])
        errors.should eq({"UNIQUE constraint failed: t.c", "UNIQUE constraint failed: t.c"})
      end

      # C SQLite 3.51.0 rewrote `excluded.z` as the renamed table's own column,
      # so the upsert kept the old value.
      it "reads the refused row in a trigger after the upsert's table is renamed" do
        renamed = [
          "CREATE TABLE t(a INTEGER PRIMARY KEY, z)", "CREATE TABLE s(a, z)",
          "CREATE TRIGGER s_insert AFTER INSERT ON s BEGIN INSERT INTO t VALUES (new.a, new.z) ON CONFLICT(a) DO UPDATE SET z = excluded.z; END",
          "ALTER TABLE t RENAME TO t2", "INSERT INTO s VALUES (1, 'old')", "INSERT INTO s VALUES (1, 'new')",
        ]
        both_values(renamed, "SELECT z FROM t2").should eq({"new", "new"})
        both_values(renamed, "SELECT instr(sql, 'SET z = excluded.z') > 0 FROM sqlite_schema WHERE name = 's_insert'").should eq({1_i64, 1_i64})
      end

      it "stores a REAL column's real beside a VIRTUAL column" do
        both_values([
          "CREATE TABLE t(a INTEGER PRIMARY KEY, v AS (1), r REAL, c UNIQUE, o)", "INSERT INTO t(a, r, c) VALUES (3, 1, 1)",
          "INSERT INTO t(a, r, c) VALUES (8, 7, 1) ON CONFLICT(c) DO UPDATE SET o = excluded.r",
        ], "SELECT typeof(o) FROM t").should eq({"real", "real"})
      end

      it "applies column affinity to a DEFAULT before a rowid conflict DO UPDATE" do
        both_values([
          "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT DEFAULT 7, c UNIQUE, o)", "INSERT INTO t(a, c) VALUES (3, 1)",
          "INSERT INTO t(a, c) VALUES (8, 2), (3, 3) ON CONFLICT(a) DO UPDATE SET o = excluded.b",
        ], "SELECT typeof(o) FROM t WHERE a = 3").should eq({"text", "text"})
      end
    end

    it "matches C on 300 generated workloads" do
      300_u64.times do |number|
        statements = UpsertWorkload.statements(379_000_u64 + number)
        result = ReplaceDifferential.run(statements)
        result.difference.should be_nil
        result.list_of_named.should be_empty
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("matches C on 300 generated workloads")
  end
end
