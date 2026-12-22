require "spec"
require "file_utils"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/query_oracle"

# An ORDER BY over a FROM that gives one row at most needs no sort
# (WHERE_ONEROW). Every query here runs in Grant's engine and in C SQLite
# 3.51.0, and the rows must come in the same order: a unique key that is
# taken for one row while it finds several would leave them unsorted.
module OneRowOrderFixture
  TABLES = [
    "CREATE TABLE u(id INTEGER PRIMARY KEY, a INT UNIQUE, b TEXT, c INT, d INT, e TEXT, n INT)",
    "CREATE UNIQUE INDEX u_cd ON u(c, d)",
    "CREATE UNIQUE INDEX u_b ON u(b COLLATE NOCASE)",
    "CREATE UNIQUE INDEX u_down ON u(d DESC, e DESC)",
    "CREATE UNIQUE INDEX u_part ON u(e) WHERE c = 1",
    "CREATE UNIQUE INDEX u_expression ON u(n + 100)",
    # NULL keys come several times, and n runs against the rowid.
    "INSERT INTO u VALUES (1, 10, 'x', 1, 1, 'p', 9), (2, NULL, NULL, 1, NULL, 'q', 8), (3, NULL, NULL, 1, NULL, 'r', 7), " \
    "(4, NULL, 'Y', NULL, 1, NULL, 6), (5, 50, 'z', NULL, 1, NULL, 5), (6, 60, NULL, 2, 1, 's', 4), (7, 70, 'w', 2, 2, 'p', 3), (8, NULL, 'v', NULL, NULL, NULL, 2)",
    "CREATE TABLE w(k TEXT PRIMARY KEY, v INT UNIQUE, n INT) WITHOUT ROWID",
    "INSERT INTO w VALUES ('a', 1, 9), ('b', NULL, 8), ('c', NULL, 7), ('d', 4, 6)",
    "CREATE TABLE pair(k TEXT, l TEXT, n INT, PRIMARY KEY (k, l)) WITHOUT ROWID",
    "INSERT INTO pair VALUES ('a', 'x', 3), ('a', 'y', 2), ('b', 'x', 1)",
    "CREATE TABLE m(id INTEGER PRIMARY KEY, uid INT, ub TEXT, n INT)",
    "INSERT INTO m VALUES (1, 1, 'X', 5), (2, 1, 'x', 4), (3, 2, NULL, 3), (4, 9, 'Y', 2), (5, NULL, 'y', 1)",
  ]

  # FROM and WHERE of a query over u.
  ONE_TABLE = [
    "u WHERE id = 3", "u WHERE id IS 3", "u WHERE id = NULL", "u WHERE id IS NULL", "u WHERE id = '3'", "u WHERE id = 3.0", "u WHERE id = 3 AND c = 1",
    # IN lists of one, several, repeated and NULL values, and an IN subquery.
    "u WHERE id IN (3)", "u WHERE id IN (3, 1, 2)", "u WHERE id IN (1, 1)", "u WHERE id IN (NULL)", "u WHERE id IN (3, NULL)",
    "u WHERE id IN (SELECT uid FROM m)", "u WHERE a IN (10)", "u WHERE a IN (70, 10, 50)", "u WHERE a IN (NULL)", "u WHERE (c, d) IN (VALUES (1, 1))",
    # A unique column holds several NULLs.
    "u WHERE a = 10", "u WHERE a IS 10", "u WHERE a IS NULL", "u WHERE a IS (SELECT NULL)", "u WHERE a = NULL", "u WHERE a IS NOT NULL", "u WHERE a IS NOT 10",
    "u WHERE a IS NOT DISTINCT FROM NULL",
    # Both columns of a unique key, one of them, and NULL in either.
    "u WHERE c = 1 AND d = 1", "u WHERE c = 1", "u WHERE d = 1", "u WHERE c = 1 AND d IS NULL", "u WHERE c IS NULL AND d = 1", "u WHERE c IS NULL AND d IS NULL",
    "u WHERE c = 1 AND d > 0", "u WHERE c = 1 AND d IN (1, 2)", "u WHERE c = 1 OR d = 1",
    # The comparison's collation, not the column's, decides about the index.
    "u WHERE b = 'X'", "u WHERE b = 'X' COLLATE NOCASE", "u WHERE b COLLATE NOCASE = 'x'", "u WHERE b COLLATE NOCASE IS NULL", "u WHERE b = 'x' COLLATE RTRIM",
    # Descending keys, a partial index and an expression index.
    "u WHERE d = 1 AND e = 'p'", "u WHERE d = 1 AND e IS NULL", "u WHERE d IS NULL AND e IS NULL", "u WHERE d = 1 AND e >= 'a'",
    "u WHERE e = 'p' AND c = 1", "u WHERE e = 'p'", "u WHERE e = 'p' AND c = 2", "u WHERE e IS NULL AND c = 1",
    "u WHERE n + 100 = 105", "u WHERE n + 100 > 105", "u INDEXED BY u_cd WHERE c = 1 AND d IS NULL", "u NOT INDEXED WHERE a = 10",
  ]

  ORDERS = ["n", "n DESC", "e, n", "d DESC, n", "a, n DESC", "b COLLATE NOCASE DESC, n", "c + d, n", "3, 1 DESC", "n % 3, id DESC", "a IS NULL, n"]

  OTHERS = [
    # WITHOUT ROWID tables, by primary key and by another unique key.
    "SELECT k, v, n FROM w WHERE k = 'b' ORDER BY n", "SELECT k, v, n FROM w WHERE v = 1 ORDER BY n", "SELECT k, v, n FROM w WHERE v IS NULL ORDER BY n",
    "SELECT k, v, n FROM w WHERE v IS NULL ORDER BY k DESC", "SELECT k, v, n FROM w WHERE k IN ('d', 'a', 'c') ORDER BY n",
    "SELECT * FROM pair WHERE k = 'a' ORDER BY n", "SELECT * FROM pair WHERE k = 'a' AND l = 'y' ORDER BY n", "SELECT * FROM pair WHERE l = 'x' ORDER BY n",
    # Joins: one row in the first table, in both, in the second only.
    "SELECT u.id, m.id FROM u JOIN m ON m.uid = u.id WHERE u.id = 1 ORDER BY m.n", "SELECT u.id, m.id FROM u JOIN m ON m.uid = u.id WHERE u.id = 1 ORDER BY u.n",
    "SELECT u.id, m.id FROM u JOIN m ON m.uid = u.id WHERE u.id = 1 ORDER BY u.n, m.n", "SELECT u.id, m.id FROM u JOIN m WHERE u.id = 1 AND m.id = 4 ORDER BY m.n",
    "SELECT m.id, u.id FROM m JOIN u ON u.id = m.uid ORDER BY u.n, m.n", "SELECT m.id, u.id FROM m CROSS JOIN u ON u.id = m.uid ORDER BY m.n",
    "SELECT m.id, u.id FROM m CROSS JOIN u WHERE u.id = 1 ORDER BY m.n", "SELECT m.id, u.id FROM m JOIN u ON u.b = m.ub COLLATE NOCASE ORDER BY m.n DESC",
    "SELECT u.id, m.id FROM u JOIN m WHERE u.a IS NULL AND m.id = 4 ORDER BY u.n", "SELECT u.id, m.id FROM u JOIN m WHERE u.a = 10 ORDER BY m.n",
    "SELECT p.id, q.id FROM u AS p JOIN u AS q WHERE p.a = 10 AND q.a IS NULL ORDER BY q.n",
    "SELECT p.id, q.id FROM u AS p JOIN u AS q ON q.id = p.id WHERE p.id = 2 ORDER BY q.n, p.n",
    # LEFT JOIN: the right side gives one row, none, or several.
    "SELECT u.id, m.id FROM u LEFT JOIN m ON m.uid = u.id WHERE u.id = 1 ORDER BY m.n", "SELECT u.id, m.id FROM u LEFT JOIN m ON m.id = u.id WHERE u.id = 1 ORDER BY m.n",
    "SELECT u.id, m.id FROM u LEFT JOIN m ON m.id = u.id ORDER BY m.n, u.n", "SELECT u.id, m.id FROM u LEFT JOIN m ON m.id = 99 WHERE u.id = 1 ORDER BY m.n",
    "SELECT u.id, m.id FROM u LEFT JOIN m ON m.uid = u.id WHERE u.a IS NULL ORDER BY u.n", "SELECT m.id, u.id FROM m LEFT JOIN u ON u.a IS NULL WHERE m.id = 1 ORDER BY u.n",
    "SELECT m.id, u.id FROM m LEFT JOIN u ON u.a = 10 WHERE m.id = 1 ORDER BY u.n", "SELECT m.id, u.id FROM m LEFT JOIN u ON u.id = m.uid WHERE m.id = 5 ORDER BY u.n",
    # Groups, DISTINCT, LIMIT and subqueries around one row.
    "SELECT u.id, count(*) FROM u JOIN m WHERE u.id = 1 GROUP BY u.n ORDER BY count(*)", "SELECT m.uid, count(*) FROM u JOIN m WHERE u.id = 1 GROUP BY m.uid ORDER BY m.uid",
    "SELECT m.n % 2, count(*) FROM u JOIN m WHERE u.id = 1 GROUP BY m.n % 2 ORDER BY 1 DESC", "SELECT n, count(*) FROM u WHERE a IS NULL GROUP BY n",
    "SELECT n, count(*) FROM u WHERE a IS NULL GROUP BY n ORDER BY n DESC", "SELECT DISTINCT n FROM u WHERE a IS NULL ORDER BY n",
    "SELECT DISTINCT e FROM u WHERE id = 3 ORDER BY n", "SELECT id FROM u WHERE a IS NULL ORDER BY n LIMIT 2", "SELECT id FROM u WHERE a IS NULL ORDER BY n LIMIT 1 OFFSET 2",
    "SELECT id FROM u WHERE id = 3 ORDER BY n LIMIT 1 OFFSET 1", "SELECT id, (SELECT n FROM u AS q WHERE q.a IS p.a ORDER BY n LIMIT 1) FROM u AS p ORDER BY id",
    "SELECT id, (SELECT q.id FROM u AS q WHERE q.a = p.a ORDER BY n) FROM u AS p ORDER BY id", "SELECT group_concat(id) FROM (SELECT id FROM u WHERE a IS NULL ORDER BY n)",
  ]

  def self.list_of_queries : Array(String)
    ONE_TABLE.flat_map { |source| ORDERS.map { |order| "SELECT id, a, b, n FROM #{source} ORDER BY #{order}" } } + OTHERS
  end
