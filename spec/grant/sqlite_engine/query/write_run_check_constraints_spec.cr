require "spec"
require "../../../../src/grant/sqlite_engine"

# A key that refuses or skips the row is checked before the rowid's REPLACE
# deletes the old one, so the old row and its child stay (#352, #382).
# replace_skipped_insert_differential_spec.cr compares whole statements with C.
private module CheckConstraintsFixture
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
  # so COMMIT passes.
  def self.with_parent_and_child(action : String, & : Query::Session -> Nil) : Nil
    with_session do |session|
      run(session, "CREATE TABLE p(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE, b UNIQUE ON CONFLICT #{action})",
        "CREATE TABLE k(x REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)",
        "INSERT INTO p VALUES (1, 1, 1), (2, 2, 2)", "INSERT INTO k VALUES (1)")
      yield session
      run(session, "COMMIT")
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#check_constraints" do
    it "stores the new row in place of the one it REPLACEs, and counts it" do
      CheckConstraintsFixture.with_parent_and_child("IGNORE") do |session|
        total = session.total_changes
        CheckConstraintsFixture.run(session, "INSERT INTO p VALUES (1, 5, 9) ON CONFLICT(a) DO NOTHING")
        CheckConstraintsFixture.rows(session, "SELECT * FROM p ORDER BY id").should eq([1, 5, 9, 2, 2, 2])
        (session.total_changes - total).should eq(1)
      end
    end

    context "at the boundary: the last key skips the row before the REPLACE deletes one" do
      it "keeps the row, the deferred violations and total_changes()" do
        CheckConstraintsFixture.with_parent_and_child("IGNORE") do |session|
          total = session.total_changes
          CheckConstraintsFixture.run(session, "INSERT INTO p VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING")
          CheckConstraintsFixture.rows(session, "SELECT * FROM p ORDER BY id").should eq([1, 1, 1, 2, 2, 2])
          session.total_changes.should eq(total)
        end
      end
    end

    context "just past the boundary: the last key fails the statement" do
      it "keeps the same, and raises" do
        CheckConstraintsFixture.with_parent_and_child("FAIL") do |session|
          expect_raises(Exception, "UNIQUE constraint failed: p.b") do
            CheckConstraintsFixture.run(session, "INSERT INTO p VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING")
          end
          CheckConstraintsFixture.rows(session, "SELECT * FROM p ORDER BY id").should eq([1, 1, 1, 2, 2, 2])
        end
      end
    end
  end
end
