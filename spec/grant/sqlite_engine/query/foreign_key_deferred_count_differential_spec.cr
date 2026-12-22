require "../../../support/sqlite_engine/foreign_key_differential"
require "../../../support/sqlite_engine/replace_differential"

# C counts the deferred violations of a transaction up and down and refuses
# its COMMIT for any sum but zero (sqlite3VdbeCheckFkDeferred). A parent row
# that arrives for two orphans, one of them stored before the transaction,
# takes the count below zero.
module ForeignKeyDeferredCount
  ON       = "PRAGMA foreign_keys = ON"
  DEFERRED = "DEFERRABLE INITIALLY DEFERRED"
  # One orphan stored with enforcement off.
  STORED = ["CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(x REFERENCES p(a) #{DEFERRED})", "INSERT INTO c VALUES (2)", ON]
  # Counts one more orphan, then resolves both.
  BELOW_ZERO = ["INSERT INTO c VALUES (2)", "INSERT INTO p VALUES (2)"]
  ROWS       = ["SELECT changes(), total_changes()", "SELECT * FROM p ORDER BY 1", "SELECT * FROM c ORDER BY 1"]

  # The script, then every table as it stands, after a ROLLBACK, and after
  # one more transaction.
  def self.check(description : String, list_of_statements : Array(String)) : Nil
    ForeignKeyDifferential.check(description, STORED + list_of_statements + ROWS + ["ROLLBACK"] + ROWS +
                                              ["BEGIN", "INSERT INTO p VALUES (8)", "COMMIT"] + ROWS)
  end
end

describe "A deferred foreign key count below zero against C SQLite (item 1 of #355)" do
  below_zero = ForeignKeyDeferredCount::BELOW_ZERO

  ForeignKeyDeferredCount.check("refuses COMMIT and keeps the transaction open", ["BEGIN"] + below_zero + ["COMMIT", "END"])

  ForeignKeyDeferredCount.check("refuses RELEASE of the savepoint that opened the transaction",
    ["SAVEPOINT s"] + below_zero + ["RELEASE s", "ROLLBACK TO s", "RELEASE s"])

  ForeignKeyDeferredCount.check("releases an inner savepoint and refuses the COMMIT after it",
    ["BEGIN", "SAVEPOINT s"] + below_zero + ["RELEASE s", "COMMIT"])

  ForeignKeyDeferredCount.check("commits after ROLLBACK TO a savepoint opened at zero",
    ["BEGIN", "SAVEPOINT s"] + below_zero + ["ROLLBACK TO s", "COMMIT"])

  ForeignKeyDeferredCount.check("refuses COMMIT after ROLLBACK TO a savepoint opened below zero",
    ["BEGIN"] + below_zero + ["SAVEPOINT s", "INSERT INTO c VALUES (9)", "ROLLBACK TO s", "COMMIT"])

  ForeignKeyDeferredCount.check("commits once a new orphan brings the count back to zero",
    ["BEGIN"] + below_zero + ["COMMIT", "INSERT INTO c VALUES (9)", "COMMIT"])

  ForeignKeyDeferredCount.check("commits after the statement that went below zero is undone by an error",
    ["BEGIN", "INSERT INTO c VALUES (2)", "INSERT INTO p VALUES (2), (2)", "DELETE FROM c WHERE rowid = 2", "COMMIT"])

  ["", " RETURNING a"].each do |returning|
    ForeignKeyDifferential.check("undoes an autocommit INSERT#{returning} that ends below zero", [
      "CREATE TABLE s(a UNIQUE, x REFERENCES s(a) #{ForeignKeyDeferredCount::DEFERRED})",
      "INSERT INTO s VALUES (1, 50), (2, 50)",
      ForeignKeyDeferredCount::ON,
      "INSERT INTO s VALUES (3, 99), (50, NULL)#{returning}",
      "SELECT * FROM s ORDER BY a",
      "INSERT INTO s VALUES (4, 1)#{returning}",
      "SELECT * FROM s ORDER BY a",
    ])
  end