end

describe "Grant::SQLiteEngine::Query ORDER BY over one row at most" do
  directory = File.join(Dir.tempdir, "grant-one-row-order-#{Process.pid}")
  Dir.mkdir_p(directory)
  Spec.after_suite { FileUtils.rm_rf(directory) }

  it "sorts the rows a unique column holds NULL in" do
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(File.join(directory, "engine.db"), read_write: true))
    OneRowOrderFixture::TABLES.each { |sql| SQLiteQueryOracle.engine_query(session, sql).error.should be_nil }
    ids = SQLiteQueryOracle.engine_query(session, "SELECT id FROM u WHERE a IS NULL ORDER BY n").list_of_rows.map(&.first)
    ids.should eq([8_i64, 4_i64, 3_i64, 2_i64] of Grant::SQLiteEngine::Value)
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "gives C's rows in C's order for every kind of key" do
      path = File.join(directory, "order.db")
      oracle = SQLiteQueryOracle::Connection.new(path)
      OneRowOrderFixture::TABLES.each { |sql| oracle.exec(sql).should be_nil }
      session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path))
      failures = OneRowOrderFixture.list_of_queries.compact_map do |sql|
        difference = SQLiteQueryOracle.difference(oracle.query(sql), SQLiteQueryOracle.engine_query(session, sql), ordered: true)
        "#{sql}\n    #{difference}" if difference
      end
      failures.should eq([] of String)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("matching C on the order of rows found by a unique key")
  end
end
