require "spec"
require "../../../../src/grant/sqlite_engine"

# The two counts of deferred foreign key violations, and how a Session's
# transaction starts them, commits by them and gives them back.
# foreign_key_deferred_count_differential_spec.cr compares the same rules
# with C SQLite 3.51.0.
module DeferredViolationsFixture
  alias DeferredViolations = Grant::SQLiteEngine::Query::DeferredViolations

  # A self-reference with two stored orphans that wait for the key 50.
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

describe Grant::SQLiteEngine::Query::DeferredViolations do
  describe "#refuse_commit?" do
    it "refuses a count above zero" do
      Grant::SQLiteEngine::Query::DeferredViolations.new(1_i64, 0_i64).refuse_commit?.should be_true
    end

    context "at the boundary: one below zero" do
      it "refuses it" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(0_i64, -1_i64).refuse_commit?.should be_true
      end
    end

    context "just past the boundary: two counts that add up to zero" do
      it "lets the transaction commit" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(1_i64, -1_i64).refuse_commit?.should_not be_true
      end
    end
  end

  describe "#nothing_counted?" do
    it "finds nothing counted in a new transaction" do
      Grant::SQLiteEngine::Query::DeferredViolations.new.nothing_counted?.should be_true
    end

    context "at the boundary: one violation of an immediate key" do
      it "finds it" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(0_i64, 1_i64).nothing_counted?.should be_false
      end
    end

    context "just past the boundary: two counts that add up to zero" do
      it "finds them" do
        Grant::SQLiteEngine::Query::DeferredViolations.new(1_i64, -1_i64).nothing_counted?.should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  counts = DeferredViolationsFixture::DeferredViolations

  describe "#begin_transaction" do
    it "starts with nothing counted" do
      session = DeferredViolationsFixture.session
      session.begin_transaction
      session.deferred_violations.nothing_counted?.should be_true
    end

    context "at the boundary: a count left below zero" do
      it "clears it" do
        session = DeferredViolationsFixture.session
        session.deferred_violations = counts.new(1_i64, -1_i64)
        session.begin_transaction
        session.deferred_violations.nothing_counted?.should be_true
      end
    end

    context "just past the boundary: a transaction already open" do
      it "refuses and keeps its count" do
        session = DeferredViolationsFixture.session
        session.begin_transaction
        session.deferred_violations = counts.new(1_i64, 0_i64)
        expect_raises(Grant::SQLiteEngine::SQLError, "cannot start a transaction within a transaction") { session.begin_transaction }
        session.deferred_violations.should eq(counts.new(1_i64, 0_i64))
      end
    end
  end

  describe "#commit_transaction" do
    it "commits with nothing counted" do
      session = DeferredViolationsFixture.session
      session.begin_transaction
      session.commit_transaction
      session.in_transaction?.should be_false
    end

    context "at the boundary: two counts that add up to zero" do
      it "commits and clears them" do
        session = DeferredViolationsFixture.session
        session.begin_transaction
        session.deferred_violations = counts.new(1_i64, -1_i64)
        session.commit_transaction
        session.in_transaction?.should be_false
        session.deferred_violations.nothing_counted?.should be_true
      end
    end

    context "just past the boundary: one above or below zero" do
      {1_i64, -1_i64}.each do |count|
        it "refuses #{count}, keeps the transaction open and commits once it is zero" do
          session = DeferredViolationsFixture.session
          session.begin_transaction
          session.deferred_violations = counts.new(count, 0_i64)
          expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { session.commit_transaction }
          session.in_transaction?.should be_true
          session.deferred_violations.of_deferred_keys.should eq(count)
          session.deferred_violations = counts.new
          session.commit_transaction
          session.in_transaction?.should be_false
        end
      end
    end
  end

  describe "#rollback_to" do
    it "goes back to the counts the savepoint opened with" do
      session = DeferredViolationsFixture.session
      session.begin_transaction
      session.savepoint("s")
      session.deferred_violations = counts.new(2_i64, 1_i64)
      session.rollback_to("s")
      session.deferred_violations.nothing_counted?.should be_true
    end

    context "at the boundary: a savepoint opened one below zero" do
      it "goes back below zero" do
        session = DeferredViolationsFixture.session
        session.begin_transaction
        session.deferred_violations = counts.new(-1_i64, 0_i64)
        session.savepoint("s")
        session.deferred_violations = counts.new
        session.rollback_to("s")
        session.deferred_violations.should eq(counts.new(-1_i64, 0_i64))
      end
    end

    context "just past the boundary: no such savepoint" do
      it "refuses and keeps the counts" do
        session = DeferredViolationsFixture.session
        session.begin_transaction
        session.deferred_violations = counts.new(-1_i64, 0_i64)
        expect_raises(Grant::SQLiteEngine::SQLError, "no such savepoint: s") { session.rollback_to("s") }
        session.deferred_violations.should eq(counts.new(-1_i64, 0_i64))
      end
    end
  end

  describe "#finish_pending_commit" do
    it "commits an INSERT RETURNING without a violation and counts its row" do
      session = DeferredViolationsFixture.session
      total = session.total_changes
      DeferredViolationsFixture.run(session, "INSERT INTO s VALUES (4, 1) RETURNING a")
      session.pending_commit?.should be_false
      session.changes.should eq(1)
      session.total_changes.should eq(total + 1)
    end

    context "at the boundary: an INSERT RETURNING whose rows end the count at zero" do
      it "commits both rows" do
        session = DeferredViolationsFixture.session
        total = session.total_changes
        DeferredViolationsFixture.run(session, "INSERT INTO s VALUES (3, 99), (99, NULL) RETURNING a")
        session.total_changes.should eq(total + 2)
      end
    end

    context "just past the boundary: one that ends below zero" do
      it "undoes it and counts none of its rows" do
        session = DeferredViolationsFixture.session
        total = session.total_changes
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          DeferredViolationsFixture.run(session, "INSERT INTO s VALUES (3, 99), (50, NULL) RETURNING a")
        end
        session.pending_commit?.should be_false
        session.deferred_violations.nothing_counted?.should be_true
        session.changes.should eq(0)
        session.total_changes.should eq(total)
      end
    end
  end
end
