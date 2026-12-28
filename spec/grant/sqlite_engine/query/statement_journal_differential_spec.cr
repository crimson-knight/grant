require "../../../support/sqlite_engine/foreign_key_differential"

# What a statement that fails part way leaves in an open transaction, next
# to C SQLite (issue #351). An ordinary failure undoes the statement whole.
# A full database undoes the statement when it has a statement journal
# (isMultiWrite and mayAbort), and otherwise ends the whole transaction
# (sqlite3VdbeHalt), so it shows C's own answer for every statement here:
# the row written before the statement stays, or goes with it, and COMMIT
# succeeds, or finds no transaction. Every row of every table is compared
# after each statement, and the files are compared at the end.
#
# `probe` takes the short values in the page it has and has no room for the
# long one. OR IGNORE keeps its unique key from giving the statement a way
# to abort.
module StatementJournalScenario
  PROBE = "CREATE TABLE probe (v UNIQUE)"
  # A value of two pages, written three times over by the triggers here, so
  # the page its own row gives back is not enough.
  LONG = "'#{"x" * 5000}'"
  # No page more than the database has: the smallest limit is its size.
  FULL = "PRAGMA max_page_count = 1"
  # The copy a trigger makes of t's last row in probe finds the database full.
  T_ROWS    = ["CREATE TABLE t (id INTEGER PRIMARY KEY, v)", "INSERT INTO t VALUES (1, 10), (2, 20), (3, #{LONG})"]
  PARENTS   = ["CREATE TABLE p (id INTEGER PRIMARY KEY, v)", "INSERT INTO p VALUES (1, 10), (2, 20), (3, 30)"]
  SET_NULL  = "CREATE TABLE c (x INTEGER PRIMARY KEY REFERENCES p(id) ON DELETE SET NULL)"
  CHILD_ROW = "INSERT INTO c VALUES (3)"

  # Runs *setup*, then *statement* inside a transaction that already holds
  # a row, then COMMIT.
  def self.check(description : String, setup : Array(String), statement : String, foreign_keys : Bool = true, compares_counts : Bool = true) : Nil
    ForeignKeyDifferential.check(description,
      ["PRAGMA foreign_keys = #{foreign_keys ? "ON" : "OFF"}", "CREATE TABLE kept (a)"] + setup +
      [FULL, "BEGIN", "INSERT INTO kept VALUES (1)", statement, "INSERT INTO kept VALUES (2)", "COMMIT"], compares_counts)
  end

  # An action or trigger fails on the last of several rows: *body* is the
  # trigger's program.
  def self.check_trigger(description : String, body : String, statement : String, event : String = "AFTER UPDATE", setup : Array(String) = [] of String) : Nil
    check(description, T_ROWS + [PROBE] + setup + ["CREATE TRIGGER r #{event} ON t BEGIN #{body} END"], statement)
  end
end

private alias Scenario = StatementJournalScenario

