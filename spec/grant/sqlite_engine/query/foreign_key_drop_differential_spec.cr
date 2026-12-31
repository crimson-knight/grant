require "../../../support/sqlite_engine/foreign_key_differential"

describe "The implicit DELETE of DROP TABLE against C SQLite (#274)" do
  ForeignKeyDifferential.check("drops a parent with no usable key and keeps the child row", [
    "CREATE TABLE p(a, b)",
    "CREATE TABLE c(x REFERENCES p(b))",
    "INSERT INTO p VALUES (1, 2)",
    "INSERT INTO c VALUES (2)",
    "PRAGMA foreign_keys = ON",
    "DROP TABLE p",
    "SELECT name FROM sqlite_schema ORDER BY name",
    "SELECT * FROM c",
  ])

  ["", " UNIQUE"].each do |constraint|
    ForeignKeyDifferential.check("drops a parent with an empty child and b#{constraint}", [
      "CREATE TABLE p(a, b#{constraint})",
      "CREATE TABLE c(x REFERENCES p(b))",
      "INSERT INTO p VALUES (1, 2)",
      "PRAGMA foreign_keys = ON",
      "DROP TABLE p",
      "SELECT name FROM sqlite_schema ORDER BY name",
      "SELECT * FROM c",
    ])
  end

  ["2", "3"].each do |value|
    ForeignKeyDifferential.check("counts only new orphans of a valid key for child #{value}", [
      "CREATE TABLE p(a, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES p(b))",
      "INSERT INTO p VALUES (1, 2)",
      "INSERT INTO c VALUES (#{value})",
      "PRAGMA foreign_keys = ON",
      "DROP TABLE p",
      "SELECT name FROM sqlite_schema ORDER BY name",
      "SELECT * FROM p",
      "SELECT * FROM c",
    ])
  end

  ["CREATE TABLE p(a, b, UNIQUE(a, b))", "CREATE TABLE p(a, b, PRIMARY KEY(a, b)) WITHOUT ROWID"].each do |parent|
    ForeignKeyDifferential.check("skips SET NULL when REFERENCES repeats b and omits a for #{parent}", [
      parent,
      "CREATE TABLE c(x, g AS (x), FOREIGN KEY(g, x) REFERENCES p(b, b) ON DELETE SET NULL)",
      "INSERT INTO p VALUES (1, 2)",
      "PRAGMA foreign_keys = ON",
      "DROP TABLE p",
      "SELECT changes(), total_changes()",
      "SELECT name FROM sqlite_schema ORDER BY name",
      "SELECT * FROM c",
    ])
  end

  ForeignKeyDifferential.check("rolls back DROP for a valid sibling of a repeated parent column", [
    "CREATE TABLE p(a PRIMARY KEY, b, UNIQUE(a, b))",
    "CREATE TABLE c(x, g AS (x), FOREIGN KEY(g, x) REFERENCES p(b, b) ON DELETE SET NULL)",
    "CREATE TABLE d(x REFERENCES p(a))",
    "INSERT INTO p VALUES (1, 2)",
    "INSERT INTO d VALUES (1)",
    "PRAGMA foreign_keys = ON",
    "DROP TABLE p",
    "SELECT changes(), total_changes()",
    "SELECT name FROM sqlite_schema ORDER BY name",
    "SELECT * FROM p",
    "SELECT * FROM c",
    "SELECT * FROM d",
    "DELETE FROM p",
  ])

  ForeignKeyDifferential.check("skips only the unusable key during DROP and enforces its valid sibling", [
    "CREATE TABLE p(a PRIMARY KEY, b)",
    "CREATE TABLE valid(x REFERENCES p(a))",
    "CREATE TABLE invalid(x REFERENCES p(b) ON DELETE CASCADE)",
    "INSERT INTO p VALUES (1, 2)",
    "INSERT INTO valid VALUES (1)",
    "INSERT INTO invalid VALUES (2)",
    "PRAGMA foreign_keys = ON",
    "DELETE FROM p",
    "DROP TABLE p",
    "SELECT * FROM p",
    "SELECT * FROM valid",
    "SELECT * FROM invalid",
    "DELETE FROM valid",
    "DROP TABLE p",
    "SELECT name FROM sqlite_schema ORDER BY name",
    "SELECT * FROM invalid",
  ])
  # sqlite3FkLocateIndex pairs each term of UNIQUE(a, a) with the first
  # REFERENCES column named a, so the action assigns y alone and x's own
  # malformed key is never prepared. UNIQUE(a, b) makes x a target too.
  [{"UNIQUE(a, a)", true}, {"UNIQUE(a, a)", false}, {"UNIQUE(a, b)", true}].each do |index, stored_child|
    list_of_rows = stored_child ? ["INSERT INTO c VALUES (2, 1)"] : [] of String
    ForeignKeyDifferential.check("prepares DROP's SET NULL from the terms of #{index} with #{list_of_rows.size} child rows", [
      "CREATE TABLE p(a, b, #{index})",
      "CREATE TABLE c(x REFERENCES p(b), y, FOREIGN KEY(y, x) REFERENCES p(a, b) ON DELETE SET NULL)",
    ] + list_of_rows + [
      "PRAGMA foreign_keys = ON",
      "DELETE FROM p",
      "DROP TABLE p",
      "SELECT changes(), total_changes()",
      "SELECT name FROM sqlite_schema ORDER BY name",
      "SELECT * FROM c",
    ])
  end

  ForeignKeyDifferential.check("matches and writes only the child column each repeated index term pairs with", [
    "CREATE TABLE p(a, b, UNIQUE(a, a))",
    "CREATE TABLE c(x, y, FOREIGN KEY(y, x) REFERENCES p(a, b) ON DELETE SET NULL ON UPDATE CASCADE)",
    "INSERT INTO p VALUES (1, 9), (3, 9)",
    "INSERT INTO c VALUES (2, 1), (4, 3)",
    "PRAGMA foreign_keys = ON",
    "UPDATE p SET a = 7 WHERE a = 3",
    "SELECT changes(), total_changes()",
    "DELETE FROM p WHERE a = 1",
    "SELECT changes(), total_changes()",
    "INSERT INTO c VALUES (5, 8)",
    "SELECT * FROM c",
  ])
