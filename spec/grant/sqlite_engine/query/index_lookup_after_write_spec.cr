require "../../../support/sqlite_engine/foreign_key_differential"

# A subquery that finds rows through an index, run again after its own
# statement wrote to that index, next to C SQLite (issue #392). C seeks from
# the root for each row; the engine may go on from where the last lookup of
# the run stopped only while nothing was written in between.
module IndexLookupAfterWriteScenario
  TABLE = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)", "CREATE INDEX ti ON t (v)"]
  # Row 9 holds an entry past every one the statements write.
  ROWS = "INSERT INTO t VALUES (1, 1, 0), (2, 2, 0), (3, 3, 0), (4, 4, 0), (5, 5, 0), (9, 1000, 0)"
  # The rows each finds are the ones written just before it.
  SET = "v = id + 10, w = coalesce((SELECT o.id FROM t AS o WHERE o.v = t.id + 9), -1)"
  # Fires for no row; C and the engine compute the SET list per row with it.
  TRIGGER = "CREATE TRIGGER idle AFTER UPDATE ON t WHEN 0 BEGIN SELECT 1; END"

  def self.check(description : String, statements : Array(String)) : Nil
    ForeignKeyDifferential.check(description, statements + ["SELECT * FROM t ORDER BY 1, 2", "PRAGMA integrity_check"])
  end
end

private alias Scenario = IndexLookupAfterWriteScenario

