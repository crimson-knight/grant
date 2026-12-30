require "../../../support/sqlite_engine/foreign_key_differential"
require "../../../support/sqlite_engine/replace_differential"

# The rows an UPDATE stores when an earlier row changes what a later one
# reads, next to C SQLite 3.51.0 (issue #379). sqlite3Update computes the SET
# list when it writes a row, from the rows as they are then; only UPDATE ...
# FROM keeps the values of its first pass. Every value here is read from a
# column: a constant hides the difference.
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

  KINDS = {"a rowid table" => "", "a WITHOUT ROWID table" => " WITHOUT ROWID"}

  # Runs *statements* on both, then reads t.
  def self.check(description : String, statements : Array(String)) : Nil
    ForeignKeyDifferential.check(description, statements + ["SELECT * FROM t ORDER BY 1, 2"])
  end

  # Reads both expected row sets from the original data. The UPDATE is
  # identical on both connections. Grant follows the 3.51 answer.
  def self.check_versions(description : String, statements : Array(String), earlier : String, current : String,
                          earlier_error : String? = nil, only_345 : Bool = false) : Nil
    it description do
      ReplaceDifferential.with_pair do |pair|
        statements[0...-1].each { |sql| pair.step(sql).should be_nil }
        test = "SELECT sqlite_version() < '3.55'"
        test += " AND sqlite_version() LIKE '3.45.%'" if only_345
        older = rows(pair.c_step(test).outcome) == ["i:1"]
        # On a self-reference recheck C can refuse a valid key (#382).
        expected = rows(pair.c_step(only_345 || earlier_error ? current : earlier).outcome)
        reference = rows(pair.c_step(older ? earlier : current).outcome)
        update = statements.last
        if older && earlier_error
          pair.c_step(update).outcome.error.should eq(earlier_error)
          pair.engine_step(update).outcome.error.should be_nil
        else
          pair.step(update).should be_nil
        end
        read = "SELECT * FROM t ORDER BY 1, 2"
        rows(pair.c_step(read).outcome).should eq(reference)
        rows(pair.engine_step(read).outcome).should eq(expected)
        pair.file_difference.should be_nil if reference == expected
      end
    end
  end

  private def self.rows(outcome : SQLiteQueryOracle::Outcome) : Array(String)
    outcome.error.should be_nil
    outcome.list_of_rows.map { |row| SQLiteQueryOracle.row_token(row) }
  end

  # In 3.45.1 the first NULL still evaluates the operand, so total(v)
  # reads 1+2+3+4. In 3.51.0 and 3.55.0 it first reads 100+2+3+4.
  # For these CASE expressions the THEN arm first runs on row 2 or never.
  def self.check_operand(description : String, setup : Array(String), expression : String) : Nil
    total = "(SELECT total(v) FROM t)"
    early = expression.sub(total, "10.0").sub(total, "109.0")
    late = expression.sub(total, "109.0").sub(total, "109.0")
    check_versions(description, setup + ["UPDATE t SET v = #{expression}"],
      "SELECT id, #{early}, w FROM t ORDER BY id", "SELECT id, #{late}, w FROM t ORDER BY id", only_345: true)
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

      Scenario.check("reads the rows inside an open transaction",
        ["CREATE TABLE t #{columns}", Scenario::ROWS, "BEGIN", "#{verb} SET id = v", "SELECT id, v, w FROM t ORDER BY id", "ROLLBACK"])
    end
  end

  # updateFromSelect keeps its rows under the key of the target, where a later
  # match takes the place of an earlier one.
  describe "a FROM that matches one row several times" do
    Scenario::KINDS.each do |kind, suffix|
      setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)#{suffix}", "CREATE TABLE f (k, x)", Scenario::ROWS,
               "INSERT INTO f VALUES (4, 'a'), (1, 'b'), (4, 'c'), (1, 'd'), (6, 'e')"]
      Scenario.check("stores the last match in #{kind}", setup + ["UPDATE t SET v = f.x FROM f WHERE f.k = t.id"])
      Scenario.check("returns each row of #{kind} once", setup + ["UPDATE t SET v = f.x FROM f WHERE f.k = t.id RETURNING id, v"])
      Scenario.check("stores the only match in #{kind}", setup + ["UPDATE t SET v = f.x FROM f WHERE f.k = t.id AND f.x < 'c'"])
    end
    Scenario.check("tells keys of two columns apart",
      ["CREATE TABLE t (id TEXT COLLATE NOCASE, k, v, PRIMARY KEY (id, k)) WITHOUT ROWID", "CREATE TABLE f (id, k, x)",
       "INSERT INTO t VALUES ('a', 1, 0), ('a', 2, 0), ('b', 1, 0)",
       "INSERT INTO f VALUES ('A', 1, 1), ('a', 2, 2), ('a', 1, 3), ('B', 1, 4), ('b', 1, 5)",
       "UPDATE t SET v = f.x FROM f WHERE t.id = f.id AND t.k = f.k"])
  end

  # The first row takes key 4. The target 4 then names the row that is there
  # now, whose values C computes from.
  describe "an earlier row took the target's key" do
    rows = "INSERT INTO t (id, a, b) VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3), (4, 4, 4)"
    deferred = "DEFERRABLE INITIALLY DEFERRED"
    Scenario::KINDS.each do |kind, suffix|
      {
        "a row that is computed again" => {"a, b", ["UPDATE OR REPLACE t SET id = 4, a = 10 - a"]},
        "a WHERE on the key"           => {"a UNIQUE, b UNIQUE, d REFERENCES t(b) #{deferred}, e REFERENCES t(id)",
                                 ["UPDATE t SET d = 3 WHERE id = 3", "UPDATE OR REPLACE t SET id = 4, d = 8 - d, a = 1 WHERE id >= 2"]},
        "the key itself" => {"a INTEGER UNIQUE, b INTEGER UNIQUE, d INTEGER REFERENCES t(b), e INTEGER REFERENCES t(b) #{deferred}",
                             ["UPDATE OR REPLACE t SET a = a, b = 6, e = id, id = 4, d = 2 WHERE b <= 4"]},
        "two unique values at a reused key" => {"a UNIQUE, b UNIQUE, d REFERENCES t(id) #{deferred}, e REFERENCES t(a)",
                                                ["UPDATE OR REPLACE t SET a = a, d = 5, id = 4, b = 8 - b, e = 2 WHERE b <= 4"]},
        "a parent key"        => {"a UNIQUE, b UNIQUE, d REFERENCES t(a), e REFERENCES t(b) #{deferred}", ["UPDATE OR REPLACE t SET a = a, id = 4, d = 4"]},
        "a value set to NULL" => {"a UNIQUE, b UNIQUE, d REFERENCES t(a), e REFERENCES t(a)",
                                  ["UPDATE t SET d = 4 WHERE id = 4", "UPDATE t SET d = 3 WHERE id = 3",
                                   "UPDATE OR REPLACE t SET d = 8 - d, id = 4, a = NULL, b = NULL, e = 3"]},
      }.each do |form, (columns, updates)|
        ["OFF", "ON"].each do |setting|
          description = "reads #{form} from the row there now, on #{kind}, foreign keys #{setting}"
          statements = ["PRAGMA foreign_keys = #{setting}", "CREATE TABLE t (id INTEGER PRIMARY KEY, #{columns})#{suffix}", rows] + updates
          if form == "a WHERE on the key" && suffix.empty? && setting == "ON"
            ReplaceDifferential.check_named("identifies the valid UPDATE refused in the recheck (#382)",
              ReplaceDifferential::Named::CRefusedAValidUpdate, statements)
            Scenario.check_versions(description, statements, "SELECT * FROM t ORDER BY id", "SELECT 4, 1, 3, 3, NULL",
              earlier_error: "UNIQUE constraint failed: t.b")
          else
            Scenario.check(description, statements)
          end
        end
      end

      {"a sum" => "a = (SELECT sum(x.a) FROM t x WHERE x.id <> t.id)", "EXISTS" => "a = EXISTS (SELECT 1 FROM t x WHERE x.a = t.a - 1)",
       "two values" => "a = (SELECT max(a) FROM t) + 1, b = (SELECT count(*) FROM t x WHERE x.a > t.a)"}.each do |form, list|
        Scenario.check("reads #{form} over the rows written before, on #{kind}",
          ["CREATE TABLE t (id INTEGER PRIMARY KEY, a, b)#{suffix}", rows, "UPDATE t SET #{list}"])
      end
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
    Scenario::KINDS.each do |kind, suffix|
      table = "CREATE TABLE t (id INTEGER PRIMARY KEY, v)#{suffix}"
      rows = "INSERT INTO t VALUES (1, 1), (2, 2), (3, 3), (4, 4)"
      Scenario.check("reads the rows written before in #{kind}",
        [table, rows, "UPDATE t SET v = coalesce((SELECT o.v FROM t AS o WHERE o.id = t.id - 1), 0) + v"])
      Scenario.check("tests them with EXISTS and IN over #{kind}",
        [table, rows, "UPDATE t SET v = CASE WHEN EXISTS (SELECT 1 FROM t AS o WHERE o.id < t.id AND o.v = 0) THEN 5 ELSE 0 END",
         "UPDATE t SET v = v + (t.id IN (SELECT o.v FROM t AS o WHERE o.id < t.id))"])
      Scenario.check("computes a subquery that names no row of #{kind} once",
        [table, rows, "UPDATE t SET v = (SELECT sum(v) FROM t)"])
      Scenario.check("computes a subquery at the first row that needs it in #{kind}",
        [table, rows, "UPDATE t SET v = CASE WHEN id < 3 THEN 100 ELSE (SELECT sum(v) FROM t) END"])
      Scenario.check("reads the first row that fits, over and over, in #{kind}",
        [table, rows, "UPDATE t SET v = (SELECT o.v FROM t AS o WHERE o.v >= t.v ORDER BY o.id LIMIT 1) + 1"])
      Scenario.check("resolves a schema-qualified name and an alias over #{kind}",
        [table, rows, "UPDATE main.t SET v = main.t.v + (SELECT count(*) FROM t AS o WHERE o.v > main.t.v)",
         "UPDATE t AS x SET v = x.v + (SELECT count(*) FROM t AS o WHERE o.v > x.v)"])
      Scenario.check("reads a table a trigger writes, beside #{kind}",
        [table, rows, "CREATE TABLE log (a)",
         "CREATE TRIGGER r AFTER UPDATE ON t BEGIN INSERT INTO log VALUES (new.v); END",
         "UPDATE t SET v = v + (SELECT count(*) FROM log WHERE a >= t.id)", "SELECT * FROM log"])
      # The subquery is read as far as the row needs it, and goes on for the
      # next row after the trigger deleted the row it stopped at.
      Scenario.check("reads on in a subquery whose rows a trigger deletes, beside #{kind}",
        [table, rows, "CREATE TABLE u (a)", "INSERT INTO u VALUES (1), (2), (3), (4)",
         "CREATE TRIGGER r AFTER UPDATE ON t BEGIN DELETE FROM u WHERE a = new.id; END",
         "UPDATE t SET v = (SELECT s.a * 10 FROM (SELECT a FROM u LIMIT 4) AS s WHERE s.a >= t.id LIMIT 1)", "SELECT * FROM u"])
    end
  end

  # sqlite3FindInIndex reads the table's own index when one holds the column
  # (its rows as they are now), and builds a set once when none does.
  describe "x IN (SELECT column FROM t)" do
    Scenario::KINDS.each do |kind, suffix|
      table = "CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)#{suffix}"
      rows = "INSERT INTO t VALUES (1, 1, 4), (2, 2, 3), (3, 3, 2), (4, 4, 1)"
      update = "UPDATE t SET v = CASE WHEN (id + 9) IN (SELECT v FROM t) THEN 99 ELSE id + 10 END"
      {"an index" => ["CREATE INDEX ti ON t (v)"], "a DESC index" => ["CREATE INDEX ti ON t (v DESC)"],
       "an index of two columns" => ["CREATE INDEX ti ON t (v, w)"], "an index of another collation" => ["CREATE INDEX ti ON t (v COLLATE NOCASE)"],
       "a partial index" => ["CREATE INDEX ti ON t (v) WHERE v > 0"], "no index" => [] of String}.each do |holder, index|
        Scenario.check("reads v through #{holder} on #{kind}", [table] + index + [rows, update])
        description = "reads v NOT IN through #{holder} on #{kind}, with a NULL"
        statements = [table] + index + [rows, "UPDATE t SET v = NULL WHERE id = 4", update.sub(" IN ", " NOT IN ")]
        if holder == "a DESC index"
          Scenario.check_versions(description, statements, "SELECT id, 99, w FROM t ORDER BY id", "SELECT id, id + 10, w FROM t ORDER BY id")
        else
          Scenario.check(description, statements)
        end
      end
      Scenario.check_versions("reads SELECT DISTINCT v FROM t on #{kind}",
        [table, "CREATE INDEX ti ON t (v)", rows, update.sub("SELECT v", "SELECT DISTINCT v")],
        "SELECT id, id + 10, w FROM t ORDER BY id", "SELECT id, CASE WHEN id IN (2,4) THEN 99 ELSE id + 10 END, w FROM t ORDER BY id")
      ["SELECT v FROM t WHERE 1", "SELECT v FROM t LIMIT 9", "SELECT +v FROM t", "SELECT v FROM t GROUP BY v",
       "WITH s AS (SELECT 1) SELECT v FROM t", "WITH T AS (SELECT 11 AS v) SELECT v FROM t", "SELECT v FROM t UNION ALL SELECT 0",
       "SELECT o.v FROM main.t AS o ORDER BY w", "SELECT v FROM (SELECT v FROM t)"].each do |subquery|
        Scenario.check("reads #{subquery} on #{kind}",
          [table, "CREATE INDEX ti ON t (v)", rows, update.sub("SELECT v FROM t", subquery)])
      end
      ["", " STORED"].each do |storage|
        Scenario.check("reads a generated column#{storage} through its index on #{kind}",
          ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, g AS (v)#{storage})#{suffix}", "CREATE INDEX ti ON t (g)",
           rows.sub("INTO t", "INTO t (id, v, w)"), update.sub("SELECT v", "SELECT g")])
      end
      Scenario.check("reads the keys as they move on #{kind}",
        [table, rows, "UPDATE t SET id = id + 10, v = (id + 9) IN (SELECT id FROM t)"])
      # Each row takes the value of the one before, which REPLACE then
      # deletes from the page the test has just read.
      Scenario.check("reads v while REPLACE deletes the rows on #{kind}",
        [table.sub("v,", "v UNIQUE,"), rows, "UPDATE OR REPLACE t SET v = v IN (SELECT v FROM t)"])
      Scenario.check("reads v while REPLACE deletes the rows of a transaction on #{kind}",
        [table.sub("v,", "v TEXT UNIQUE,"), "BEGIN", rows, "UPDATE OR REPLACE t SET v = 'b', w = v IN (SELECT v FROM t)",
         "UPDATE OR REPLACE t SET v = v NOT IN (SELECT v FROM t)", "COMMIT"])
      Scenario.check("reads v from a table that holds one row on #{kind}",
        [table, "CREATE INDEX ti ON t (v)", "INSERT INTO t VALUES (1, 1, 4)", "UPDATE t SET v = 1 IN (SELECT v FROM t)",
         "UPDATE t SET v = 9 IN (SELECT v FROM t)", "DELETE FROM t", "UPDATE t SET v = 9 IN (SELECT v FROM t)"])
      Scenario.check("looks for a NULL again after the row that held it is written on #{kind}",
        [table, "CREATE INDEX ti ON t (v)", "INSERT INTO t VALUES (1, NULL, 0), (2, 2, 0), (3, 3, 0)", "UPDATE t SET v = id + 10, w = 99 IN (SELECT v FROM t)"])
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
    Scenario::KINDS.each do |kind, suffix|
      {"ascending" => "v", "descending" => "v DESC", "covering" => "v, w"}.each do |order, columns|
        setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)#{suffix}", "CREATE INDEX ti ON t (#{columns})",
                 "INSERT INTO t VALUES (1, 1, 4), (2, 2, 3), (3, 3, 2), (4, 4, 1), (5, 5, 0)"]
        Scenario.check("finds each row written before, #{order}, on #{kind}",
          setup + ["UPDATE t SET v = id + 10, w = coalesce((SELECT o.w + 1 FROM t AS o WHERE o.v = t.id + 9), 50) WHERE id > 0"])
        Scenario.check("finds the rows of a range, #{order}, on #{kind}",
          setup + ["UPDATE t SET v = id + 10, w = (SELECT count(*) FROM t AS o WHERE o.v > t.id + 8) WHERE id > 0"])
      end
    end
  end

  describe "the order the rows are written in" do
    rows = "INSERT INTO t VALUES (1,1,3,'b'), (2,2,1,'d'), (3,3,5,'a'), (4,4,2,'c'), (5,5,NULL,'e'), (6,6,1,'aa')"
    running = "UPDATE t SET v = v + (SELECT max(o.v) FROM t AS o WHERE o.id <> t.id)"
    ["w > 0", "w >= 2", "2 > w", "w = 1", "w BETWEEN 1 AND 3", "w > 1 AND w < 5", "id > 2"].each do |where|
      Scenario.check("follows the index where #{where}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x)", "CREATE INDEX ti ON t (w)", rows, "#{running} WHERE #{where}"])
    end

    # Two passes: the rows go in the order of the key, whatever was scanned.
    two_passes = {
      "a WHERE with a subquery"         => {"", "#{running} WHERE w > (SELECT 0)"},
      "a RETURNING"                     => {"", "#{running} WHERE w > 0 RETURNING id, v"},
      "a SET list that changes the key" => {"", "#{running.sub("SET ", "SET id = id + 100, ")} WHERE w > 0"},
      "a changed index of the scan"     => {"", "#{running.sub("SET ", "SET w = 7, ")} WHERE w > 0"},
      "OR REPLACE"                      => {"", "#{running.sub("UPDATE t", "UPDATE OR REPLACE t")} WHERE w > 0"},
      "a changed REPLACE index"         => {", y UNIQUE ON CONFLICT REPLACE", "#{running.sub("SET ", "SET y = id, ")} WHERE w > 0"},
    }
    # One pass: a REPLACE index the SET list leaves alone counts for nothing.
    one_pass = {
      "a REPLACE index left alone"               => {", y UNIQUE ON CONFLICT REPLACE", "#{running} WHERE w > 0"},
      "OR ABORT over a changed REPLACE index"    => {", y UNIQUE ON CONFLICT REPLACE", "#{running.sub("UPDATE t SET ", "UPDATE OR ABORT t SET y = id, ")} WHERE w > 0"},
      "a changed partial WHERE of another index" => {"", "#{running.sub("SET ", "SET x = 'z', ")} WHERE w > 0"},
    }
    # C finds the rows of a WITHOUT ROWID table through ti as well, where
    # Grant reads the table's own b-tree: which one is read is #408's, so the
    # order of one pass is compared on the rowid table.
    scenarios = Scenario::KINDS.flat_map { |kind, suffix| two_passes.map { |reason, given| {kind, suffix, reason, given} } } +
                one_pass.map { |reason, given| {"a rowid table", "", reason, given} }
    scenarios.each do |kind, suffix, reason, (column, update)|
      list = column.empty? ? "" : ", NULL"
      Scenario.check("is the one #{reason} gives, on #{kind}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x#{column})#{suffix}", "CREATE INDEX tx ON t (v) WHERE x > 'zz'", "CREATE INDEX ti ON t (w)",
         rows.gsub(/'\)/, "'#{list})"), update])
    end

    # sqlite3FkRequired: a key the SET list leaves alone needs no work.
    {"leaves the parent key alone" => "SET v =", "changes the parent key" => "SET p = id + 10, v ="}.each do |change, list|
      ["OFF", "ON"].each do |setting|
        Scenario.check("is the one of an UPDATE that #{change}, foreign keys #{setting}",
          ["PRAGMA foreign_keys = #{setting}", "CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, p UNIQUE)", "CREATE TABLE c (q REFERENCES t (p))",
           "CREATE INDEX ti ON t (w)", rows.gsub(/'[a-z]+'/, "NULL"), "#{running.sub("SET v =", list)} WHERE w > 0"])
      end
    end

    # The scanned index is partial, and the SET list can change what it holds.
    {"changes" => "SET x = x || 'z', v =", "leaves" => "SET v ="}.each do |change, list|
      Scenario.check("is the one of a scan of a partial index whose WHERE the SET list #{change}",
        ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x)", "CREATE INDEX ti ON t (w) WHERE x > 'a'", rows,
         "#{running.sub("SET v =", list)} WHERE w > 0 AND x > 'a'"])
    end

    Scenario::KINDS.each do |kind, suffix|
      ["", " WHERE w > 1", " WHERE id > 2"].each do |where|
        Scenario.check("is the table's beside a partial index of no use#{where}, on #{kind}",
          ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w, x)#{suffix}", "CREATE INDEX ti ON t (w) WHERE x > 'b'", rows, "#{running}#{where}"])
      end
    end
  end

  describe "the order a WITHOUT ROWID table's rows are written in" do
    setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w) WITHOUT ROWID", "CREATE INDEX tv ON t (v)",
             "CREATE TABLE log (n INTEGER PRIMARY KEY, id)", "INSERT INTO t VALUES (3, 6, 3), (4, 1, 2), (5, NULL, 1)"]
    {"every row" => "", "rows found through an index" => " WHERE v > 0"}.each do |rows, where|
      Scenario.check("is primary key order with a trigger over #{rows}",
        setup + ["CREATE TRIGGER r AFTER UPDATE ON t BEGIN INSERT INTO log (id) VALUES (old.id); END", "UPDATE t SET w = v#{where}", "SELECT * FROM log"])
    end
    Scenario.check("is primary key order with a FROM",
      setup + ["CREATE TABLE f (k, x)", "INSERT INTO f VALUES (5, 1), (3, 2), (4, 3)",
               "CREATE TRIGGER r AFTER UPDATE ON t BEGIN INSERT INTO log (id) VALUES (old.id); END",
               "UPDATE t SET w = f.x FROM f WHERE f.k = t.id", "SELECT * FROM log"])
  end

  # sqlite3Update computes a new rowid first and tests it (OP_MustBeInt), then
  # the columns as the table declares them.
  describe "the order one row's values are computed in" do
    fails = "abs(-9223372036854775807 - v)"
    ["(id INTEGER PRIMARY KEY, a, b, v)", "(a, b, v, id INTEGER PRIMARY KEY)", "(a, b, v, id PRIMARY KEY) WITHOUT ROWID"].each do |columns|
      {"a new key that is no integer"  => "b = #{fails}, id = 'x'",
       "a new key that is NULL"        => "b = #{fails}, id = NULL",
       "two failing columns"           => "b = #{fails}, a = json('{')",
       "two failing columns in order"  => "a = json('{'), b = #{fails}",
       "a new key that fails itself"   => "a = json('{'), id = #{fails}",
       "a key and no other column"     => "id = id + 10",
       "a key given as text"           => "a = id, id = (id + 10) || ''",
       "one column twice"              => "a = #{fails}, a = 1",
       "a new key and other columns"   => "b = id, id = id + 10, a = (SELECT max(o.id) FROM t AS o)",
       "two names that do not resolve" => "b = nowhere, a = missing",
      }.each do |values, list|
        Scenario.check("is C's for #{values}, on t #{columns}",
          ["CREATE TABLE t #{columns}", "INSERT INTO t (id, a, b, v) VALUES (1, 1, 1, 1), (2, 2, 2, 2)", "UPDATE t SET #{list}"])
      end
    end
    Scenario.check("is C's for a rowid set by name",
      ["CREATE TABLE t (a, b)", "INSERT INTO t VALUES (1, 1), (2, 2)", "UPDATE t SET a = json('{'), rowid = 'x'",
       "UPDATE t SET a = rowid, rowid = rowid + 10", "SELECT rowid, * FROM t"])
  end

  # exprComputeOperands computes the operand that holds a subquery last, and
  # not at all beside a NULL. A subquery that names no row is computed once,
  # so it reads the rows as they are at the first row that needs it.
  describe "an operand beside a subquery" do
    setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v, w)", "INSERT INTO t VALUES (1, 1, NULL), (2, 2, 7), (3, 3, 2), (4, 4, NULL)"]
    total = "(SELECT total(v) FROM t)"
    ["+", "-", "*", "/", "%", "&", "|", "<<", ">>", "||", "=", "<>", "<", "<=", ">", ">=", "IS", "IS NOT"].each do |operator|
      {"on its right" => "w #{operator} #{total}", "on its left" => "#{total} #{operator} w"}.each do |side, value|
        description = "is computed first for #{operator}, with the subquery #{side}"
        assigned = "coalesce(#{value}, 100)"
        if operator.in?("+", "-", "*", "/", "%", "&", "|", "<<", ">>", "||")
          Scenario.check_operand(description, setup, assigned)
        else
          Scenario.check(description, setup + ["UPDATE t SET v = #{assigned}"])
        end
        condition = "CASE WHEN #{value} THEN v + #{total} ELSE 100 END"
        description = "is computed first for #{operator} in a condition, with the subquery #{side}"
        if operator.in?("%", "&", "<<")
          Scenario.check_operand(description, setup, condition)
        else
          Scenario.check(description, setup + ["UPDATE t SET v = #{condition}"])
        end
      end
    end
    {"x BETWEEN a subquery and a value" => "w BETWEEN #{total} AND 50", "x BETWEEN a value and a subquery" => "v BETWEEN w AND #{total}",
     "a subquery BETWEEN two values" => "#{total} BETWEEN w AND v + 90", "a subquery on both sides" => "#{total} + (SELECT max(w) FROM t WHERE v < 0)",
     "a subquery deeper in an operand" => "w + abs(1 + #{total})", "x NOT BETWEEN a subquery and a value" => "w NOT BETWEEN #{total} AND 50",
    }.each do |form, value|
      if form == "a subquery deeper in an operand"
        Scenario.check_operand("is computed as C does for #{form}", setup, "coalesce(#{value}, 100)")
      else
        Scenario.check("is computed as C does for #{form}", setup + ["UPDATE t SET v = coalesce(#{value}, 100)"])
      end
      Scenario.check("is computed as C does for #{form}, in a condition", setup + ["UPDATE t SET v = CASE WHEN #{value} THEN 5 ELSE 100 END"])
    end
    # The first bound comes first, whichever holds the subquery.
    fails = "abs(-9223372036854775807 - 1)"
    {"a failing first bound with a subquery"    => "5 BETWEEN (SELECT #{fails} FROM t AS o WHERE o.id = t.id) AND 0",
     "a failing second bound beside a subquery" => "5 BETWEEN (SELECT 9 FROM t AS o WHERE o.id = t.id) AND #{fails}"}.each do |form, value|
      Scenario.check("is computed as C does for #{form}", setup + ["UPDATE t SET v = #{value}"])
      Scenario.check("is computed as C does for #{form}, in a condition", setup + ["UPDATE t SET v = CASE WHEN #{value} THEN 5 ELSE 100 END"])
    end
    Scenario.check("is computed beside a NULL where neither holds a subquery",
      setup + ["UPDATE t SET v = w || abs(-9223372036854775807 - 1)", "UPDATE t SET v = w + abs(-9223372036854775807 - 1)"])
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
      {"the SET list" => "SET a = CASE WHEN id = 2 THEN NULL ELSE abs(b) END", "the WHERE" => "SET a = CASE WHEN id = 2 THEN NULL ELSE b END WHERE abs(b) > 0"}.each do |place, list|
        Scenario.check("reports an earlier row's constraint first, in #{place}, OR #{policy}",
          ["CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b)", rows, "BEGIN", "INSERT INTO t VALUES (9, 9, 9)",
           "UPDATE OR #{policy} t #{list}", "COMMIT"])
      end
    end

    Scenario.check("reports the SET list of the first row before the WHERE of the third",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b)", rows, "UPDATE t SET a = json(b || 'x') WHERE abs(b) > 0"])
    Scenario.check("reports the WHERE of the third row first when the keys are collected",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, a NOT NULL, b)", rows, "UPDATE t SET id = json(b || 'x') WHERE abs(b) > 0"])
    Scenario.check("reports an unknown column of the SET list before one of the WHERE",
      ["CREATE TABLE t (id INTEGER PRIMARY KEY, a, b)", rows, "UPDATE t SET a = nowhere WHERE missing = 1"])
  end
end