end

# The DROP deletes the rows of t one by one, and the actions of a deleted row
# change or delete rows of t that are still to come. Counting such a row with the
# key it had before took a violation off the count that was never on it.
describe "DROP TABLE of a table that refers to itself against C SQLite (#497, #355)" do
  look = ["SELECT * FROM t ORDER BY id", "SELECT * FROM c", "PRAGMA foreign_key_check"]
  {"immediate keys" => "", "deferred keys" => " DEFERRABLE INITIALLY DEFERRED"}.each do |keys, deferred|
    {"SET NULL", "SET DEFAULT", "CASCADE", "NO ACTION", "RESTRICT"}.each do |action|
      {"", " WITHOUT ROWID"}.each do |without_rowid|
        table = ->(name : String) { "CREATE TABLE #{name}(id INTEGER PRIMARY KEY, a UNIQUE, d DEFAULT 2 REFERENCES t(a) ON DELETE #{action}#{deferred})#{without_rowid}" }
        child = "CREATE TABLE c(x REFERENCES t(a)#{deferred})"
        rebuild = [table.call("t2"), "INSERT INTO t2 SELECT * FROM t", "DROP TABLE t", "ALTER TABLE t2 RENAME TO t", "COMMIT"]
        # A row that refers to an earlier one, to a later one, to itself.
        {"an earlier row" => "(1, 1, NULL), (2, 2, NULL), (3, 3, 1)", "a later row" => "(1, 1, 3), (2, 2, NULL), (3, 3, NULL)",
         "itself" => "(1, 1, 1), (2, 2, NULL)", "a chain" => "(1, 1, NULL), (2, 2, 1), (3, 3, 2)", "no row" => "(1, 1, NULL), (2, 2, NULL)"}.each do |refers, rows|
          start = ["PRAGMA foreign_keys = ON", table.call("t"), "INSERT INTO t VALUES #{rows}"]
          name = "ON DELETE #{action}#{without_rowid}, #{keys}, a row that refers to #{refers}"
          ForeignKeyDifferential.check("drops the table: #{name}", start + ["DROP TABLE t", "SELECT name FROM sqlite_schema ORDER BY name"])
          ForeignKeyDifferential.check("refuses a rebuild with a child in another table as C does: #{name}",
            start + [child, "INSERT INTO c VALUES (2)", "BEGIN", "PRAGMA defer_foreign_keys = ON"] + rebuild + look + ["ROLLBACK"] + look)
          ForeignKeyDifferential.check("keeps a violation that was open before the rebuild: #{name}",
            start + [child, "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO c VALUES (8)"] + rebuild + look + ["ROLLBACK"] + look)
          ForeignKeyDifferential.check("rebuilds without another table's child: #{name}",
            start + [child, "BEGIN", "PRAGMA defer_foreign_keys = ON"] + rebuild + look)
        end
      end
    end
  end

  # The two scripts of #497.
  ForeignKeyDifferential.check("refuses a rebuild that would set the copied references to NULL", [
    "PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, b UNIQUE, d REFERENCES t(b) ON DELETE SET NULL)",
    "CREATE TABLE c(x REFERENCES t(b))", "INSERT INTO t VALUES (1, 1, NULL), (2, 2, NULL), (3, 3, NULL)", "UPDATE t SET d = 1 WHERE id = 3",
    "INSERT INTO c VALUES (2)", "BEGIN", "PRAGMA defer_foreign_keys = ON",
    "CREATE TABLE t2(id INTEGER PRIMARY KEY, b UNIQUE, d REFERENCES t(b) ON DELETE SET NULL)", "INSERT INTO t2 SELECT * FROM t",
    "DROP TABLE t", "ALTER TABLE t2 RENAME TO t", "COMMIT", "SELECT id, b, d FROM t", "ROLLBACK", "SELECT id, b, d FROM t",
  ])

  ForeignKeyDifferential.check("refuses a rebuild after a row of another table was stored without its parent", [
    "PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED)",
    "CREATE TABLE c(x REFERENCES t(id) DEFERRABLE INITIALLY DEFERRED)", "INSERT INTO t VALUES (1, 1, NULL), (2, 2, NULL), (3, 3, 1)",
    "BEGIN", "INSERT INTO c VALUES (5)", "CREATE TABLE t2(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)",
    "INSERT INTO t2 SELECT * FROM t", "DROP TABLE t", "ALTER TABLE t2 RENAME TO t", "COMMIT", "PRAGMA foreign_key_check", "ROLLBACK",
    "SELECT * FROM t", "SELECT * FROM c",
  ])
end