describe "An index lookup after a write of its own statement, next to C (#392)" do
  start = Scenario::TABLE + [Scenario::ROWS]
  upsert = "INSERT INTO t VALUES (1, 0, 0), (2, 0, 0), (3, 0, 0), (4, 0, 0), (5, 0, 0) ON CONFLICT (id) DO UPDATE SET"

  describe "a value the statement stores" do
    Scenario.check("is right in an upsert's SET list", start + ["#{upsert} #{Scenario::SET}"])
    Scenario.check("is right in an UPDATE of a table with a trigger",
      start + [Scenario::TRIGGER, "UPDATE t SET #{Scenario::SET} WHERE id < 9"])
    Scenario.check("is right in an UPDATE of a table with a foreign key action",
      ["PRAGMA foreign_keys = ON"] + start +
      ["CREATE TABLE c (x REFERENCES t (id) ON UPDATE CASCADE)", "INSERT INTO c VALUES (3)", "UPDATE t SET #{Scenario::SET} WHERE id < 9"])
    Scenario.check("is right in an upsert's WHERE",
      start + ["#{upsert} v = id + 10, w = 7 WHERE t.id = 1 OR EXISTS (SELECT 1 FROM t AS o WHERE o.v = excluded.id + 9)"])
  end

  describe "a row RETURNING gives back" do
    before = "id, (SELECT o.id FROM t AS o WHERE o.v = t.id + 9)"
    Scenario.check("is right for an UPDATE", start + ["UPDATE t SET v = id + 10 WHERE id < 9 RETURNING #{before}"])
    Scenario.check("is right for an upsert", start + ["#{upsert} v = id + 10 RETURNING #{before}"])
    Scenario.check("is right for an INSERT whose trigger adds entries",
      start + ["CREATE TRIGGER more AFTER INSERT ON t WHEN new.id < 50 BEGIN INSERT INTO t VALUES (new.id + 50, new.v + 1, 0); END",
               "INSERT INTO t VALUES (11, 20, 0), (12, 30, 0), (13, 40, 0) RETURNING id, (SELECT o.id FROM t AS o WHERE o.v = (t.id - 10) * 10 + 1)"])
    # The DELETE moves the entry of a row it never touches.
    Scenario.check("is right for a DELETE",
      Scenario::TABLE + ["INSERT INTO t VALUES (1, 10, 0), (2, 20, 0), (3, 30, 0), (4, 40, 0), (5, 50, 0)",
                         "DELETE FROM t WHERE id < 3 RETURNING id, (SELECT o.id FROM t AS o WHERE o.v = 20 + t.id * 5)"])
  end

  describe "the lookup" do
    context "at the boundary: nothing is written between two lookups" do
      Scenario.check("goes on in key order, forward and backward",
        start + ["SELECT a.id, b.id FROM t AS a JOIN t AS b ON b.v = a.v + 1 ORDER BY a.id",
                 "SELECT id, (SELECT o.id FROM t AS o WHERE o.v = t.id - 1) FROM t ORDER BY id DESC"])
    end

    context "just past the boundary: one write between two lookups" do
      Scenario.check("starts from the root again",
        start + ["INSERT INTO t VALUES (1, 0, 0), (2, 0, 0) ON CONFLICT (id) DO UPDATE SET #{Scenario::SET}"])
    end
  end

  describe "with REPLACE, group totals and many pages" do
    Scenario.check("seed236 one update",
      ["CREATE TABLE t(id INT, a INT UNIQUE, b, c)",
       "INSERT INTO t VALUES (12,13,3,3),(3,6,2,8),(10,11,1,6),(5,12,0,0),(13,8,1,5),(11,3,1,3)",
       "CREATE INDEX i0 ON t(c, a DESC)",
       "CREATE INDEX i1 ON t(id DESC)",
       Scenario::TRIGGER,
       "UPDATE OR REPLACE t SET a = coalesce((SELECT min(o.b) FROM t AS o WHERE o.id = t.id - 1), 0) + 0 WHERE c BETWEEN 2 AND 9"])
    Scenario.check("constant value, same moves",
      ["CREATE TABLE t(id INT, a INT UNIQUE, b, c)",
       "INSERT INTO t VALUES (12,13,3,3),(3,6,2,8),(10,11,1,6),(5,12,0,0),(13,8,1,5),(11,3,1,3)",
       Scenario::TRIGGER,
       "UPDATE OR REPLACE t SET a = 0 WHERE c BETWEEN 2 AND 9"])
    Scenario.check("correlated, no extra index",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT UNIQUE, b)",
       "INSERT INTO t VALUES (1,11,1),(2,12,2),(3,13,3),(4,14,4),(5,15,5)",
       Scenario::TRIGGER,
       "UPDATE OR REPLACE t SET a = (SELECT min(o.b) FROM t AS o WHERE o.id >= t.id) * 0"])
    Scenario.check("correlated through index",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT UNIQUE, b, k)",
       "INSERT INTO t VALUES (1,11,1,1),(2,12,2,2),(3,13,3,3),(4,14,4,4),(5,15,5,5)",
       "CREATE INDEX i1 ON t(k)",
       Scenario::TRIGGER,
       "UPDATE OR REPLACE t SET a = (SELECT min(o.b) FROM t AS o WHERE o.k = t.k) * 0"])
    Scenario.check("correlated through index, id = previous",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT UNIQUE, b, k)",
       "INSERT INTO t VALUES (1,11,1,1),(2,12,2,2),(3,13,3,3),(4,14,4,4),(5,15,5,5)",
       "CREATE INDEX i1 ON t(k)",
       Scenario::TRIGGER,
       "UPDATE OR REPLACE t SET a = coalesce((SELECT o.b FROM t AS o WHERE o.k = t.k - 1), 0) * 0"])
    Scenario.check("many rows",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, a INT UNIQUE, b, k)",
       "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n < 2000) INSERT INTO t SELECT n, n + 5000, printf('%0100d', n), n FROM c",
       "CREATE INDEX i1 ON t(k)",
       Scenario::TRIGGER,
       "UPDATE OR REPLACE t SET a = coalesce((SELECT o.a FROM t AS o WHERE o.k = t.k - 1), 0) % 50"])
    Scenario.check("running group total through an index",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, k, v)",
       "INSERT INTO t VALUES (1,1,10),(2,1,20),(3,2,30),(4,2,40),(5,3,50),(6,3,60)",
       "CREATE INDEX tk ON t(k, v)",
       Scenario::TRIGGER,
       "UPDATE t SET v = (SELECT sum(o.v) FROM t AS o WHERE o.k = t.k)"])
    Scenario.check("running previous value through an index",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, pos, total)",
       "INSERT INTO t VALUES (1,1,10),(2,2,20),(3,3,30),(4,4,40),(5,5,50)",
       "CREATE INDEX tp ON t(pos, total)",
       Scenario::TRIGGER,
       "UPDATE t SET total = total + coalesce((SELECT o.total FROM t AS o WHERE o.pos = t.pos - 1), 0)"])
    Scenario.check("count of the same status",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, status, n)",
       "INSERT INTO t VALUES (1,1,0),(2,2,0),(3,3,0),(4,4,0),(5,5,0),(6,6,0)",
       "CREATE INDEX ts ON t(status)",
       Scenario::TRIGGER,
       "UPDATE t SET n = (SELECT count(*) FROM t AS o WHERE o.status = t.status), status = status + 1"])
    Scenario.check("many rows, group totals",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, k, v)",
       "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n < 3000) INSERT INTO t SELECT n, n / 3, n FROM c",
       "CREATE INDEX tk ON t(k, v)",
       Scenario::TRIGGER,
       "UPDATE t SET v = (SELECT sum(o.v) FROM t AS o WHERE o.k = t.k) % 1000"])
    Scenario.check("many rows, previous row by rowid",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)",
       "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n < 3000) INSERT INTO t SELECT n, printf('%0*d', n % 90, n) FROM c",
       Scenario::TRIGGER,
       "UPDATE t SET v = v || substr((SELECT o.v FROM t AS o WHERE o.id = t.id - 1), 1, 60)"])
    Scenario.check("returning through an index",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, k, v)",
       "INSERT INTO t VALUES (1,1,10),(2,1,20),(3,2,30),(4,2,40),(5,3,50),(6,3,60)",
       "CREATE INDEX tk ON t(k, v)",
       Scenario::TRIGGER,
       "UPDATE t SET v = v * 3 RETURNING id, (SELECT sum(o.v) FROM t AS o WHERE o.k = t.k)"])
  end
end
