require "spec"
require "../../../support/sqlite_engine/replace_workload"

# A parent row's child rows, found through an index where C SQLite 3.51.0 may
# use one, next to C (#468): the rows left, the errors, the change counters, the
# order child triggers fire in, foreign_key_check and integrity_check. A child
# row the search misses shows as an orphan, or as a delete C refuses.
#
# Each child table here has an index whose order is not that of the rowids.
private module ForeignKeyChildrenFixture
  LOG = ["CREATE TABLE log(x)",
         "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO log VALUES ('d' || old.id); END",
         "CREATE TRIGGER u AFTER UPDATE ON c BEGIN INSERT INTO log VALUES ('u' || old.id || ' ' || quote(new.x)); END"]

  # Runs *writes* with foreign keys on and reads back what they left.
  def self.check(description : String, tables : Array(String), writes : Array(String)) : Nil
    ReplaceDifferential.check(description, tables + LOG + ["PRAGMA foreign_keys = ON"] + writes +
                                           ["SELECT x FROM log ORDER BY rowid", "SELECT * FROM c ORDER BY 1", "PRAGMA foreign_key_check"])
  end

  # A parent with one key column, a child table and its rows.
  def self.tables(parent_type : String, child_type : String, clauses : String, list_of_indexes : Array(String)) : Array(String)
    ["CREATE TABLE p(k #{parent_type} PRIMARY KEY, v)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x #{child_type} DEFAULT 3 REFERENCES p(k) #{clauses}, v)"] +
      list_of_indexes +
      ["INSERT INTO p VALUES (1, 0), (2, 0), (3, 0)",
       "INSERT INTO c VALUES (1, 2, 40), (2, 1, 30), (3, 2, 20), (4, 2, 30), (5, NULL, 0), (6, 1, 10)"]
  end

  # The errors of *list_of_statements* on the engine and the rows *query* reads.
  def self.rows_after(list_of_statements : Array(String), query : String = "SELECT id, x, typeof(x) FROM c ORDER BY id") : Array(String)
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    found = [] of String
    (list_of_statements + [query]).each do |sql|
      statement = session.prepare(sql)
      while statement.step
        found << statement.row.join('|')
      end
    rescue error : Grant::SQLiteEngine::Error
      found << error.message.to_s
    end
    found
  end

  # Runs *count* random workloads from *seed* on and reports all that differ.
  def self.check_random(description : String, seed : UInt64, count : UInt64) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      differences = (seed...seed + count).compact_map do |number|
        difference = ReplaceDifferential.run(ReplaceWorkload.of_kind("children", number), compares_total_changes: false).difference
        "seed #{number}: #{difference}" if difference
      end
      differences.should eq([] of String)
    end
  end
end

private alias Fixture = ForeignKeyChildrenFixture

