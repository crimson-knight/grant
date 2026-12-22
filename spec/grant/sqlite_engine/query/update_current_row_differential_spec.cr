require "../../../support/sqlite_engine/foreign_key_differential"

# The values an UPDATE of several rows stores when an earlier row changes
# what the SET list of a later one reads, next to C SQLite (issue #379).
# sqlite3Update computes the SET list in the update loop, from the row as it
# is then; only UPDATE ... FROM keeps the values of the first pass. Every
# value here is read from a column: a constant hides the difference.
module UpdateCurrentRowScenario
  # The key 1 moves to is held by a row still to be written.
  ROWS = "INSERT INTO t (id, v, w) VALUES (1, 4, 2), (4, 3, 1), (6, 4, 3)"

  # {what holds the key, the columns of t, the verb that replaces}
  TABLES = [
    {"a rowid key, OR REPLACE", "(id INTEGER PRIMARY KEY, v, w)", "UPDATE OR REPLACE t"},
    {"a rowid key declared ON CONFLICT REPLACE", "(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, v, w)", "UPDATE t"},
    {"a WITHOUT ROWID key, OR REPLACE", "(id INTEGER PRIMARY KEY, v, w) WITHOUT ROWID", "UPDATE OR REPLACE t"},
    {"a WITHOUT ROWID key declared ON CONFLICT REPLACE", "(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, v, w) WITHOUT ROWID", "UPDATE t"},
    {"a key of two columns", "(k DEFAULT 1, id, v, w, PRIMARY KEY (k, id)) WITHOUT ROWID", "UPDATE OR REPLACE t"},
    {"a UNIQUE column, OR REPLACE", "(n INTEGER PRIMARY KEY, id UNIQUE, v, w)", "UPDATE OR REPLACE t"},
    {"a UNIQUE column declared ON CONFLICT REPLACE", "(n INTEGER PRIMARY KEY, id UNIQUE ON CONFLICT REPLACE, v, w)", "UPDATE t"},
  ]

  ASSIGNMENTS = {
    "a column"                 => "id = v",
    "a column, and others"     => "id = v, v = w, w = id",
    "an expression"            => "id = id + w, w = w || v",
    "a value and a function"   => "id = abs(v), w = coalesce(w, 0) + 10",
    "a subquery over the rows" => "id = v, w = (SELECT count(*) FROM t AS o WHERE o.v >= t.v)",
  }

  # Runs *statements* on both, then reads t.
  def self.check(description : String, statements : Array(String)) : Nil
    ForeignKeyDifferential.check(description, statements + ["SELECT * FROM t ORDER BY 1, 2"])
  end
end

private alias Scenario = UpdateCurrentRowScenario

