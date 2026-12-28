require "spec"
require "../../../support/sqlite_engine/replace_differential"

# What a statement leaves of a row without its parent on each side: a cascade
# that fails halfway and the row of #399 (#382), and a BEFORE trigger that moves
# the parent key (#268).
module ForeignKeyOrphanFixture
  # What one side is left with: the error of the statement, the rows of t and
  # c after COMMIT, and how many rows foreign_key_check reports.
  record Outcome, error : String?, rows_of_t : Array(String), rows_of_c : Array(String), violation_count : Int32

  # Runs *list_of_statements*, then COMMIT, and returns what C and the engine
  # are left with; the last statement is the one whose error counts.
  def self.outcomes(list_of_statements : Array(String)) : {Outcome, Outcome}
    ReplaceDifferential.with_pair do |pair|
      errors = {nil.as(String?), nil.as(String?)}
      list_of_statements.each { |sql| errors = {pair.c_step(sql).outcome.error, pair.engine_step(sql).outcome.error} }
      {pair.c_step("COMMIT"), pair.engine_step("COMMIT")}.each(&.outcome.error.should be_nil)
      {outcome(errors[0], pair.c_path), outcome(errors[1], pair.engine_path)}
    end
  end

  private def self.outcome(error : String?, path : String) : Outcome
    connection = SQLiteQueryOracle::Connection.new(path)
    rows = ["SELECT * FROM t", "SELECT * FROM c", "PRAGMA foreign_key_check"].map do |sql|
      connection.query(sql).list_of_rows.map { |row| row.map(&.to_s).join("|") }
    end
    Outcome.new(error, rows[0], rows[1], rows[2].size)
  ensure
    connection.try(&.close)
  end
end

describe "a statement that can leave an orphan (#382)" do
  refused = "FOREIGN KEY constraint failed"
  if SQLiteEngineReferenceLibrary.linked?
    it "undoes a DELETE that RAISE(FAIL) ends in its cascade" do
      of_c, of_engine = ForeignKeyOrphanFixture.outcomes([
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a)",
        "CREATE TABLE c(x REFERENCES t(id) ON DELETE CASCADE, y)",
        "INSERT INTO t VALUES (2, 2)", "INSERT INTO c VALUES (2, 2)",
        "CREATE TRIGGER r BEFORE DELETE ON c BEGIN SELECT RAISE(FAIL, 'x'); END",
        "BEGIN", "DELETE FROM t WHERE id = 2",
      ])
      {of_c, of_engine}.each(&.should eq(ForeignKeyOrphanFixture::Outcome.new(refused, ["2|2"], ["2|2"], 0)))
    end

    # The row keeps the missing key it had, so no row is newly without a parent and
    # the engine stores it. C counts it as a new one, with OR REPLACE and without.
    {"UPDATE t SET id = 5", "UPDATE OR REPLACE t SET id = 5"}.each do |sql|
      {"", " WITHOUT ROWID"}.each do |options|
        table = ["CREATE TABLE t(id INT PRIMARY KEY, d REFERENCES t(id) ON DELETE SET NULL)#{options}", "CREATE TABLE c(x)",
                 "INSERT INTO t VALUES (2, 6)", "PRAGMA foreign_keys = ON", "BEGIN"]

        it "stores #{sql} of a row that never had a parent#{options}, which C refuses (#399)" do
          of_c, of_engine = ForeignKeyOrphanFixture.outcomes(table + [sql])
          of_engine.should eq(ForeignKeyOrphanFixture::Outcome.new(nil, ["5|6"], [] of String, 1))
          of_c.should eq(ForeignKeyOrphanFixture::Outcome.new(refused, ["2|6"], [] of String, 1))
        end

        it "just past the boundary: refuses #{sql}, d = 7, another missing key#{options}" do
          of_c, of_engine = ForeignKeyOrphanFixture.outcomes(table + ["#{sql}, d = 7"])
          {of_c, of_engine}.each(&.should eq(ForeignKeyOrphanFixture::Outcome.new(refused, ["2|6"], [] of String, 1)))
        end
      end
    end

    # C runs its checks and actions for the key the row had before the trigger;
    # the engine for the key the UPDATE or DELETE takes away.
    {"UPDATE" => {"UPDATE t SET a = 20", ["1|20"], ["20"], ["11"]}, "DELETE" => {"DELETE FROM t", [] of String, [] of String, ["11"]}}.each do |event, expected|
      sql, rows_of_t, children, children_of_c = expected
      it "cascades the #{event} of a key a BEFORE trigger moved to the children it has now (#268)" do
        of_c, of_engine = ForeignKeyOrphanFixture.outcomes([
          "PRAGMA foreign_keys = ON",
          "CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER UNIQUE)",
          "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE)",
          "INSERT INTO t VALUES (1, 10)", "INSERT INTO c VALUES (10)",
          "CREATE TRIGGER r BEFORE #{event} ON t WHEN old.a = 10 BEGIN UPDATE t SET a = 11; END",
          "BEGIN", sql,
        ])
        of_engine.should eq(ForeignKeyOrphanFixture::Outcome.new(nil, rows_of_t, children, 0))
        of_c.should eq(ForeignKeyOrphanFixture::Outcome.new(nil, rows_of_t, children_of_c, 1))
      end
    end

    # The row without a parent was stored with foreign keys off. The trigger
    # gives it one, and the UPDATE takes it away again.
    it "refuses an UPDATE that takes away the parent its trigger gave an old orphan" do
      of_c, of_engine = ForeignKeyOrphanFixture.outcomes([
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER UNIQUE)",
        "CREATE TABLE c(x REFERENCES t(a))",
        "INSERT INTO t VALUES (1, 10)", "INSERT INTO c VALUES (11)",
        "CREATE TRIGGER r BEFORE UPDATE ON t WHEN old.a = 10 BEGIN UPDATE t SET a = 11; END",
        "PRAGMA foreign_keys = ON", "BEGIN", "UPDATE t SET a = 20",
      ])
      of_engine.should eq(ForeignKeyOrphanFixture::Outcome.new(refused, ["1|10"], ["11"], 1))
      of_c.should eq(ForeignKeyOrphanFixture::Outcome.new(nil, ["1|20"], ["11"], 1))
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("a statement after which C keeps an orphan")
  end
end