describe "The child rows of a parent row, next to C (#468)" do
  writes = ["DELETE FROM p WHERE k = 2", "UPDATE p SET k = 9 WHERE k = 1", "REPLACE INTO p VALUES (9, 5)", "DELETE FROM p"]

  describe "every action, with two indexes that fit" do
    indexes = ["CREATE INDEX i ON c(x, v)", "CREATE INDEX j ON c(x DESC)"]
    ["CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT", "NO ACTION"].each do |action|
      ["", " DEFERRABLE INITIALLY DEFERRED"].each do |deferred|
        Fixture.check("ON DELETE and ON UPDATE #{action}#{deferred}",
          Fixture.tables("INTEGER", "INTEGER", "ON DELETE #{action} ON UPDATE #{action}#{deferred}", indexes), writes)
      end
    end
  end

  describe "an index C may not use for the key" do
    actions = "ON DELETE CASCADE ON UPDATE CASCADE"
    index = ["CREATE INDEX i ON c(x, v)"]
    Fixture.check("on a column without a type", Fixture.tables("INTEGER", "", actions, index), ["INSERT INTO c VALUES (7, 2, 1), (8, 2.0, 2)"] + writes)
    Fixture.check("with another collation", ["CREATE TABLE p(k TEXT COLLATE NOCASE PRIMARY KEY)",
                                             "CREATE TABLE c(id INTEGER PRIMARY KEY, x TEXT REFERENCES p(k) #{actions})", "CREATE INDEX i ON c(x)",
                                             "INSERT INTO p VALUES ('a'), ('b')", "INSERT INTO c VALUES (1, 'A'), (2, 'a'), (3, 'B')"],
      ["UPDATE p SET k = 'c' WHERE k = 'b'", "DELETE FROM p WHERE k = 'a'"])
    Fixture.check("that leaves some child rows out", Fixture.tables("INTEGER", "INTEGER", actions, ["CREATE INDEX i ON c(x) WHERE v > 25"]), writes)
  end

  # C compares a text value with a number in one way for the look-up of a parent
  # and in others for its children. The engine follows the look-up: a child is a
  # row that foreign_key_check pairs with the parent (#413, #382).
  describe "a type on the child that is not the parent's (#413, #386)" do
    it "gives the rows the same children with an index as without" do
      list_of_wrong = [] of String
      {"INTEGER", "", "TEXT", "REAL"}.each do |parent_type|
        {"INTEGER", "", "TEXT", "REAL"}.each do |child_type|
          tables = ["CREATE TABLE p(k #{parent_type} UNIQUE)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x #{child_type} REFERENCES p(k) ON DELETE CASCADE ON UPDATE CASCADE)",
                    "INSERT INTO p VALUES (1), (2), ('3'), (4.5)", "INSERT INTO c VALUES (1, 1), (2, '1'), (3, 2), (4, '2'), (5, 3), (6, '3'), (7, '2.0'), (8, 2.0), (9, '4.5')"]
          writes = ["PRAGMA foreign_keys = ON", "DELETE FROM p WHERE k = 1", "UPDATE p SET k = 9 WHERE k = '3'", "DELETE FROM p WHERE k = 2", "DELETE FROM p"]
          scanned = Fixture.rows_after(tables + writes)
          indexed = Fixture.rows_after(tables + ["CREATE INDEX i ON c(x)"] + writes)
          list_of_wrong << "#{parent_type} and #{child_type}: #{indexed} instead of #{scanned}" unless indexed == scanned
        end
      end
      list_of_wrong.should eq([] of String)
    end

    {"a UNIQUE, b TEXT" => true, "a TEXT UNIQUE, b TEXT" => false, "a UNIQUE, b" => false, "a INTEGER PRIMARY KEY, b INTEGER" => false}.each do |columns, refused|
      it "#{refused ? "refuses" : "accepts, as C does,"} an UPDATE of a row to its own old key with #{columns}" do
        rows = Fixture.rows_after(["CREATE TABLE t(#{columns} REFERENCES t(a) ON UPDATE SET NULL)", "INSERT INTO t VALUES (1, NULL)", "PRAGMA foreign_keys = ON",
                                   "UPDATE t SET a = 21, b = 1"], "SELECT a, b FROM t")
        rows.should eq(refused ? ["FOREIGN KEY constraint failed", "1|"] : ["21|"])
      end
    end
  end

  describe "a child row the statement itself changes" do
    self_table = "CREATE TABLE c(id INTEGER PRIMARY KEY, x INTEGER REFERENCES c(id) ON DELETE CASCADE ON UPDATE CASCADE)"
    rows = "INSERT INTO c VALUES (1, 1), (2, 1), (3, 2), (4, 2), (5, 3)"
    Fixture.check("is found in a table that refers to itself", [self_table, "CREATE INDEX i ON c(x)", rows],
      ["UPDATE c SET id = 20 WHERE id = 2", "DELETE FROM c WHERE id = 20", "DELETE FROM c WHERE id = 1"])
    Fixture.check("is skipped once a trigger of the action deleted it",
      Fixture.tables("INTEGER", "INTEGER", "ON DELETE CASCADE", ["CREATE INDEX i ON c(x, v)"]) +
      ["CREATE TRIGGER e AFTER DELETE ON c WHEN old.id = 1 BEGIN DELETE FROM c WHERE id = 4; UPDATE c SET v = 99 WHERE id = 3; END"],
      ["DELETE FROM p WHERE k = 2"])
  end

  describe "random tables, indexes, triggers and writes" do
    4.times { |batch| Fixture.check_random("match in batch #{batch + 1}", batch.to_u64 * 15 + 1, 15_u64) }
  end
end
