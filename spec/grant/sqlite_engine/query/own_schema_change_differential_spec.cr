require "spec"
require "../../../support/sqlite_engine/prepared_statement_scenarios"

# A statement prepared before its own connection changed the schema in the open
# transaction is prepared again before its first step (#373), as sqlite3_step
# does when OP_Transaction finds another schema cookie or generation.
private module OwnSchemaChange
  def self.setup(schema : String) : Array(String)
    lines = [
      "CREATE TABLE #{schema}.a(x, y, w)", "INSERT INTO #{schema}.a VALUES (1, 2, 'one'), (3, 4, 'three')",
      "CREATE TABLE #{schema}.b(z)", "INSERT INTO #{schema}.b VALUES ('b1'), ('b2')",
      "CREATE INDEX #{schema}.by_y ON a(y)",
      "CREATE TRIGGER #{schema}.copies AFTER INSERT ON a BEGIN INSERT INTO b VALUES (new.x); END",
    ]
    lines << "CREATE VIEW v AS SELECT x, y FROM a" if schema == "main"
    lines
  end

  # The statements prepared before the change, in the order they run after it.
  # An INSERT names its table alone: C puts a schema that the statement writes
  # into the error text, as in "table main.a has 4 columns".
  def self.statements(schema : String) : Hash(String, String)
    a = "#{schema}.a"
    list = {
      "every column"        => "SELECT * FROM #{a} ORDER BY rowid",
      "two columns"         => "SELECT x, y FROM #{a} ORDER BY rowid",
      "through the index"   => "SELECT y FROM #{a} WHERE y > 0 ORDER BY y",
      "a join"              => "SELECT * FROM #{a}, #{schema}.b ORDER BY 1, 2, 3, 4",
      "a count"             => "SELECT count(*) FROM #{a}",
      "INSERT"              => "INSERT INTO a VALUES (5, 6, 'five')",
      "INSERT RETURNING"    => "INSERT INTO a(x) VALUES (7) RETURNING *",
      "INSERT from a query" => "INSERT INTO b SELECT x FROM #{a} ORDER BY x",
      "UPDATE"              => "UPDATE #{a} SET y = 40 WHERE x = 3",
      "UPDATE RETURNING"    => "UPDATE #{a} SET x = x + 10 WHERE x = 1 RETURNING *",
      "DELETE RETURNING"    => "DELETE FROM #{a} WHERE x = 5 RETURNING *",
      "DELETE"              => "DELETE FROM #{a} WHERE x = 3",
      "the other table"     => "SELECT z FROM #{schema}.b ORDER BY rowid",
    }
    list["a view"] = "SELECT * FROM v ORDER BY 1" if schema == "main"
    list
  end

  # What changes the schema inside the transaction.
  def self.changes(schema : String) : Hash(String, Array(String))
    a = "#{schema}.a"
    list = {
      "DROP TABLE"                                  => ["DROP TABLE #{a}"],
      "DROP and CREATE of tables with other shapes" => [
        "DROP TABLE #{a}", "DROP TABLE #{schema}.b", "CREATE TABLE #{schema}.b(q)", "CREATE TABLE #{a}(p)",
        "INSERT INTO #{schema}.b VALUES ('in b')", "INSERT INTO #{a} VALUES ('in a')",
      ],
      "ALTER TABLE RENAME TO"     => ["ALTER TABLE #{a} RENAME TO c"],
      "ALTER TABLE RENAME COLUMN" => ["ALTER TABLE #{a} RENAME COLUMN y TO why"],
      "ALTER TABLE ADD COLUMN"    => ["ALTER TABLE #{a} ADD COLUMN extra DEFAULT 9"],
      "ALTER TABLE DROP COLUMN"   => ["ALTER TABLE #{a} DROP COLUMN w"],
      "CREATE TABLE"              => ["CREATE TABLE #{schema}.c(q)"],
      "CREATE INDEX"              => ["CREATE INDEX #{schema}.by_x ON a(x)"],
      "CREATE UNIQUE INDEX"       => ["INSERT INTO #{a} VALUES (5, 5, 5)", "CREATE UNIQUE INDEX #{schema}.one_x ON a(x)"],
      "DROP INDEX"                => ["DROP INDEX #{schema}.by_y"],
      "CREATE TRIGGER"            => ["CREATE TRIGGER #{schema}.counts AFTER UPDATE ON a BEGIN INSERT INTO b VALUES ('updated'); END"],
      "DROP TRIGGER"              => ["DROP TRIGGER #{schema}.copies"],
    }
    if schema == "main"
      list["DROP VIEW"] = ["DROP VIEW v"]
      list["DROP and CREATE VIEW"] = ["DROP VIEW v", "CREATE VIEW v AS SELECT z FROM b"]
      list["a table in place of the view"] = ["DROP VIEW v", "CREATE TABLE v(t)", "INSERT INTO v VALUES ('table')"]
    end
    list
  end

  def self.keep(schema : String) : Array(String)
    statements(schema).map { |name, sql| "keep #{name}: #{sql}" }
  end

  def self.run(schema : String) : Array(String)
    statements(schema).keys.map { |name| "run #{name}" }
  end

  TWO_TABLES = ["CREATE TABLE a(x, y)", "INSERT INTO a VALUES (1, 2), (3, 4)", "CREATE TABLE b(z)", "INSERT INTO b VALUES ('b1'), ('b2')"]
