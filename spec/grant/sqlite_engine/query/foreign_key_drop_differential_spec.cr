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
end
