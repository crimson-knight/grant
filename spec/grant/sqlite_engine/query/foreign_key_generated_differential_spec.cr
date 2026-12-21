require "../../../support/sqlite_engine/foreign_key_differential"

describe "Foreign key actions on generated columns against C SQLite (#264)" do
  ForeignKeyDifferential.check("refuses assignments to generated child columns and preserves both rows", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(x INTEGER PRIMARY KEY)",
    "INSERT INTO p VALUES (1), (2)",
    "CREATE TABLE c1(id INTEGER PRIMARY KEY, a, g AS (a) STORED REFERENCES p(x) ON UPDATE CASCADE)",
    "CREATE TABLE c2(id INTEGER PRIMARY KEY, a, g AS (a) REFERENCES p(x) ON DELETE SET NULL)",
    "INSERT INTO c1(id, a) VALUES (1, 1)",
    "INSERT INTO c2(id, a) VALUES (1, 2)",
    "UPDATE p SET x = 3 WHERE x = 1",
    "DELETE FROM p WHERE x = 2",
    "SELECT * FROM p",
    "SELECT id, a, g FROM c1",
    "SELECT id, a, g FROM c2",
  ])

  ["VIRTUAL", "STORED"].each do |storage|
    ["", " WITHOUT ROWID"].each do |layout|
      ["CASCADE", "SET NULL", "SET DEFAULT"].each do |action|
        ["UPDATE", "DELETE"].each do |event|
          change = event == "UPDATE" ? "UPDATE p SET x = 3" : "DELETE FROM p"
          ForeignKeyDifferential.check("prepares ON #{event} #{action} for #{storage}#{layout}", [
            "CREATE TABLE p(x INTEGER PRIMARY KEY, other)",
            "CREATE TABLE c(id INTEGER PRIMARY KEY, a, g AS (a) #{storage} REFERENCES p(x) ON #{event} #{action})#{layout}",
            "INSERT INTO p VALUES (1, 10), (2, 20)",
            "#{change} WHERE 0",
            "PRAGMA foreign_keys = ON",
            "UPDATE p SET other = 11 WHERE x = 1",
            "#{change} WHERE 0",
            "SELECT changes(), total_changes()",
            "INSERT INTO c(id, a) VALUES (1, 1)",
            "#{change} WHERE x = 1",
            "SELECT changes(), total_changes()",
            "SELECT * FROM p ORDER BY x",
            "SELECT id, a, g FROM c",
            "PRAGMA foreign_key_check",
          ])
        end
      end
    end
  end

  ForeignKeyDifferential.check("uses the declared name in a self-reference and leaves a non-key update alone", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(k UNIQUE, a, Gen AS (a) REFERENCES t(k) ON UPDATE CASCADE, other)",
    "INSERT INTO t(k, a) VALUES (1, 1)",
    "UPDATE t SET other = 1",
    "UPDATE t SET k = 2",
    "SELECT * FROM t",
  ])

  ForeignKeyDifferential.check("reports the first generated target in parent index order, including the implicit DELETE", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a, b, UNIQUE(b, a))",
    "CREATE TABLE c(x, y, ga AS (x), gb AS (y), FOREIGN KEY(ga, gb) REFERENCES p(a, b) ON DELETE SET NULL ON UPDATE CASCADE)",
    "DELETE FROM p",
    "UPDATE p SET a = 1",
    "DROP TABLE p",
    "SELECT name FROM sqlite_schema ORDER BY name",
  ])

  ForeignKeyDifferential.check("prepares distinct actions on the same generated column", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(k PRIMARY KEY)",
    "CREATE TABLE c(a, g AS (a), FOREIGN KEY(g) REFERENCES p(k) ON DELETE SET NULL, FOREIGN KEY(g) REFERENCES p(k) ON DELETE CASCADE)",
    "DELETE FROM p WHERE 0",
    "DROP TABLE p",
    "SELECT name FROM sqlite_schema ORDER BY name",
  ])

  ForeignKeyDifferential.check("updates ordinary child columns beside generated columns", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(k PRIMARY KEY)",
    "CREATE TABLE c(a REFERENCES p(k) ON UPDATE CASCADE ON DELETE SET NULL, g AS (a))",
    "INSERT INTO p VALUES (1)",
    "INSERT INTO c(a) VALUES (1)",
    "UPDATE p SET k = 2",
    "SELECT * FROM c",
    "DELETE FROM p",
    "SELECT * FROM c",
  ])
end