describe "An UPDATE whose earlier rows change later ones, next to C (#379)" do
  Scenario::TABLES.each do |holder, columns, verb|
    describe holder do
      Scenario::ASSIGNMENTS.each do |values, list|
        Scenario.check("stores #{values}",
          ["CREATE TABLE t #{columns}", Scenario::ROWS, "#{verb} SET #{list}"])
      end

      Scenario.check("reads the rows a WHERE names through an index",
        ["CREATE TABLE t #{columns}", "CREATE INDEX tw ON t (w)", Scenario::ROWS, "#{verb} SET id = v WHERE w > 0"])

      Scenario.check("returns the rows it stored",
        ["CREATE TABLE t #{columns}", Scenario::ROWS, "#{verb} SET id = v, w = w + 1 RETURNING id, v, w"])

      Scenario.check("keeps the values of the first pass with a FROM",
        ["CREATE TABLE t #{columns}", "CREATE TABLE f (k, x)", Scenario::ROWS, "INSERT INTO f VALUES (1, 4), (4, 3)",
         "#{verb} SET id = f.x FROM f WHERE f.k = t.id"])
    end
  end

  describe "a row that moves to a key another REPLACE freed" do
    Scenario.check("stores the row that is there now",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, u UNIQUE ON CONFLICT REPLACE, v)",
       "INSERT INTO t VALUES (1, 1, 5), (2, 9, 1), (3, 5, 7), (4, 8, 2)",
       "UPDATE t SET id = CASE id WHEN 2 THEN 3 ELSE id END, u = v"])
  end

  describe "generated columns" do
    Scenario.check("computes them from the row that is there now",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, g AS (v + 1), s AS (w * 2) STORED)", Scenario::ROWS,
       "UPDATE OR REPLACE t SET id = g - 1, w = s"])
  end

  describe "a trigger's UPDATE" do
    Scenario.check("reads the row that is there now",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)", "CREATE TABLE go (a)", Scenario::ROWS,
       "CREATE TRIGGER r AFTER INSERT ON go BEGIN UPDATE OR REPLACE t SET id = v + new.a; END", "INSERT INTO go VALUES (0)"])
  end

  describe "a subquery of the SET list" do
    {"a rowid table" => "", "a WITHOUT ROWID table" => " WITHOUT ROWID"}.each do |kind, suffix|
      table = "CREATE TABLE t (id INTEGER PRIMARY KEY, v)#{suffix}"
      rows = "INSERT INTO t VALUES (1, 1), (2, 2), (3, 3), (4, 4)"
      Scenario.check("reads the rows written before in #{kind}",
        [table, rows, "UPDATE t SET v = coalesce((SELECT o.v FROM t AS o WHERE o.id = t.id - 1), 0) + v"])
      # C reads these through a co-routine, a kept copy or an index it builds
      # once: the values of the first pass are right for each.
      {
        "a view named twice"                       => "UPDATE t SET v = v + (SELECT a.total + b.total + t.id FROM a, a AS b)",
        "a LEFT JOIN of a subquery that is a join" => "UPDATE t SET v = v + (SELECT sum(o.s) + t.id FROM one LEFT JOIN (SELECT p.v + q.v AS s FROM t AS p JOIN t AS q ON q.id = p.id) AS o ON true)",
        "a WITH table used in WHERE and SET"       => "WITH s AS (SELECT sum(v) AS total FROM t) UPDATE t SET v = v + (SELECT s.total + t.id FROM s) WHERE id < (SELECT s.total FROM s)",
        "a WITH table AS MATERIALIZED"             => "WITH s AS MATERIALIZED (SELECT sum(v) AS total FROM t) UPDATE t SET v = v + (SELECT s.total + t.id FROM s)",
        "a NOT MATERIALIZED table named twice"     => "WITH s AS NOT MATERIALIZED (SELECT sum(v) AS total FROM t) UPDATE t SET v = v + (SELECT s.total + q.total + t.id FROM s, s AS q)",
      }.each do |source, update|
        Scenario.check("reads #{source} over #{kind}",
          [table, rows, "CREATE TABLE one (a)", "INSERT INTO one VALUES (1)", "CREATE VIEW a AS SELECT sum(v) AS total FROM t", update])
      end
      Scenario.check("tests them with EXISTS and IN over #{kind}",
        [table, rows, "UPDATE t SET v = CASE WHEN EXISTS (SELECT 1 FROM t AS o WHERE o.id < t.id AND o.v = 0) THEN 5 ELSE 0 END",
         "UPDATE t SET v = v + (t.id IN (SELECT o.v FROM t AS o WHERE o.id < t.id))"])
      Scenario.check("computes a subquery that names no row of #{kind} once",
        [table, rows, "UPDATE t SET v = (SELECT sum(v) FROM t)"])
      Scenario.check("resolves a schema-qualified name and an alias over #{kind}",
        [table, rows, "UPDATE main.t SET v = main.t.v + (SELECT count(*) FROM t AS o WHERE o.v > main.t.v)",
         "UPDATE t AS x SET v = x.v + (SELECT count(*) FROM t AS o WHERE o.v > x.v)"])
    end
  end

  # sqlite3FindInIndex reads the table's own index when one holds the column
  # (its rows as they are now), and builds a set once when none does.
  describe "x IN (SELECT column FROM t)" do
    {"a rowid table" => "", "a WITHOUT ROWID table" => " WITHOUT ROWID"}.each do |kind, suffix|
      table = "CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)#{suffix}"
      rows = "INSERT INTO t VALUES (1, 1, 4), (2, 2, 3), (3, 3, 2), (4, 4, 1)"
      update = "UPDATE t SET v = CASE WHEN (id + 9) IN (SELECT v FROM t) THEN 99 ELSE id + 10 END"
      {"an index" => ["CREATE INDEX ti ON t (v)"], "a DESC index" => ["CREATE INDEX ti ON t (v DESC)"],
       "an index of two columns" => ["CREATE INDEX ti ON t (v, w)"], "an index of another collation" => ["CREATE INDEX ti ON t (v COLLATE NOCASE)"],
       "a partial index" => ["CREATE INDEX ti ON t (v) WHERE v > 0"], "no index" => [] of String}.each do |holder, index|
        Scenario.check("reads v through #{holder} on #{kind}", [table] + index + [rows, update])
        Scenario.check("reads v NOT IN through #{holder} on #{kind}, with a NULL",
          [table] + index + [rows, "UPDATE t SET v = NULL WHERE id = 4", update.sub(" IN ", " NOT IN ")])
      end
      Scenario.check("reads the keys as they move on #{kind}",
        [table, rows, "UPDATE t SET id = id + 10, v = (id + 9) IN (SELECT id FROM t)"])
      Scenario.check("compares with the affinity of v on #{kind}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT, w)#{suffix}", "CREATE INDEX ti ON t (v)", rows,
         "UPDATE t SET v = CASE WHEN (id + 9) IN (SELECT v FROM t) THEN 99 ELSE id + 10 END"])
      Scenario.check("reads them in an upsert on #{kind}",
        [table, "CREATE INDEX ti ON t (v)", rows,
         "INSERT INTO t VALUES (1, 50, 5), (2, 60, 6), (3, 50, 1) ON CONFLICT (id) DO UPDATE SET v = CASE WHEN excluded.v IN (SELECT v FROM t) THEN -1 ELSE excluded.v END"])
      Scenario.check("reads them in a trigger on #{kind}",
        [table, "CREATE INDEX ti ON t (v)", rows, "CREATE TABLE go (a)", "CREATE TRIGGER r AFTER INSERT ON go BEGIN #{update}; END", "INSERT INTO go VALUES (1), (2)"])
    end
  end

  describe "a correlated subquery that reads the written table through an index" do
    {"a rowid table" => "", "a WITHOUT ROWID table" => " WITHOUT ROWID"}.each do |kind, suffix|
      {"ascending" => "v", "descending" => "v DESC", "covering" => "v, w"}.each do |order, columns|
        setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)#{suffix}", "CREATE INDEX ti ON t (#{columns})",
                 "INSERT INTO t VALUES (1, 1, 4), (2, 2, 3), (3, 3, 2), (4, 4, 1), (5, 5, 0)"]
        Scenario.check("finds each row written before, #{order}, on #{kind}",
          setup + ["UPDATE t SET v = id + 10, w = coalesce((SELECT o.w + 1 FROM t AS o WHERE o.v = t.id + 9), 50)"])
        Scenario.check("finds the rows of a range, #{order}, on #{kind}",
          setup + ["UPDATE t SET v = id + 10, w = (SELECT count(*) FROM t AS o WHERE o.v > t.id + 8)"])
      end
    end

    # C builds an index on the join column once, before the first write.
    Scenario.check("keeps the first pass's values where C joins through an index of its own",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)", "INSERT INTO t VALUES (1, 1, 4), (2, 2, 3), (3, 3, 2), (4, 4, 1)",
       "CREATE TABLE u (k, x)", "INSERT INTO u VALUES (1, 10), (2, 20), (3, 30), (4, 40)",
       "UPDATE t SET w = coalesce((SELECT sum(b.w) FROM u AS a JOIN t AS b ON b.v = a.k WHERE a.k <= t.id), 0) + 10"])
  end

  describe "a value that depends on the rows written before" do
    rows = "INSERT INTO t VALUES (1,1,3,'b'), (2,2,1,'d'), (3,3,5,'a'), (4,4,2,'c'), (5,5,NULL,'e'), (6,6,1,'aa')"
    running = "UPDATE t SET v = v + (SELECT max(o.v) FROM t AS o WHERE o.id <> t.id)"
    ["w > 0", "w >= 2", "2 > w", "w = 1", "w BETWEEN 1 AND 3", "w > 1 AND w < 5", "id > 2"].each do |where|
      Scenario.check("follows the index where #{where}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x)", "CREATE INDEX ti ON t (w)", rows, "#{running} WHERE #{where}"])
    end

    # C reads these in table order, so the running values follow the key.
    {"a partial index of no use" => "CREATE INDEX ti ON t (w) WHERE x > 'b'", "an index of another first column" => "CREATE INDEX ti ON t (x, w)"}.each do |kind, index|
      ["", " WHERE w > 1", " WHERE id > 2"].each do |where|
        ["", " WITHOUT ROWID"].each do |suffix|
          next if suffix != "" && kind.starts_with?("an") && where != " WHERE id > 2"
          Scenario.check("follows the table beside #{kind}#{where}#{suffix}",
            ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x)#{suffix}", index, rows, "#{running}#{where}"])
        end
      end
    end

    # The UPDATE leaves the REPLACE index alone, so C writes in its order.
    Scenario.check("follows a unique index declared ON CONFLICT REPLACE",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, c)", "INSERT INTO t VALUES (1, 9, 1), (2, 3, 2), (3, 5, 3)",
       "UPDATE t SET c = c + (SELECT max(o.c) FROM t AS o WHERE o.id <> t.id) WHERE a > 2"])

    # C goes through the descending index, so it reads only rows not written yet.
    {"a WITHOUT ROWID table" => {" WITHOUT ROWID", ""}, "a rowid table" => {"", " WHERE id BETWEEN 2 AND 9"}}.each do |kind, (suffix, where)|
      Scenario.check("keeps the first pass's values where C reads #{kind} backward",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, b)#{suffix}", "CREATE INDEX i ON t (id DESC)",
         "INSERT INTO t VALUES (1, 0), (3, 1), (5, 1), (6, 1), (9, 1)",
         "UPDATE t SET b = EXISTS (SELECT 1 FROM t AS o WHERE o.id < t.id AND o.b = 0)#{where}"])
    end
  end

  describe "the order a WITHOUT ROWID table's rows are written in" do
    setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w) WITHOUT ROWID", "CREATE INDEX tv ON t (v)",
             "CREATE TABLE log (n INTEGER PRIMARY KEY, id)", "INSERT INTO t VALUES (3, 6, 3), (4, 1, 2), (5, NULL, 1)"]
    {"an UPDATE" => {"UPDATE", "UPDATE t SET w = v"}, "a DELETE" => {"DELETE", "DELETE FROM t"}}.each do |kind, (event, statement)|
      {"every row" => "", "rows found through an index" => " WHERE v > 0"}.each do |rows, where|
        Scenario.check("is primary key order for #{kind} with a trigger over #{rows}",
          setup + ["CREATE TRIGGER r AFTER #{event} ON t BEGIN INSERT INTO log (id) VALUES (old.id); END", statement + where, "SELECT * FROM log"])
      end
    end
  end

  describe "a virtual column whose function fails for a later row" do
    {"ABORT", "FAIL"}.each do |policy|
      Scenario.check("reports an earlier row's constraint first, OR #{policy}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b, g AS (abs(b)))",
         "INSERT INTO t (id, a, b) VALUES (1, 1, 1), (2, 2, NULL), (3, 3, 4)",
         "UPDATE OR #{policy} t SET a = g"])
      Scenario.check("stops at the row that overflows, OR #{policy}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b, g AS (abs(b)))",
         "INSERT INTO t (id, a, b) VALUES (1, 1, 1), (2, 2, NULL), (3, 3, -9223372036854775808)",
         "UPDATE OR #{policy} t SET a = g"])
    end
  end

  describe "a function that fails for a later row" do
    rows = "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, -9223372036854775808)"
    {"ABORT", "FAIL", "ROLLBACK", "IGNORE", "REPLACE"}.each do |policy|
      Scenario.check("reports an earlier row's constraint first, OR #{policy}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b)", rows, "BEGIN",
         "UPDATE OR #{policy} t SET a = CASE WHEN id = 2 THEN NULL ELSE abs(b) END", "COMMIT"])
    end
  end
end
