require "spec"
require "../../../support/sqlite_engine/foreign_key_truth"
require "../../../support/sqlite_engine/replace_differential"

# A row that loses its parent, or is stored without one, beside an old row that
# never had one (#491). C SQLite 3.51.0 keeps a sum: the old row's repair takes
# one off for a row it never counted, and the new row goes unnoticed. The engine
# refuses the statement or the COMMIT: a named difference (#382).
#
# Each example states the rows foreign_key_check reports afterward, by table and
# rowid, so an old row and a new one with the same missing key are told apart.
private module LostParentFixture
  alias Query = Grant::SQLiteEngine::Query

  ON       = "PRAGMA foreign_keys = ON"
  PUT_OFF  = "PRAGMA defer_foreign_keys = ON"
  DEFERRED = " DEFERRABLE INITIALLY DEFERRED"
  # The two ways a violation waits for COMMIT: the clause of the key, and the
  # statements that follow BEGIN.
  WAYS_TO_WAIT = {"a deferred key" => {DEFERRED, [] of String}, "PRAGMA defer_foreign_keys" => {"", [PUT_OFF]}}

  enum Outcome : UInt8
    Accepted
    Refused
  end

  # Registers one example. Every statement before the last is accepted, and the
  # last ends as *outcome* says, on C as *outcome_in_c* says.
  def self.check(description : String, outcome : Outcome, list_of_statements : Array(String), list_of_orphans : Array(String) = [] of String,
                 outcome_in_c : Outcome = outcome) : Nil
    it "#{outcome.to_s.downcase}: #{description}" do
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      list_of_statements[0...-1].each { |sql| error_of(session, sql).should be_nil }
      error = error_of(session, list_of_statements.last)
      orphans(session).should eq(list_of_orphans)
      error.should eq(message(outcome))
      if SQLiteEngineReferenceLibrary.linked?
        ReplaceDifferential.last_errors(list_of_statements).first.should eq(message(outcome_in_c))
      end
    end
  end

  private def self.message(outcome : Outcome) : String?
    ForeignKeyTruth::REFUSED if outcome.refused?
  end

  private def self.error_of(session : Query::Session, sql : String) : String?
    query = session.prepare(sql)
    while query.step
    end
  rescue error : Query::ConstraintError
    error.message
  end

  # The table and rowid of each row without a parent.
  private def self.orphans(session : Query::Session) : Array(String)
    query = session.prepare("PRAGMA foreign_key_check")
    rows = [] of String
    while query.step
      rows << query.row[0, 2].join('|')
    end
    rows
  end

  # Tables p and t, whose d refers to p.
  def self.parent_and_child(clause : String = "") : Array(String)
    ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause})"]
  end

  # Table t, which refers to its own a, and table c, which refers to it too. Row
  # 2 of t is a child of row 1.
  def self.two_children(on_delete : String = "") : Array(String)
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a)#{on_delete})",
     "CREATE TABLE c(x REFERENCES t(a)#{on_delete} ON UPDATE CASCADE, y)",
     "INSERT INTO t VALUES (1, 1, 1, NULL), (2, 2, 2, 1)"]
  end
end

