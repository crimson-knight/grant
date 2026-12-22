require "spec"
require "../../../support/sqlite_engine/foreign_key_truth"
require "../../../support/sqlite_engine/replace_differential"

# What foreign keys make of rows without a parent that the statement or the
# transaction did not cause, and of violations PRAGMA defer_foreign_keys put off
# before it was turned off again. C SQLite 3.51.0 forgets those, and its COMMIT
# stores the orphans; the engine refuses them: a named difference (#382).
private module CommitJudgeFixture
  alias Query = Grant::SQLiteEngine::Query
  alias ForeignKeyCheck = Query::ForeignKeyCheck

  ON         = "PRAGMA foreign_keys = ON"
  OFF        = "PRAGMA foreign_keys = OFF"
  PUT_OFF    = "PRAGMA defer_foreign_keys = ON"
  PUT_OFF_NO = "PRAGMA defer_foreign_keys = OFF"

  # The outcome of the last statement.
  enum Outcome : UInt8
    Accepted
    Refused
  end

  # A session in which *list_of_statements* ran.
  def self.session_after(*list_of_statements : String) : Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_statements.each { |sql| error_of(session, sql).should be_nil }
    session
  end

  # The parent rows of the foreign key of table c.
  def self.parent_rows(session : Query::Session) : Query::ParentRows?
    child = session.write_table("c") || raise "no table c"
    Query::ParentRows.for_child(Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value), child.list_of_foreign_keys.first, child)
  end

  # Runs *list_of_statements*: one that starts with ! is refused for a foreign
  # key, every other one before the last is accepted, and the last ends as
  # *outcome* says, on C as *outcome_in_c* says. Afterward foreign_key_check
  # reports *orphan_count* rows. Without *beside_c*, C has no such statement.
  def self.check(description : String, outcome : Outcome, list_of_statements : Array(String), orphan_count : Int32 = outcome.refused? ? 1 : 0,
                 outcome_in_c : Outcome = outcome, beside_c : Bool = true) : Nil
    it "#{outcome.to_s.downcase}: #{description}" do
      pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
      session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
      list_of_statements.each_with_index do |sql, position|
        refused = position == list_of_statements.size - 1 ? outcome.refused? : sql.starts_with?('!')
        error_of(session, sql.lchop('!')).should eq(refused ? ForeignKeyTruth::REFUSED : nil)
      end
      ForeignKeyCheck.new(session, nil, compares_rows: true).rows.size.should eq(orphan_count)
      if beside_c && SQLiteEngineReferenceLibrary.linked?
        c_error, _ = ReplaceDifferential.last_errors(list_of_statements.map(&.lchop('!')))
        c_error.should eq(outcome_in_c.refused? ? ForeignKeyTruth::REFUSED : nil)
      end
    end
  end

  def self.error_of(session : Query::Session, sql : String) : String?
    query = session.prepare(sql)
    while query.step
    end
  rescue error : Query::ConstraintError
    error.message
  end

  # The statements of a migration that builds table *name* again with *ddl*,
  # which creates new_*name*, from the rows *copied* selects.
  def self.rebuild(name : String, ddl : String, copied : String) : Array(String)
    [ddl, "INSERT INTO new_#{name} #{copied}", "DROP TABLE #{name}", "ALTER TABLE new_#{name} RENAME TO #{name}"]
  end
end