# UNIQUE(a, a) pairs both of its terms with y, so x is no part of the key:
# a NULL in x leaves the key enforced, on the child's side as on the parent's.
describe "A child column no parent index term pairs with against C SQLite (#350)" do
  parent = "CREATE TABLE p(a, b, UNIQUE(a, a))"
  immediate_child = "CREATE TABLE c(x, y, FOREIGN KEY(y, x) REFERENCES p(a, b))"
  deferred_child = "CREATE TABLE c(x, y, FOREIGN KEY(y, x) REFERENCES p(a, b) DEFERRABLE INITIALLY DEFERRED)"
  list_of_first_rows = ["PRAGMA foreign_keys = ON", "INSERT INTO p VALUES (1, 9)", "INSERT INTO c VALUES (NULL, 1)"]

  {
    "commits after the parent and then its NULL child are deleted" => [
      "DELETE FROM p", "DELETE FROM c", "COMMIT", "SELECT count(*) FROM c", "SELECT count(*) FROM p",
    ],
    "commits after the parent of a NULL child is deleted and restored" => [
      "DELETE FROM p", "INSERT INTO p VALUES (1, 9)", "COMMIT", "SELECT * FROM c",
    ],
    "refuses COMMIT while a NULL child has lost its parent" => [
      "DELETE FROM p", "COMMIT", "SELECT count(*) FROM p",
    ],
    "commits a NULL child whose parent arrives later" => [
      "INSERT INTO c VALUES (NULL, 5)", "INSERT INTO p VALUES (5, 9)", "COMMIT", "SELECT * FROM c",
    ],
    "refuses COMMIT for a second orphan after a NULL child is repaired" => [
      "INSERT INTO c VALUES (NULL, 5)", "INSERT INTO c VALUES (3, 6)", "INSERT INTO p VALUES (5, 9)", "COMMIT", "SELECT * FROM c",
    ],
    "commits a child with no NULL whose parent arrives later" => [
      "INSERT INTO c VALUES (3, 6)", "INSERT INTO p VALUES (6, 9)", "COMMIT", "SELECT * FROM c",
    ],
    "refuses COMMIT after an UPDATE moves a NULL child to a missing parent" => [
      "UPDATE c SET y = 5", "COMMIT", "UPDATE c SET y = 1", "COMMIT", "SELECT * FROM c",
    ],
    "commits an orphan whose paired column becomes NULL" => [
      "INSERT INTO c VALUES (NULL, 5)", "UPDATE c SET y = NULL WHERE y = 5", "COMMIT", "SELECT * FROM c",
    ],
  }.each do |description, list_of_statements|
    ForeignKeyDifferential.check(description, [parent, deferred_child] + list_of_first_rows + ["BEGIN"] + list_of_statements)
  end

  ForeignKeyDifferential.check("refuses to delete the parent of a NULL child under an immediate key",
    [parent, immediate_child] + list_of_first_rows + ["DELETE FROM p", "SELECT count(*) FROM p"])

  ForeignKeyDifferential.check("refuses an immediate INSERT of a NULL child with no parent", [
    parent,
    immediate_child,
    "PRAGMA foreign_keys = ON",
    "INSERT INTO c VALUES (5, NULL)",
    "INSERT INTO c VALUES (NULL, 5)",
    "SELECT changes(), total_changes()",
    "SELECT * FROM c",
  ])

  ForeignKeyDifferential.check("reports a stored NULL child with no parent from foreign_key_check", [
    parent,
    immediate_child,
    "INSERT INTO c VALUES (NULL, 5), (5, NULL)",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_key_check(c)",
  ])

  ForeignKeyDifferential.check("skips a NULL in any child column when foreign_key_check finds no parent table", [
    "CREATE TABLE c(x, y, FOREIGN KEY(y, x) REFERENCES nosuch(a, b))",
    "INSERT INTO c VALUES (NULL, 5), (5, NULL), (5, 5)",
    "PRAGMA foreign_key_check",
  ])
end

