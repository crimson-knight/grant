require "../../../support/sqlite_engine/foreign_key_differential"

# A statement that ends with FAIL keeps its earlier rows, and outside a
# transaction it commits them. sqlite3VdbeHalt checks the deferred foreign
# keys first, and undoes the statement when one is violated (issue #381).
module FailDeferredScenario
  PARENT   = "CREATE TABLE p (id INTEGER PRIMARY KEY)"
  DEFERRED = "CREATE TABLE c (id INTEGER PRIMARY KEY, u UNIQUE, w REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)"
  RAISES   = "BEGIN SELECT RAISE(FAIL, 'f'); END"

  # Runs *statements* with foreign keys on, then reads both tables and the
  # violations left behind.
  def self.check(description : String, statements : Array(String), child : String = DEFERRED) : Nil
    ForeignKeyDifferential.check(description, ["PRAGMA foreign_keys = ON", PARENT, child, "INSERT INTO p VALUES (1), (2)"] + statements +
                                              ["PRAGMA foreign_key_check", "SELECT * FROM p", "SELECT * FROM c", "INSERT INTO p VALUES (30)"])
  end
end

private alias Scenario = FailDeferredScenario

describe "FAIL with a deferred foreign key violation, next to C (#381)" do
  describe "outside a transaction" do
    Scenario.check("undoes INSERT OR FAIL", ["INSERT OR FAIL INTO c VALUES (6, 1, 5), (6, 2, 5)"])
    Scenario.check("undoes INSERT OR FAIL ... SELECT", ["INSERT OR FAIL INTO c SELECT 6, id, 5 FROM p"])
    Scenario.check("undoes UPDATE OR FAIL",
      ["INSERT INTO c VALUES (1, 1, 1), (2, 2, 1)", "UPDATE OR FAIL c SET u = 5, w = 9"])
    Scenario.check("undoes an INSERT whose trigger raises FAIL",
      ["CREATE TRIGGER r AFTER INSERT ON c #{Scenario::RAISES}", "INSERT INTO c VALUES (4, 1, 3)"])
    Scenario.check("undoes the DELETE of a parent whose trigger raises FAIL",
      ["INSERT INTO c VALUES (1, 1, 1)", "CREATE TRIGGER r AFTER DELETE ON p #{Scenario::RAISES}", "DELETE FROM p WHERE id = 1"])
    Scenario.check("undoes it for an immediate key under defer_foreign_keys",
      ["PRAGMA defer_foreign_keys = ON", "INSERT OR FAIL INTO c VALUES (6, 1, 5), (6, 2, 5)"],
      child: "CREATE TABLE c (id INTEGER PRIMARY KEY, u UNIQUE, w REFERENCES p(id))")

    Scenario.check("keeps the earlier rows when no key is violated", ["INSERT OR FAIL INTO c VALUES (6, 1, 1), (6, 2, 1)"])
    Scenario.check("keeps them when a later row mends the key",
      ["CREATE TRIGGER r AFTER INSERT ON c BEGIN INSERT OR IGNORE INTO p VALUES (new.w); END", "INSERT OR FAIL INTO c VALUES (6, 1, 5), (6, 2, 5)"])
  end

  describe "inside a transaction" do
    Scenario.check("keeps the rows, and COMMIT refuses them",
      ["BEGIN", "INSERT OR FAIL INTO c VALUES (6, 1, 5), (6, 2, 5)", "SELECT * FROM c", "COMMIT", "ROLLBACK"])
    Scenario.check("keeps the rows, and COMMIT takes them once the parent exists",
      ["BEGIN", "INSERT OR FAIL INTO c VALUES (6, 1, 5), (6, 2, 5)", "INSERT INTO p VALUES (5)", "COMMIT"])
  end
end
