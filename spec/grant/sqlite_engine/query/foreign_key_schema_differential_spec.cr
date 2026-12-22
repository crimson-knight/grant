require "../../../support/sqlite_engine/foreign_key_differential"

describe "Foreign keys in main, temp and attached schemas against C SQLite (#273)" do
  ForeignKeyDifferential.check("resolves missing parents, local keys and a view in the child schema", [
    "PRAGMA foreign_keys = ON",
    "ATTACH ':memory:' AS aux",
    "CREATE TEMP TABLE c0(x REFERENCES nosuch(a))",
    "INSERT INTO c0 VALUES (NULL)",
    "CREATE TABLE mp(a INTEGER PRIMARY KEY, b)",
    "INSERT INTO mp VALUES (1, 2)",
    "CREATE TEMP TABLE tc(x REFERENCES mp(a))",
    "INSERT INTO tc VALUES (1)",
    "SELECT total_changes()",
    "CREATE TABLE aux.c1(x REFERENCES nosuch(a))",
    "INSERT INTO aux.c1 VALUES (NULL)",
    "CREATE TABLE pu(a INTEGER PRIMARY KEY, b UNIQUE)",
    "CREATE TABLE aux.pu(a INTEGER PRIMARY KEY, b)",
    "CREATE TABLE aux.cu(x REFERENCES pu(b))",
    "INSERT INTO aux.cu VALUES (NULL)",
    "CREATE TABLE vt(a)",
    "CREATE VIEW vp AS SELECT a FROM vt",
    "CREATE TABLE cv(x REFERENCES vp(a))",
    "DELETE FROM cv WHERE 0",
    "INSERT INTO cv VALUES (NULL)",
    "PRAGMA foreign_key_check(cv)",
  ])

  ForeignKeyDifferential.check("ignores a temp child during main writes", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a, b)",
    "CREATE TEMP TABLE c(x REFERENCES p(a))",
    "INSERT INTO p VALUES (1,2)",
    "UPDATE p SET a = 5",
    "UPDATE p SET b = 5",
    "DELETE FROM p",
    "SELECT count(*) FROM p",
  ])

  ForeignKeyDifferential.check("ignores an attached child during main writes", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a, b)",
    "ATTACH ':memory:' AS aux",
    "CREATE TABLE aux.c(x REFERENCES p(a))",
    "INSERT INTO p VALUES (1,2)",
    "UPDATE main.p SET a = 5",
    "UPDATE main.p SET a = 1 WHERE 0",
    "DELETE FROM main.p",
    "SELECT count(*) FROM main.p",
  ])

  ForeignKeyDifferential.check("ignores a temp child when enforcement starts after the parent insert", [
    "CREATE TABLE p(a, b)",
    "CREATE TEMP TABLE c(x REFERENCES p(a))",
    "INSERT INTO p VALUES (1,2)",
    "PRAGMA foreign_keys = ON",
    "DELETE FROM p",
    "SELECT count(*) FROM p",
  ])

  ForeignKeyDifferential.check("uses the REFERENCES spelling for a temp mismatch (X6)", [
    "CREATE TEMP TABLE P(a, b)",
    "CREATE TEMP TABLE c(x REFERENCES p(b))",
    "INSERT INTO c VALUES (1)",
    "PRAGMA foreign_key_check",
    "PRAGMA temp.foreign_key_check",
    "PRAGMA temp.foreign_key_check(c)",
    "PRAGMA foreign_keys=ON",
    "DELETE FROM P",
    "DELETE FROM temp.P",
  ])

  ForeignKeyDifferential.check("uses the REFERENCES spelling for a main mismatch (X6)", [
    "CREATE TABLE P(a, b)",
    "CREATE TABLE c(x REFERENCES p(b))",
    "INSERT INTO c VALUES (1)",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_keys=ON",
    "DELETE FROM P",
    "INSERT INTO c VALUES (2)",
  ])

  ForeignKeyDifferential.check("checks main despite a temp table hiding its child (X3)", [
    "CREATE TABLE p(a PRIMARY KEY)",
    "CREATE TABLE c(x REFERENCES p(a))",
    "INSERT INTO c VALUES (1)",
    "CREATE TEMP TABLE c(y)",
    "INSERT INTO c VALUES (2)",
    "PRAGMA foreign_key_check",
    "PRAGMA main.foreign_key_check",
    "PRAGMA main.foreign_key_check(c)",
  ])

  ["temp", "aux"].each do |schema|
    ForeignKeyDifferential.check("checks and cascades only local rows in #{schema}, including after a schema change", [
      "ATTACH ':memory:' AS aux",
      "CREATE TABLE main.p(id INTEGER PRIMARY KEY)",
      "CREATE TABLE main.c(x REFERENCES p(id) ON DELETE CASCADE)",
      "INSERT INTO main.p VALUES (1)",
      "INSERT INTO main.c VALUES (1)",
      "PRAGMA foreign_keys = ON",
      "UPDATE main.p SET id = id",
      "CREATE TABLE #{schema}.p(id INTEGER PRIMARY KEY)",
      "CREATE TABLE #{schema}.c(x REFERENCES p(id) ON DELETE CASCADE)",
      "INSERT INTO #{schema}.p VALUES (2)",
      "INSERT INTO #{schema}.c VALUES (2)",
      "INSERT INTO #{schema}.c VALUES (1)",
      "INSERT INTO main.c VALUES (2)",
      "PRAGMA #{schema}.foreign_key_check",
      "DELETE FROM main.p",
      "SELECT * FROM main.c",
      "SELECT * FROM #{schema}.c",
      "DELETE FROM #{schema}.p",
      "SELECT * FROM #{schema}.c",
      "DROP TABLE #{schema}.c",
      "DROP TABLE #{schema}.p",
      "INSERT INTO main.p VALUES (3)",
      "PRAGMA main.foreign_key_check",
    ])
  end

  ForeignKeyDifferential.check("reports orphans only in the requested database and skips NULL keys", [
    "ATTACH ':memory:' AS aux",
    "CREATE TABLE p(id PRIMARY KEY)",
    "INSERT INTO p VALUES (1)",
    "CREATE TABLE aux.c(x REFERENCES p(id))",
    "INSERT INTO aux.c VALUES (NULL), (1)",
    "PRAGMA foreign_key_check",
    "PRAGMA aux.foreign_key_check",
    "PRAGMA aux.foreign_key_check(c)",
    "PRAGMA main.foreign_key_check(c)",
    "CREATE TABLE aux.p(id PRIMARY KEY)",
    "INSERT INTO aux.p VALUES (1)",
    "PRAGMA aux.foreign_key_check(c)",
  ])

  ForeignKeyDifferential.check("searches temp first for a named unqualified check, and main for a schema scan", [
    "CREATE TABLE e(a REFERENCES nosuch(x))",
    "INSERT INTO e VALUES (1)",
    "CREATE TEMP TABLE e(x)",
    "PRAGMA foreign_key_check(e)",
    "PRAGMA foreign_key_check",
    "PRAGMA main.foreign_key_check(e)",
    "CREATE VIEW v AS SELECT * FROM main.e",
    "PRAGMA foreign_key_check(v)",
    "PRAGMA temp.foreign_key_check(v)",
  ])

  ForeignKeyDifferential.check("checks the schema of a DROP even when another schema names the same tables", [
    "CREATE TABLE p(k PRIMARY KEY)",
    "CREATE TEMP TABLE p(k PRIMARY KEY)",
    "CREATE TEMP TABLE c(x REFERENCES p(k))",
    "INSERT INTO main.p VALUES (1), (2)",
    "INSERT INTO temp.p VALUES (1)",
    "INSERT INTO temp.c VALUES (1)",
    "PRAGMA foreign_keys = ON",
    "DROP TABLE main.p",
    "SELECT changes(), total_changes()",
    "DROP TABLE temp.p",
    "SELECT * FROM temp.p",
  ])
end
