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

describe "The triggers of the actions a DROP TABLE runs against C SQLite (#465)" do
  after = ["SELECT changes(), total_changes()", "SELECT * FROM log", "SELECT name FROM sqlite_schema ORDER BY name", "SELECT * FROM k"]
  parent = ["PRAGMA foreign_keys = ON", "CREATE TABLE log(z)", "CREATE TABLE p(a INTEGER PRIMARY KEY, b)", "INSERT INTO p VALUES (1, 1), (2, 2)"]

  {"CASCADE" => "DELETE", "SET NULL" => "UPDATE", "SET DEFAULT" => "UPDATE"}.each do |action, event|
    {"BEFORE", "AFTER"}.each do |time|
      ForeignKeyDifferential.check("fires #{time} #{event} of ON DELETE #{action}", parent + [
        "CREATE TABLE k(x DEFAULT NULL REFERENCES p(a) ON DELETE #{action})", "INSERT INTO k VALUES (1), (1), (2)",
        "CREATE TRIGGER g #{time} #{event} ON k BEGIN INSERT INTO log VALUES (old.x); END", "DROP TABLE p",
      ] + after)
    end

    ForeignKeyDifferential.check("refuses a DROP whose ON DELETE #{action} fires a trigger that does not compile", parent + [
      "CREATE TABLE k(x DEFAULT NULL REFERENCES p(a) ON DELETE #{action})", "INSERT INTO k VALUES (1)",
      "CREATE TRIGGER g AFTER #{event} ON k BEGIN INSERT INTO gone VALUES (old.x); END", "DROP TABLE p", "SELECT * FROM p",
      "CREATE TABLE gone(z)", "DROP TABLE p", "SELECT * FROM gone",
    ] + after)
  end

  cascade = parent + ["CREATE TABLE k(x REFERENCES p(a) ON DELETE CASCADE)", "INSERT INTO k VALUES (1), (2)"]
  ForeignKeyDifferential.check("at the boundary: refuses it with no row in either table", cascade + [
    "DELETE FROM p", "CREATE TRIGGER g AFTER DELETE ON k BEGIN INSERT INTO gone VALUES (1); END", "DROP TABLE p", "SELECT * FROM p",
  ] + after)
  ForeignKeyDifferential.check("just past the boundary: drops with foreign keys off and fires nothing", cascade + [
    "PRAGMA foreign_keys = OFF", "CREATE TRIGGER g AFTER DELETE ON k BEGIN INSERT INTO gone VALUES (1); END", "DROP TABLE p",
  ] + after)
  ForeignKeyDifferential.check("neither fires nor compiles the dropped table's own triggers", cascade + [
    "CREATE TRIGGER own AFTER DELETE ON p BEGIN INSERT INTO log VALUES ('own'); END", "CREATE TRIGGER bad BEFORE DELETE ON p BEGIN INSERT INTO gone VALUES (1); END", "DROP TABLE p",
  ] + after)
  ForeignKeyDifferential.check("fires them for the rows an action deletes from the table itself", [
    "PRAGMA foreign_keys = ON", "CREATE TABLE log(z)", "CREATE TABLE k(x)", "CREATE TABLE p(a INTEGER PRIMARY KEY, b REFERENCES p(a) ON DELETE CASCADE)",
    "INSERT INTO p VALUES (1, 1), (2, 1), (3, 2), (4, NULL)", "CREATE TRIGGER own AFTER DELETE ON p BEGIN INSERT INTO log VALUES (old.a); END", "DROP TABLE p",
  ] + after)
  ForeignKeyDifferential.check("fires those of a second level of actions", cascade + [
    "CREATE TABLE m(a INTEGER PRIMARY KEY REFERENCES p(a) ON DELETE CASCADE)", "CREATE TABLE n(y REFERENCES m(a) ON DELETE SET NULL)", "INSERT INTO m VALUES (1), (2)", "INSERT INTO n VALUES (1), (2)",
    "CREATE TRIGGER g AFTER UPDATE ON n BEGIN INSERT INTO log VALUES ('n' || old.y); END", "CREATE TRIGGER h AFTER DELETE ON m BEGIN INSERT INTO log VALUES ('m' || old.a); END", "DROP TABLE p",
  ] + after)
  ForeignKeyDifferential.check("lets a trigger write and delete rows of the dropped table", cascade + [
    "CREATE TRIGGER g AFTER DELETE ON k WHEN old.x = 1 BEGIN DELETE FROM p WHERE a = 2; INSERT INTO p VALUES (9, 9); INSERT INTO log SELECT a FROM p; END", "DROP TABLE p",
  ] + after)
  {"ABORT", "FAIL", "ROLLBACK"}.each do |action|
    ForeignKeyDifferential.check("ends the DROP on a RAISE(#{action}) of such a trigger", cascade + [
      "BEGIN", "INSERT INTO log VALUES ('before')", "CREATE TRIGGER g AFTER DELETE ON k WHEN old.x = 2 BEGIN SELECT RAISE(#{action}, 'no'); END", "DROP TABLE p", "SELECT * FROM p",
    ] + after)
    ForeignKeyDifferential.check("counts the deleted parents on a RAISE(#{action}) in a DELETE", cascade + [
      "CREATE TRIGGER g AFTER DELETE ON k WHEN old.x = 2 BEGIN SELECT RAISE(#{action}, 'no'); END", "DELETE FROM p", "SELECT * FROM p",
    ] + after)
  end
  ForeignKeyDifferential.check("goes on after a RAISE(IGNORE) of such a trigger", cascade + [
    "CREATE TRIGGER g BEFORE DELETE ON k WHEN old.x = 2 BEGIN SELECT RAISE(IGNORE); END", "DROP TABLE p", "SELECT * FROM p",
  ] + after)
end