describe "a row that loses its parent beside one that never had any (#491)" do
  accepted, refused = LostParentFixture::Outcome::Accepted, LostParentFixture::Outcome::Refused
  on = LostParentFixture::ON

  describe "in one ordinary statement" do
    LostParentFixture.check("a parent's key moves to the value an old orphan names", refused,
      LostParentFixture.parent_and_child + ["INSERT INTO p VALUES (1)", "INSERT INTO t VALUES (1, 1), (2, 6)", on, "UPDATE p SET id = 6 WHERE id = 1"],
      ["t|2"], outcome_in_c: accepted)
    LostParentFixture.check("at the boundary: no row names the old key, so the old orphan only gets its parent", accepted,
      LostParentFixture.parent_and_child + ["INSERT INTO p VALUES (1)", "INSERT INTO t VALUES (2, 6)", on, "UPDATE p SET id = 6 WHERE id = 1"])
    LostParentFixture.check("just past the boundary: there is no old orphan", refused,
      LostParentFixture.parent_and_child + ["INSERT INTO p VALUES (1)", "INSERT INTO t VALUES (1, 1)", on, "UPDATE p SET id = 6 WHERE id = 1"])
    LostParentFixture.check("a REPLACE takes one parent away and brings the old orphan's", refused,
      LostParentFixture.two_children + ["INSERT INTO c(rowid, x, y) VALUES (2, 6, 2)", on, "INSERT OR REPLACE INTO t VALUES (1, 6, 1, NULL)"],
      ["c|2"], outcome_in_c: accepted)
  end

  describe "under a trigger that moves the key" do
    before_update = "CREATE TRIGGER r0 BEFORE UPDATE ON t WHEN old.a = 1 BEGIN UPDATE t SET a = 6 WHERE id = old.id; END"
    after_update = "CREATE TRIGGER r0 AFTER UPDATE ON t WHEN old.a = 1 BEGIN UPDATE t SET a = 7 WHERE id = old.id; END"

    LostParentFixture.check("BEFORE UPDATE", refused,
      LostParentFixture.two_children + ["INSERT INTO c VALUES (1, 1), (6, 2)", before_update, on, "UPDATE t SET b = 3"], ["c|2"], outcome_in_c: accepted)
    LostParentFixture.check("AFTER UPDATE, with ON DELETE CASCADE keys", refused,
      LostParentFixture.two_children(" ON DELETE CASCADE") + ["INSERT INTO c VALUES (1, 1)", "INSERT INTO c VALUES (7, 2)", after_update, on, "UPDATE t SET b = 3"],
      ["c|2"], outcome_in_c: accepted)
    LostParentFixture.check("at the boundary: no row of t names the key", accepted,
      LostParentFixture.two_children + ["UPDATE t SET d = NULL", "INSERT INTO c VALUES (1, 1), (6, 2)", before_update, on, "UPDATE t SET b = 3"])
  end

  LostParentFixture::WAYS_TO_WAIT.each do |way, (clause, put_off)|
    describe "in a transaction with #{way}" do
      own = ["CREATE TABLE t(id INTEGER PRIMARY KEY, n, d REFERENCES t(id)#{clause})", "INSERT INTO t VALUES (1, 0, 99), (2, 0, NULL)", on, "BEGIN"] + put_off
      other = LostParentFixture.parent_and_child(clause) + ["INSERT INTO t VALUES (1, 99)", on, "BEGIN"] + put_off

      LostParentFixture.check("the old orphan is written, a new one stored and the old one deleted", refused,
        own + ["UPDATE t SET n = 1 WHERE id = 1", "UPDATE t SET d = 98 WHERE id = 2", "DELETE FROM t WHERE id = 1", "COMMIT"], ["t|2"], outcome_in_c: accepted)
      LostParentFixture.check("a new orphan is stored and the old one set to NULL", refused,
        own + ["UPDATE t SET d = 98 WHERE id = 2", "UPDATE t SET d = NULL WHERE id = 1", "COMMIT"], ["t|2"], outcome_in_c: accepted)
      LostParentFixture.check("a new orphan is stored and the old one gets its parent", refused,
        own + ["UPDATE t SET d = 98 WHERE id = 2", "INSERT INTO t VALUES (99, 0, NULL)", "COMMIT"], ["t|2"], outcome_in_c: accepted)
      LostParentFixture.check("a new orphan is stored, the old one gets its parent, and the new one is written again", refused,
        own + ["UPDATE t SET d = 98 WHERE id = 2", "INSERT INTO t VALUES (99, 0, NULL)", "UPDATE t SET n = 5 WHERE id = 2", "COMMIT"], ["t|2"], outcome_in_c: accepted)
      # The parent takes two off a sum of one, and C refuses any sum but 0.
      LostParentFixture.check("a second row names the old orphan's key, and then the parent comes", accepted,
        other + ["INSERT INTO t VALUES (2, 99)", "INSERT INTO p VALUES (99)", "COMMIT"], outcome_in_c: refused)
      LostParentFixture.check("just past the boundary: the same, and a third row stays without a parent", refused,
        other + ["INSERT INTO t VALUES (2, 99)", "INSERT INTO p VALUES (99)", "INSERT INTO t VALUES (3, 98)", "COMMIT"], ["t|3"], outcome_in_c: accepted)
      LostParentFixture.check("at the boundary: the old orphan is only written", accepted, own + ["UPDATE t SET n = 1 WHERE id = 1", "COMMIT"], ["t|1"])
      LostParentFixture.check("at the boundary: the old orphan is deleted", accepted, own + ["DELETE FROM t WHERE id = 1", "COMMIT"])
      LostParentFixture.check("at the boundary: the new orphan gets its parent as well", accepted,
        own + ["UPDATE t SET d = 98 WHERE id = 2", "DELETE FROM t WHERE id = 1", "INSERT INTO t VALUES (98, 0, NULL)", "COMMIT"])
      # C, 0.32.1 and 0.32.2 all accept it, and no row is newly without a parent.
      LostParentFixture.check("the old orphan's own key is written while another row waits for its parent", accepted,
        own + ["UPDATE t SET d = 5 WHERE id = 2", "UPDATE t SET id = 3 WHERE id = 1", "INSERT INTO t VALUES (5, 0, NULL)", "COMMIT"], ["t|3"])
      LostParentFixture.check("both name the same missing key, the new orphan first", refused,
        other + ["INSERT INTO t VALUES (2, 99)", "DELETE FROM t WHERE id = 1", "COMMIT"], ["t|2"], outcome_in_c: accepted)
      LostParentFixture.check("both name the same missing key, the old orphan first", refused,
        other + ["DELETE FROM t WHERE id = 1", "INSERT INTO t VALUES (2, 99)", "COMMIT"], ["t|2"])

      describe "when the waiting row" do
        waiting = other + ["INSERT INTO t VALUES (2, 98)"]

        LostParentFixture.check("gets another rowid and stays without a parent", refused,
          waiting + ["DELETE FROM t WHERE id = 1", "UPDATE t SET id = 3 WHERE id = 2", "COMMIT"], ["t|3"], outcome_in_c: accepted)
        LostParentFixture.check("at the boundary: gets another rowid and then its parent", accepted,
          waiting + ["UPDATE t SET id = 3 WHERE id = 2", "INSERT INTO p VALUES (98)", "COMMIT"], ["t|1"])
        LostParentFixture.check("is repaired, and the old orphan takes the rowid it had", accepted,
          waiting + ["UPDATE t SET id = 3 WHERE id = 2", "UPDATE t SET id = 2 WHERE id = 1", "UPDATE t SET d = NULL WHERE id = 3", "COMMIT"], ["t|2"])
        LostParentFixture.check("is in a table that is renamed", refused,
          waiting + ["DELETE FROM t WHERE id = 1", "ALTER TABLE t RENAME TO u", "COMMIT"], ["u|2"], outcome_in_c: accepted)
        LostParentFixture.check("at the boundary: is in a table that is dropped", accepted, waiting + ["DROP TABLE t", "COMMIT"])
        LostParentFixture.check("at the boundary: is taken back by ROLLBACK TO", accepted,
          other + ["SAVEPOINT s", "INSERT INTO t VALUES (2, 98)", "ROLLBACK TO s", "DELETE FROM t WHERE id = 1", "COMMIT"])
        LostParentFixture.check("just past the boundary: has only its repair taken back by ROLLBACK TO", refused,
          waiting + ["SAVEPOINT s", "DELETE FROM t WHERE id = 1", "DELETE FROM t WHERE id = 2", "ROLLBACK TO s", "COMMIT"], ["t|1", "t|2"])
      end
    end
  end

  describe "when the parent column has no type and the child is an INTEGER" do
    waiting = ["CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(x INTEGER REFERENCES p(a)#{LostParentFixture::DEFERRED})", on, "BEGIN", "INSERT INTO c VALUES (1)"]

    LostParentFixture.check("a new parent holds the number as text", refused, waiting + ["INSERT INTO p VALUES ('1')", "COMMIT"], ["c|1"], outcome_in_c: accepted)
    LostParentFixture.check("at the boundary: a new parent holds the number", accepted, waiting + ["INSERT INTO p VALUES (1)", "COMMIT"])
  end
end