end

describe "The two deferred foreign key counts against C SQLite" do
  # nDeferredImmCons holds what PRAGMA defer_foreign_keys put off.
  put_off = ["CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(x REFERENCES p(a))", "INSERT INTO c VALUES (2)", ForeignKeyDeferredCount::ON,
             "BEGIN", "PRAGMA defer_foreign_keys = ON"] + ForeignKeyDeferredCount::BELOW_ZERO

  ForeignKeyDifferential.check("refuses COMMIT when an immediate key put off ends below zero", put_off + ["COMMIT"] + ForeignKeyDeferredCount::ROWS +
                                                                                               ["ROLLBACK"] + ForeignKeyDeferredCount::ROWS)

  # C forgets the count when defer_foreign_keys is turned off, so its COMMIT
  # stores the orphan (#382); new_parent_check_spec.cr holds the repairs.
  ReplaceDifferential.check_named("refuses the COMMIT of an orphan after defer_foreign_keys is turned off", ReplaceDifferential::Named::CKeptAnOrphan,
    ["CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(x REFERENCES p(a))", ForeignKeyDeferredCount::ON, "BEGIN", "PRAGMA defer_foreign_keys = ON",
     "INSERT INTO c VALUES (2)", "PRAGMA defer_foreign_keys = OFF", "COMMIT"])

  # The stored orphan of the immediate key leaves while only the deferred
  # key's count holds something, so nothing is taken off.
  both = ["CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(x REFERENCES p(a))", "CREATE TABLE d(x REFERENCES p(a) #{ForeignKeyDeferredCount::DEFERRED})",
          "INSERT INTO c VALUES (5)", ForeignKeyDeferredCount::ON, "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO d VALUES (6)", "DELETE FROM c"]
  rows = ForeignKeyDeferredCount::ROWS + ["SELECT * FROM d ORDER BY 1"]

  ForeignKeyDifferential.check("keeps a deferred key's orphan when an immediate key's orphan leaves", both + ["COMMIT"] + rows + ["ROLLBACK"] + rows)

  ForeignKeyDifferential.check("commits once that orphan gets its parent", both + ["INSERT INTO p VALUES (6)", "COMMIT"] + rows)
end

describe "Statements that end with foreign key violations against C SQLite" do
  ForeignKeyDifferential.check("undoes an autocommit INSERT OR FAIL that kept a deferred orphan", [
    "CREATE TABLE s(a UNIQUE, x REFERENCES s(a) #{ForeignKeyDeferredCount::DEFERRED})",
    "INSERT INTO s VALUES (1, NULL)",
    ForeignKeyDeferredCount::ON,
    "INSERT OR FAIL INTO s VALUES (70, 71), (1, NULL)",
    "SELECT * FROM s ORDER BY a",
    "INSERT OR FAIL INTO s VALUES (70, 1), (1, NULL)",
    "SELECT * FROM s ORDER BY a",
  ])

  # The action gives c the key both stored rows of d were waiting for.
  ForeignKeyDifferential.check("refuses a DROP TABLE whose immediate count ends below zero", [
    "CREATE TABLE p(a PRIMARY KEY)",
    "CREATE TABLE c(x DEFAULT 0 UNIQUE REFERENCES p(a) ON DELETE SET DEFAULT)",
    "CREATE TABLE d(z REFERENCES c(x))",
    "INSERT INTO p VALUES (1)",
    "INSERT INTO c VALUES (1)",
    "INSERT INTO d VALUES (0), (0)",
    ForeignKeyDeferredCount::ON,
    "DROP TABLE p",
    "SELECT name FROM sqlite_schema ORDER BY name",
    "SELECT * FROM p",
    "SELECT * FROM c",
    "SELECT * FROM d",
  ])
end
