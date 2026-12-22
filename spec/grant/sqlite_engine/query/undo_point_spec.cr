require "spec"
require "../../../../src/grant/sqlite_engine"

# The savepoint WriteRun opens inside a statement, for a REPLACE's delete that a
# later key of the same row can still take back (#352, #382).
# replace_skipped_insert_differential_spec.cr compares whole statements with C.
private module UndoPointFixture
  alias Query = Grant::SQLiteEngine::Query

  # A session inside a transaction that has written row 1 of t.
  def self.with_session(& : Query::Session -> Nil) : Nil
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(
      Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")))
    run(session, "PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY)",
      "CREATE TABLE c(x REFERENCES t(id) DEFERRABLE INITIALLY DEFERRED)", "BEGIN", "INSERT INTO t VALUES (1)")
    yield session
  ensure
    session.database.close if session
  end

  def self.run(session : Query::Session, *list_of_statements : String) : Nil
    list_of_statements.each do |sql|
      query = session.prepare(sql)
      while query.step
      end
    end
  end

  def self.ids(session : Query::Session) : Array(Grant::SQLiteEngine::Value)
    rows(session, "SELECT id FROM t ORDER BY id")
  end

  # The values of every row *sql* returns, in one list.
  def self.rows(session : Query::Session, sql : String) : Array(Grant::SQLiteEngine::Value)
    list = [] of Grant::SQLiteEngine::Value
    query = session.prepare(sql)
    while query.step
      list.concat(query.row)
    end
    list
  end

  # A session with rows 1 and 2 of p, whose last key takes *action*, and a child
  # of row 1 that waits for COMMIT. Row 1 is there at the end of every example,
  # so no deferred violation may be left and COMMIT passes.
  def self.with_parent_and_child(action : String, & : Query::Session -> Nil) : Nil
    with_session do |session|
      run(session, "CREATE TABLE p(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE, b UNIQUE ON CONFLICT #{action})",
        "CREATE TABLE k(x REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)",
        "INSERT INTO p VALUES (1, 1, 1), (2, 2, 2)", "INSERT INTO k VALUES (1)")
      yield session
      session.deferred_violations.nothing_counted?.should be_true
      run(session, "COMMIT")
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#open_undo_point" do
    it "opens each point inside the one before it" do
      UndoPointFixture.with_session do |session|
        depth = session.open_undo_point
        session.open_undo_point.should eq(depth + 1)
      end
    end

    context "at the boundary: one write has opened the transaction" do
      it "returns the depth of the savepoint it opens" do
        UndoPointFixture.with_session do |session|
          depth = session.open_undo_point
          depth.should eq(session.database.pager.savepoint_depth)
        end
      end
    end

    context "just past the boundary: no write transaction is open" do
      it "raises" do
        UndoPointFixture.with_session do |session|
          UndoPointFixture.run(session, "COMMIT")
          expect_raises(Grant::SQLiteEngine::Error, "no write transaction is open") { session.open_undo_point }
        end
      end
    end
  end

  describe "#close_undo_point" do
    context "at the boundary: the innermost open point" do
      it "keeps what was written since" do
        UndoPointFixture.with_session do |session|
          before = session.database.pager.savepoint_depth
          depth = session.open_undo_point
          UndoPointFixture.run(session, "INSERT INTO t VALUES (2)")
          session.close_undo_point(depth)
          session.database.pager.savepoint_depth.should eq(before)
          UndoPointFixture.ids(session).should eq([1, 2])
        end
      end
    end

    it "leaves the writes to the point around it" do
      UndoPointFixture.with_session do |session|
        outer = session.open_undo_point
        inner = session.open_undo_point
        UndoPointFixture.run(session, "INSERT INTO t VALUES (2)")
        session.close_undo_point(inner)
        session.undo_to(outer)
        UndoPointFixture.ids(session).should eq([1])
      end
    end

    context "just past the boundary: a point already closed" do
      it "changes nothing" do
        UndoPointFixture.with_session do |session|
          depth = session.open_undo_point
          UndoPointFixture.run(session, "INSERT INTO t VALUES (2)")
          2.times { session.close_undo_point(depth) }
          (session.database.pager.savepoint_depth >= depth).should be_false
          UndoPointFixture.ids(session).should eq([1, 2])
        end
      end
    end
  end

  describe "#undo_to" do
    context "at the boundary: the innermost open point" do
      it "takes back what was written since, and closes the point" do
        UndoPointFixture.with_session do |session|
          before = session.database.pager.savepoint_depth
          depth = session.open_undo_point
          UndoPointFixture.run(session, "INSERT INTO t VALUES (2)", "DELETE FROM t WHERE id = 1")
          session.undo_to(depth)
          session.database.pager.savepoint_depth.should eq(before)
          UndoPointFixture.ids(session).should eq([1])
        end
      end
    end

    it "takes back the writes of the points inside it" do
      UndoPointFixture.with_session do |session|
        outer = session.open_undo_point
        UndoPointFixture.run(session, "INSERT INTO t VALUES (2)")
        session.open_undo_point
        UndoPointFixture.run(session, "INSERT INTO t VALUES (3)")
        session.undo_to(outer)
        UndoPointFixture.ids(session).should eq([1])
      end
    end

    it "keeps the writes of the point around it" do
      UndoPointFixture.with_session do |session|
        outer = session.open_undo_point
        UndoPointFixture.run(session, "INSERT INTO t VALUES (2)")
        inner = session.open_undo_point
        UndoPointFixture.run(session, "INSERT INTO t VALUES (3)")
        session.undo_to(inner)
        session.close_undo_point(outer)
        UndoPointFixture.ids(session).should eq([1, 2])
      end
    end

    it "leaves the counters to its caller, which restores them (WriteRun::UndoPoint)" do
      UndoPointFixture.with_session do |session|
        total = session.total_changes
        depth = session.open_undo_point
        UndoPointFixture.run(session, "INSERT INTO c VALUES (9)")
        session.undo_to(depth)
        session.total_changes.should eq(total + 1)
        session.deferred_violations.of_deferred_keys.should eq(1)
      end
    end

    context "just past the boundary: a point already closed" do
      it "changes nothing" do
        UndoPointFixture.with_session do |session|
          depth = session.open_undo_point
          UndoPointFixture.run(session, "INSERT INTO t VALUES (2)")
          session.close_undo_point(depth)
          (session.database.pager.savepoint_depth >= depth).should be_false
          session.undo_to(depth)
          UndoPointFixture.ids(session).should eq([1, 2])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#check_constraints" do
    it "stores the new row in place of the one it REPLACEs, and counts it" do
      UndoPointFixture.with_parent_and_child("IGNORE") do |session|
        total = session.total_changes
        UndoPointFixture.run(session, "INSERT INTO p VALUES (1, 5, 9) ON CONFLICT(a) DO NOTHING")
        UndoPointFixture.rows(session, "SELECT * FROM p ORDER BY id").should eq([1, 5, 9, 2, 2, 2])
        (session.total_changes - total).should eq(1)
      end
    end

    context "at the boundary: the last key skips the row after the REPLACE deleted one" do
      it "restores the row, the deferred violations and total_changes()" do
        UndoPointFixture.with_parent_and_child("IGNORE") do |session|
          total = session.total_changes
          UndoPointFixture.run(session, "INSERT INTO p VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING")
          UndoPointFixture.rows(session, "SELECT * FROM p ORDER BY id").should eq([1, 1, 1, 2, 2, 2])
          session.total_changes.should eq(total)
        end
      end
    end

    context "just past the boundary: the last key fails the statement" do
      it "restores the same, and raises" do
        UndoPointFixture.with_parent_and_child("FAIL") do |session|
          expect_raises(Exception, "UNIQUE constraint failed: p.b") do
            UndoPointFixture.run(session, "INSERT INTO p VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING")
          end
          UndoPointFixture.rows(session, "SELECT * FROM p ORDER BY id").should eq([1, 1, 1, 2, 2, 2])
        end
      end
    end
  end
end
