require "../../../support/sqlite_engine/foreign_key_differential"

describe "RESTRICT under defer_foreign_keys against C SQLite (#275)" do
  ForeignKeyDifferential.check("repairs a deleted and an updated parent before commit", [
    "CREATE TABLE s(id INTEGER PRIMARY KEY, u UNIQUE)",
    "CREATE TABLE e(x REFERENCES s(u) ON DELETE RESTRICT ON UPDATE RESTRICT)",
    "INSERT INTO s VALUES(5,1)",
    "INSERT INTO e VALUES(1)",
    "PRAGMA foreign_keys=ON",
    "PRAGMA defer_foreign_keys=ON",
    "BEGIN",
    "DELETE FROM s",
    "INSERT INTO s VALUES(5,1)",
    "COMMIT",
    "PRAGMA defer_foreign_keys=ON",
    "BEGIN",
    "UPDATE s SET u=2",
    "UPDATE s SET u=1",
    "COMMIT",
    "SELECT * FROM s",
  ])

  [
    {"DELETE FROM s", "INSERT INTO s VALUES (5, 1)"},
    {"UPDATE s SET u = 2", "UPDATE s SET u = 1"},
  ].each do |change, repair|
    ForeignKeyDifferential.check("defers #{change} through a failed commit, then resets on repair and rollback", [
      "CREATE TABLE s(id INTEGER PRIMARY KEY, u UNIQUE)",
      "CREATE TABLE e(x REFERENCES s(u) ON DELETE RESTRICT ON UPDATE RESTRICT)",
      "INSERT INTO s VALUES (5, 1)",
      "INSERT INTO e VALUES (1)",
      "PRAGMA foreign_keys = ON",
      "PRAGMA defer_foreign_keys",
      "UPDATE s SET u = 1",
      change,
      "SELECT * FROM s",
      "BEGIN",
      "PRAGMA defer_foreign_keys = ON",
      "PRAGMA foreign_key_check",
      change,
      "SELECT * FROM s",
      "PRAGMA foreign_key_check",
      "COMMIT",
      "PRAGMA defer_foreign_keys",
      "PRAGMA foreign_key_check",
      repair,
      "PRAGMA foreign_key_check",
      "COMMIT",
      "PRAGMA defer_foreign_keys",
      change,
      "SELECT * FROM s",
      "BEGIN",
      "PRAGMA defer_foreign_keys = ON",
      change,
      "ROLLBACK",
      "PRAGMA defer_foreign_keys",
      change,
      "SELECT * FROM s",
      "SELECT * FROM e",
    ])
  end
end