describe Grant::SQLiteEngine::Query::DeferredViolations do
  describe "#without_deferral" do
    counts = Grant::SQLiteEngine::Query::DeferredViolations

    it "sets the violations of immediate keys aside, and ON brings them back" do
      aside = counts.new(of_deferred_keys: 1_i64, of_immediate_keys: 2_i64).without_deferral
      aside.should eq(counts.new(of_deferred_keys: 1_i64, set_aside: 2_i64, rows_decide: true))
      aside.with_deferral.should eq(counts.new(of_deferred_keys: 1_i64, of_immediate_keys: 2_i64, rows_decide: true))
    end

    context "at the boundary: one count above zero and one below" do
      it "still asks the rows, for neither hides the other" do
        counts.new(of_deferred_keys: 1_i64, of_immediate_keys: -1_i64).refuse_commit?.should be_false
        counts.new(of_deferred_keys: 1_i64, of_immediate_keys: -1_i64).without_deferral.refuse_commit?.should be_true
      end
    end

    context "just past the boundary: nothing is counted" do
      it "does not ask the rows" do
        counts.new.without_deferral.rows_decide.should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ParentRows do
  describe ".for_child" do
    it "finds the parent columns of a table without the key" do
      session = CommitJudgeFixture.session_after("CREATE TABLE p(v, a)", "CREATE TABLE c(x REFERENCES p(a))", "INSERT INTO p VALUES (1, 5)")
      CommitJudgeFixture.parent_rows(session).try(&.parent_exists?([5_i64] of Grant::SQLiteEngine::Value)).should be_true
    end

    context "at the boundary: the key names no column, and the PRIMARY KEY has as many as the child" do
      it "takes the PRIMARY KEY's" do
        session = CommitJudgeFixture.session_after("CREATE TABLE p(v, a PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p)", "INSERT INTO p VALUES (1, 5)")
        CommitJudgeFixture.parent_rows(session).try(&.parent_exists?([5_i64] of Grant::SQLiteEngine::Value)).should be_true
      end
    end

    context "just past the boundary: no table with such a column" do
      it "is nil for a missing column, a view and a missing table" do
        {"CREATE TABLE p(v)", "CREATE VIEW p AS SELECT 5 AS a", "CREATE TABLE other(a)"}.each do |parent|
          session = CommitJudgeFixture.session_after(parent, "CREATE TABLE c(x REFERENCES p(a))")
          CommitJudgeFixture.parent_rows(session).should_not be_a(Grant::SQLiteEngine::Query::ParentRows)
        end
      end
    end
  end

  describe "#parent_exists?" do
    parent = CommitJudgeFixture.parent_rows(CommitJudgeFixture.session_after("CREATE TABLE p(a TEXT COLLATE NOCASE)", "CREATE TABLE c(x REFERENCES p(a))",
      "INSERT INTO p VALUES (NULL), ('5'), ('b')")) || raise "no table p"

    it "finds the value in any row" do
      parent.parent_exists?(["b"] of Grant::SQLiteEngine::Value).should be_true
    end

    context "at the boundary: a value equal only by the parent column's type or collation" do
      it "finds it" do
        parent.parent_exists?([5_i64] of Grant::SQLiteEngine::Value).should be_true
        parent.parent_exists?(["B"] of Grant::SQLiteEngine::Value).should be_true
      end
    end

    context "just past the boundary: a value no row holds" do
      it "does not find it" do
        parent.parent_exists?([5.0] of Grant::SQLiteEngine::Value).should_not be_true
        parent.parent_exists?(["c"] of Grant::SQLiteEngine::Value).should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#defer_foreign_keys=" do
    open = {CommitJudgeFixture::ON, "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id))", "BEGIN",
            CommitJudgeFixture::PUT_OFF, "INSERT INTO c VALUES (5)"}

    it "leaves a repaired transaction to its rows once it is off" do
      session = CommitJudgeFixture.session_after(*open)
      session.defer_foreign_keys = false
      CommitJudgeFixture.error_of(session, "INSERT INTO p VALUES (5)").should be_nil
      CommitJudgeFixture.error_of(session, "COMMIT").should be_nil
    end

    context "at the boundary: off and on again" do
      it "counts the repair" do
        session = CommitJudgeFixture.session_after(*open)
        session.defer_foreign_keys = false
        session.defer_foreign_keys = true
        CommitJudgeFixture.error_of(session, "INSERT INTO p VALUES (5)").should be_nil
        session.deferred_violations.of_immediate_keys.should eq(0)
      end
    end

    context "just past the boundary: off, and the row is not repaired" do
      it "refuses the COMMIT" do
        session = CommitJudgeFixture.session_after(*open)
        session.defer_foreign_keys = false
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, ForeignKeyTruth::REFUSED) { session.commit_transaction }
      end
    end
  end

  accepted = CommitJudgeFixture::Outcome::Accepted
  refused = CommitJudgeFixture::Outcome::Refused
  on = CommitJudgeFixture::ON
  put_off = CommitJudgeFixture::PUT_OFF
  put_off_no = CommitJudgeFixture::PUT_OFF_NO
  initially_deferred = " DEFERRABLE INITIALLY DEFERRED"

  describe "an UPDATE OR REPLACE of a row that had no parent before foreign_keys was on" do
    {"", " WITHOUT ROWID"}.each do |without_rowid|
      {"", initially_deferred}.each do |deferred|
        kind = "#{deferred}#{without_rowid}"
        parent = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, x REFERENCES p(id)#{deferred})#{without_rowid}",
                  "INSERT INTO t VALUES (1, 1, 99), (2, 2, NULL)", on]
        CommitJudgeFixture.check("another column is set and replaces a row#{kind}", accepted, parent + ["UPDATE OR REPLACE t SET a = 2 WHERE id = 1"], orphan_count: 1)
        CommitJudgeFixture.check("the same in a transaction#{kind}", accepted, parent + ["BEGIN", "UPDATE OR REPLACE t SET a = 2 WHERE id = 1", "COMMIT"], orphan_count: 1)
        CommitJudgeFixture.check("at the boundary: another column is set and replaces nothing#{kind}", accepted, parent + ["UPDATE OR REPLACE t SET a = 3 WHERE id = 1"], orphan_count: 1)
        CommitJudgeFixture.check("just past the boundary: its reference is set to another missing row#{kind}", refused, parent + ["UPDATE OR REPLACE t SET a = 2, x = 98 WHERE id = 1"])
        CommitJudgeFixture.check("the row names its own table#{kind}", accepted,
          ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(id)#{deferred})#{without_rowid}", "INSERT INTO t VALUES (1, 1, 99), (2, 2, NULL)", on,
           "UPDATE OR REPLACE t SET a = 2 WHERE id = 1"], orphan_count: 1)
      end
    end
  end

  # The UPDATE writes back what it read before the REPLACE's trigger ran.
  describe "an UPDATE whose REPLACE runs a trigger that changes the row's reference" do
    {7 => accepted, 8 => refused}.each do |value, outcome|
      CommitJudgeFixture.check("the value written back is #{value}, and 7 is there", outcome,
        ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, x REFERENCES p(id))",
         "CREATE TABLE q(y REFERENCES t(a) ON DELETE CASCADE)", "CREATE TRIGGER z AFTER DELETE ON q BEGIN UPDATE t SET x = #{15 - value} WHERE id = 1; END",
         "INSERT INTO p VALUES (7)", "INSERT INTO t VALUES (1, 1, #{value}), (2, 2, NULL)", "INSERT INTO q VALUES (2)", on, "UPDATE t SET a = 2 WHERE id = 1"],
        outcome_in_c: value == 7 ? refused : accepted)
    end
  end

  describe "the COMMIT after PRAGMA defer_foreign_keys = OFF" do
    {"", initially_deferred}.each do |deferred|
      empty = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id)#{deferred})"]
      open = [on, "BEGIN", put_off, "INSERT INTO c VALUES (2, 5)", put_off_no]
      CommitJudgeFixture.check("the row still has no parent#{deferred}", refused, empty + open + ["COMMIT"], outcome_in_c: accepted)
      CommitJudgeFixture.check("the same after ON again#{deferred}", refused, empty + open + [put_off, "COMMIT"], outcome_in_c: accepted)
      CommitJudgeFixture.check("the same by the RELEASE of the outermost savepoint#{deferred}", refused,
        empty + [on, "SAVEPOINT s", put_off, "INSERT INTO c VALUES (2, 5)", put_off_no, "RELEASE s"], outcome_in_c: accepted)
      {"INSERT INTO p VALUES (5)", "INSERT OR IGNORE INTO p VALUES (5)", "INSERT INTO p VALUES (5), (6)", "DELETE FROM c", "DROP TABLE c",
       "UPDATE c SET x = NULL"}.each do |repair|
        CommitJudgeFixture.check("#{repair} repairs it#{deferred}", accepted, empty + open + [repair, "COMMIT"])
        CommitJudgeFixture.check("#{repair} repairs it after a refused COMMIT#{deferred}", accepted, empty + open + ["!COMMIT", repair, "COMMIT"], beside_c: false)
      end
      CommitJudgeFixture.check("an UPDATE of the parent's key repairs it#{deferred}", accepted,
        empty + ["INSERT INTO p VALUES (1)"] + open + ["UPDATE p SET id = 5", "COMMIT"])

      # The orphan from before the transaction is not its business.
      old = empty + ["INSERT INTO c VALUES (1, 99)"]
      CommitJudgeFixture.check("an old orphan, and a savepoint from before the violation takes it back#{deferred}", accepted,
        old + [on, "BEGIN", "SAVEPOINT s", put_off, "INSERT INTO c VALUES (2, 5)", put_off_no, "ROLLBACK TO s", "INSERT INTO p VALUES (3)", "COMMIT"], orphan_count: 1)
      CommitJudgeFixture.check("an old orphan, and nothing is counted at OFF#{deferred}", accepted,
        old + [on, "BEGIN", put_off, "INSERT INTO c VALUES (2, 5)", "INSERT INTO p VALUES (5)", put_off_no, "COMMIT"], orphan_count: 1)
      CommitJudgeFixture.check("an old orphan, and OFF comes outside a transaction#{deferred}", accepted,
        old + [on, put_off, put_off_no, "BEGIN", "INSERT INTO p VALUES (3)", "COMMIT"], orphan_count: 1)
      CommitJudgeFixture.check("old orphans that a later INSERT of parents ends as well#{deferred}", accepted,
        empty + ["INSERT INTO c VALUES (1, 5), (3, 5)"] + open + ["INSERT INTO p VALUES (5), (6)", "COMMIT"])
      CommitJudgeFixture.check("ROLLBACK TO brings the violation back#{deferred}", refused,
        empty + [on, "BEGIN", put_off, "INSERT INTO c VALUES (2, 5)", "SAVEPOINT s", "DELETE FROM c", put_off_no, "ROLLBACK TO s", "COMMIT"])
    end

    # The count of a key declared DEFERRED misses no repair, so it is back at
    # zero. An immediate key's is not: the rows decide, and an old orphan is one.
    # 0.32.1 refuses it too.
    old_and_new = {"" => refused, initially_deferred => accepted}
    old_and_new.each do |deferred, outcome|
      CommitJudgeFixture.check("an old orphan is left, and the new one is repaired#{deferred}", outcome,
        ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id)#{deferred})", "INSERT INTO c VALUES (1, 99)", on,
         "BEGIN", put_off, "INSERT INTO c VALUES (2, 5)", put_off_no, "INSERT INTO p VALUES (5)", "COMMIT"], orphan_count: 1, outcome_in_c: accepted)
    end

    CommitJudgeFixture.check("the orphan is in a TEMP table", refused,
      [on, "CREATE TEMP TABLE p(id INTEGER PRIMARY KEY)", "CREATE TEMP TABLE c(x REFERENCES p(id))", "BEGIN", put_off, "INSERT INTO c VALUES (5)", put_off_no, "COMMIT"],
      orphan_count: 0, outcome_in_c: accepted)
    CommitJudgeFixture.check("OFF and ON again, an old orphan is left, and the new one is repaired", accepted,
      ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id))", "INSERT INTO c VALUES (1, 99)", on,
       "BEGIN", put_off, "INSERT INTO c VALUES (2, 5)", put_off_no, put_off, "INSERT INTO p VALUES (5)", "COMMIT"], orphan_count: 1)

    # A parent table made again without its key: every row is compared.
    {"", initially_deferred}.each do |deferred|
      without_key = ["CREATE TABLE p(a TEXT COLLATE NOCASE UNIQUE)", "CREATE TABLE c(x REFERENCES p(a)#{deferred})", "INSERT INTO p VALUES ('5'), ('b')",
                     "INSERT INTO c VALUES (5), ('B'), (NULL)", on, "BEGIN", put_off]
      new_p = "CREATE TABLE new_p(a TEXT COLLATE NOCASE)"
      CommitJudgeFixture.check("every row finds its parent in a table without the key#{deferred}", accepted,
        without_key + CommitJudgeFixture.rebuild("p", new_p, "SELECT a FROM p") + [put_off_no, "COMMIT"])
      CommitJudgeFixture.check("a row finds no parent in a table without the key#{deferred}", refused,
        without_key + CommitJudgeFixture.rebuild("p", new_p, "SELECT a FROM p WHERE a = 'b'") + [put_off_no, "COMMIT"], outcome_in_c: accepted)
      CommitJudgeFixture.check("the parent table has no such column any more#{deferred}", refused,
        without_key + CommitJudgeFixture.rebuild("p", "CREATE TABLE new_p(b)", "SELECT a FROM p") + [put_off_no, "COMMIT"], orphan_count: 2, outcome_in_c: accepted)
      CommitJudgeFixture.check("a view takes the parent's place#{deferred}", refused,
        without_key + ["DROP TABLE p", "CREATE VIEW p AS SELECT '5' AS a", put_off_no, "COMMIT"], orphan_count: 2, outcome_in_c: accepted)
      CommitJudgeFixture.check("the parent table is gone#{deferred}", refused,
        without_key + ["DROP TABLE p", put_off_no, "COMMIT"], orphan_count: 2, outcome_in_c: accepted)
    end
  end

  # A migration's table rebuild. A DROP TABLE counts the children of the rows it
  # deletes, and ALTER TABLE ... RENAME TO takes none of them off again.
  describe "a table rebuild" do
    {"", initially_deferred}.each do |deferred|
      two = ["CREATE TABLE p(id INTEGER PRIMARY KEY, v)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id)#{deferred})",
             "INSERT INTO p VALUES (1, 'a'), (2, 'b')", "INSERT INTO c VALUES (1, 1), (2, 2)", on]
      own = ["CREATE TABLE t(id INTEGER PRIMARY KEY, x REFERENCES t(id)#{deferred})", "INSERT INTO t VALUES (1, NULL), (2, 1), (3, 3)", on]
      new_p = "CREATE TABLE new_p(id INTEGER PRIMARY KEY, v, w)"
      new_c = "CREATE TABLE new_c(id INTEGER PRIMARY KEY, x REFERENCES p(id)#{deferred}, w)"
      new_t = "CREATE TABLE new_t(id INTEGER PRIMARY KEY, x REFERENCES t(id)#{deferred}, w)"
      new_t_of_its_own = new_t.sub("REFERENCES t(id)", "REFERENCES new_t(id)")
      {
        {"a parent table", two, "p", new_p, "(id, v) SELECT id, v FROM p", "(id, v) SELECT id, v FROM p WHERE id = 1", refused},
        {"a child table", two, "c", new_c, "(id, x) SELECT id, x FROM c", "(id, x) SELECT id, x + (id = 2) FROM c", accepted},
        {"a table that names itself", own, "t", new_t, "(id, x) SELECT id, x FROM t", "(id, x) SELECT id, x FROM t WHERE id <> 1", refused},
        {"a table whose copy names itself", own, "t", new_t_of_its_own, "(id, x) SELECT id, x FROM t", "(id, x) SELECT id, x FROM t WHERE id <> 1", accepted},
      }.each do |description, tables, name, ddl, all_rows, without_a_parent, outcome_when_put_off_to_the_end|
        valid = CommitJudgeFixture.rebuild(name, ddl, all_rows)
        broken = CommitJudgeFixture.rebuild(name, ddl, without_a_parent)
        CommitJudgeFixture.check("#{description}, foreign_keys OFF around it#{deferred}", accepted, tables + [CommitJudgeFixture::OFF, "BEGIN"] + valid + ["COMMIT"])
        CommitJudgeFixture.check("#{description}, defer_foreign_keys ON, and OFF before COMMIT#{deferred}", accepted, tables + ["BEGIN", put_off] + valid + [put_off_no, "COMMIT"])
        CommitJudgeFixture.check("#{description}, the same with a row that lost its parent#{deferred}", refused, tables + ["BEGIN", put_off] + broken + [put_off_no, "COMMIT"],
          outcome_in_c: accepted)
        # C and every version of the engine refuse the valid rows too when the
        # count of the DROP TABLE is still there.
        CommitJudgeFixture.check("#{description}, defer_foreign_keys ON until COMMIT#{deferred}", outcome_when_put_off_to_the_end, tables + ["BEGIN", put_off] + valid + ["COMMIT"],
          orphan_count: 0)
        CommitJudgeFixture.check("#{description}, the same with a row that lost its parent, ON until COMMIT#{deferred}", refused, tables + ["BEGIN", put_off] + broken + ["COMMIT"])
      end
    end
  end
end