end

describe "SQLite engine: a statement prepared before its own connection changed the schema" do
  {"main", "temp", "aux"}.each do |schema|
    describe "in #{schema}" do
      OwnSchemaChange.changes(schema).each do |change, sql|
        setup = OwnSchemaChange.setup(schema)
        keep = OwnSchemaChange.keep(schema)
        run = OwnSchemaChange.run(schema)

        PreparedStatementScenarios.matches_c "runs as in C inside the transaction of #{change}, and after its COMMIT",
          setup + keep + ["BEGIN"] + sql + run + ["COMMIT"] + run

        PreparedStatementScenarios.matches_c "runs as in C after ROLLBACK of #{change}",
          setup + keep + ["BEGIN"] + sql + ["run every column", "ROLLBACK"] + run

        PreparedStatementScenarios.matches_c "runs as in C after ROLLBACK TO before #{change}, and after COMMIT",
          setup + keep + ["BEGIN", "SAVEPOINT s"] + sql + ["run every column", "ROLLBACK TO s"] + run + ["COMMIT"] + run

        PreparedStatementScenarios.matches_c "runs as in C after ROLLBACK when it was prepared after #{change}",
          setup + ["BEGIN"] + sql + keep + ["ROLLBACK"] + run

        PreparedStatementScenarios.matches_c "runs as in C after ROLLBACK TO when it was prepared after #{change}",
          setup + ["BEGIN", "SAVEPOINT s"] + sql + keep + ["ROLLBACK TO s"] + run + ["COMMIT"] + run
      end
    end
  end

  {"DELETE", "WAL"}.each do |journal_mode|
    context "in #{journal_mode} mode" do
      PreparedStatementScenarios.matches_c "keeps its bindings, and reads the new names of its columns after the first step",
        OwnSchemaChange::TWO_TABLES + ["keep s: SELECT ?1 AS bound, * FROM a WHERE x = ?1", "bind s: 3", "BEGIN", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "step s", "reset s", "bind s: 1", "run s", "COMMIT", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "fails each time while its table is gone, and runs once there is one again",
        OwnSchemaChange::TWO_TABLES + ["keep s: SELECT * FROM a", "BEGIN", "DROP TABLE a", "step s", "step s", "reset s", "run s", "CREATE TABLE a(back)", "INSERT INTO a VALUES (5)", "run s", "COMMIT", "run s"], journal_mode

      {"CREATE TABLE c(q)", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "ALTER TABLE a RENAME COLUMN y TO why", "CREATE INDEX i ON a(y)", "DROP TABLE a", "DROP TABLE b", "DROP TABLE no_table"}.each do |change|
        PreparedStatementScenarios.matches_c "reads on with its old columns when #{change} comes between two steps, then runs again",
          OwnSchemaChange::TWO_TABLES + ["BEGIN", "keep s: SELECT * FROM a", "step s", change, "step s", "step s", "reset s", "run s", "COMMIT", "run s"], journal_mode

        PreparedStatementScenarios.matches_c "ends as in C when #{change} comes between two steps and ROLLBACK follows",
          OwnSchemaChange::TWO_TABLES + ["BEGIN", "keep s: SELECT * FROM a", "step s", change, "ROLLBACK", "step s", "reset s", "run s"], journal_mode

        PreparedStatementScenarios.matches_c "ends as in C when #{change} comes between two steps and ROLLBACK TO follows",
          OwnSchemaChange::TWO_TABLES + ["BEGIN", "SAVEPOINT p", "keep s: SELECT * FROM a", "step s", change, "ROLLBACK TO p", "step s", "reset s", "run s", "COMMIT", "run s"], journal_mode

        PreparedStatementScenarios.matches_c "returns its rows when #{change} comes between two rows of RETURNING, then runs again",
          OwnSchemaChange::TWO_TABLES + ["BEGIN", "keep s: UPDATE a SET y = y + 1 RETURNING *", "step s", change, "step s", "reset s", "run s", "COMMIT", "run s"], journal_mode
      end

      {"INSERT INTO a VALUES (5, 6), (7, 8)", "UPDATE a SET y = y + 1", "DELETE FROM a"}.each do |write|
        {"ALTER TABLE a ADD COLUMN w", "CREATE INDEX i ON a(y)", "ALTER TABLE b ADD COLUMN w", "CREATE INDEX j ON b(z)"}.each do |ddl|
          PreparedStatementScenarios.matches_c "#{ddl} during #{write} RETURNING and after reset",
            OwnSchemaChange::TWO_TABLES + ["BEGIN", "keep w: #{write} RETURNING *", "step w", ddl, "reset w", ddl, "COMMIT", "SELECT * FROM a"], journal_mode
        end
      end

      # DROP COLUMN changes the cookie before OP_DbLock. Roll back the
      # refused change before retrying so the schema is loaded from disk.
      {"INSERT INTO a VALUES (5, 6), (7, 8)", "UPDATE a SET y = y + 1", "DELETE FROM a"}.each do |write|
        PreparedStatementScenarios.matches_c "refuses DROP COLUMN during #{write} RETURNING, then permits it after rollback",
          OwnSchemaChange::TWO_TABLES + ["BEGIN", "keep w: #{write} RETURNING *", "step w", "ALTER TABLE a DROP COLUMN y", "reset w", "ROLLBACK", "ALTER TABLE a DROP COLUMN y", "SELECT * FROM a"], journal_mode
      end

      PreparedStatementScenarios.matches_c "locks a trigger's target until the outer writer resets",
        OwnSchemaChange::TWO_TABLES + ["CREATE TRIGGER tr AFTER UPDATE ON a BEGIN INSERT INTO b VALUES(new.y); END", "BEGIN", "keep w: UPDATE a SET y=7 RETURNING *", "step w", "CREATE INDEX bi ON b(z)", "reset w", "CREATE INDEX bi ON b(z)", "COMMIT"], journal_mode

      PreparedStatementScenarios.matches_c "follows each level of nested savepoints",
        OwnSchemaChange::TWO_TABLES + ["keep s: SELECT * FROM a", "BEGIN", "SAVEPOINT p", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "run s", "SAVEPOINT q", "ALTER TABLE a RENAME COLUMN x TO ex", "run s", "ROLLBACK TO q", "run s", "RELEASE q", "ROLLBACK TO p", "run s", "ALTER TABLE a ADD COLUMN u DEFAULT 8", "run s", "RELEASE p", "run s", "ROLLBACK", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "runs in a transaction that SAVEPOINT opened, and after its RELEASE",
        OwnSchemaChange::TWO_TABLES + ["keep s: SELECT * FROM a", "SAVEPOINT p", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "run s", "RELEASE p", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "runs after INSERT OR ROLLBACK undid the change",
        OwnSchemaChange::TWO_TABLES + ["CREATE UNIQUE INDEX one_x ON a(x)", "keep s: SELECT * FROM a", "BEGIN", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "run s", "keep t: SELECT * FROM a", "INSERT OR ROLLBACK INTO a(x) VALUES (1)", "run s", "run t", "COMMIT"], journal_mode

      PreparedStatementScenarios.matches_c "runs after an INSERT that filled the database undid the change",
        OwnSchemaChange::TWO_TABLES + ["PRAGMA max_page_count = 8", "keep s: SELECT * FROM a", "BEGIN", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "run s", "keep t: SELECT * FROM a", "INSERT INTO a(x) VALUES (zeroblob(100000))", "run s", "run t", "COMMIT"], journal_mode

      PreparedStatementScenarios.matches_c "runs after a change that failed inside the transaction",
        OwnSchemaChange::TWO_TABLES + ["INSERT INTO a VALUES (1, 5)", "keep s: SELECT * FROM a WHERE x = 1", "keep i: INSERT INTO a VALUES (1, 6)", "BEGIN", "CREATE UNIQUE INDEX one_x ON a(x)", "run s", "run i", "ALTER TABLE a DROP COLUMN no_column", "run s", "COMMIT", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "changes the schema a second time as in C when it is such a statement itself",
        OwnSchemaChange::TWO_TABLES + ["keep c: CREATE TABLE c(q)", "keep i: CREATE INDEX i ON a(x)", "keep n: ALTER TABLE a ADD COLUMN w", "keep d: DROP TABLE b", "keep e: DROP TABLE IF EXISTS b", "BEGIN", "run c", "run i", "run n", "run d", "run c", "run i", "run n", "run d", "run e", "ROLLBACK", "run c", "run i", "run n", "run d", "run e"], journal_mode

      PreparedStatementScenarios.matches_c "reports the changed table through PRAGMA table_info",
        OwnSchemaChange::TWO_TABLES + ["keep p: PRAGMA table_info(a)", "keep f: SELECT name FROM pragma_table_info('a')", "keep m: SELECT type, name FROM sqlite_schema ORDER BY name", "BEGIN", "ALTER TABLE a ADD COLUMN w DEFAULT 9", "run p", "run f", "run m", "ROLLBACK", "run p", "run f", "run m"], journal_mode

      PreparedStatementScenarios.matches_c "obeys a foreign key made in the transaction",
        OwnSchemaChange::TWO_TABLES + ["PRAGMA foreign_keys = ON", "CREATE UNIQUE INDEX one_x ON a(x)", "keep d: DELETE FROM a WHERE x = 1", "BEGIN", "CREATE TABLE child(x REFERENCES a(x))", "INSERT INTO child VALUES (1)", "run d", "DROP TABLE child", "run d", "ROLLBACK", "run d"], journal_mode

      PreparedStatementScenarios.matches_c "reads a TEMP table that now hides its own, and its own again once that is gone",
        OwnSchemaChange::TWO_TABLES + ["keep s: SELECT * FROM a", "BEGIN", "CREATE TEMP TABLE a(hides)", "INSERT INTO temp.a VALUES ('temp')", "run s", "DROP TABLE temp.a", "run s", "CREATE TEMP TABLE a(again)", "run s", "ROLLBACK", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "reads tables of all three databases changed in one transaction",
        OwnSchemaChange::TWO_TABLES + ["CREATE TEMP TABLE t(a)", "INSERT INTO t VALUES (1)", "CREATE TABLE aux.u(b)", "INSERT INTO aux.u VALUES (2)", "keep s: SELECT * FROM main.b, temp.t, aux.u", "BEGIN", "ALTER TABLE main.b ADD COLUMN c DEFAULT 'm'", "run s", "ALTER TABLE temp.t ADD COLUMN d DEFAULT 't'", "run s", "ALTER TABLE aux.u ADD COLUMN e DEFAULT 'x'", "run s", "ROLLBACK", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "runs with statistics that ANALYZE made in the transaction",
        OwnSchemaChange::TWO_TABLES + ["CREATE INDEX i ON a(y)", "keep s: SELECT x FROM a WHERE y > 0 ORDER BY y", "BEGIN", "ANALYZE", "run s", "ANALYZE", "run s", "ROLLBACK", "run s"], journal_mode

      PreparedStatementScenarios.matches_c "runs in the first transaction of a table that is new, and after its ROLLBACK",
        ["DROP TABLE first", "BEGIN", "CREATE TABLE a(x)", "keep s: SELECT * FROM a", "run s", "ALTER TABLE a ADD COLUMN y", "INSERT INTO a VALUES (1, 2)", "run s", "ROLLBACK", "run s"], journal_mode
    end
  end

  columns = (1..1999).join(", ") { |number| "c#{number}" }
  PreparedStatementScenarios.matches_c "reads a table that takes its 2000th column, and stays there when the 2001st is refused",
    ["CREATE TABLE wide(#{columns})", "INSERT INTO wide(c1) VALUES (1)", "keep s: SELECT * FROM wide", "BEGIN", "ALTER TABLE wide ADD COLUMN c2000 DEFAULT 2000", "run s", "code: ALTER TABLE wide ADD COLUMN c2001", "run s", "COMMIT", "run s"]

  # A named difference: C prepares a statement again when a file it uses
  # changed, Grant's engine when any file of the connection did. The rows differ
  # only for a table that is named without its database and then gets a
  # namesake in a database searched earlier.
  {"inside a transaction" => ["BEGIN"], "without a transaction" => [] of String}.each do |place, begin_lines|
    if SQLiteEngineReferenceLibrary.linked?
      it "reads main's new table of the same name #{place}, where C reads on in the attached file" do
        lines = ["CREATE TABLE aux.only(x)", "INSERT INTO aux.only VALUES ('aux')", "keep s: SELECT * FROM only"] +
                begin_lines + ["CREATE TABLE only(y)", "INSERT INTO main.only VALUES ('main')", "run s"]
        c_answers = PreparedStatementScenarios.answers(PreparedStatementScenarios::Engine::LibSQLite3Engine.new, lines, "DELETE")
        answers = PreparedStatementScenarios.answers(PreparedStatementScenarios::Engine::GrantEngine.new, lines, "DELETE")
        c_answers.should contain(%(run s -> 101 [x] ["T:aux"]))
        answers.should contain(%(run s -> 101 [y] ["T:main"]))
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("reads main's new table of the same name #{place}")
    end
  end
end
