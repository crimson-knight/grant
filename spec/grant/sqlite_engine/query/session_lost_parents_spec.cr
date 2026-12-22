require "spec"
require "../../../../src/grant/sqlite_engine"

# The rows a Session's transaction left without a parent: how it starts with
# none, commits by them and gives them back. lost_parent_spec.cr compares the
# statements with C SQLite 3.51.0.
module SessionLostParentsFixture
  # A self-reference with two old orphans that name the key 50.
  def self.session : Grant::SQLiteEngine::Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    run(session, "CREATE TABLE s(a UNIQUE, x REFERENCES s(a) DEFERRABLE INITIALLY DEFERRED)")
    run(session, "INSERT INTO s VALUES (1, 50), (2, 50)")
    session.foreign_keys = true
    session
  end

  def self.run(session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  new_orphan = "INSERT INTO s VALUES (3, 99)"

  describe "#foreign_keys=" do
    it "makes prepared statements compile again" do
      session = SessionLostParentsFixture.session
      before = session.schema_stamp
      session.foreign_keys = false
      session.foreign_keys?.should be_false
      session.schema_stamp.should_not eq(before)
    end

    context "at the boundary: the setting it has" do
      it "leaves them as they are" do
        session = SessionLostParentsFixture.session
        before = session.schema_stamp
        session.foreign_keys = true
        session.schema_stamp.should eq(before)
      end
    end

    context "just past the boundary: turned on after the statement was prepared" do
      it "refuses the row the statement would have stored" do
        session = SessionLostParentsFixture.session
        session.foreign_keys = false
        query = session.prepare(new_orphan)
        session.foreign_keys = true
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { query.step }
      end
    end
  end

  describe "#begin_transaction" do
    it "starts with no row" do
      session = SessionLostParentsFixture.session
      session.begin_transaction
      session.lost_parents.empty?.should be_true
    end

    context "at the boundary: the transaction before it was rolled back with a row" do
      it "starts with none" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        session.rollback_transaction
        session.begin_transaction
        session.lost_parents.empty?.should be_true
      end
    end

    context "just past the boundary: a transaction already open" do
      it "refuses and keeps its rows" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        expect_raises(Grant::SQLiteEngine::SQLError, "cannot start a transaction within a transaction") { session.begin_transaction }
        session.lost_parents.size.should eq(1)
      end
    end
  end

  describe "#commit_transaction" do
    it "commits with no row, though two old orphans are stored" do
      session = SessionLostParentsFixture.session
      session.begin_transaction
      session.commit_transaction
      session.in_transaction?.should be_false
    end

    context "at the boundary: a row whose parent came" do
      it "commits and forgets it" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (99, NULL)")
        session.commit_transaction
        session.lost_parents.empty?.should be_true
      end
    end

    context "just past the boundary: the parent of the two old orphans came instead" do
      it "refuses, keeps the transaction open and commits once the row is repaired" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (50, NULL)")
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { session.commit_transaction }
        session.in_transaction?.should be_true
        session.lost_parents.size.should eq(1)
        SessionLostParentsFixture.run(session, "DELETE FROM s WHERE a = 3")
        session.commit_transaction
        session.in_transaction?.should be_false
      end
    end
  end

  describe "#commit_refused?" do
    # Whether a COMMIT would be refused in a transaction that ran *list_of_statements*.
    refused = ->(list_of_statements : Array(String)) do
      session = SessionLostParentsFixture.session
      session.begin_transaction
      list_of_statements.each { |sql| SessionLostParentsFixture.run(session, sql) }
      session.commit_refused?
    end

    it "is true while a new row waits for its parent" do
      refused.call([new_orphan]).should be_true
    end

    context "at the boundary: the parent of the waiting row came" do
      it "is false, though the old orphans are there" do
        refused.call([new_orphan, "INSERT INTO s VALUES (99, NULL)"]).should be_false
      end
    end

    context "just past the boundary: no row waits" do
      it "is not true" do
        refused.call(["INSERT INTO s VALUES (3, 1)"]).should_not be_true
      end
    end
  end

  # As in C, a statement no check can abort keeps what it did before a runtime
  # error, inside a transaction (#490). C stores the orphan it left.
  describe "#commit_transaction after a DELETE that failed halfway through its cascade" do
    failed = ->(failing_row : Int32, schema : String) do
      session = SessionLostParentsFixture.session
      ["ATTACH ':memory:' AS aux", "CREATE TABLE #{schema}.p(id INTEGER PRIMARY KEY)", "CREATE TABLE #{schema}.c(id INTEGER PRIMARY KEY, x REFERENCES p(id) ON DELETE CASCADE)", "CREATE TABLE #{schema}.log(id INTEGER PRIMARY KEY)",
       "CREATE TRIGGER #{schema}.z BEFORE DELETE ON c WHEN old.id = #{failing_row} BEGIN INSERT OR IGNORE INTO log VALUES ('abc'); END",
       "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1, 1), (2, 1), (3, 2)", "BEGIN"].each { |sql| SessionLostParentsFixture.run(session, sql) }
      expect_raises(Grant::SQLiteEngine::SQLError, "datatype mismatch") { SessionLostParentsFixture.run(session, "DELETE FROM p") }
      session
    end

    commits_once_the_child_is_gone = ->(session : Grant::SQLiteEngine::Query::Session) do
      expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { session.commit_transaction }
      SessionLostParentsFixture.run(session, "DROP TRIGGER z")
      SessionLostParentsFixture.run(session, "DELETE FROM c WHERE id = 2")
      session.commit_transaction
      !session.in_transaction?
    end

    it "refuses while a child is left without its parent, and commits once it is deleted" do
      commits_once_the_child_is_gone.call(failed.call(2, "main")).should be_true
    end

    it "does the same when only an attached file is written" do
      commits_once_the_child_is_gone.call(failed.call(2, "aux")).should be_true
    end

    context "at the boundary: it failed on the first child of the last parent" do
      it "commits once that parent is back" do
        session = failed.call(3, "main")
        SessionLostParentsFixture.run(session, "INSERT OR IGNORE INTO p VALUES (2)")
        session.commit_transaction
        session.in_transaction?.should be_false
      end
    end

    context "just past the boundary: a later statement leaves no row of its own" do
      it "accepts that statement, and still refuses COMMIT for the rows of the failed one" do
        session = failed.call(2, "main")
        SessionLostParentsFixture.run(session, "INSERT INTO p VALUES (7)")
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { session.commit_transaction }
      end
    end
  end

  describe "#savepoint" do
    it "remembers the rows it opened with" do
      session = SessionLostParentsFixture.session
      session.begin_transaction
      SessionLostParentsFixture.run(session, new_orphan)
      session.savepoint("s")
      SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (4, 98)")
      session.rollback_to("s")
      session.lost_parents.size.should eq(1)
    end

    context "at the boundary: one inside another" do
      it "keeps the rows of each" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        {"INSERT INTO s VALUES (3, 99)", "INSERT INTO s VALUES (4, 98)", "INSERT INTO s VALUES (5, 97)"}.each_with_index do |sql, position|
          session.savepoint("s#{position}")
          SessionLostParentsFixture.run(session, sql)
        end
        session.rollback_to("s2")
        session.lost_parents.size.should eq(2)
        session.rollback_to("s1")
        session.lost_parents.size.should eq(1)
      end
    end

    context "just past the boundary: it is released" do
      it "keeps the later rows, and cannot be gone back to" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        session.savepoint("s")
        SessionLostParentsFixture.run(session, new_orphan)
        session.release("s")
        session.lost_parents.size.should eq(1)
        expect_raises(Grant::SQLiteEngine::SQLError, "no such savepoint: s") { session.rollback_to("s") }
      end
    end
  end

  # A million waiting rows take tens of megabytes, so their sets must go, not
  # only the rows in them.
  describe "the memory for the rows" do
    held = ->(session : Grant::SQLiteEngine::Query::Session) do
      lost = session.lost_parents
      {lost.@list_of_children.size, lost.@list_of_changes.size, session.@spare_write_run.try(&.@lost_parents)}
    end
    waiting = -> do
      session = SessionLostParentsFixture.session
      ["BEGIN", "SAVEPOINT v", new_orphan].each { |sql| SessionLostParentsFixture.run(session, sql) }
      session
    end

    it "is held while a row waits, and given back by COMMIT, ROLLBACK and RELEASE" do
      [["INSERT INTO s VALUES (99, NULL)", "COMMIT"], ["ROLLBACK"], ["DELETE FROM s WHERE a = 3", "COMMIT"]].each do |list_of_statements|
        session = waiting.call
        held.call(session).should eq({1, 1, nil})
        list_of_statements.each { |sql| SessionLostParentsFixture.run(session, sql) }
        held.call(session).should eq({0, 0, nil})
      end
      session = SessionLostParentsFixture.session
      ["SAVEPOINT v", new_orphan, "DELETE FROM s WHERE a = 3", "RELEASE v"].each { |sql| SessionLostParentsFixture.run(session, sql) }
      held.call(session).should eq({0, 0, nil})
    end

    context "at the boundary: an immediate key's rows, found again within one statement" do
      it "is given back when that statement ends, inside a transaction and outside" do
        [["BEGIN"], [] of String].each do |list_of_statements|
          session = SessionLostParentsFixture.session
          (list_of_statements + ["CREATE TABLE i(a UNIQUE, x REFERENCES i(a))", "INSERT INTO i VALUES (1, 2), (2, 1)"]).each { |sql| SessionLostParentsFixture.run(session, sql) }
          held.call(session).should eq({0, 0, nil})
        end
      end
    end

    context "just past the boundary: COMMIT is refused" do
      it "is still held, for the next COMMIT" do
        session = waiting.call
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { SessionLostParentsFixture.run(session, "COMMIT") }
        held.call(session).should eq({1, 1, nil})
      end
    end
  end

  describe "#rollback_to" do
    it "goes back to the rows the savepoint opened with" do
      session = SessionLostParentsFixture.session
      session.begin_transaction
      session.savepoint("s")
      SessionLostParentsFixture.run(session, new_orphan)
      session.rollback_to("s")
      session.lost_parents.empty?.should be_true
    end

    context "at the boundary: a savepoint opened with one row, which is then deleted" do
      it "brings the row back, twice" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        session.savepoint("s")
        2.times do
          SessionLostParentsFixture.run(session, "DELETE FROM s WHERE a = 3")
          session.lost_parents.empty?.should be_true
          session.rollback_to("s")
          session.lost_parents.size.should eq(1)
        end
      end
    end

    context "just past the boundary: no such savepoint" do
      it "refuses and keeps the rows" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        expect_raises(Grant::SQLiteEngine::SQLError, "no such savepoint: s") { session.rollback_to("s") }
        session.lost_parents.size.should eq(1)
      end
    end
  end

  describe "#finish_pending_commit" do
    it "commits an INSERT RETURNING without a violation and counts its row" do
      session = SessionLostParentsFixture.session
      total = session.total_changes
      SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (4, 1) RETURNING a")
      session.pending_commit?.should be_false
      session.changes.should eq(1)
      session.total_changes.should eq(total + 1)
    end

    context "at the boundary: an INSERT RETURNING whose second row is the parent of the first" do
      it "commits both rows" do
        session = SessionLostParentsFixture.session
        total = session.total_changes
        SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (3, 99), (99, NULL) RETURNING a")
        session.total_changes.should eq(total + 2)
      end
    end

    context "just past the boundary: one whose rows give two old orphans a parent and leave a new one" do
      it "undoes it and counts none of its rows" do
        session = SessionLostParentsFixture.session
        total = session.total_changes
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (3, 99), (50, NULL) RETURNING a")
        end
        session.pending_commit?.should be_false
        session.lost_parents.empty?.should be_true
        session.changes.should eq(0)
        session.total_changes.should eq(total)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  new_orphan = "INSERT INTO s VALUES (3, 99)"

  describe "#forget_lost_parents" do
    it "leaves no row of the statement" do
      session = SessionLostParentsFixture.session
      table = session.write_table("s") || raise "no table s"
      run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
      run.lost_parents.add(table, table.list_of_foreign_keys.first, 1_i64)
      run.forget_lost_parents
      run.leaves_an_orphan?.should be_false
    end

    context "at the boundary: the statement lost none" do
      it "changes nothing" do
        run = Grant::SQLiteEngine::Query::WriteRun.new(SessionLostParentsFixture.session, [] of Grant::SQLiteEngine::Value)
        run.forget_lost_parents
        run.lost_parents.empty?.should be_true
      end
    end

    context "just past the boundary: the rows that wait for COMMIT" do
      it "does not touch them" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value).forget_lost_parents
        session.lost_parents.empty?.should_not be_true
      end
    end
  end
  # Rows 1 and 2 of s are old orphans, and row 9 is a parent.
  judge = ->(rowid : Int64, sql : String) do
    session = SessionLostParentsFixture.session
    SessionLostParentsFixture.run(session, "INSERT INTO s VALUES (9, NULL)")
    SessionLostParentsFixture.run(session, sql)
    table = session.write_table("s") || raise "no table s"
    run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
    run.lost_parents.add(table, table.list_of_foreign_keys.first, rowid)
    run
  end

  describe "#leaves_an_orphan?" do
    it "finds a remembered row without a parent" do
      judge.call(1_i64, "PRAGMA user_version").leaves_an_orphan?.should be_true
    end

    context "at the boundary: its parent came" do
      it "finds none, though another old orphan is stored" do
        judge.call(1_i64, "UPDATE s SET x = 9 WHERE a = 1").leaves_an_orphan?.should be_false
      end
    end

    context "at the boundary: another row waits for COMMIT without a parent" do
      it "looks at no such row, so a statement costs the same however many wait" do
        session = SessionLostParentsFixture.session
        session.begin_transaction
        SessionLostParentsFixture.run(session, new_orphan)
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        run.holds_an_orphan?(session.lost_parents).should be_true
        run.leaves_an_orphan?.should be_false
      end
    end

    context "just past the boundary: no row is remembered" do
      it "finds none" do
        run = Grant::SQLiteEngine::Query::WriteRun.new(SessionLostParentsFixture.session, [] of Grant::SQLiteEngine::Value)
        run.leaves_an_orphan?.should_not be_true
      end
    end
  end

  describe "#holds_an_orphan?" do
    it "finds a row that no parent repairs any more, though its parent is there" do
      run = judge.call(1_i64, "UPDATE s SET x = 9 WHERE a = 1")
      table = run.table("s")
      run.lost_parents.leave_unrepaired(table, table.list_of_foreign_keys.first)
      run.holds_an_orphan?(run.lost_parents).should be_true
    end

    context "at the boundary: the rows alone decide" do
      it "finds its parent" do
        run = judge.call(1_i64, "UPDATE s SET x = 9 WHERE a = 1")
        table = run.table("s")
        run.lost_parents.leave_unrepaired(table, table.list_of_foreign_keys.first)
        run.holds_an_orphan?(run.lost_parents, compares_rows: true).should be_false
      end
    end

    context "just past the boundary: the row is gone, or its reference is NULL" do
      it "finds none" do
        {"DELETE FROM s WHERE a = 1", "UPDATE s SET x = NULL WHERE a = 1"}.each do |sql|
          run = judge.call(1_i64, sql)
          run.holds_an_orphan?(run.lost_parents).should_not be_true
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::SchemaAlteration do
  describe "#perform" do
    # A row of t waits for a parent in p under the second of two keys.
    waiting = -> do
      session = SessionLostParentsFixture.session
      ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE t(id INTEGER PRIMARY KEY, x REFERENCES p(id), y REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)",
       "BEGIN", "INSERT INTO t VALUES (1, NULL, 5)"].each { |sql| SessionLostParentsFixture.run(session, sql) }
      session
    end

    it "takes the waiting rows along when the table is renamed" do
      session = waiting.call
      SessionLostParentsFixture.run(session, "ALTER TABLE t RENAME TO u")
      table = session.write_table("u") || raise "no table u"
      session.lost_parents.includes?(table, table.list_of_foreign_keys[1], 1_i64).should be_true
    end

    context "at the boundary: DROP COLUMN takes out the key before theirs" do
      it "moves them to the key's new place" do
        session = waiting.call
        SessionLostParentsFixture.run(session, "ALTER TABLE t DROP COLUMN x")
        table = session.write_table("t") || raise "no table t"
        session.lost_parents.includes?(table, table.list_of_foreign_keys[0], 1_i64).should be_true
      end
    end

    context "just past the boundary: the statement is refused" do
      it "leaves them where they are" do
        session = waiting.call
        expect_raises(Grant::SQLiteEngine::SQLError, "there is already another table or index with this name: p") do
          SessionLostParentsFixture.run(session, "ALTER TABLE t RENAME TO p")
        end
        table = session.write_table("t") || raise "no table t"
        session.lost_parents.includes?(table, table.list_of_foreign_keys[1], 1_i64).should be_true
      end
    end
  end
end
