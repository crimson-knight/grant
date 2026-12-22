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

  describe "#begin_transaction" do
    it "starts with no row" do
      session = SessionLostParentsFixture.session
      session.begin_transaction
      session.lost_parents.empty?.should be_true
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
