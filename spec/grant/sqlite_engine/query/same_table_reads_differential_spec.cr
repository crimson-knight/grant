require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/replace_differential"
require "../../../support/sqlite_engine/trigger_differential"

# Expressions a write statement evaluates per row that read the target
# table while the statement changes it, on Grant's engine against C SQLite
# 3.51.0: RETURNING and an upsert's DO UPDATE with subqueries over the
# same table (#150), and an UPDATE whose SET list reads columns a foreign
# key action of an earlier row changed (#151). Every statement's rows,
# error, changes() and total_changes() are compared, then both files.
module SameTableReadsDifferentialFixture
  # Three rows, the start of every RETURNING and upsert scenario.
  SETUP = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, n INTEGER NOT NULL)",
    "INSERT INTO t VALUES (1, 1), (2, 5), (3, 7)",
  ]

  def self.scenario(name : String, list_of_statements : Array(String)) : TriggerScenario
    TriggerScenario.new(name, SETUP + list_of_statements + ["SELECT * FROM t ORDER BY id"])
  end

  def self.list_of_returning_scenarios : Array(TriggerScenario)
    [
      scenario("UPDATE RETURNING a subquery over the same table", [
        "UPDATE t SET n = n + 1 WHERE id = 1 RETURNING id, (SELECT count(*) FROM t), (SELECT sum(n) FROM t)",
        "UPDATE t SET n = n * 2 RETURNING id, n, (SELECT sum(n) FROM t)",
      ]),
      scenario("UPDATE RETURNING through an alias, with a correlated subquery", [
        "UPDATE t AS x SET n = n + 1 WHERE id < 3 RETURNING x.n, (SELECT max(n) FROM t), (SELECT count(*) FROM t AS o WHERE o.n > x.n)",
      ]),
      scenario("INSERT RETURNING a subquery over the same table", [
        "INSERT INTO t VALUES (4, 9), (5, 2) RETURNING id, (SELECT count(*) FROM t), (SELECT sum(n) FROM t)",
        "INSERT INTO t AS a VALUES (6, 3) RETURNING a.n, (SELECT max(id) FROM t), (SELECT count(*) FROM t AS o WHERE o.n > a.n)",
      ]),
      scenario("DELETE RETURNING a subquery over the same table", [
        "DELETE FROM t WHERE id > 1 RETURNING id, (SELECT count(*) FROM t), (SELECT sum(n) FROM t)",
      ]),
      scenario("DELETE RETURNING through an alias", [
        "DELETE FROM t AS d WHERE id < 3 RETURNING d.id, (SELECT count(*) FROM t AS o WHERE o.n > d.n)",
      ]),
    ]
  end

  # RETURNING beside AFTER triggers that log each row: a row is returned
  # after it is written and before its AFTER triggers run; a subquery over
  # another table is computed once per statement, one whose own FROM names
  # the table written once per row.
  def self.list_of_returning_order_scenarios : Array(TriggerScenario)
    logged = SETUP + [
      "CREATE TABLE log(seq INTEGER PRIMARY KEY, x)",
      "CREATE TRIGGER t_au AFTER UPDATE ON t BEGIN INSERT INTO log (x) VALUES (new.n); END",
      "CREATE TRIGGER t_ai AFTER INSERT ON t BEGIN INSERT INTO log (x) VALUES (new.n); END",
      "CREATE TRIGGER t_ad AFTER DELETE ON t BEGIN INSERT INTO log (x) VALUES (-old.n); END",
    ]
    finish = ["SELECT * FROM t ORDER BY id", "SELECT * FROM log ORDER BY seq"]
    [
      TriggerScenario.new("RETURNING before AFTER triggers, subqueries once or per row", logged + [
        "UPDATE t SET n = n * 2 RETURNING id, n, (SELECT sum(n) FROM t), (SELECT count(*) FROM log), " \
        "(SELECT count(*) FROM log WHERE x <> t.id), (SELECT sum(n) FROM t AS o), (SELECT count(*) FROM log, t)",
        "INSERT INTO t VALUES (4, 0), (5, 0) RETURNING id, (SELECT count(*) FROM log), (SELECT count(*) FROM t)",
        "DELETE FROM t WHERE id > 3 RETURNING id, (SELECT count(*) FROM log), (SELECT count(*) FROM t)",
        "INSERT INTO t VALUES (1, 0), (2, 0) ON CONFLICT (id) DO UPDATE SET n = n + 1 RETURNING id, n, (SELECT count(*) FROM log)",
      ] + finish),
      TriggerScenario.new("RETURNING subqueries nested, compound, through a FROM subquery and a WITH table", logged + [
        "UPDATE t SET n = n + 1 RETURNING id, (SELECT (SELECT sum(n) FROM t) FROM log LIMIT 1), " \
        "(SELECT sum(n) FROM (SELECT * FROM t)), (SELECT sum(n) FROM main.t), EXISTS (SELECT 1 FROM t WHERE n > 7), " \
        "8 IN (SELECT n FROM t), (SELECT sum(n) FROM t UNION ALL SELECT 0 LIMIT 1), " \
        "(SELECT max(v) FROM (SELECT 0 AS v UNION ALL SELECT sum(n) FROM t)), " \
        "(SELECT sum(n) FROM t WHERE 0 UNION ALL SELECT sum(n) FROM t ORDER BY 1 DESC LIMIT 1), " \
        "(WITH c AS (SELECT n FROM t) SELECT sum(n) FROM c)",
      ] + finish),
      TriggerScenario.new("RETURNING leaves out a row a BEFORE trigger skipped or deleted", logged + [
        "CREATE TRIGGER t_bd BEFORE DELETE ON t WHEN old.id = 2 BEGIN SELECT RAISE(IGNORE); END",
        "CREATE TRIGGER t_bu BEFORE UPDATE ON t WHEN old.id = 1 BEGIN DELETE FROM t WHERE id = 1; END",
        "UPDATE t SET n = n + 1 RETURNING id, n",
        "DELETE FROM t RETURNING id, n, (SELECT count(*) FROM t)",
      ] + finish),
      TriggerScenario.new("UPDATE with triggers: an uncorrelated SET subquery is computed once", logged + [
        "UPDATE t SET n = (SELECT sum(n) FROM t)",
        "UPDATE t SET n = (SELECT count(*) FROM log) + id",
        "UPDATE t SET n = (SELECT sum(n) FROM t AS o WHERE o.id <> t.id)",
      ] + finish),
    ]
  end

  def self.list_of_upsert_scenarios : Array(TriggerScenario)
    [
      scenario("upsert SET with an uncorrelated subquery over the same table", [
        "INSERT INTO t VALUES (2, 0) ON CONFLICT (id) DO UPDATE SET n = (SELECT sum(n) FROM t)",
        "INSERT INTO t VALUES (1, 0), (3, 4) ON CONFLICT (id) DO UPDATE SET n = (SELECT sum(n) FROM t) + excluded.n",
      ]),
      scenario("upsert SET with a correlated subquery over the same table", [
        "INSERT INTO t VALUES (1, 0) ON CONFLICT (id) DO UPDATE SET n = (SELECT count(*) FROM t AS o WHERE o.n > t.n)",
        "INSERT INTO t AS a VALUES (3, 0) ON CONFLICT (id) DO UPDATE SET n = (SELECT max(n) FROM t WHERE id <> excluded.id) + a.n",
      ]),
      scenario("upsert WHERE and RETURNING with subqueries over the same table", [
        "INSERT INTO t VALUES (2, 0) ON CONFLICT (id) DO UPDATE SET n = n + 1 WHERE (SELECT count(*) FROM t) > 2 " \
        "RETURNING id, n, (SELECT sum(n) FROM t)",
      ]),
    ]
  end

  # A table whose rows refer to rows of the same table, with *action* for
  # *event* ("UPDATE" or "DELETE").
  def self.self_reference(event : String, action : String) : Array(String)
    [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER DEFAULT 3 REFERENCES p(id) ON #{event} #{action}, n INTEGER)",
      "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0), (3, NULL, 0), (4, 2, 0)",
    ]
  end

  # #153: isSetNullAction (fkey.c) skips the new-parent check when the
  # newest trigger program the statement has coded is the foreign key's
  # own SET NULL action. A REPLACE delete on a self-reference codes it, so
  # C lets each new row of the statement keep a parent that is gone,
  # unless the action's UPDATE codes a program after it (an UPDATE trigger
  # on the key's column) or the statement codes no REPLACE.
  def self.list_of_replace_set_null_scenarios : Array(TriggerScenario)
    three_rows = "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0), (3, NULL, 0), (4, 2, 0), (5, 2, 0)"
    two_rows = "UPDATE OR REPLACE p SET id = CASE id WHEN 2 THEN 1 ELSE id END WHERE id IN (2, 4)"
    three = "UPDATE OR REPLACE p SET id = CASE id WHEN 2 THEN 1 ELSE id END, n = coalesce(parent, -1) WHERE id IN (2, 4, 5)"
    finish = ["SELECT changes(), total_changes()", "SELECT * FROM p ORDER BY id"]
    list = [] of TriggerScenario
    list << TriggerScenario.new("UPDATE OR REPLACE of two rows of a self-reference with ON DELETE SET NULL: C skips the check",
      self_reference("DELETE", "SET NULL") + [two_rows] + finish)
    {"SET NULL", "CASCADE", "SET DEFAULT"}.each do |action|
      list << TriggerScenario.new("UPDATE OR REPLACE of three rows of a self-reference with ON DELETE #{action}#{": C skips the check" if action == "SET NULL"}",
        self_reference("DELETE", action)[0, 2] + [three_rows, three] + finish)
    end
    list << TriggerScenario.new("UPDATE OR REPLACE with ON DELETE SET NULL and an UPDATE trigger on the key: C checks the parent",
      self_reference("DELETE", "SET NULL") + [
        "CREATE TRIGGER p_parent AFTER UPDATE OF parent ON p BEGIN SELECT 1; END",
        two_rows,
      ] + finish)
    list << TriggerScenario.new("UPDATE OR REPLACE with ON DELETE SET NULL and an unrelated UPDATE trigger: C skips the check",
      self_reference("DELETE", "SET NULL") + [
        "CREATE TRIGGER p_n AFTER UPDATE OF n ON p BEGIN SELECT 1; END",
        "PRAGMA recursive_triggers = ON",
        "CREATE TRIGGER p_gone AFTER DELETE ON p BEGIN SELECT 1; END",
        two_rows,
      ] + finish)
    list << TriggerScenario.new("UPDATE OR REPLACE that codes no REPLACE: C checks the parent",
      self_reference("DELETE", "SET NULL") + ["UPDATE OR REPLACE p SET parent = 9 WHERE id = 2"] + finish)
    list << TriggerScenario.new("INSERT OR REPLACE into a self-reference with ON DELETE SET NULL: C skips the check", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, n INTEGER)",
      "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0)",
      "INSERT OR REPLACE INTO p VALUES (1, 9, 5)",
      "INSERT OR REPLACE INTO p VALUES (5, 8, 5), (6, 7, 6)",
      "INSERT INTO p VALUES (7, 99, 0)",
    ] + finish)
    list
  end

  # Whether C skips the parent check of a new row in *scenario*, as its name
  # says, and stores the orphan. The engine refuses it: a named difference
  # (#421, #382).
  def self.c_skips_a_check?(scenario : TriggerScenario) : Bool
    scenario.name.matches?(/C skips|skips the check|skipped as|skipped check/)
  end

  # #155: the same skip reached by any program coding order. Each body
  # deletes from the self-reference, which codes its ON DELETE SET NULL
  # action; C skips the check of a later site's new rows only while that
  # action is still the newest program the statement has coded.
  def self.list_of_coded_set_null_scenarios : Array(TriggerScenario)
    base = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, n INTEGER)",
      "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0)",
      "CREATE TABLE log(x)",
    ]
    finish = ["SELECT changes(), total_changes()", "SELECT * FROM p ORDER BY id", "SELECT * FROM log"]
    deletes = "DELETE FROM p WHERE id = 1000"
    list = [] of TriggerScenario
    list << TriggerScenario.new("INSERT after a BEFORE INSERT trigger codes the SET NULL action: C skips the check",
      base + ["CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{deletes}; END", "INSERT INTO p VALUES (5, 77, 0)"] + finish)
    list << TriggerScenario.new("UPDATE after a BEFORE UPDATE trigger codes the SET NULL action: the action's UPDATE codes the trigger again, C checks",
      base + ["CREATE TRIGGER p_bu BEFORE UPDATE ON p BEGIN #{deletes}; END", "UPDATE p SET parent = 77 WHERE id = 2"] + finish)
    list << TriggerScenario.new("UPDATE OF n after a BEFORE UPDATE OF n trigger codes the SET NULL action: C skips the check",
      base + ["CREATE TRIGGER p_bu BEFORE UPDATE OF n ON p BEGIN #{deletes}; END", "UPDATE p SET n = 9, parent = 77 WHERE id = 2"] + finish)
    list << TriggerScenario.new("INSERT whose trigger codes another program after the action: C checks",
      base + [
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{deletes}; INSERT INTO log VALUES (1); END",
        "CREATE TRIGGER log_ai AFTER INSERT ON log BEGIN SELECT 1; END",
        "INSERT INTO p VALUES (5, 77, 0)",
      ] + finish)
    list << TriggerScenario.new("INSERT whose trigger writes another table whose trigger codes the action: C skips the check",
      base + [
        "CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN #{deletes}; END",
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN INSERT INTO log VALUES (1); END",
        "INSERT INTO p VALUES (5, 77, 0)",
      ] + finish)
    list << TriggerScenario.new("a trigger body that deletes, then inserts a row with a missing parent: C skips the check",
      base + ["CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN #{deletes}; INSERT INTO p VALUES (6, 66, 0); END",
              "INSERT INTO log VALUES (1)"] + finish)
    list << TriggerScenario.new("a trigger body that inserts, then deletes: the insert is coded first, C checks",
      base + ["CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN INSERT INTO p VALUES (6, 66, 0); #{deletes}; END",
              "INSERT INTO log VALUES (1)"] + finish)
    list << TriggerScenario.new("an AFTER INSERT trigger codes the action after the INSERT's own check: C checks the INSERT",
      base + ["CREATE TRIGGER p_ai AFTER INSERT ON p BEGIN #{deletes}; END", "INSERT INTO p VALUES (5, 77, 0)"] + finish)
    list << TriggerScenario.new("UPDATE whose AFTER UPDATE trigger codes the action first, for the column mask: C skips the check",
      base + ["CREATE TRIGGER p_au AFTER UPDATE OF n ON p BEGIN #{deletes}; END", "UPDATE p SET n = 3, parent = 77 WHERE id = 2"] + finish)
    list << TriggerScenario.new("UPDATE OR REPLACE whose REPLACE delete reuses the action a trigger coded, after another program: C checks",
      base + [
        "CREATE TRIGGER p_bu BEFORE UPDATE ON p BEGIN #{deletes}; INSERT INTO log VALUES (1); END",
        "CREATE TRIGGER log_ai AFTER INSERT ON log BEGIN SELECT 1; END",
        "INSERT INTO p VALUES (4, 2, 0)",
        "UPDATE OR REPLACE p SET id = 1, parent = 77 WHERE id = 4",
      ] + finish)
    list << TriggerScenario.new("a trigger fired twice reuses its program: the second firing's row is skipped as the first's",
      base + [
        "CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN #{deletes}; INSERT INTO p VALUES (new.x + 10, new.x + 70, 0); END",
        "INSERT INTO log VALUES (1), (2)",
      ] + finish)
    list << TriggerScenario.new("an upsert's DO UPDATE after a BEFORE INSERT trigger codes the action: C skips its check",
      base + [
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{deletes}; END",
        "INSERT INTO p VALUES (2, 1, 0) ON CONFLICT(id) DO UPDATE SET parent = 88",
      ] + finish)
    list << TriggerScenario.new("ON DELETE CASCADE from another table codes the child's trigger, whose body codes the action: C skips",
      base + [
        "CREATE TABLE q(id INTEGER PRIMARY KEY)",
        "INSERT INTO q VALUES (1)",
        "CREATE TABLE r(id INTEGER PRIMARY KEY, q_id INTEGER REFERENCES q(id) ON DELETE CASCADE)",
        "INSERT INTO r VALUES (1, 1)",
        "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN #{deletes}; INSERT INTO p VALUES (7, 99, 0); END",
        "DELETE FROM q WHERE id = 1",
      ] + finish)
    list << TriggerScenario.new("ON UPDATE SET NULL coded by a trigger's UPDATE of the parent key: C skips the INSERT's check",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON UPDATE SET NULL, n INTEGER)",
        "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0)",
        "CREATE TABLE log(x)",
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN UPDATE p SET id = id + 100 WHERE id = 1000; END",
        "INSERT INTO p VALUES (5, 77, 0)",
      ] + finish)
    list << TriggerScenario.new("recursive triggers: a REPLACE delete codes a DELETE trigger before the action: C skips the check",
      base + [
        "PRAGMA recursive_triggers = ON",
        "CREATE TRIGGER p_ad AFTER DELETE ON p BEGIN INSERT INTO log VALUES (old.id); END",
        "CREATE TRIGGER log_ai AFTER INSERT ON log BEGIN SELECT 1; END",
        "INSERT INTO p VALUES (3, 2, 0)",
        "INSERT OR REPLACE INTO p VALUES (2, 55, 0)",
      ] + finish)
    list << TriggerScenario.new("a WHEN that is false still codes the program: C skips the check",
      base + ["CREATE TRIGGER p_bi BEFORE INSERT ON p WHEN 0 BEGIN #{deletes}; END", "INSERT INTO p VALUES (5, 77, 0)"] + finish)
    list << TriggerScenario.new("a trigger that codes another program before the action: C skips the check",
      base + [
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN INSERT INTO log VALUES (1); #{deletes}; END",
        "CREATE TRIGGER log_ai AFTER INSERT ON log BEGIN SELECT 1; END",
        "INSERT INTO p VALUES (5, 77, 0)",
      ] + finish)
    list << TriggerScenario.new("SELECT and trigger-less INSERT steps after the action code nothing: C skips the check",
      base + ["CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{deletes}; SELECT 1; INSERT INTO log VALUES (1); END",
              "INSERT INTO p VALUES (5, 77, 0)"] + finish)
    list << TriggerScenario.new("an upsert's DO UPDATE to a missing parent with no action coded: C checks",
      base + ["INSERT INTO p VALUES (2, 1, 0) ON CONFLICT(id) DO UPDATE SET parent = 88"] + finish)
    list << TriggerScenario.new("deferred keys: a skipped check leaves nothing for COMMIT to find",
      [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED, n INTEGER)",
        "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0)",
        "CREATE TABLE log(x)",
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{deletes}; END",
        "BEGIN",
        "INSERT INTO p VALUES (5, 77, 0)",
        "COMMIT",
      ] + finish)
    list.concat(list_of_constraint_order_scenarios(finish, deletes))
    list.concat(list_of_view_write_scenarios(base, finish, deletes))
    list
  end

  # sqlite3GenerateConstraintChecks codes the rowid check first, then the
  # indexes upsert clauses target, then the other indexes in list order
  # (REPLACE indexes last): an upsert's DO UPDATE coded before an index's
  # REPLACE delete leaves the delete's SET NULL action the newest program.
  def self.list_of_constraint_order_scenarios(finish : Array(String), deletes : String) : Array(TriggerScenario)
    keyed = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, k INTEGER UNIQUE, u INTEGER UNIQUE ON CONFLICT REPLACE)",
      "INSERT INTO p VALUES (1, NULL, 1, 1), (2, 1, 2, 2)",
      "CREATE TABLE log(x)",
      "CREATE TRIGGER p_au AFTER UPDATE ON p BEGIN SELECT 1; END",
    ]
    plain = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, u INTEGER UNIQUE)",
      "INSERT INTO p VALUES (1, NULL, 1), (2, 1, 2)",
      "CREATE TABLE log(x)",
      "CREATE TRIGGER p_au AFTER UPDATE ON p BEGIN SELECT 1; END",
    ]
    list = [] of TriggerScenario
    list << TriggerScenario.new("an upsert on one index before a REPLACE index's delete: C codes the DO UPDATE first and skips the check",
      keyed + ["INSERT INTO p VALUES (5, 77, 5, 2) ON CONFLICT(k) DO UPDATE SET k = excluded.k"] + finish)
    list << TriggerScenario.new("INSERT OR REPLACE with an upsert on the rowid: C codes the DO UPDATE, then the index's REPLACE delete, and skips the check",
      plain + ["INSERT OR REPLACE INTO p VALUES (5, 77, 2) ON CONFLICT(id) DO UPDATE SET u = excluded.u"] + finish)
    list << TriggerScenario.new("INSERT OR REPLACE with an upsert on an index: C codes the rowid's REPLACE delete first, then the DO UPDATE, and checks",
      plain + ["INSERT OR REPLACE INTO p VALUES (2, 77, 9) ON CONFLICT(u) DO UPDATE SET parent = excluded.parent"] + finish)
    # A WITHOUT ROWID table's PRIMARY KEY is an index like any other in
    # C's upsert order: a later clause that targets it is checked second,
    # after the first clause's index, not after the REPLACE indexes.
    keyless = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE p(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, c INTEGER UNIQUE, parent INTEGER REFERENCES p(c) ON DELETE SET NULL, " \
      "k INTEGER UNIQUE, u INTEGER UNIQUE ON CONFLICT REPLACE) WITHOUT ROWID",
      "INSERT INTO p VALUES (1, 1, NULL, 1, 1), (2, 2, 1, 2, 2), (3, 3, 1, 3, 3)",
      "CREATE TABLE log(x)",
      "CREATE TRIGGER p_au AFTER UPDATE ON p BEGIN SELECT 1; END",
    ]
    list << TriggerScenario.new("WITHOUT ROWID: the primary key's upsert as the first clause, before the REPLACE indexes: C checks",
      keyless + ["INSERT INTO p VALUES (3, 30, 1, 9, 8) ON CONFLICT(id) DO UPDATE SET parent = 77 ON CONFLICT(k) DO UPDATE SET k = excluded.k"] + finish)
    list << TriggerScenario.new("WITHOUT ROWID: the primary key's upsert as the second clause is still checked before the REPLACE indexes: C checks",
      keyless + ["INSERT INTO p VALUES (3, 30, 1, 9, 8) ON CONFLICT(k) DO UPDATE SET k = excluded.k ON CONFLICT(id) DO UPDATE SET parent = 77"] + finish)
    list << TriggerScenario.new("WITHOUT ROWID: the second clause's primary key upsert with a REPLACE index conflicting too: C checks and writes nothing",
      keyless + ["INSERT INTO p VALUES (3, 30, 1, 9, 2) ON CONFLICT(k) DO UPDATE SET k = excluded.k ON CONFLICT(id) DO UPDATE SET parent = 77"] + finish)
    # C ignores a second clause naming a key an earlier clause named
    # (bUsed in sqlite3GenerateConstraintChecks): the first clause's
    # DO UPDATE is the one coded and run.
    list << TriggerScenario.new("a duplicate ON CONFLICT target on an index: C runs the first clause's DO UPDATE",
      plain + ["INSERT INTO p VALUES (5, 1, 2) ON CONFLICT(u) DO UPDATE SET parent = 1 ON CONFLICT(u) DO UPDATE SET parent = 77"] + finish)
    list << TriggerScenario.new("a duplicate ON CONFLICT target on the rowid: C runs the first clause's DO UPDATE",
      plain + ["INSERT INTO p VALUES (2, 1, 9) ON CONFLICT(id) DO UPDATE SET parent = 77 ON CONFLICT(id) DO UPDATE SET parent = 1"] + finish)
    list << TriggerScenario.new("WITHOUT ROWID: the primary key named by two clauses after another index: C checks the first DO UPDATE",
      keyless + ["INSERT INTO p VALUES (3, 30, 1, 9, 8) ON CONFLICT(k) DO UPDATE SET k = excluded.k ON CONFLICT(id) DO UPDATE SET parent = 77 " \
                 "ON CONFLICT(id) DO UPDATE SET parent = 1"] + finish)
    list << TriggerScenario.new("WITHOUT ROWID: a duplicate index target before the primary key: C checks the primary key's DO UPDATE",
      keyless + ["INSERT INTO p VALUES (3, 30, 1, 9, 8) ON CONFLICT(k) DO UPDATE SET k = excluded.k ON CONFLICT(k) DO NOTHING " \
                 "ON CONFLICT(id) DO UPDATE SET parent = 77"] + finish)
    list << TriggerScenario.new("an upsert's DO UPDATE coded after the REPLACE delete: its own check follows the action's UPDATE trigger",
      plain + [
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{deletes}; END",
        "INSERT OR REPLACE INTO p VALUES (7, 1, 2) ON CONFLICT(u) DO UPDATE SET parent = 66",
      ] + finish)
    list
  end

  # A write of a view codes its INSTEAD OF trigger programs like any
  # trigger: one coded after the SET NULL action is the newest program.
  def self.list_of_view_write_scenarios(base : Array(String), finish : Array(String), deletes : String) : Array(TriggerScenario)
    view = base + [
      "CREATE VIEW v AS SELECT x FROM log",
      "CREATE TABLE t2(x)",
    ]
    list = [] of TriggerScenario
    list << TriggerScenario.new("a trigger body writes a view after the action: its INSTEAD OF program is the newest, C checks the body's insert",
      view + [
        "CREATE TRIGGER v_ii INSTEAD OF INSERT ON v BEGIN SELECT 1; END",
        "CREATE TRIGGER t2_bi BEFORE INSERT ON t2 BEGIN #{deletes}; INSERT INTO v VALUES (1); INSERT INTO p VALUES (6, 66, 0); END",
        "INSERT INTO t2 VALUES (1)",
      ] + finish)
    list << TriggerScenario.new("a trigger body writes a view before the action: C skips the body's insert",
      view + [
        "CREATE TRIGGER v_ii INSTEAD OF INSERT ON v BEGIN SELECT 1; END",
        "CREATE TRIGGER t2_bi BEFORE INSERT ON t2 BEGIN INSERT INTO v VALUES (1); #{deletes}; INSERT INTO p VALUES (6, 66, 0); END",
        "INSERT INTO t2 VALUES (1)",
      ] + finish)
    list << TriggerScenario.new("an INSTEAD OF trigger body deletes, then inserts a row with a missing parent: C skips the check",
      view + [
        "CREATE TRIGGER v_ii INSTEAD OF INSERT ON v BEGIN #{deletes}; INSERT INTO p VALUES (6, 66, 0); END",
        "INSERT INTO v VALUES (1)",
      ] + finish)
    list << TriggerScenario.new("an INSTEAD OF UPDATE trigger body deletes, then updates to a missing parent: C skips the check",
      view + [
        "INSERT INTO log VALUES (1)",
        "CREATE TRIGGER v_iu INSTEAD OF UPDATE ON v BEGIN #{deletes}; UPDATE p SET n = 5, parent = 66 WHERE id = 2; END",
        "UPDATE v SET x = 2",
      ] + finish)
    list
  end

  # sqlite3DeleteFrom codes the row delete with OE_Default, so the DELETE
  # triggers an ON DELETE CASCADE runs keep each step's own OR clause.
  def self.list_of_cascade_policy_scenarios : Array(TriggerScenario)
    cascade = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE log(x UNIQUE)",
      "INSERT INTO log VALUES (1)",
      "CREATE TABLE q(id INTEGER PRIMARY KEY)",
      "INSERT INTO q VALUES (1), (2)",
      "CREATE TABLE r(id INTEGER PRIMARY KEY, q_id INTEGER REFERENCES q(id) ON DELETE CASCADE)",
      "INSERT INTO r VALUES (1, 1), (2, 2)",
    ]
    finish = ["SELECT changes(), total_changes()", "SELECT * FROM q ORDER BY id", "SELECT * FROM r ORDER BY id", "SELECT * FROM log ORDER BY x"]
    list = [] of TriggerScenario
    {"BEFORE", "AFTER"}.each do |time|
      list << TriggerScenario.new("a CASCADE delete runs the child's #{time} DELETE trigger with each step's own OR IGNORE",
        cascade + [
          "CREATE TRIGGER r_d #{time} DELETE ON r BEGIN INSERT OR IGNORE INTO log VALUES (1); INSERT INTO log VALUES (old.id + 1); END",
          "DELETE FROM q WHERE id = 1",
        ] + finish)
      list << TriggerScenario.new("a CASCADE delete runs the child's #{time} DELETE trigger with each step's own OR REPLACE",
        cascade + [
          "CREATE TRIGGER r_d #{time} DELETE ON r BEGIN INSERT OR REPLACE INTO log VALUES (1); INSERT INTO log VALUES (old.id + 5); END",
          "DELETE FROM q WHERE id = 2",
        ] + finish)
    end
    list
  end

  def self.list_of_foreign_key_scenarios : Array(TriggerScenario)
    list = [] of TriggerScenario
    {"CASCADE", "SET NULL", "SET DEFAULT"}.each do |action|
      list << TriggerScenario.new("UPDATE of a self-reference with ON UPDATE #{action}", self_reference("UPDATE", action) + [
        "UPDATE p SET id = id + 10, n = coalesce(parent, -1) WHERE id IN (1, 2)",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY id",
        "UPDATE p SET n = parent * 100 + n",
        "SELECT * FROM p ORDER BY id",
      ])
    end
    {"CASCADE", "SET DEFAULT"}.each do |action|
      list << TriggerScenario.new("UPDATE OR REPLACE of two rows of a self-reference with ON DELETE #{action}", self_reference("DELETE", action) + [
        "UPDATE OR REPLACE p SET id = CASE id WHEN 2 THEN 1 ELSE id END, n = coalesce(parent, -1) WHERE id IN (2, 4)",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY id",
        "DELETE FROM p WHERE id IN (1, 3) RETURNING id, parent, n",
        "SELECT * FROM p ORDER BY id",
      ])
    end
    {"CASCADE", "SET NULL", "SET DEFAULT", "NO ACTION"}.each do |action|
      list << TriggerScenario.new("UPDATE OR REPLACE of one row of a self-reference with ON DELETE #{action}", self_reference("DELETE", action) + [
        "UPDATE OR REPLACE p SET id = 1, n = coalesce(parent, -1) WHERE id = 2",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY id",
        "UPDATE OR REPLACE p SET id = 1 WHERE id = 3",
        "SELECT changes(), total_changes()",
        "SELECT * FROM p ORDER BY id",
      ])
      list << TriggerScenario.new("DELETE of rows that refer to themselves with ON DELETE #{action}", [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE q(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES q(id) ON DELETE #{action})",
        "INSERT INTO q VALUES (1, 1), (5, 5), (6, 5), (7, 6)",
        "DELETE FROM q WHERE id = 1",
        "SELECT changes(), total_changes()",
        "DELETE FROM q WHERE id IN (5, 6)",
        "SELECT changes(), total_changes()",
        "SELECT * FROM q ORDER BY id",
      ])
    end
    list.concat(list_of_replace_set_null_scenarios)
    list.concat(list_of_coded_set_null_scenarios)
    list.concat(list_of_cascade_policy_scenarios)
    list << TriggerScenario.new("UPDATE of a parent whose child table has ON UPDATE CASCADE", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE parent_rows(id INTEGER PRIMARY KEY, n INTEGER)",
      "CREATE TABLE child_rows(id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parent_rows(id) ON UPDATE CASCADE)",
      "INSERT INTO parent_rows VALUES (1, 0), (2, 0)",
      "INSERT INTO child_rows VALUES (1, 1), (2, 2)",
      "UPDATE parent_rows SET id = id + 10, n = (SELECT count(*) FROM child_rows WHERE parent_id > parent_rows.id)",
      "SELECT * FROM parent_rows ORDER BY id",
      "SELECT * FROM child_rows ORDER BY id",
    ])
    list
  end