# DROP TABLE lists the rows of a parent table and deletes them one by one. The
# action of one row can delete or change a later one, which refers to it.
describe "DROP TABLE of a table that refers to itself against C SQLite (item 3 of #355)" do
  on = "PRAGMA foreign_keys = ON"
  left = ["SELECT changes(), total_changes()", "SELECT x FROM log ORDER BY rowid", "SELECT name FROM sqlite_schema ORDER BY name", "PRAGMA foreign_key_check"]
  log = ["CREATE TABLE log(x)",
         "CREATE TRIGGER pd AFTER DELETE ON p BEGIN INSERT INTO log VALUES ('p-' || old.a); END",
         "CREATE TRIGGER pu AFTER UPDATE ON p BEGIN INSERT INTO log VALUES ('p' || old.a || quote(new.x)); END"]
  # Two levels deep: 1 <- 2 <- 3, two rows under 1, and one that is its own parent.
  rows = "INSERT INTO p VALUES (1, NULL), (2, 1), (3, 2), (4, 1), (5, 5)"

  {"a rowid table" => "a UNIQUE, x DEFAULT NULL %s)", "a WITHOUT ROWID table" => "a PRIMARY KEY, x DEFAULT NULL %s) WITHOUT ROWID"}.each do |name, columns|
    {"", "CREATE INDEX px ON p(x)"}.each do |index|
      ["CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT", "NO ACTION"].each do |action|
        {"", " DEFERRABLE INITIALLY DEFERRED"}.each do |deferred|
          table = ["CREATE TABLE p(#{columns % "REFERENCES p(a) ON DELETE #{action}#{deferred}"}"]
          table << index unless index.empty?
          ForeignKeyDifferential.check_each("drops #{name}#{index.empty? ? "" : " with an index on the child column"} under #{action}#{deferred}", [
            table + log + [on, rows, "DROP TABLE p"] + left,
            table + log + [on, rows, "PRAGMA recursive_triggers = ON", "DROP TABLE p"] + left,
            table + log + [on, rows, "BEGIN", "DROP TABLE p"] + left + ["ROLLBACK", "SELECT * FROM p ORDER BY a"] + left,
            # The children come before their parents.
            table + log + [on, "INSERT INTO p VALUES (1, 2), (2, 3), (3, NULL)", "DROP TABLE p"] + left,
          ])
        end
      end
    end
  end

  # One row past the last child: nothing refers to any row.
  ForeignKeyDifferential.check("drops one with rows that have no parent and no child", [
    "CREATE TABLE p(a UNIQUE, x REFERENCES p(a) ON DELETE CASCADE)", on, "INSERT INTO p VALUES (1, NULL), (2, NULL)", "DROP TABLE p",
    "SELECT changes(), total_changes()", "SELECT name FROM sqlite_schema",
  ])

  ForeignKeyDifferential.check("refuses it while a row of another table refers to a row the cascade deletes", [
    "CREATE TABLE p(a UNIQUE, x REFERENCES p(a) ON DELETE CASCADE)", "CREATE TABLE c(y REFERENCES p(a))", on,
    "INSERT INTO p VALUES (1, NULL), (2, 1), (3, 2)", "INSERT INTO c VALUES (3)", "DROP TABLE p", "SELECT changes(), total_changes()",
    "SELECT * FROM p", "SELECT * FROM c", "DELETE FROM c", "DROP TABLE p", "SELECT name FROM sqlite_schema",
  ])
end

describe "The audit row of a DROP TABLE against C SQLite (#465)" do
  parent = ["PRAGMA foreign_keys = 1", "CREATE TABLE t(a INTEGER PRIMARY KEY, b)", "INSERT INTO t VALUES (1, 1)", "CREATE TABLE log(z)"]
  child = "CREATE TABLE k(x REFERENCES t(a) ON DELETE CASCADE)"
  audit = "CREATE TRIGGER g AFTER DELETE ON k BEGIN INSERT INTO log VALUES (old.x); END"
  setup = parent + [child, "INSERT INTO k VALUES (1)", audit]
  drop = ["DROP TABLE t", "SELECT * FROM log", "SELECT changes(), total_changes()", "SELECT * FROM k"]

  ForeignKeyDifferential.check("logs the deleted key and counts all three writes", setup + drop)
  ForeignKeyDifferential.check("restores both tables and removes the audit row on rollback",
    setup + ["BEGIN"] + drop + ["ROLLBACK", "SELECT * FROM t", "SELECT * FROM k", "SELECT * FROM log"])
  ForeignKeyDifferential.check("keeps the child without logging when keys are off", setup + ["PRAGMA foreign_keys = OFF"] + drop)
  ForeignKeyDifferential.check("refuses an empty child whose audit table is missing",
    parent + [child, "CREATE TRIGGER g AFTER DELETE ON k BEGIN INSERT INTO gone VALUES (old.x); END"] + drop + ["SELECT * FROM t"])
  ForeignKeyDifferential.check("keeps both rows when RESTRICT stops the drop",
    parent + ["CREATE TABLE k(x REFERENCES t(a) ON DELETE RESTRICT)", "INSERT INTO k VALUES (1)", audit] + drop + ["SELECT * FROM t"])
end

describe "The triggers of the child tables of a dropped table against C SQLite (item 3 of #355)" do
  on = "PRAGMA foreign_keys = ON"
  left = ["SELECT changes(), total_changes()", "SELECT x FROM log ORDER BY rowid", "SELECT * FROM c ORDER BY 1", "SELECT * FROM g ORDER BY 1",
          "SELECT name FROM sqlite_schema ORDER BY name"]

  ["CASCADE", "SET NULL", "SET DEFAULT"].each do |action|
    tables = ["CREATE TABLE log(x)", "CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(b UNIQUE, y REFERENCES p(a) ON DELETE #{action})",
              "CREATE TABLE g(z REFERENCES c(b) ON DELETE #{action})",
              "CREATE TRIGGER pd AFTER DELETE ON p BEGIN INSERT INTO log VALUES ('p-' || old.a); END"]
    triggers = ["BEFORE", "AFTER"].flat_map do |time|
      ["CREATE TRIGGER cd#{time} #{time} DELETE ON c BEGIN INSERT INTO log VALUES ('#{time} c-' || old.b); END",
       "CREATE TRIGGER cu#{time} #{time} UPDATE ON c BEGIN INSERT INTO log VALUES ('#{time} c' || old.b); END",
       "CREATE TRIGGER gd#{time} #{time} DELETE ON g BEGIN INSERT INTO log VALUES ('#{time} g-' || old.z); END"]
    end
    rows = [on, "INSERT INTO p VALUES (1), (2), (3)", "INSERT INTO c VALUES (10, 1), (11, 1), (12, 2), (13, NULL)", "INSERT INTO g VALUES (10), (12), (13)"]

    ForeignKeyDifferential.check("fire once for each row that #{action} changes, two levels deep, and the table's own do not",
      tables + triggers + rows + ["DROP TABLE p"] + left)

    ["ABORT", "FAIL", "IGNORE"].each do |kind|
      raises = "CREATE TRIGGER r BEFORE #{action == "CASCADE" ? "DELETE" : "UPDATE"} ON c WHEN old.b = 12 BEGIN SELECT RAISE(#{kind}#{kind == "IGNORE" ? "" : ", 'no'"}); END"
      ForeignKeyDifferential.check("can stop #{action} with RAISE(#{kind})", tables + [raises] + rows + ["DROP TABLE p"] + left)
    end
  end

  ForeignKeyDifferential.check("end the open transaction with RAISE(ROLLBACK)", [
    "CREATE TABLE log(x)", "CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(b UNIQUE, y REFERENCES p(a) ON DELETE CASCADE)", "CREATE TABLE g(z)",
    "CREATE TRIGGER r AFTER DELETE ON c WHEN old.b = 11 BEGIN SELECT RAISE(ROLLBACK, 'no'); END", on, "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (10, 1), (11, 2)",
    "BEGIN", "INSERT INTO g VALUES (7)", "DROP TABLE p",
  ] + left + ["COMMIT"])

  # The rows that a trigger step writes wait like any other for the COMMIT.
  {"INSERT INTO c VALUES (20, 9)", "INSERT INTO p VALUES (9)"}.each do |step|
    ForeignKeyDifferential.check("leave the COMMIT to judge what #{step} wrote under a deferred key", [
      "CREATE TABLE log(x)", "CREATE TABLE p(a INTEGER PRIMARY KEY)", "CREATE TABLE g(z)",
      "CREATE TABLE c(b UNIQUE, y REFERENCES p(a) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED)",
      "CREATE TRIGGER r AFTER DELETE ON c WHEN old.b = 10 BEGIN #{step}; END", on, "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (10, 1), (11, 2)",
      "BEGIN", "DROP TABLE p",
    ] + left + ["COMMIT", "ROLLBACK"] + left)
  end

  ForeignKeyDifferential.check("have their work undone by ROLLBACK TO", [
    "CREATE TABLE log(x)", "CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(b UNIQUE, y REFERENCES p(a) ON DELETE SET NULL)", "CREATE TABLE g(z)",
    "CREATE TRIGGER r AFTER UPDATE ON c BEGIN INSERT INTO log VALUES (old.y); END", on, "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (10, 1), (11, 2)",
    "SAVEPOINT s", "DROP TABLE p",
  ] + left + ["ROLLBACK TO s"] + left + ["DROP TABLE p", "RELEASE s"] + left)
end

# A row counts as it is deleted, before the actions run for it, and the rows of an
# action count when the action ends (OP_Delete, OP_ResetCount). A trigger that
# raises stops the action at its second row, so the first of them never counts.
describe "The counts of a statement that a child's trigger stops, against C SQLite (#465)" do
  tables = ["CREATE TABLE log(x)", "CREATE TABLE p(a INTEGER PRIMARY KEY)",
            "CREATE TABLE c(b UNIQUE, y REFERENCES p(a) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED)", "PRAGMA foreign_keys = ON",
            "INSERT INTO p VALUES (1), (2), (3)", "INSERT INTO c VALUES (10, 1), (11, 2), (12, 2), (13, 3)"]
  after = ["SELECT changes(), total_changes()", "SELECT * FROM c ORDER BY 1", "ROLLBACK", "SELECT changes(), total_changes()", "SELECT * FROM p"]

  ["DROP TABLE p", "DELETE FROM p"].each do |statement|
    {"RAISE(ABORT, 'no')", "RAISE(FAIL, 'no')", "RAISE(ROLLBACK, 'no')", "RAISE(IGNORE)"}.each do |raises|
      ForeignKeyDifferential.check_each("are C's for #{statement} with #{raises}", ["BEFORE", "AFTER"].map do |time|
        trigger = "CREATE TRIGGER r #{time} DELETE ON c WHEN old.b = 12 BEGIN INSERT INTO log VALUES (total_changes()); SELECT #{raises}; END"
        tables + [trigger, "BEGIN", statement, "SELECT * FROM log"] + after
      end)
    end
  end
end

# C codes the actions, and the triggers of their tables, while it prepares the
# DROP. A trigger that cannot compile refuses it before the first row goes, so
# changes() and total_changes() keep their values. Each script runs without a
# row, with a row of p alone, and with a row of c that refers to it.
describe "A trigger that cannot compile, below a DROP TABLE, against C SQLite (#465)" do
  on = "PRAGMA foreign_keys = ON"
  p = "CREATE TABLE p(a INTEGER PRIMARY KEY)"
  cascade = "CREATE TABLE c(k UNIQUE, y REFERENCES p(a) ON DELETE CASCADE)"
  set_null = "CREATE TABLE c(k UNIQUE, y REFERENCES p(a) ON DELETE SET NULL)"
  broken = ->(name : String, event : String) { "CREATE TRIGGER #{name}_broken AFTER #{event} BEGIN INSERT INTO gone_#{name} VALUES (1); END" }
  # p2 is another parent, which the steps of c's trigger write to.
  second = [p, cascade, "CREATE TABLE p2(a INTEGER PRIMARY KEY, b)", "CREATE TABLE c2(y REFERENCES p2(a) ON DELETE CASCADE ON UPDATE CASCADE)", "INSERT INTO p2 VALUES (1, 1), (2, 2)"]
  step = ->(sql : String) { "CREATE TRIGGER s AFTER DELETE ON c BEGIN #{sql}; END" }
  # A REPLACE into p3 can fire p3's DELETE trigger, with recursive_triggers on.
  # A body takes the OR clause of the statement that fires it, so the trigger x
  # of p2 replaces in p3 only below a REPLACE.
  third = second + ["CREATE TABLE p3(a INTEGER PRIMARY KEY)", broken.call("p3", "DELETE ON p3")]
  x = ->(event : String, sql : String) { "CREATE TRIGGER x #{event} ON p2 BEGIN #{sql} INTO p3 VALUES (1); END" }
  upsert = "INSERT INTO p2 VALUES (1, 5) ON CONFLICT (a) DO UPDATE SET"

  {
    "DELETE, under CASCADE"                                      => [p, cascade, broken.call("c", "DELETE ON c")],
    "DELETE, under CASCADE, BEFORE the row goes"                 => [p, cascade, "CREATE TRIGGER r BEFORE DELETE ON c BEGIN INSERT INTO gone VALUES (1); END"],
    "DELETE, in a WHEN that names a missing column"              => [p, cascade, "CREATE TRIGGER r AFTER DELETE ON c WHEN old.nope = 1 BEGIN SELECT 1; END"],
    "DELETE, a TEMP trigger"                                     => [p, cascade, "CREATE TEMP TRIGGER r AFTER DELETE ON main.c BEGIN INSERT INTO gone VALUES (1); END"],
    "UPDATE, under CASCADE, where none fires"                    => [p, cascade, broken.call("c", "UPDATE ON c")],
    "UPDATE, under SET NULL"                                     => [p, set_null, broken.call("c", "UPDATE ON c")],
    "UPDATE OF the key, under SET NULL"                          => [p, set_null, broken.call("c", "UPDATE OF y ON c")],
    "UPDATE OF another column, where none fires"                 => [p, set_null, broken.call("c", "UPDATE OF k ON c")],
    "DELETE, under SET NULL, where none fires"                   => [p, set_null, broken.call("c", "DELETE ON c")],
    "UPDATE OF the key, under SET DEFAULT"                       => [p, "CREATE TABLE c(k UNIQUE, y DEFAULT 5 REFERENCES p(a) ON DELETE SET DEFAULT)", broken.call("c", "UPDATE OF y ON c")],
    "both events, under RESTRICT, which changes no row"          => [p, "CREATE TABLE c(k UNIQUE, y REFERENCES p(a) ON DELETE RESTRICT)", broken.call("c", "UPDATE ON c"), "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO gone VALUES (1); END"],
    "both events, under NO ACTION"                               => [p, "CREATE TABLE c(k UNIQUE, y REFERENCES p(a))", broken.call("c", "UPDATE ON c"), "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO gone VALUES (1); END"],
    "DELETE on the dropped table itself"                         => [p, cascade, broken.call("p", "DELETE ON p")],
    "DELETE on the grandchild"                                   => [p, cascade, "CREATE TABLE g(z REFERENCES c(k) ON DELETE CASCADE)", broken.call("g", "DELETE ON g")],
    "DELETE on a table that a step deletes from"                 => second + [broken.call("p2", "DELETE ON p2"), step.call("DELETE FROM p2")],
    "DELETE on the child of a table a step deletes from"         => second + [broken.call("c2", "DELETE ON c2"), step.call("DELETE FROM p2 WHERE a = 9")],
    "UPDATE on the child of a table a step updates"              => second + [broken.call("c2", "UPDATE ON c2"), step.call("UPDATE p2 SET a = a + 10")],
    "UPDATE on the child, where the step leaves the key"         => second + [broken.call("c2", "UPDATE ON c2"), step.call("UPDATE p2 SET b = 3")],
    "DELETE on the child of a table a step replaces in"          => second + [broken.call("c2", "DELETE ON c2"), step.call("REPLACE INTO p2 VALUES (1, 5)")],
    "UPDATE on the child of a table a step upserts"              => second + [broken.call("c2", "UPDATE ON c2"), step.call("INSERT INTO p2 VALUES (1, 5) ON CONFLICT (a) DO UPDATE SET a = 7")],
    "INSERT on a table that a step inserts into"                 => second + [broken.call("p2", "INSERT ON p2"), step.call("INSERT INTO p2 VALUES (6, 6)")],
    "DELETE on a table a step replaces in"                       => second + [broken.call("p2", "DELETE ON p2"), step.call("REPLACE INTO p2 VALUES (1, 5)")],
    "none, while two triggers fire each other"                   => second + [step.call("DELETE FROM c2"), "CREATE TRIGGER back AFTER DELETE ON c2 BEGIN DELETE FROM c; END"],
    "UPDATE OF a key that a step sets by the name rowid"         => second + [broken.call("p2", "UPDATE OF a ON p2"), step.call("UPDATE p2 SET rowid = rowid + 5")],
    "DELETE below a REPLACE that a trigger of SET NULL makes"    => [p, set_null, "CREATE TABLE p3(a INTEGER PRIMARY KEY)", broken.call("p3", "DELETE ON p3"), "CREATE TRIGGER s AFTER UPDATE ON c BEGIN REPLACE INTO p3 VALUES (1); END"],
    "DELETE below a REPLACE that a trigger of CASCADE makes"     => third + [step.call("REPLACE INTO p3 VALUES (1)")],
    "DELETE below a REPLACE that a trigger of a DO UPDATE makes" => third + [x.call("AFTER UPDATE", "REPLACE"), step.call("#{upsert} b = 3")],
    "DELETE below a REPLACE that a trigger of an UPDATE makes"   => third + [x.call("AFTER UPDATE", "REPLACE"), step.call("UPDATE p2 SET b = 3")],
    "DELETE below an INSERT that takes the REPLACE of its step"  => third + [x.call("AFTER DELETE", "INSERT"), step.call("REPLACE INTO p2 VALUES (1, 5)")],
    "DELETE below an INSERT that a DELETE makes"                 => third + [x.call("AFTER DELETE", "INSERT"), step.call("DELETE FROM p2")],
  }.each do |event, tables|
    [on, "#{on}; PRAGMA recursive_triggers = ON"].each do |settings|
      list_of_settings = settings.split("; ")
      ForeignKeyDifferential.check_each("for #{event}#{list_of_settings.size == 2 ? ", with recursive_triggers" : ""}", [
        [] of String, ["INSERT INTO p VALUES (1), (2)"], ["INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (10, 1), (11, NULL)"],
      ].map do |rows|
        tables + list_of_settings + rows + ["DROP TABLE p", "SELECT name FROM sqlite_schema ORDER BY name", "SELECT * FROM c"]
      end)
    end
  end

  {"CASCADE", "SET NULL"}.each do |action|
    {"DELETE", "UPDATE"}.each do |event|
      ForeignKeyDifferential.check("for #{event} on the dropped table, which refers to itself with #{action}", [
        "CREATE TABLE p(a INTEGER PRIMARY KEY, y REFERENCES p(a) ON DELETE #{action})", broken.call("p", "#{event} ON p"), on,
        "INSERT INTO p VALUES (1, NULL)", "DROP TABLE p", "SELECT name FROM sqlite_schema",
      ])
    end
  end

  # An error of the program itself is reported before one of a program below it.
  {
    "the child's before the grandchild's"                          => [p, cascade, "CREATE TABLE g(z REFERENCES c(k) ON DELETE CASCADE)", broken.call("g", "DELETE ON g"), broken.call("c", "DELETE ON c")],
    "a key of the child before its trigger"                        => [p, "CREATE TABLE n(a)", "CREATE TABLE c(k REFERENCES n(a), y REFERENCES p(a) ON DELETE CASCADE)", broken.call("c", "DELETE ON c")],
    "a key of the grandchild before a child trigger"               => [p, set_null, "CREATE TABLE g(z REFERENCES c(y) ON UPDATE CASCADE)", broken.call("c", "UPDATE ON c")],
    "a step's table before the child of that table"                => second + [broken.call("p2", "DELETE ON p2"), broken.call("c2", "DELETE ON c2"), step.call("DELETE FROM p2")],
    "a BEFORE INSERT trigger before the child of the replaced row" => third + [broken.call("c2", "DELETE ON c2"), x.call("BEFORE INSERT", "INSERT"), step.call("REPLACE INTO p2 VALUES (1, 5)")],
    "a BEFORE UPDATE trigger before the child of the replaced row" => third + [broken.call("c2", "DELETE ON c2"), x.call("BEFORE UPDATE", "INSERT"), step.call("UPDATE OR REPLACE p2 SET a = 2")],
    "the child of an upsert before an AFTER INSERT trigger"        => second + [broken.call("c2", "UPDATE ON c2"), broken.call("p2", "INSERT ON p2"), step.call("#{upsert} a = 3")],
    "a BEFORE INSERT trigger before the child of an upsert"        => second + [broken.call("c2", "UPDATE ON c2"), "CREATE TRIGGER x BEFORE INSERT ON p2 BEGIN INSERT INTO gone VALUES (1); END", step.call("#{upsert} a = 3")],
    "the newest child's of two"                                    => [p, cascade, "CREATE TABLE d(y REFERENCES p(a) ON DELETE CASCADE)", broken.call("c", "DELETE ON c"), broken.call("d", "DELETE ON d")],
    "the newest trigger's of two"                                  => [p, cascade, broken.call("c", "DELETE ON c"), "CREATE TRIGGER r BEFORE DELETE ON c BEGIN INSERT INTO gone VALUES (1); END"],
  }.each do |order, tables|
    ForeignKeyDifferential.check_each("reports #{order}", ["OFF", "ON"].map do |recursive|
      tables + [on, "PRAGMA recursive_triggers = #{recursive}", "INSERT INTO p VALUES (1)", "DROP TABLE p", "SELECT * FROM p"]
    end)
  end

  ForeignKeyDifferential.check("refuses it in a transaction, which goes on", [
    p, cascade, broken.call("c", "DELETE ON c"), on, "INSERT INTO p VALUES (1)", "INSERT INTO c VALUES (10, 1)", "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO p VALUES (2)",
    "DROP TABLE IF EXISTS p", "INSERT INTO p VALUES (3)", "SAVEPOINT s", "DROP TABLE p", "RELEASE s", "COMMIT", "SELECT * FROM p", "SELECT * FROM c",
  ])

  ForeignKeyDifferential.check("lets it through once the table is there, and refuses it again once it is gone", [
    p, cascade, broken.call("c", "DELETE ON c"), on, "INSERT INTO p VALUES (1)", "INSERT INTO c VALUES (10, 1)", "DROP TABLE p", "CREATE TABLE gone_c(x)", "BEGIN", "DROP TABLE p",
    "SELECT * FROM gone_c", "ROLLBACK", "DROP TABLE gone_c", "DROP TABLE p", "DROP TRIGGER c_broken", "DROP TABLE p", "SELECT name FROM sqlite_schema ORDER BY name",
  ])

  ForeignKeyDifferential.check("lets it through with foreign_keys off", [p, cascade, broken.call("c", "DELETE ON c"), "INSERT INTO p VALUES (1)", "INSERT INTO c VALUES (10, 1)", "DROP TABLE p", "SELECT * FROM c"])

  ForeignKeyDifferential.check("reports a generated child column that an action cannot set", [
    p, "CREATE TABLE c(k, y AS (k) STORED REFERENCES p(a) ON DELETE SET NULL)", broken.call("c", "UPDATE ON c"), on, "INSERT INTO p VALUES (1)", "DROP TABLE p", "SELECT * FROM p",
  ])
end

# With foreign_keys on, DROP TABLE runs a hidden DELETE of the rows, and changes()
# counts it: always for a table a foreign key refers to, and for a table with a
# deferred key only while a row of any table waits for its parent
# (sqlite3FkDropTable, OP_FkIfZero). TriggerDifferential compares changes() and
# total_changes() after every statement.
describe "changes() after DROP TABLE against C SQLite" do
  on = "PRAGMA foreign_keys = ON"
  put_off = "PRAGMA defer_foreign_keys = ON"
  deferred = " DEFERRABLE INITIALLY DEFERRED"
  # w holds the row that waits. The trigger of other logs both counts as a
  # statement after the DROP sees them.
  tables = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE w(x REFERENCES p(id)#{deferred})", "CREATE TABLE log(a, b)", "CREATE TABLE other(z)",
            "CREATE TRIGGER o AFTER INSERT ON other BEGIN INSERT INTO log VALUES (changes(), total_changes()); END", "INSERT INTO p VALUES (1), (2), (3)"]
  after = ["SELECT changes(), total_changes()", "CREATE TABLE later(q)", "SELECT changes(), total_changes()", "INSERT INTO other VALUES (1)", "SELECT * FROM log",
           "UPDATE other SET z = 2", "SELECT changes(), total_changes()"]

  dropped = {
    "a parent"                                   => ["CREATE TABLE d(a UNIQUE)", "CREATE TABLE k(y REFERENCES d(a) ON DELETE CASCADE)", "INSERT INTO d VALUES (1), (2)", "INSERT INTO k VALUES (1)"],
    "a parent without a child row"               => ["CREATE TABLE d(a UNIQUE)", "CREATE TABLE k(y REFERENCES d(a))", "INSERT INTO d VALUES (1), (2)"],
    "a child with a deferred key"                => ["CREATE TABLE d(a, x REFERENCES p(id)#{deferred})", "INSERT INTO d VALUES (1, 1), (2, 2)"],
    "a child with an immediate key"              => ["CREATE TABLE d(a, x REFERENCES p(id))", "INSERT INTO d VALUES (1, 1), (2, 2)"],
    "a child with a deferred and another key"    => ["CREATE TABLE d(a REFERENCES p(id), x REFERENCES p(id)#{deferred})", "INSERT INTO d VALUES (1, 1), (2, 2)"],
    "a child WITHOUT ROWID with a deferred key"  => ["CREATE TABLE d(a PRIMARY KEY, x REFERENCES p(id)#{deferred}) WITHOUT ROWID", "INSERT INTO d VALUES (1, 1), (2, 2)"],
    "a table that refers to itself"              => ["CREATE TABLE d(a UNIQUE, x REFERENCES d(a) ON DELETE SET NULL#{deferred})", "INSERT INTO d VALUES (1, NULL), (2, 1)"],
    "a table without a foreign key"              => ["CREATE TABLE d(a)", "INSERT INTO d VALUES (1), (2)"],
    "an empty parent"                            => ["CREATE TABLE d(a UNIQUE)", "CREATE TABLE k(y REFERENCES d(a))"],
    "an empty child"                             => ["CREATE TABLE d(a, x REFERENCES p(id)#{deferred})"],
    "a child with an old row without its parent" => ["CREATE TABLE d(a, x REFERENCES p(id)#{deferred})", "INSERT INTO d VALUES (1, 77), (2, 2)"],
  }
  before = {
    "outside a transaction"                      => [] of String,
    "in a transaction where no row waits"        => ["BEGIN", "INSERT INTO other VALUES (0)"],
    "while a row of another table waits"         => ["BEGIN", "INSERT INTO w VALUES (9)"],
    "after the parent of the waiting row came"   => ["BEGIN", "INSERT INTO w VALUES (9)", "INSERT INTO p VALUES (9)"],
    "after the waiting row went"                 => ["BEGIN", "INSERT INTO w VALUES (9)", "DELETE FROM w"],
    "after a COMMIT the waiting row refused"     => ["BEGIN", "INSERT INTO w VALUES (9)", "COMMIT"],
    "while a row waits under defer_foreign_keys" => ["BEGIN", put_off, "INSERT INTO w VALUES (9)"],
    "with defer_foreign_keys and no waiting row" => ["BEGIN", put_off],
    "with a waiting row and foreign_keys off"    => ["BEGIN", "INSERT INTO w VALUES (9)", "ROLLBACK", "PRAGMA foreign_keys = OFF"],
  }
  dropped.each do |table, statements|
    ForeignKeyDifferential.check_each("counts the rows of #{table} as C does", before.values.map do |start|
      tables + statements + [on] + start + ["DROP TABLE d"] + after + ["ROLLBACK", "SELECT changes(), total_changes()"]
    end)
  end

  waits = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE w(d REFERENCES p(id)#{deferred})", "CREATE TABLE z(a REFERENCES p(id)#{deferred})"]
  counts = "SELECT changes(), total_changes()"
  ForeignKeyDifferential.check("counts rows whose reference is NULL while a row of another table waits",
    waits + ["INSERT INTO z VALUES (NULL), (NULL)", on, "BEGIN", "INSERT INTO w VALUES (5)", counts, "DROP TABLE z", counts])
  ForeignKeyDifferential.check("counts none when the other table's reference is NULL, so no row waits",
    waits + ["INSERT INTO z VALUES (NULL), (NULL)", on, "BEGIN", "INSERT INTO w VALUES (NULL)", counts, "DROP TABLE z", counts])
  ForeignKeyDifferential.check("counts the rows that wait in the dropped table itself, and the COMMIT succeeds",
    waits + [on, "BEGIN", "INSERT INTO z VALUES (5), (6), (7)", "DROP TABLE z", counts, "COMMIT", counts, "PRAGMA foreign_key_check"])

  {"", deferred}.each do |clause|
    children = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id)#{clause})", "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1), (2), (NULL)"]
    ForeignKeyDifferential.check("drops a parent and then its child in one transaction#{clause}",
      children + [on, "BEGIN", put_off, "DROP TABLE p", counts, "DROP TABLE c", counts, "COMMIT", counts, "SELECT name FROM sqlite_schema"])
    ForeignKeyDifferential.check("drops a child and then its parent in one transaction#{clause}",
      children + [on, "BEGIN", put_off, "DROP TABLE c", counts, "DROP TABLE p", counts, "COMMIT", counts, "SELECT name FROM sqlite_schema"])
  end
end
