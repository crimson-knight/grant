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
  # last ends as *outcome* says, on C as *outcome_in_c* says. *list_of_orphans* is
  # nil where foreign_key_check itself reports a parent table without the key. Without
  # *beside_c*, C refuses an earlier statement and is left out. *left* holds the
  # references of table c afterward.
  def self.check(description : String, outcome : Outcome, list_of_statements : Array(String), list_of_orphans : Array(String)? = [] of String,
                 outcome_in_c : Outcome = outcome, beside_c : Bool = true, left : Array(String)? = nil) : Nil
    it "#{outcome.to_s.downcase}: #{description}" do
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      list_of_statements[0...-1].each { |sql| error_of(session, sql).should be_nil }
      error = error_of(session, list_of_statements.last)
      orphans(session).should eq(list_of_orphans) if list_of_orphans
      error.should eq(message(outcome))
      rows(session, "SELECT x FROM c ORDER BY x").should eq(left) if left
      if beside_c && SQLiteEngineReferenceLibrary.linked?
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
    rows(session, "PRAGMA foreign_key_check", columns: 2)
  end

  # The first *columns* values of each row *sql* returns.
  private def self.rows(session : Query::Session, sql : String, columns : Int32 = 1) : Array(String)
    query = session.prepare(sql)
    rows = [] of String
    while query.step
      rows << query.row[0, columns].join('|')
    end
    rows
  end

  COUNTS = "SELECT changes(), total_changes()"

  # What `COUNTS` gives after *list_of_statements*, all of them accepted.
  def self.counts_after(list_of_statements : Array(String)) : String
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_statements.each { |sql| error_of(session, sql).should be_nil }
    query = session.prepare(COUNTS)
    query.step
    query.row.join('|')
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
      below_zero = ["INSERT INTO t VALUES (2, 99)", "INSERT INTO p VALUES (99)"]
      LostParentFixture.check("the same in a savepoint released before", accepted, other + ["SAVEPOINT s"] + below_zero + ["RELEASE s", "COMMIT"], outcome_in_c: refused)
      LostParentFixture.check("the same with a later row taken back by ROLLBACK TO", accepted,
        other + below_zero + ["SAVEPOINT s", "INSERT INTO t VALUES (3, 98)", "ROLLBACK TO s", "COMMIT"], outcome_in_c: refused)
      LostParentFixture.check("the same by the RELEASE of the outermost savepoint", accepted,
        other.map { |sql| sql == "BEGIN" ? "SAVEPOINT o" : sql } + below_zero + ["RELEASE o"], outcome_in_c: refused)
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

  describe "an old orphan that is written again" do
    old = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id), n)", "INSERT INTO t VALUES (1, 99, 0)", on]

    # C counts the reference it had before: a named difference (#382).
    LostParentFixture.check("an UPDATE writes the same reference", accepted, old + ["UPDATE t SET d = 99, n = 1 WHERE id = 1"], ["t|1"], outcome_in_c: refused)
    LostParentFixture.check("an upsert writes the same reference", accepted,
      old + ["INSERT INTO t VALUES (1, 99, 1) ON CONFLICT(id) DO UPDATE SET d = excluded.d, n = excluded.n"], ["t|1"], outcome_in_c: refused)
    LostParentFixture.check("its own key moves in a table that refers to itself", accepted,
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES t(id))", "INSERT INTO t VALUES (2, 6)", on, "UPDATE t SET id = 5"], ["t|5"], outcome_in_c: refused)
    LostParentFixture.check("just past the boundary: it names another missing key", refused, old + ["UPDATE t SET d = 98 WHERE id = 1"], ["t|1"])
    LostParentFixture.check("just past the boundary: the row was its own parent, and names its old key", refused,
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a))", "INSERT INTO t VALUES (1, 1, 1)", on, "UPDATE t SET a = 2, d = 1"])
  end

  LostParentFixture::WAYS_TO_WAIT.each do |way, (clause, put_off)|
    describe "beside a row that waits for COMMIT and is then repaired, with #{way}" do
      old = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause}, n)", "INSERT INTO t VALUES (1, 99, 0)", on, "BEGIN"] + put_off + ["INSERT INTO t VALUES (2, 5, 0)"]
      repair = ["INSERT INTO p VALUES (5)", "COMMIT"]

      LostParentFixture.check("the old orphan is written with the same reference", accepted, old + ["UPDATE t SET d = 99, n = 1 WHERE id = 1"] + repair, ["t|1"])
      # Without the waiting row C refuses these four as well: named (#382).
      LostParentFixture.check("the old orphan's parent comes and goes", refused, old + ["INSERT INTO p VALUES (99)", "DELETE FROM p WHERE id = 99"] + repair,
        ["t|1"], outcome_in_c: accepted)
      LostParentFixture.check("the old orphan is deleted and inserted again", refused, old + ["DELETE FROM t WHERE id = 1", "INSERT INTO t VALUES (1, 99, 1)"] + repair,
        ["t|1"], outcome_in_c: accepted)
      LostParentFixture.check("the old orphan is replaced by the same row", refused, old + ["INSERT OR REPLACE INTO t VALUES (1, 99, 1)"] + repair,
        ["t|1"], outcome_in_c: accepted)
      LostParentFixture.check("the old orphan gets another missing key", refused, old + ["UPDATE t SET d = 98 WHERE id = 1"] + repair, ["t|1"], outcome_in_c: accepted)
    end

    describe "when the schema changes under a row that waits, with #{way}" do
      begins = [on, "BEGIN"] + put_off
      p, q = "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE q(id INTEGER PRIMARY KEY)"
      child = [p, "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause})", "INSERT INTO p VALUES (5)", "INSERT INTO t VALUES (1, 5)"] + begins

      LostParentFixture.check("a key before its own is dropped with its column", refused,
        [p, q, "CREATE TABLE t(id INTEGER PRIMARY KEY, x REFERENCES q(id)#{clause}, d REFERENCES p(id)#{clause})"] + begins +
        ["INSERT INTO t VALUES (1, NULL, 5)", "ALTER TABLE t DROP COLUMN x", "COMMIT"], ["t|1"])
      LostParentFixture.check("a column with a key is added before a key of the table", refused,
        [p, q, "CREATE TABLE t(id INTEGER PRIMARY KEY, d, FOREIGN KEY(d) REFERENCES p(id)#{clause})"] + begins +
        ["INSERT INTO t VALUES (1, 5)", "ALTER TABLE t ADD COLUMN x REFERENCES q(id)", "COMMIT"], ["t|1"])
      LostParentFixture.check("its parent table is dropped by a statement of its own", refused, (child - begins) + [on, "DROP TABLE p"]) if put_off.empty?
      LostParentFixture.check("its parent table is dropped", refused, child + ["DROP TABLE p", "COMMIT"], ["t|1"])
      LostParentFixture.check("a view takes the name of its parent table", refused, child + ["DROP TABLE p", "CREATE VIEW p AS SELECT 5 AS id", "COMMIT"], nil)
      rebuilt = ["INSERT INTO np(id) SELECT id FROM p", "DROP TABLE p", "ALTER TABLE np RENAME TO p", "COMMIT"]
      # C counts no repair for a RENAME. The refusal also undoes what DROP TABLE
      # did to a child with ON DELETE SET NULL, whose references it empties.
      renamed = child + ["CREATE TABLE np(id INTEGER PRIMARY KEY, w)"] + rebuilt
      LostParentFixture.check("its parent table is built again and renamed", refused, renamed)
      LostParentFixture.check("the same beside a child with ON DELETE SET NULL", refused,
        ["CREATE TABLE n(x REFERENCES p(id) ON DELETE SET NULL)", "INSERT INTO n VALUES (NULL)"] + child + ["UPDATE n SET x = 5"] + renamed[child.size..])
      LostParentFixture.check("at the boundary: the row is deleted after the RENAME", accepted, renamed[0...-1] + ["DELETE FROM t", "COMMIT"], outcome_in_c: refused)
      LostParentFixture.check("at the boundary: no row refers to the table built again", accepted,
        child + ["CREATE TABLE np(id INTEGER PRIMARY KEY, w)", "DELETE FROM t"] + rebuilt)
      LostParentFixture.check("its parent table is built again and copied back", accepted,
        child + ["CREATE TABLE cp AS SELECT * FROM p", "DROP TABLE p", "CREATE TABLE p(id INTEGER PRIMARY KEY, w)", "INSERT INTO p(id) SELECT id FROM cp", "COMMIT"])
      LostParentFixture.check("just past the boundary: its parent table is built again without the key", refused,
        child + ["CREATE TABLE np(id INT, w)"] + rebuilt, nil)

      # The RENAME alone repairs nothing. A parent row that arrives after it does.
      two = [p, "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause})", "INSERT INTO p VALUES (5), (6)", "INSERT INTO t VALUES (1, 5), (2, 6)"] +
            begins + ["CREATE TABLE np(id INTEGER PRIMARY KEY, w)"]
      drop, rename, insert = "DROP TABLE p", "ALTER TABLE np RENAME TO p", "INSERT INTO p(id) VALUES (5), (6)"
      copy, later = "INSERT INTO np(id) VALUES (5), (6)", "INSERT INTO np(id) VALUES (15), (16)"
      {"INSERT" => [insert], "INSERT OR REPLACE" => ["INSERT OR REPLACE INTO p(id) VALUES (5), (6)"],
       "a trigger" => ["CREATE TABLE s(x)", "CREATE TRIGGER g AFTER INSERT ON s BEGIN INSERT INTO p(id) VALUES (new.x); END", "INSERT INTO s VALUES (5), (6)"],
       "INSERT inside a savepoint" => ["SAVEPOINT s", insert, "RELEASE s"], "INSERT, undone and repeated" => ["SAVEPOINT s", insert, "ROLLBACK TO s", insert],
       "INSERT into a third table of the name" => [drop, p, insert]}.each do |name, list_of_statements|
        LostParentFixture.check("the parents come after the RENAME by #{name}", accepted, two + [drop, rename] + list_of_statements + ["COMMIT"])
      end
      {"UPDATE" => "UPDATE p SET id = id - 10", "an upsert" => "INSERT INTO p(id) VALUES (15), (16) ON CONFLICT(id) DO UPDATE SET id = id - 10"}.each do |name, sql|
        LostParentFixture.check("the parents get their keys after the RENAME by #{name}", accepted, two + [later, drop, rename, sql, "COMMIT"])
      end
      LostParentFixture.check("the RENAME is undone, and the parents go into a new table", accepted,
        two + [drop, "SAVEPOINT s", rename, "ROLLBACK TO s", p, insert, "COMMIT"])
      LostParentFixture.check("the parents of a TEXT key come after the RENAME", accepted,
        ["CREATE TABLE p(id TEXT UNIQUE)", "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause})", "INSERT INTO p VALUES (5)", "INSERT INTO t VALUES (1, '5')"] +
        begins + ["CREATE TABLE np(w, id TEXT UNIQUE)", drop, rename, "INSERT INTO p(id) VALUES (5)", "COMMIT"])
      LostParentFixture.check("just past the boundary: one of two parents comes after the RENAME", refused,
        two + [drop, rename, "INSERT INTO p(id) VALUES (5)", "COMMIT"], ["t|2"])
      LostParentFixture.check("half the parents come before the RENAME, half after", refused,
        two + ["INSERT INTO np(id) VALUES (5)", drop, rename, "INSERT INTO p(id) VALUES (6)", "COMMIT"])
      LostParentFixture.check("the parents come between the DROP and the RENAME", refused, two + [drop, copy, rename, "COMMIT"])
      LostParentFixture.check("another column of the parents is written after the RENAME", refused, two + [copy, drop, rename, "UPDATE p SET w = 1", "COMMIT"])
      LostParentFixture.check("the parents that came after the RENAME are undone", refused,
        two + [drop, rename, "SAVEPOINT s", insert, "ROLLBACK TO s", "COMMIT"], ["t|1", "t|2"])
      LostParentFixture.check("a parent that came after the RENAME is deleted", refused, two + [drop, rename, insert, "DELETE FROM p WHERE id = 5", "COMMIT"], ["t|1"])
      LostParentFixture.check("the RENAME is undone and made again with the parents", refused,
        two + [drop, "SAVEPOINT s", rename, "ROLLBACK TO s", copy, rename, "COMMIT"])
      # C counts one repair too few in these, for rows that all have a parent.
      {"half the parents come after the RENAME, and the child of the others is deleted" => ["INSERT INTO np(id) VALUES (5)", drop, rename, "INSERT INTO p(id) VALUES (6)", "DELETE FROM t WHERE id = 1"],
       "the parents are deleted and inserted again after the RENAME"                    => [copy, drop, rename, "DELETE FROM p", insert],
       "the parents are replaced after the RENAME"                                      => [copy, drop, rename, "INSERT OR REPLACE INTO p(id) VALUES (5), (6)"],
       "the children get another parent after the RENAME"                               => [copy, drop, rename, "UPDATE t SET d = 11 - d"],
       "the references are emptied after the RENAME"                                    => [copy, drop, rename, "UPDATE t SET d = NULL"]}.each do |name, list_of_statements|
        LostParentFixture.check(name, accepted, two + list_of_statements + ["COMMIT"], outcome_in_c: refused)
      end

      self_reference = ["CREATE TABLE p(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause})", "INSERT INTO p VALUES (1, 1), (2, 1)"] + begins +
                       ["CREATE TABLE np(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause})"]
      LostParentFixture.check("a table that refers to itself is filled after the RENAME", accepted, self_reference + [drop, rename, "INSERT INTO p VALUES (2, 1), (1, 1)", "COMMIT"])
      LostParentFixture.check("a row of it that waited before the RENAME gets its parent after it", accepted,
        self_reference + ["INSERT INTO np VALUES (2, 3)", drop, rename, "INSERT INTO p VALUES (3, 2)", "COMMIT"])
      LostParentFixture.check("just past the boundary: it gets another row", refused,
        self_reference + ["INSERT INTO np VALUES (2, 3)", drop, rename, "INSERT INTO p VALUES (4, 2)", "COMMIT"], ["p|2"])
      LostParentFixture.check("a table that refers to itself is copied before the RENAME", refused, self_reference + ["INSERT INTO np SELECT * FROM p", drop, rename, "COMMIT"])

      {"temp" => [] of String, "a" => ["ATTACH ':memory:' AS a"]}.each do |schema, attach|
        inside = ->(list : Array(String)) { attach + list.map(&.gsub(/(INTO|FROM|(?:CREATE|DROP|ALTER) TABLE) (np|p|t)\b/) { "#{$1} #{schema}.#{$2}" }) }
        LostParentFixture.check("the parents come after the RENAME in the schema #{schema}", accepted, inside.call(two + [drop, rename, insert, "COMMIT"]))
        LostParentFixture.check("they come before it in the schema #{schema}", refused, inside.call(two + [copy, drop, rename, "COMMIT"]))
        LostParentFixture.check("they come after it in main, not in the schema #{schema}", refused,
          inside.call(two + [drop, rename]) + ["CREATE TABLE main.p(id INTEGER PRIMARY KEY)", "INSERT INTO main.p VALUES (5), (6)", "COMMIT"], nil)
      end

      LostParentFixture.check("its rowid and the column of another key change in one UPDATE", refused,
        [p, q, "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{clause}, y REFERENCES q(id)#{clause})", "INSERT INTO q VALUES (1)"] + begins +
        ["INSERT INTO t VALUES (1, 5, NULL)", "UPDATE t SET id = 2, y = 1", "COMMIT"], ["t|2"])
      LostParentFixture.check("it is written while a parent of another collation is there, which then goes", refused,
        ["CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))", "CREATE TABLE c(x TEXT REFERENCES p#{clause}, n)"] + begins +
        ["INSERT INTO c VALUES ('a', 0)", "INSERT INTO p VALUES ('A')", "UPDATE c SET x = 'a', n = 1", "DELETE FROM p", "COMMIT"], ["c|1"])
    end
  end

  describe "a row that waits for COMMIT" do
    deferred = LostParentFixture::DEFERRED
    off = "PRAGMA defer_foreign_keys = OFF"
    child = LostParentFixture.parent_and_child + [on, "BEGIN", LostParentFixture::PUT_OFF, "INSERT INTO t VALUES (1, 5)", off]

    LostParentFixture.check("its reference is written again once the pragma is off", refused, child + ["UPDATE t SET d = 5"], ["t|1"])
    LostParentFixture.check("it gets another missing key once the pragma is off", refused, child + ["UPDATE t SET d = 6"], ["t|1"])
    LostParentFixture.check("at the boundary: it gets its parent after such a refusal", accepted, child + ["INSERT INTO p VALUES (5)", "UPDATE t SET d = 5", "COMMIT"])
    LostParentFixture.check("a RENAME of its table is taken back by ROLLBACK TO", refused,
      LostParentFixture.parent_and_child(deferred) + ["INSERT INTO t VALUES (9, 99)", on, "BEGIN", "INSERT INTO t VALUES (1, 5)", "SAVEPOINT s",
                                                      "ALTER TABLE t RENAME TO u", "DELETE FROM u WHERE id = 1", "ROLLBACK TO s", "COMMIT"], ["t|1", "t|9"])
    LostParentFixture.check("its PRIMARY KEY changes its case, and the row is deleted", accepted,
      ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(k TEXT COLLATE NOCASE PRIMARY KEY, d REFERENCES p(id)#{deferred}) WITHOUT ROWID", on, "BEGIN",
       "INSERT INTO t VALUES ('a', 5)", "UPDATE t SET k = 'A'", "DELETE FROM t WHERE k = 'a'", "COMMIT"])
    LostParentFixture.check("a table in temp has the same name, and its row alone is repaired", refused,
      LostParentFixture.parent_and_child(deferred) + ["CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "CREATE TEMP TABLE t(id INTEGER PRIMARY KEY, d REFERENCES p(id)#{deferred})",
                                                      on, "BEGIN", "INSERT INTO main.t VALUES (1, 5)", "INSERT INTO temp.t VALUES (1, 5)", "INSERT INTO temp.p VALUES (5)", "COMMIT"], ["t|1"])
    LostParentFixture.check("a statement of its own returns rows", refused,
      LostParentFixture.parent_and_child(deferred) + [on, "INSERT INTO t VALUES (1, 5) RETURNING id"])
  end

  # Parent and child are paired by the parent column's type alone, whether the
  # child looks for its parent or the parent for its children (fkParentChildEq).
  # C pairs the 2^53 + 1 of an INTEGER column with no REAL key, because it
  # compares it unrounded; the engine rounds it first.
  describe "when text and numbers are paired (#413)" do
    pairs = [
      {"TEXT", "", "'1042'", "1042"}, {"TEXT", "REAL", "'5.0'", "5"}, {"REAL", "TEXT", "5", "'5'"}, {"INTEGER", "", "2", "'2'"},
      {"TEXT", "INTEGER", "'1042'", "1042"}, {"INTEGER", "TEXT", "1042", "'01042'"}, {"REAL", "INTEGER", "9007199254740992", "9007199254740993"},
    ]
    pairs.each do |parent_type, child_type, parent, child|
      name = "#{parent} in a #{parent_type} key and #{child} in a #{child_type.presence || "typeless"} child"
      beside_c = child != "9007199254740993"
      rows = ["CREATE TABLE p(a #{parent_type} UNIQUE)", "CREATE TABLE c(x #{child_type} REFERENCES p(a)%s)", on, "INSERT INTO p VALUES (#{parent})", "INSERT INTO c VALUES (#{child})"]
      {"" => refused, " ON DELETE CASCADE" => accepted, " ON DELETE SET NULL" => accepted}.each do |action, outcome|
        LostParentFixture.check("DELETE of the parent#{action}: #{name}", outcome, rows.map(&.sub("%s", action)) + ["DELETE FROM p"], beside_c: beside_c)
        LostParentFixture.check("DROP TABLE of the parent#{action}: #{name}", outcome, rows.map(&.sub("%s", action)) + ["DROP TABLE p"], beside_c: beside_c)
      end
      LostParentFixture.check("at the boundary: another parent goes: #{name}", accepted,
        rows.map(&.sub("%s", "")) + ["INSERT INTO p VALUES (77)", "DELETE FROM p WHERE a = 77"], beside_c: beside_c)
    end

    # The child column's type would make these equal, and it is not asked.
    { {"TEXT", "INTEGER", "'2.0'", "2"}, {"TEXT", "NUMERIC", "'02'", "2"}, {"TEXT", "REAL", "'2'", "2"}, {"", "INTEGER", "'2'", "2"} }.each do |parent_type, child_type, parent, child|
      LostParentFixture.check("just past the boundary: #{parent} is no parent of #{child} (#{parent_type.presence || "typeless"}, #{child_type}), and may go", accepted,
        ["CREATE TABLE p(a #{parent_type} UNIQUE)", "CREATE TABLE c(x #{child_type} REFERENCES p(a) ON DELETE CASCADE)", "INSERT INTO c VALUES (#{child})", on,
         "INSERT INTO p VALUES (#{parent})", "DELETE FROM p"], ["c|1"])
    end
  end

  # DROP TABLE deletes and counts the rows of a table with a deferred key while a
  # row waits. The old orphan that goes makes C's sum 0, so C counts none (#382).
  it "counts the rows of a dropped table while a new row waits, though an old one went" do
    list_of_statements = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE w(d REFERENCES p(id)#{LostParentFixture::DEFERRED})",
                          "CREATE TABLE z(a REFERENCES p(id)#{LostParentFixture::DEFERRED})", "INSERT INTO w VALUES (9)", "INSERT INTO z VALUES (NULL), (NULL)", on,
                          "BEGIN", "INSERT INTO w VALUES (5)", "DELETE FROM w WHERE d = 9", "DROP TABLE z"]
    # Four rows were written and one deleted; the DROP adds two.
    LostParentFixture.counts_after(list_of_statements[0...-1]).should eq("1|5")
    LostParentFixture.counts_after(list_of_statements).should eq("2|7")
    if SQLiteEngineReferenceLibrary.linked?
      ReplaceDifferential.with_pair do |pair|
        list_of_statements.each { |sql| pair.c_connection.query(sql).error.should be_nil }
        pair.c_connection.query(LostParentFixture::COUNTS).list_of_rows.first.join('|').should eq("0|5")
      end
    end
  end

  describe "when the key's index has another collation than its column (#413)" do
    # C compares a row's own key by its bytes, and any other row's by the index.
    LostParentFixture.check("a row names its own key in another case", accepted,
      ["CREATE TABLE t(k TEXT NOT NULL, d TEXT REFERENCES t, PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID", on, "INSERT INTO t VALUES ('b', 'B')"], outcome_in_c: refused)
    LostParentFixture.check("just past the boundary: it names a key no row has", refused,
      ["CREATE TABLE t(k TEXT NOT NULL, d TEXT REFERENCES t, PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID", on, "INSERT INTO t VALUES ('b', 'C')"])
    LostParentFixture.check("the index ignores case, and the parent goes", refused,
      ["CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))", "CREATE TABLE c(x TEXT REFERENCES p)", on, "INSERT INTO p VALUES ('A')", "INSERT INTO c VALUES ('a')", "DELETE FROM p"],
      outcome_in_c: accepted)
    LostParentFixture.check("the column ignores case, and another parent comes", refused,
      ["CREATE TABLE p(a TEXT COLLATE NOCASE, PRIMARY KEY(a COLLATE BINARY))", "CREATE TABLE c(x TEXT REFERENCES p#{LostParentFixture::DEFERRED})", on,
       "INSERT INTO p VALUES ('a')", "INSERT INTO c VALUES ('a')", "BEGIN", "INSERT INTO c VALUES ('q')", "INSERT INTO p VALUES ('A')", "COMMIT"], ["c|2"], outcome_in_c: accepted)

    # An ON UPDATE action compares the old key with the new one. C does it by the
    # column's collation: it refuses the change where the child keeps its parent,
    # and stores a row without its parent where the child loses it.
    {"" => "", " WITHOUT ROWID" => " NOT NULL"}.each do |layout, not_null|
      {"SET NULL", "SET DEFAULT", "CASCADE", "RESTRICT", "NO ACTION"}.each do |action|
        LostParentFixture.check("the index ignores case, and the parent's case changes#{layout}, ON UPDATE #{action}", accepted,
          ["CREATE TABLE p(a TEXT#{not_null}, PRIMARY KEY(a COLLATE NOCASE))#{layout}", "CREATE TABLE c(x REFERENCES p ON UPDATE #{action})", on,
           "INSERT INTO p VALUES ('A')", "INSERT INTO c VALUES ('A')", "UPDATE p SET a = 'a'"], outcome_in_c: refused, left: ["A"])
      end
      {"SET NULL" => [""], "SET DEFAULT" => ["B"], "CASCADE" => ["a"]}.each do |action, left|
        LostParentFixture.check("the column ignores case, and the parent's case changes#{layout}, ON UPDATE #{action}", accepted,
          ["CREATE TABLE p(a TEXT COLLATE NOCASE#{not_null}, PRIMARY KEY(a COLLATE BINARY))#{layout}", "CREATE TABLE c(x DEFAULT 'B' REFERENCES p ON UPDATE #{action})", on,
           "INSERT INTO p VALUES ('A'), ('B')", "INSERT INTO c VALUES ('A')", "UPDATE p SET a = 'a' WHERE a = 'A' COLLATE BINARY"], left: left)
      end
      {"RESTRICT", "NO ACTION"}.each do |action|
        LostParentFixture.check("the column ignores case, and the parent's case changes#{layout}, ON UPDATE #{action}", refused,
          ["CREATE TABLE p(a TEXT COLLATE NOCASE#{not_null}, PRIMARY KEY(a COLLATE BINARY))#{layout}", "CREATE TABLE c(x REFERENCES p ON UPDATE #{action})", on,
           "INSERT INTO p VALUES ('A')", "INSERT INTO c VALUES ('A')", "UPDATE p SET a = 'a'"], outcome_in_c: accepted, left: ["A"])
      end
    end
  end

  describe "when '2' and 2 are in one key column without a type" do
    LostParentFixture.check("an upsert stores '2' beside the parent of 2", refused,
      ["CREATE TABLE t(id UNIQUE, a, d NUMERIC REFERENCES t(id))", "CREATE TRIGGER r AFTER UPDATE ON t BEGIN SELECT 1; END", "INSERT INTO t VALUES (2, 2, 2)", on,
       "INSERT INTO t VALUES ('2', 3, 9) ON CONFLICT(id) DO UPDATE SET a = 7"], outcome_in_c: accepted)
  end

  describe "when the parent column has no type and the child is an INTEGER" do
    waiting = ["CREATE TABLE p(a UNIQUE)", "CREATE TABLE c(x INTEGER REFERENCES p(a)#{LostParentFixture::DEFERRED})", on, "BEGIN", "INSERT INTO c VALUES (1)"]

    LostParentFixture.check("a new parent holds the number as text", refused, waiting + ["INSERT INTO p VALUES ('1')", "COMMIT"], ["c|1"], outcome_in_c: accepted)
    LostParentFixture.check("at the boundary: a new parent holds the number", accepted, waiting + ["INSERT INTO p VALUES (1)", "COMMIT"])
  end
end