end

describe "Grant::SQLiteEngine::Query writes that read their own table against C SQLite 3.51.0" do
  if SQLiteEngineReferenceLibrary.linked?
    list = SameTableReadsDifferentialFixture.list_of_returning_scenarios +
           SameTableReadsDifferentialFixture.list_of_returning_order_scenarios +
           SameTableReadsDifferentialFixture.list_of_upsert_scenarios +
           SameTableReadsDifferentialFixture.list_of_foreign_key_scenarios
    list_of_skips, list_of_matches = list.partition { |scenario| SameTableReadsDifferentialFixture.c_skips_a_check?(scenario) }
    list_of_skips.each do |scenario|
      it "refuses the orphan C stores: #{scenario.name}" do
        result = ReplaceDifferential.run(scenario.list_of_statements.reject(&.includes?("total_changes()")))
        result.difference.should be_nil
        result.list_of_named.uniq.should eq([ReplaceDifferential::Named::CKeptAnOrphan])
      end
    end
    list_of_matches.each do |scenario|
      it "matches C: #{scenario.name}" do
        report = TriggerReport.new
        work = File.join(Dir.tempdir, "grant-same-table-reads-#{Random::Secure.hex(6)}")
        begin
          TriggerDifferential.new(report, work).run(scenario)
        ensure
          FileUtils.rm_rf(work)
        end
        report.list_of_differences.should eq([] of String)
        report.list_of_unexpressed.should eq([] of String)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("matching C on writes that read their own table")
  end
end