describe "The statement journal of a write, next to C" do
  describe "ON DELETE SET NULL on an INTEGER PRIMARY KEY child (#351)" do
    parents = Scenario::PARENTS + [Scenario::SET_NULL, Scenario::CHILD_ROW]

    Scenario.check("undoes a DELETE of every parent", parents, "DELETE FROM p")
    Scenario.check("undoes a DELETE with a WHERE", parents, "DELETE FROM p WHERE id > 1")
    Scenario.check("undoes a DELETE of one parent by its key", parents, "DELETE FROM p WHERE id = 3")
    Scenario.check("undoes a DELETE with RETURNING", parents, "DELETE FROM p RETURNING id")

    ForeignKeyDifferential.check "undoes the DELETE inside a savepoint",
      ["PRAGMA foreign_keys = ON"] + parents +
      ["SAVEPOINT s", "UPDATE p SET v = v + 1", "DELETE FROM p", "RELEASE s"]
    ForeignKeyDifferential.check "undoes the DELETE outside a transaction",
      ["PRAGMA foreign_keys = ON"] + parents + ["DELETE FROM p", "SELECT count(*) FROM p"]

    Scenario.check("undoes the DELETE when the key is deferred",
      Scenario::PARENTS + ["CREATE TABLE c (x INTEGER PRIMARY KEY REFERENCES p(id) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED)", Scenario::CHILD_ROW],
      "DELETE FROM p")
    ForeignKeyDifferential.check "undoes the DELETE under PRAGMA defer_foreign_keys",
      ["PRAGMA foreign_keys = ON"] + parents + ["BEGIN", "PRAGMA defer_foreign_keys = ON", "DELETE FROM p", "COMMIT"]

    Scenario.check("undoes the rows a CASCADE sibling deleted",
      parents + ["CREATE TABLE d (y REFERENCES p(id) ON DELETE CASCADE)", "INSERT INTO d VALUES (1), (2), (3)"], "DELETE FROM p")
    Scenario.check("undoes the DELETE when the action is two levels down",
      Scenario::PARENTS + ["CREATE TABLE m (k INTEGER PRIMARY KEY, y REFERENCES p(id) ON DELETE CASCADE)",
                           "CREATE TABLE c (x INTEGER PRIMARY KEY REFERENCES m(k) ON DELETE SET NULL)",
                           "INSERT INTO m VALUES (7, 1), (8, 2), (9, 3)", "INSERT INTO c VALUES (9)"],
      "DELETE FROM p")
    Scenario.check("undoes an UPDATE through ON UPDATE SET NULL",
      Scenario::PARENTS + ["CREATE TABLE c (x INTEGER PRIMARY KEY REFERENCES p(id) ON UPDATE SET NULL)", Scenario::CHILD_ROW],
      "UPDATE p SET id = id + 10")
    Scenario.check("undoes a DELETE through ON DELETE SET DEFAULT",
      Scenario::PARENTS + ["CREATE TABLE c (x INTEGER DEFAULT 'none' PRIMARY KEY REFERENCES p(id) ON DELETE SET DEFAULT)", Scenario::CHILD_ROW],
      "DELETE FROM p")
    Scenario.check("undoes an UPDATE OR IGNORE of the parent key",
      Scenario::PARENTS + ["CREATE TABLE c (x INTEGER PRIMARY KEY REFERENCES p(id) ON UPDATE SET NULL)", Scenario::CHILD_ROW],
      "UPDATE OR IGNORE p SET id = id + 10")
    Scenario.check("undoes a REPLACE whose delete runs the action",
      parents, "INSERT OR REPLACE INTO p SELECT id + 1, v FROM p WHERE id < 3 ORDER BY id")
    Scenario.check("undoes a DELETE whose child is a WITHOUT ROWID table",
      Scenario::PARENTS + ["CREATE TABLE c (x INTEGER PRIMARY KEY REFERENCES p(id) ON DELETE SET NULL) WITHOUT ROWID", Scenario::CHILD_ROW],
      "DELETE FROM p")
  end

  describe "a foreign key action that fires a trigger" do
    # The rows and errors, without changes() and total_changes(): the engine
    # counts an action's row before the action's step ends (issue #376).
    cascade = Scenario::PARENTS + [Scenario::PROBE, "CREATE TABLE c (y REFERENCES p(id) ON DELETE CASCADE, v)",
                                   "INSERT INTO c VALUES (1, 1), (2, 2), (3, #{Scenario::LONG})"]

    Scenario.check("ends the transaction of a cascade that fires an OR IGNORE trigger",
      cascade + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END"], "DELETE FROM p", compares_counts: false)
    Scenario.check("undoes a cascade that fires a trigger with an ABORT check",
      cascade + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT INTO probe VALUES (old.v || old.v || old.v); END"], "DELETE FROM p", compares_counts: false)
    {"ABORT", "FAIL", "ROLLBACK"}.each do |action|
      Scenario.check("follows C when the cascade's trigger names RAISE(#{action})",
        cascade + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN SELECT RAISE(#{action}, 'never') WHERE old.y = 99; INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END"],
        "DELETE FROM p", compares_counts: false)
      Scenario.check("follows C when the cascade's trigger raises #{action}",
        cascade + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN SELECT RAISE(#{action}, 'stop') WHERE old.y = 2; END"], "DELETE FROM p", compares_counts: false)
    end
    Scenario.check("follows C when the cascade's trigger raises IGNORE",
      cascade + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN SELECT RAISE(IGNORE) WHERE old.y = 2; INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END"],
      "DELETE FROM p", compares_counts: false)
    Scenario.check("undoes a SET NULL that fires a trigger, coded with ABORT whatever its step says",
      Scenario::PARENTS + [Scenario::PROBE, "CREATE TABLE c (y REFERENCES p(id) ON DELETE SET NULL, v)", "INSERT INTO c VALUES (1, 1), (3, #{Scenario::LONG})",
                           "CREATE TRIGGER r AFTER UPDATE ON c BEGIN INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END"],
      "DELETE FROM p", compares_counts: false)
    Scenario.check("undoes a DELETE with ON DELETE RESTRICT on another key",
      cascade + ["CREATE TABLE e (y REFERENCES p(id) ON DELETE RESTRICT)",
                 "CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END"],
      "DELETE FROM p", compares_counts: false)
    ForeignKeyDifferential.check "follows C when a deferred RESTRICT codes no program",
      ["PRAGMA foreign_keys = ON"] + cascade +
      ["CREATE TABLE e (y REFERENCES p(id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED)",
       "CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END",
       Scenario::FULL, "BEGIN", "DELETE FROM p", "PRAGMA defer_foreign_keys = ON", "DELETE FROM p", "COMMIT"],
      compares_counts: false
  end

  describe "a trigger" do
    Scenario.check_trigger("ends the transaction when no program can abort", "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v")
    Scenario.check_trigger("undoes the statement when a step's check is ABORT", "INSERT INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v")
    {"ABORT", "FAIL", "IGNORE", "ROLLBACK", "REPLACE"}.each do |policy|
      Scenario.check_trigger("gives its steps the statement's OR #{policy}", "INSERT INTO probe VALUES (new.v || new.v || new.v);", "UPDATE OR #{policy} t SET v = v")
      Scenario.check_trigger("gives its OR IGNORE step the statement's OR #{policy}", "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE OR #{policy} t SET v = v")
      Scenario.check_trigger("gives an INSERT's trigger the statement's OR #{policy}", "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);",
        "INSERT OR #{policy} INTO t (v) SELECT v FROM t ORDER BY id", event: "AFTER INSERT")
    end
    Scenario.check_trigger("follows C for a DELETE, whose trigger keeps its step's policy", "INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v);", "DELETE FROM t", event: "BEFORE DELETE")
    {"ABORT", "FAIL", "ROLLBACK"}.each do |action|
      Scenario.check_trigger("follows C when it names RAISE(#{action})",
        "SELECT RAISE(#{action}, 'never') WHERE new.id = 99; INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v")
      Scenario.check_trigger("follows C when it raises #{action}",
        "INSERT OR IGNORE INTO probe VALUES (new.id || new.id || new.id); SELECT RAISE(#{action}, 'stop') WHERE new.id = 2;", "UPDATE t SET v = v")
    end
    Scenario.check_trigger("follows C when it raises IGNORE",
      "SELECT RAISE(IGNORE) WHERE new.id = 2; INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v")

    nested = ["CREATE TABLE u (v)"]
    Scenario.check_trigger("ends the transaction when a nested trigger cannot abort", "INSERT INTO u VALUES (new.v);", "UPDATE t SET v = v",
      setup: nested + ["CREATE TRIGGER n AFTER INSERT ON u BEGIN INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"])
    Scenario.check_trigger("undoes the statement when only a nested trigger can abort", "INSERT INTO u VALUES (new.v);", "UPDATE t SET v = v",
      setup: nested + ["CREATE TRIGGER n AFTER INSERT ON u BEGIN INSERT INTO probe VALUES (new.v || new.v || new.v); END"])
    Scenario.check_trigger("gives a nested trigger the policy its step gives", "INSERT OR IGNORE INTO u VALUES (new.v);", "UPDATE t SET v = v",
      setup: nested + ["CREATE TRIGGER n AFTER INSERT ON u BEGIN INSERT INTO probe VALUES (new.v || new.v || new.v); END"])
    Scenario.check_trigger("undoes the statement when a nested trigger names RAISE(ABORT)", "INSERT INTO u VALUES (new.v);", "UPDATE t SET v = v",
      setup: nested + ["CREATE TRIGGER n AFTER INSERT ON u BEGIN SELECT RAISE(ABORT, 'never') WHERE new.v = 99; INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"])
    Scenario.check_trigger("reaches a foreign key action from its step", "DELETE FROM p WHERE id = new.id;", "UPDATE t SET v = v",
      setup: Scenario::PARENTS + [Scenario::SET_NULL, Scenario::CHILD_ROW])

    Scenario.check_trigger("ignores a trigger of another column", "SELECT 1;", "UPDATE t SET id = id",
      setup: ["CREATE TRIGGER other AFTER UPDATE OF v ON t BEGIN SELECT RAISE(ABORT, 'x') WHERE 0; END",
              "CREATE TRIGGER fails AFTER UPDATE OF id ON t BEGIN INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"])
    ForeignKeyDifferential.check "stops at the trigger depth limit as C does",
      ["PRAGMA recursive_triggers = ON", "CREATE TABLE t (v)", "CREATE TABLE s (v)", "INSERT INTO s VALUES (2000), (1), (1)",
       "CREATE TRIGGER r AFTER INSERT ON t WHEN new.v < 1500 BEGIN INSERT INTO t VALUES (new.v + 1); END",
       "BEGIN", "INSERT INTO t SELECT v FROM s ORDER BY rowid", "SELECT count(*) FROM t", "COMMIT"]
  end

  describe "a function call" do
    {"count of rows"        => "(SELECT count(*) FROM u)",
     "a scalar function"    => "abs(1)",
     "min of two values"    => "min(1, 2)",
     "min of one value"     => "(SELECT min(v) FROM u)",
     "an inline function"   => "coalesce(NULL, 1)",
     "iif"                  => "iif(1, 2, 3)",
     "a function in iif"    => "iif(1, abs(2), 3)",
     "LIKE"                 => "'a' LIKE 'b'",
     "CURRENT_TIMESTAMP"    => "CURRENT_TIMESTAMP IS NULL",
     "a word in a string"   => "'abs(1)'",
     "a view's function"    => "(SELECT a FROM w)",
     "a view without one"   => "(SELECT a FROM w0)",
     "a WITH table's"       => "(WITH q AS (SELECT abs(1) AS a) SELECT a FROM q)",
     "a virtual column's"   => "(SELECT g FROM g)",
     "a plain column there" => "(SELECT a FROM g)",
    }.each do |name, value|
      Scenario.check_trigger("follows C for #{name}", "UPDATE u SET v = #{value}; INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v",
        setup: ["CREATE TABLE u (v)", "INSERT INTO u VALUES (1)", "CREATE VIEW w AS SELECT abs(1) AS a", "CREATE VIEW w0 AS SELECT 1 AS a",
                "CREATE TABLE g (a, g AS (abs(a)))", "INSERT INTO g VALUES (1)"])
    end
    Scenario.check_trigger("counts one in WHEN", "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v",
      setup: ["CREATE TRIGGER w AFTER UPDATE ON t WHEN abs(new.id) = 99 BEGIN SELECT 1; END"])
    {"CREATE INDEX i ON u (abs(v))"                                => "an index expression",
     "CREATE INDEX i ON u (v) WHERE abs(v) > 0"                    => "a partial index",
     "CREATE INDEX i ON u (v) WHERE v > 0"                         => "a partial index without one",
     "CREATE TABLE u2 (v, CHECK (v IS NOT 99))"                    => "a CHECK on another table",
     "CREATE TRIGGER o AFTER DELETE ON u BEGIN SELECT abs(1); END" => "a trigger of another event",
    }.each do |object, name|
      Scenario.check_trigger("follows C for #{name}", "INSERT OR IGNORE INTO u VALUES (new.id); INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);",
        "UPDATE t SET v = v", setup: ["CREATE TABLE u (v)", object])
    end
  end

  describe "a constraint of the statement's own table" do
    {"NOT NULL ON CONFLICT IGNORE"  => "v NOT NULL ON CONFLICT IGNORE",
     "NOT NULL ON CONFLICT FAIL"    => "v NOT NULL ON CONFLICT FAIL",
     "NOT NULL"                     => "v NOT NULL",
     "NOT NULL ON CONFLICT REPLACE" => "v NOT NULL ON CONFLICT REPLACE DEFAULT 5",
     "CHECK"                        => "v CHECK (v IS NOT 99)",
     "UNIQUE"                       => "v UNIQUE",
     "UNIQUE ON CONFLICT IGNORE"    => "v UNIQUE ON CONFLICT IGNORE",
     "UNIQUE ON CONFLICT REPLACE"   => "v UNIQUE ON CONFLICT REPLACE",
     "no constraint"                => "v",
    }.each do |name, column|
      setup = [Scenario::PROBE, "CREATE TABLE t (id INTEGER PRIMARY KEY, #{column}, w)", "INSERT INTO t VALUES (1, 10, 1), (2, 20, 2), (3, #{Scenario::LONG}, 3)"]
      Scenario.check("follows C for an UPDATE of a column with #{name}",
        setup + ["CREATE TRIGGER r AFTER UPDATE ON t BEGIN INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"], "UPDATE t SET v = v")
      Scenario.check("follows C for an UPDATE beside a column with #{name}",
        setup + ["CREATE TRIGGER r AFTER UPDATE ON t BEGIN INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"], "UPDATE t SET w = w")
      Scenario.check("follows C for an INSERT into a table with #{name}",
        setup + ["CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT OR IGNORE INTO probe VALUES (new.w || new.w || new.w); END"],
        "INSERT INTO t (v, w) VALUES (100, 100), (200, 200), (300, #{Scenario::LONG})")
    end
    {"DO NOTHING"                    => "ON CONFLICT DO NOTHING",
     "a targeted DO NOTHING"         => "ON CONFLICT (id) DO NOTHING",
     "DO UPDATE"                     => "ON CONFLICT (id) DO UPDATE SET w = excluded.w",
     "DO UPDATE of a checked column" => "ON CONFLICT (id) DO UPDATE SET k = excluded.w",
     "DO UPDATE with a function"     => "ON CONFLICT (id) DO UPDATE SET w = abs(1)",
    }.each do |name, clause|
      Scenario.check("follows C for an upsert with #{name}",
        [Scenario::PROBE, "CREATE TABLE t (id INTEGER PRIMARY KEY, w, k NOT NULL ON CONFLICT IGNORE DEFAULT 0)", "INSERT INTO t VALUES (1, 1, 1)",
         "CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT OR IGNORE INTO probe VALUES (new.w || new.w || new.w); END"],
        "INSERT INTO t (id, w) VALUES (1, 5), (2, 6), (3, #{Scenario::LONG}) #{clause}")
    end
    Scenario.check("undoes an upsert on a WITHOUT ROWID table's second key",
      [Scenario::PROBE, "CREATE TABLE t (id PRIMARY KEY ON CONFLICT IGNORE, w UNIQUE, k) WITHOUT ROWID",
       "CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT OR IGNORE INTO probe VALUES (new.k || new.k || new.k); END"],
      "INSERT INTO t VALUES (1, 1, 1), (2, 1, 2), (3, 3, #{Scenario::LONG}) ON CONFLICT (w) DO UPDATE SET k = 0")
  end

  describe "a REPLACE" do
    # The second row's rowid is no integer. Its test gives the statement a
    # journal, whatever the REPLACE's delete fires.
    trigger = ["CREATE TABLE log (old_id)", "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END"]
    {true, false}.each do |recursive|
      {true, false}.each do |with_trigger|
        {"CREATE TABLE t (id INTEGER PRIMARY KEY, a)", "CREATE TABLE t (id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE)",
         "CREATE TABLE t (id INTEGER PRIMARY KEY, a, b)"}.each do |table|
          name = "recursive_triggers #{recursive ? "on" : "off"}, #{with_trigger ? "a" : "no"} DELETE trigger, #{table[13..]}"
          columns = table.ends_with?("b)") ? ", 0" : ""
          setup = ["PRAGMA recursive_triggers = #{recursive ? "ON" : "OFF"}", table] + (with_trigger ? trigger : [] of String)
          Scenario.check("follows C for INSERT OR REPLACE: #{name}", setup,
            "INSERT OR REPLACE INTO t SELECT 1, 1#{columns} UNION ALL SELECT 'x', 2#{columns}")
          Scenario.check("follows C for UPDATE OR REPLACE: #{name}",
            setup + ["INSERT INTO t VALUES (1, 1#{columns}), (2, 'x'#{columns})"], "UPDATE OR REPLACE t SET id = a")
        end
      end
    end
    Scenario.check("undoes a REPLACE into a table a key references", Scenario::PARENTS + ["CREATE TABLE c (y REFERENCES p(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (1)"],
      "INSERT OR REPLACE INTO p SELECT 1, 1 UNION ALL SELECT 'x', 2")
    Scenario.check("follows C with foreign keys off", Scenario::PARENTS + ["CREATE TABLE c (y REFERENCES p(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (1)"],
      "INSERT OR REPLACE INTO p SELECT 1, 1 UNION ALL SELECT 'x', 2", foreign_keys: false)
  end

  describe "a view" do
    view = Scenario::T_ROWS + [Scenario::PROBE, "CREATE VIEW w AS SELECT id, v FROM t"]
    {"INSERT INTO w SELECT id, v FROM t ORDER BY id" => {"INSERT", "new"},
     "UPDATE w SET v = v"                            => {"UPDATE", "new"},
     "UPDATE OR ABORT w SET v = v"                   => {"UPDATE", "new"},
     "DELETE FROM w"                                 => {"DELETE", "old"},
    }.each do |statement, (event, row)|
      {"OR IGNORE ", ""}.each do |policy|
        Scenario.check("follows C for #{statement} through INSERT #{policy}INTO",
          view + ["CREATE TRIGGER r INSTEAD OF #{event} ON w BEGIN INSERT #{policy}INTO probe VALUES (#{row}.v || #{row}.v || #{row}.v); END"], statement)
      end
    end
  end

  # The recheck after a REPLACE delete that fires triggers is ABORT, so even
  # one row has a journal: the row the REPLACE deleted comes back.
  describe "a one-row REPLACE whose delete trigger calls a function that fails" do
    {"a rowid key" => "", "a WITHOUT ROWID key" => " WITHOUT ROWID"}.each do |kind, suffix|
      {
        "INSERT OR REPLACE"                          => {"", "INSERT OR REPLACE INTO t VALUES (1, 'new')"},
        "UPDATE OR REPLACE"                          => {"", "UPDATE OR REPLACE t SET id = 1 WHERE id = 2"},
        "INSERT with a declared ON CONFLICT REPLACE" => {" ON CONFLICT REPLACE", "INSERT INTO t VALUES (1, 'new')"},
        "UPDATE with a declared ON CONFLICT REPLACE" => {" ON CONFLICT REPLACE", "UPDATE t SET id = 1 WHERE id = 2"},
      }.each do |write, (clause, statement)|
        {"ON" => "keeps the old row", "OFF" => "replaces it, firing nothing"}.each do |setting, outcome|
          Scenario.check("#{outcome} for #{write} on #{kind}, recursive_triggers #{setting}",
            ["PRAGMA recursive_triggers = #{setting}", "CREATE TABLE t (id INTEGER PRIMARY KEY#{clause}, v)#{suffix}",
             "CREATE TRIGGER d AFTER DELETE ON t BEGIN SELECT abs(-9223372036854775808); END",
             "INSERT INTO t VALUES (1, 'old'), (2, 'two')"], statement)
        end
      end
    end
  end

  # sqlite3GenerateRowDelete loads the OLD columns its triggers and foreign
  # keys read (sqlite3TriggerColmask, sqlite3FkOldmask). Loading a virtual
  # column computes it, and a function in it can abort.
  describe "the OLD columns a DELETE loads, with a function in a virtual column" do
    table = "CREATE TABLE t (a INTEGER PRIMARY KEY, b, g AS (abs(a)))"
    rows = "INSERT INTO t (a, b) VALUES (1, 1), (2, 2), (3, #{Scenario::LONG})"
    trigger = "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT OR IGNORE INTO probe VALUES (old.b || old.b || old.b); END"
    computed = [Scenario::PROBE, table, rows]

    Scenario.check("undoes a DELETE with RETURNING, which loads every column", computed + [trigger], "DELETE FROM t RETURNING a")
    Scenario.check("ends the transaction of a DELETE whose trigger reads another column", computed + [trigger], "DELETE FROM t")
    Scenario.check("undoes a DELETE whose trigger reads the virtual column",
      computed + ["CREATE TRIGGER d AFTER DELETE ON t WHEN old.g > 0 BEGIN INSERT OR IGNORE INTO probe VALUES (old.b || old.b || old.b); END"], "DELETE FROM t")

    # C resolves the names of an EXISTS before it leaves out its columns and
    # its ORDER BY, so a column of OLD there is loaded all the same.
    {
      "in the columns of an EXISTS" => "SELECT old.g", "in the ORDER BY of an EXISTS" => "SELECT 1 ORDER BY old.g",
      "in an EXISTS inside another" => "SELECT 1 WHERE EXISTS (SELECT old.g)",
    }.each do |place, query|
      ["", " WHERE a = 3"].each do |where|
        Scenario.check("undoes a DELETE#{where} whose trigger names the virtual column #{place}",
          computed + ["CREATE TRIGGER d AFTER DELETE ON t BEGIN SELECT EXISTS (#{query}); INSERT OR IGNORE INTO probe VALUES (old.b || old.b || old.b); END"],
          "DELETE FROM t#{where}")
      end
    end

    own_table = "CREATE TRIGGER d AFTER DELETE ON t BEGIN DELETE FROM t WHERE a = old.a + 100; INSERT OR IGNORE INTO probe VALUES (old.b || old.b || old.b); END"
    Scenario.check("undoes a DELETE whose trigger deletes from its own table", computed + [own_table], "DELETE FROM t")
    Scenario.check("undoes a parent's DELETE that cascades to such a table",
      Scenario::PARENTS + [Scenario::PROBE, "CREATE TABLE t (a INTEGER PRIMARY KEY, b, y REFERENCES p(id) ON DELETE CASCADE, g AS (abs(a)))",
                           "INSERT INTO t (a, b, y) VALUES (1, 1, 1), (2, 2, 2), (3, #{Scenario::LONG}, 3)", own_table],
      "DELETE FROM p", compares_counts: false)

    # A mask has 32 bits: a trigger that reads column 32 loads every column.
    {31 => "ends the transaction of", 32 => "undoes"}.each do |position, outcome|
      filler = (2...position).map { |number| "c#{number}" }.join(", ")
      Scenario.check("#{outcome} a DELETE whose trigger reads the column at position #{position}",
        [Scenario::PROBE, "CREATE TABLE t (a INTEGER PRIMARY KEY, g AS (abs(a)), #{filler}, b)", rows, trigger], "DELETE FROM t")
    end

    {"ON" => "undoes", "OFF" => "ends the transaction of"}.each do |setting, outcome|
      Scenario.check("#{outcome} a DELETE when the virtual column is a child key, foreign_keys #{setting}",
        ["CREATE TABLE p (id INTEGER PRIMARY KEY)", "INSERT INTO p VALUES (1), (2), (3)", Scenario::PROBE,
         "CREATE TABLE t (a INTEGER PRIMARY KEY, b, g AS (abs(a)) REFERENCES p)", rows, trigger],
        "DELETE FROM t", foreign_keys: setting == "ON")
    end
    Scenario.check("undoes a DELETE whose unique parent key is past column 31",
      [Scenario::PROBE, "CREATE TABLE t (a INTEGER PRIMARY KEY, b, g AS (abs(a)), #{(3...32).map { |number| "c#{number}" }.join(", ")}, k UNIQUE)", rows,
       "CREATE TABLE c (y REFERENCES t(k) ON DELETE CASCADE)", trigger], "DELETE FROM t")
  end

  describe "a virtual column with a function that a trigger's query reads" do
    reads = ["CREATE TABLE s (a, v AS (abs(a)))", "INSERT INTO s (a) VALUES (1), (2)"]
    {
      "an EXISTS with GROUP BY"       => "SELECT EXISTS (SELECT v FROM s GROUP BY a)",
      "an EXISTS of every column"     => "SELECT EXISTS (SELECT * FROM s GROUP BY a HAVING count(*) > 0)",
      "a join with USING"             => "SELECT count(*) FROM s JOIN s AS z USING (v)",
      "a NATURAL join"                => "SELECT count(*) FROM s NATURAL JOIN s AS z",
      "an EXISTS with a NATURAL join" => "SELECT EXISTS (SELECT 1 FROM s NATURAL JOIN s AS z)",
    }.each do |name, query|
      Scenario.check_trigger("undoes the statement with #{name}", "#{query}; INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v);", "DELETE FROM t", "AFTER DELETE", reads)
    end
  end

  describe "a function behind a name of the FROM clause" do
    reads = ["CREATE TABLE s (a, v AS (abs(a)))", "INSERT INTO s (a) VALUES (1), (2)", "CREATE VIEW sv AS SELECT v FROM s"]
    {
      "a WITH table that reads a later one"           => "SELECT (WITH x AS (SELECT * FROM y), y AS (SELECT abs(1)) SELECT * FROM x)",
      "a view that reads a table a WITH clause hides" => "SELECT (WITH s AS (SELECT 1 AS v) SELECT max(v) FROM sv)",
      "a join term that names a later table"          => "SELECT count(*) FROM t AS a JOIN t AS b ON a.id = c.v JOIN s AS c",
      "a table called old"                            => "SELECT count(*) FROM s AS old WHERE old.v > 0",
    }.each do |name, query|
      Scenario.check_trigger("undoes the statement with #{name}", "#{query}; INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);", "UPDATE t SET v = v", setup: reads)
    end
    Scenario.check_trigger("undoes the statement whose own WITH hides a view's table", "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);",
      "WITH s AS (SELECT 1 AS v) UPDATE t SET v = v WHERE EXISTS (SELECT v FROM sv WHERE v > 0)", setup: reads)
    Scenario.check_trigger("ends the transaction with a WITH table no FROM names", "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);",
      "WITH x AS (SELECT abs(1)), y AS (SELECT 1 AS v) UPDATE t SET v = v WHERE EXISTS (SELECT v FROM y)")
  end

  # DROP TABLE leaves the triggers that name the table. C refuses the
  # statement before it runs; Grant undoes what it wrote when one fires, so
  # changes() is 0 there and the earlier statement's in C.
  describe "a trigger that names a dropped table" do
    gone = Scenario::PARENTS + ["CREATE TABLE c (x INTEGER PRIMARY KEY, y REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE)",
                                "INSERT INTO c VALUES (1, 3)", "CREATE TABLE gone (a)"]
    upsert = "INSERT INTO p VALUES (7, 1), (3, 2) ON CONFLICT (id) DO UPDATE SET v = 5"
    {
      "a DELETE whose CASCADE fires it"             => {"AFTER DELETE ON c", "DELETE FROM p"},
      "an UPDATE whose CASCADE fires it"            => {"AFTER UPDATE ON c", "UPDATE p SET id = id + 10"},
      "an INSERT OR REPLACE whose CASCADE fires it" => {"BEFORE DELETE ON c", "INSERT OR REPLACE INTO p VALUES (7, 1), (3, 2)"},
      "an upsert whose UPDATE fires it"             => {"AFTER UPDATE ON p", upsert},
      "an INSERT"                                   => {"AFTER INSERT ON p", "INSERT INTO p VALUES (7, 1), (8, 2)"},
      "a DELETE"                                    => {"AFTER DELETE ON p", "DELETE FROM p WHERE id < 3"},
      "an UPDATE"                                   => {"AFTER UPDATE ON p", "UPDATE p SET v = v + 1"},
    }.each do |name, (event, statement)|
      ["INSERT INTO gone VALUES (1);", "DELETE FROM gone;"].each do |step|
        Scenario.check("keeps no row of #{name}, with #{step}",
          gone + ["CREATE TRIGGER r #{event} BEGIN #{step} END", "DROP TABLE gone"], statement, compares_counts: false)
      end
    end
    Scenario.check("runs once the table is back", gone + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT INTO gone VALUES (old.x); END",
                                                          "DROP TABLE gone", "CREATE TABLE gone (a, b DEFAULT 1)", "DROP TABLE gone", "CREATE TABLE gone (z)"],
      "DELETE FROM p")
  end

  # FAIL keeps the rows written before the failure, whether or not the
  # statement has a journal. Each of these has one only in Grant.
  describe "FAIL in a statement with an extra journal" do
    extra = "SELECT EXISTS (SELECT abs(new.id));"
    unique = ["CREATE TABLE u (a UNIQUE)", "INSERT INTO u VALUES (#{Scenario::LONG})"]
    Scenario.check("keeps the rows of UPDATE OR FAIL",
      Scenario::T_ROWS + ["CREATE UNIQUE INDEX t_v ON t (v)", "CREATE TRIGGER r AFTER UPDATE ON t BEGIN #{extra} END"],
      "UPDATE OR FAIL t SET v = CASE id WHEN 3 THEN 11 ELSE v + 1 END")
    Scenario.check_trigger("keeps the rows before RAISE(FAIL)", "#{extra} SELECT RAISE(FAIL, 'stop') WHERE new.id = 3;", "UPDATE t SET v = v")
    Scenario.check("keeps the rows of INSERT OR FAIL",
      Scenario::T_ROWS + unique + ["CREATE TRIGGER r AFTER INSERT ON u BEGIN #{extra.gsub("new.id", "new.a")} END"],
      "INSERT OR FAIL INTO u SELECT v FROM t")
  end

  describe "a trigger step that writes a table called old or new" do
    {"old", "NEW"}.each do |name|
      {
        "in its WHERE"              => "DELETE FROM #{name} WHERE #{name}.v = 77;",
        "in an EXISTS of its WHERE" => "DELETE FROM #{name} WHERE EXISTS (SELECT 1 WHERE #{name}.v = 77);",
        "in the WHERE of an UPDATE" => "UPDATE #{name} SET b = 2 WHERE #{name}.v = 77;",
        "in a CHECK an INSERT runs" => "INSERT OR IGNORE INTO #{name} (a, b) VALUES (3, 3);",
      }.each do |place, step|
        Scenario.check("undoes a DELETE that reads #{name}'s virtual column #{place}",
          [Scenario::PROBE, "CREATE TABLE #{name} (a, b, v AS (abs(a)), CHECK (#{name}.v <> 78))", "INSERT INTO #{name} VALUES (1, 1)",
           "CREATE TABLE t (a INTEGER PRIMARY KEY, b)", "INSERT INTO t VALUES (1, 1), (3, #{Scenario::LONG})",
           "CREATE TRIGGER d AFTER DELETE ON t BEGIN #{step} INSERT OR IGNORE INTO probe VALUES (old.b || old.b || old.b); END"],
          "DELETE FROM t WHERE a = 3")
      end
    end
  end

  # The analysis of a schema whose parts name each other ends, and gives
  # C's answer (statement_journal_spec.cr times the larger ones).
  describe "a schema whose parts name each other" do
    Scenario.check("runs an INSERT from two tables whose virtual columns share names",
      ["CREATE TABLE invoice (id INTEGER PRIMARY KEY, net INT, tax INT, total AS (net + tax))",
       "CREATE TABLE quote (id INTEGER PRIMARY KEY, total INT, tax INT, net AS (total - tax))", "CREATE TABLE report (a, b)",
       "INSERT INTO invoice (id, net, tax) VALUES (1, 10, 2)", "INSERT INTO quote (id, total, tax) VALUES (1, 30, 5)"],
      "INSERT INTO report SELECT invoice.total, quote.net FROM invoice JOIN quote ON invoice.id = quote.id")

    {"c0" => "ends the transaction", "abs(c0)" => "undoes the statement"}.each do |first, outcome|
      columns = (2..8).map { |index| "c#{index} AS (c#{index - 1} + c#{index - 1})" }
      Scenario.check("#{outcome} with a chain of virtual columns on #{first}",
        [Scenario::PROBE, "CREATE TABLE doubling (c0, c1 AS (#{first}), #{columns.join(", ")})", "INSERT INTO doubling VALUES (1), (2)",
         "CREATE TABLE t (id INTEGER PRIMARY KEY, v)", "INSERT INTO t VALUES (1, 1), (2, 2), (3, #{Scenario::LONG})",
         "CREATE TRIGGER r AFTER UPDATE ON t BEGIN SELECT max(c8) FROM doubling; INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"],
        "UPDATE t SET v = v")
    end

    {"" => "ends the transaction", "SELECT abs(new.v); " => "undoes the statement"}.each do |call, outcome|
      ring = (0..9).flat_map do |index|
        ["CREATE TABLE ring#{index} (v)",
         "CREATE TRIGGER turn#{index} AFTER INSERT ON ring#{index} BEGIN #{call if index == 9}INSERT INTO ring#{(index + 1) % 10} VALUES (new.v); END"]
      end
      Scenario.check("#{outcome} in a ring of 10 tables whose triggers write each other",
        [Scenario::PROBE] + ring + ["CREATE TRIGGER last AFTER INSERT ON ring5 BEGIN INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v); END"],
        "INSERT INTO ring0 VALUES (1), (2), (#{Scenario::LONG})", compares_counts: false)

      keys = (0..9).map { |index| "CREATE TABLE ring#{index} (id INTEGER PRIMARY KEY, v, up REFERENCES ring#{(index + 9) % 10}(id) ON DELETE CASCADE)" }
      rows = (0..9).map { |index| "INSERT INTO ring#{index} VALUES (1, 1, #{index == 0 ? "NULL" : 1}), (2, #{Scenario::LONG}, #{index == 0 ? "NULL" : 2})" }
      Scenario.check("#{outcome} in a ring of 10 foreign keys",
        [Scenario::PROBE] + keys + rows + ["UPDATE ring0 SET up = id",
                                           "CREATE TRIGGER last AFTER DELETE ON ring9 BEGIN #{call.gsub("new", "old")}INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v); END"],
        "DELETE FROM ring0", compares_counts: false)
    end
  end

  # The rule walks a column and a view once. Each script reads one in two
  # places, of which only one computes it, or both, in either order.
  describe "a virtual column or view read in two places" do
    unread = "SELECT count(*) FROM s WHERE EXISTS (SELECT 1 FROM s AS u WHERE u.a = 9);"
    column, seen = "SELECT max(v) FROM s;", "SELECT max(v) FROM sv;"
    last = "INSERT OR IGNORE INTO probe VALUES (new.v || new.v || new.v);"
    reads = ["CREATE TABLE s (a, v AS (abs(a)), CHECK (v >= 0))", "INSERT INTO s (a) VALUES (1), (2)", "CREATE VIEW sv AS SELECT v, a FROM s"]
    {
      "nowhere, then a trigger"      => {"#{unread} #{column} #{last}", "UPDATE t SET v = v"},
      "a trigger, then nowhere"      => {"#{column} #{unread} #{last}", "UPDATE t SET v = v"},
      "a view, then the table"       => {"SELECT max(a) FROM sv; #{column} #{last}", "UPDATE t SET v = v"},
      "the table, then a view"       => {"#{unread} #{seen} #{last}", "UPDATE t SET v = v"},
      "a CHECK, then the statement"  => {"INSERT INTO s (a) VALUES (5); #{last}", "UPDATE t SET v = v WHERE id IN (SELECT id FROM t, s WHERE s.v > 0)"},
      "the statement, then a view"   => {"#{seen} #{last}", "UPDATE t SET v = v WHERE EXISTS (SELECT 1 FROM s WHERE v > 0)"},
      "a hidden view, then the view" => {"SELECT (WITH sv AS (SELECT 1 AS v) SELECT v FROM sv); #{seen} #{last}", "UPDATE t SET v = v"},
      "the view, then a hidden view" => {"#{seen} SELECT (WITH sv AS (SELECT 1 AS v) SELECT v FROM sv); #{last}", "UPDATE t SET v = v"},
    }.each do |places, (body, statement)|
      Scenario.check_trigger("undoes the statement that reads #{places}", body, statement, setup: reads)
    end

    computed = [Scenario::PROBE, "CREATE TABLE t (a INTEGER PRIMARY KEY, b, g AS (abs(a)))", "INSERT INTO t VALUES (1, 1), (2, 2), (3, #{Scenario::LONG})"]
    fails = "INSERT OR IGNORE INTO probe VALUES (old.b || old.b || old.b);"
    {
      "the WHERE, then OLD"            => {["CREATE TRIGGER d AFTER DELETE ON t BEGIN SELECT old.g; #{fails} END"], "DELETE FROM t WHERE g > 0"},
      "OLD in the second trigger only" => {["CREATE TRIGGER d AFTER DELETE ON t BEGIN SELECT old.g; END", "CREATE TRIGGER e BEFORE DELETE ON t BEGIN #{fails} END"], "DELETE FROM t"},
      "OLD in the first trigger only"  => {["CREATE TRIGGER d AFTER DELETE ON t BEGIN #{fails} END", "CREATE TRIGGER e BEFORE DELETE ON t BEGIN SELECT old.g; END"], "DELETE FROM t"},
    }.each do |places, (triggers, statement)|
      Scenario.check("undoes the DELETE that reads #{places}", computed + triggers, statement)
    end
  end

  # A TEMP trigger finds its table in the temp schema first.
  describe "a TEMP trigger whose TEMP table is missing for a while" do
    ForeignKeyDifferential.check("works once the table is created",
      ["PRAGMA foreign_keys = ON"] + Scenario::PARENTS +
      ["CREATE TABLE c (x INTEGER PRIMARY KEY, y REFERENCES p(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (1, 1), (2, 2)",
       "CREATE TEMP TABLE gone (a)", "CREATE TEMP TRIGGER r AFTER DELETE ON c BEGIN INSERT INTO gone VALUES (old.x); END", "DROP TABLE gone",
       "DELETE FROM p WHERE id = 1", "CREATE TEMP TABLE gone (a)", "DELETE FROM p WHERE id = 1", "SELECT a FROM gone", "DROP TABLE gone",
       "DELETE FROM p WHERE id = 2", "CREATE TABLE gone (a)", "DELETE FROM p WHERE id = 2", "SELECT a FROM gone"], compares_counts: false)
  end

  describe "an aggregate" do
    {
      "json_group_array" => "SELECT json_group_array(old.v)", "jsonb_group_array" => "SELECT jsonb_group_array(old.v)",
      "json_group_object" => "SELECT json_group_object(old.id, old.v)", "jsonb_group_object" => "SELECT jsonb_group_object(old.id, old.v)",
      "string_agg" => "SELECT string_agg(old.v, ',')",
    }.each do |name, query|
      Scenario.check_trigger("undoes the statement with #{name}", "#{query}; INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v);", "DELETE FROM t", "AFTER DELETE")
    end
    {
      "a function inside an aggregate"           => "SELECT json_group_array(abs(old.id))",
      "a function in the WHERE of EXISTS"        => "SELECT EXISTS (SELECT 1 WHERE abs(old.id) > 0)",
      "a function inside an aggregate of EXISTS" => "SELECT EXISTS (SELECT count(abs(old.id)))",
    }.each do |name, query|
      Scenario.check_trigger("undoes the statement with #{name}", "#{query}; INSERT OR IGNORE INTO probe VALUES (old.v || old.v || old.v);", "DELETE FROM t", "AFTER DELETE")
    end
  end
end
