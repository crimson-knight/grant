require "spec"
require "../../../../src/grant/sqlite_engine"

# What an UPDATE's foreign key code takes as changed, on Grant's engine
# alone: the generated columns that read an assigned column, and when
# sqlite3FkRequired returns 2 (so update.c deletes the old row before the
# new row's check). without_rowid_foreign_key_differential_spec.cr
# compares the same shapes with C SQLite 3.51.0.
module UpdateForeignKeyChangesFixture
  SCHEMA = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE g(id INTEGER PRIMARY KEY, a, b AS (a + 0), p AS (b) STORED, q, r AS (id + 0))",
    "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent TEXT REFERENCES t(id), u UNIQUE, v) WITHOUT ROWID",
    "CREATE TABLE c(x REFERENCES t(u) ON UPDATE CASCADE)",
  ]

  def self.session : Grant::SQLiteEngine::Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    SCHEMA.each do |sql|
      query = session.prepare(sql)
      while query.step
      end
    end
    session
  end

  def self.table(session : Grant::SQLiteEngine::Query::Session, name : String) : Grant::SQLiteEngine::Query::WriteTable
    session.write_table(name) || raise "no table #{name}"
  end
end

describe Grant::SQLiteEngine::Query::WriteTable do
  describe "#list_of_changed_with_generated" do
    it "adds every generated column that reads an assigned column, through another generated column" do
      session = UpdateForeignKeyChangesFixture.session
      UpdateForeignKeyChangesFixture.table(session, "g").list_of_changed_with_generated(session, [1]).should eq([1, 2, 3])
    end

    context "at the boundary: the generated column read by the last one assigned itself" do
      it "adds only the one that reads it" do
        session = UpdateForeignKeyChangesFixture.session
        UpdateForeignKeyChangesFixture.table(session, "g").list_of_changed_with_generated(session, [2]).should eq([2, 3])
      end
    end

    context "at the boundary: the INTEGER PRIMARY KEY, assigned by name or as the rowid" do
      it "adds the generated column that reads it" do
        session = UpdateForeignKeyChangesFixture.session
        table = UpdateForeignKeyChangesFixture.table(session, "g")
        table.list_of_changed_with_generated(session, [0]).should eq([0, 5])
        table.list_of_changed_with_generated(session, [-1]).should eq([-1, 5])
      end
    end

    context "just past the boundary: a column no generated column reads" do
      it "adds nothing" do
        session = UpdateForeignKeyChangesFixture.session
        changed = UpdateForeignKeyChangesFixture.table(session, "g").list_of_changed_with_generated(session, [4])
        changed.should eq([4])
        changed.should_not contain(5)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementJournal do
  describe ".fk_required_twice?" do
    it "is true for an UPDATE of a self-reference's child column" do
      session = UpdateForeignKeyChangesFixture.session
      Grant::SQLiteEngine::Query::StatementJournal.fk_required_twice?(session, UpdateForeignKeyChangesFixture.table(session, "t"), [1]).should be_true
    end

    context "at the boundary: a parent column whose key has an ON UPDATE action" do
      it "is true" do
        session = UpdateForeignKeyChangesFixture.session
        Grant::SQLiteEngine::Query::StatementJournal.fk_required_twice?(session, UpdateForeignKeyChangesFixture.table(session, "t"), [2]).should be_true
      end
    end

    context "just past the boundary: a column no key names" do
      it "is false" do
        session = UpdateForeignKeyChangesFixture.session
        Grant::SQLiteEngine::Query::StatementJournal.fk_required_twice?(session, UpdateForeignKeyChangesFixture.table(session, "t"), [3]).should be_false
      end
    end
  end
end
