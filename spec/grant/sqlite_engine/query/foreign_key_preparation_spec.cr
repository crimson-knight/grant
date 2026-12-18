require "spec"
require "../../../../src/grant/sqlite_engine"

# ForeignKeyPreparation on Grant's engine alone: which foreign keys a write
# statement locates while it is prepared, and the message it reports (#255).
# foreign_key_preparation_differential_spec.cr compares the same shapes
# with C SQLite 3.51.0.
module ForeignKeyPreparationSpecFixture
  # p.b has no UNIQUE index, so c's key has no parent key; p.a is the
  # rowid alias, a parent key k refers to.
  SCHEMA = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a INTEGER PRIMARY KEY, b, d)",
    "CREATE TABLE c(x REFERENCES p(b))",
    "CREATE TABLE k(y REFERENCES p)",
    "CREATE TABLE q(a)",
  ]

  def self.session : Grant::SQLiteEngine::Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    SCHEMA.each { |sql| run(session, sql) }
    session
  end

  def self.run(session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  def self.table(session : Grant::SQLiteEngine::Query::Session, name : String) : Grant::SQLiteEngine::Query::WriteTable
    session.write_table(name) || raise "no table #{name}"
  end

  # The messages a preparation of the block records, in order.
  def self.messages(& : Grant::SQLiteEngine::Query::ForeignKeyPreparation, Grant::SQLiteEngine::Query::Session ->) : Array(String)
    session = self.session
    preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
    yield preparation, session
    preparation.list_of_messages
  end

  def self.first_rule(session : Grant::SQLiteEngine::Query::Session, name : String) : Grant::SQLiteEngine::Query::ForeignKeyRule
    table(session, name).list_of_foreign_keys.first
  end

  MISMATCH = %(foreign key mismatch - "c" referencing "p")
end

describe Grant::SQLiteEngine::Query::ForeignKeyPreparation do
  describe ".check" do
    it "raises the last message the block records" do
      session = ForeignKeyPreparationSpecFixture.session
      expect_raises(Grant::SQLiteEngine::SQLError, ForeignKeyPreparationSpecFixture::MISMATCH) do
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.check(session) do |preparation|
          preparation.delete(ForeignKeyPreparationSpecFixture.table(session, "p"))
        end
      end
    end

    context "at the boundary: PRAGMA foreign_keys off" do
      it "runs no preparation" do
        session = ForeignKeyPreparationSpecFixture.session
        ForeignKeyPreparationSpecFixture.run(session, "PRAGMA foreign_keys = OFF")
        ran = false
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.check(session) { ran = true }
        ran.should be_false
      end
    end

    context "just past the boundary: foreign keys on, a statement that records nothing" do
      it "raises nothing" do
        session = ForeignKeyPreparationSpecFixture.session
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.check(session) do |preparation|
          preparation.delete(ForeignKeyPreparationSpecFixture.table(session, "q"))
        end
        session.prepare("DELETE FROM q WHERE 0").should_not be_nil
      end
    end
  end

  describe "#insert" do
    it "skips the parent side of an immediate key for a single-row INSERT" do
      ForeignKeyPreparationSpecFixture.messages do |preparation, session|
        preparation.insert(ForeignKeyPreparationSpecFixture.table(session, "p"), false, [] of Grant::SQLiteEngine::Query::ConflictProgram)
      end.should eq([] of String)
    end

    context "at the boundary: an upsert DO UPDATE of a column no key names" do
      it "records nothing" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.insert(ForeignKeyPreparationSpecFixture.table(session, "p"), false, [Grant::SQLiteEngine::Query::ConflictProgram.upsert_update([2])])
        end.should eq([] of String)
      end
    end

    context "just past the boundary: an upsert DO UPDATE of the column c's key names" do
      it "records the mismatch of the DO UPDATE's program" do
        messages = ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.insert(ForeignKeyPreparationSpecFixture.table(session, "p"), false, [Grant::SQLiteEngine::Query::ConflictProgram.upsert_update([1])])
        end
        messages.should_not be_empty
        messages.should eq([ForeignKeyPreparationSpecFixture::MISMATCH, ForeignKeyPreparationSpecFixture::MISMATCH, ForeignKeyPreparationSpecFixture::MISMATCH])
      end
    end

    context "just past the boundary: a multi-row INSERT" do
      it "records the mismatch" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.insert(ForeignKeyPreparationSpecFixture.table(session, "p"), true, [] of Grant::SQLiteEngine::Query::ConflictProgram)
        end.should eq([ForeignKeyPreparationSpecFixture::MISMATCH])
      end

      it "fails the statement while it is prepared" do
        session = ForeignKeyPreparationSpecFixture.session
        expect_raises(Grant::SQLiteEngine::SQLError, ForeignKeyPreparationSpecFixture::MISMATCH) do
          session.prepare("INSERT INTO p VALUES (1, 2, 3), (2, 3, 4)")
        end
      end
    end
  end

  describe "#update" do
    it "records the mismatch of a key whose parent column the SET list assigns" do
      ForeignKeyPreparationSpecFixture.messages do |preparation, session|
        preparation.update(ForeignKeyPreparationSpecFixture.table(session, "p"), [1], false)
      end.should eq([ForeignKeyPreparationSpecFixture::MISMATCH, ForeignKeyPreparationSpecFixture::MISMATCH, ForeignKeyPreparationSpecFixture::MISMATCH])
    end

    context "at the boundary: the SET list assigns the rowid alias only, which k's key names" do
      it "locates every key naming the table (sqlite3FkOldmask), so c's mismatch is recorded once" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.update(ForeignKeyPreparationSpecFixture.table(session, "p"), [0], false)
        end.should eq([ForeignKeyPreparationSpecFixture::MISMATCH])
      end
    end

    context "just past the boundary: a column no key names" do
      it "records nothing" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.update(ForeignKeyPreparationSpecFixture.table(session, "p"), [2], false)
        end.should_not contain(ForeignKeyPreparationSpecFixture::MISMATCH)
      end
    end
  end

  describe "#delete" do
    it "records the mismatch of every key naming the table" do
      ForeignKeyPreparationSpecFixture.messages do |preparation, session|
        preparation.delete(ForeignKeyPreparationSpecFixture.table(session, "p"))
      end.should eq([ForeignKeyPreparationSpecFixture::MISMATCH, ForeignKeyPreparationSpecFixture::MISMATCH])
    end

    context "at the boundary: a table that is only a child, of a parent key that exists" do
      it "records nothing" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.delete(ForeignKeyPreparationSpecFixture.table(session, "k"))
        end.should eq([] of String)
      end
    end

    context "just past the boundary: a child whose key has no parent key" do
      it "records the mismatch" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.delete(ForeignKeyPreparationSpecFixture.table(session, "c"))
        end.should_not eq([] of String)
      end
    end
  end

  describe ".parent_modified?" do
    it "is true when every column may change (no SET list)" do
      session = ForeignKeyPreparationSpecFixture.session
      rule = ForeignKeyPreparationSpecFixture.first_rule(session, "c")
      Grant::SQLiteEngine::Query::ForeignKeyPreparation.parent_modified?(rule, ForeignKeyPreparationSpecFixture.table(session, "p"), nil).should be_true
    end

    context "at the boundary: a key naming no columns, and the rowid assigned by name" do
      it "counts the rowid alias of the PRIMARY KEY" do
        session = ForeignKeyPreparationSpecFixture.session
        rule = ForeignKeyPreparationSpecFixture.first_rule(session, "k")
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.parent_modified?(rule, ForeignKeyPreparationSpecFixture.table(session, "p"), [-1]).should be_true
      end
    end

    context "just past the boundary: the column after the one the key names" do
      it "is not modified" do
        session = ForeignKeyPreparationSpecFixture.session
        rule = ForeignKeyPreparationSpecFixture.first_rule(session, "c")
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.parent_modified?(rule, ForeignKeyPreparationSpecFixture.table(session, "p"), [2]).should_not be_true
      end
    end
  end

  describe ".child_modified?" do
    it "is true when the SET list assigns the child column" do
      session = ForeignKeyPreparationSpecFixture.session
      rule = ForeignKeyPreparationSpecFixture.first_rule(session, "c")
      Grant::SQLiteEngine::Query::ForeignKeyPreparation.child_modified?(rule, ForeignKeyPreparationSpecFixture.table(session, "c"), [0]).should be_true
    end

    context "at the boundary: no SET list" do
      it "is true" do
        session = ForeignKeyPreparationSpecFixture.session
        rule = ForeignKeyPreparationSpecFixture.first_rule(session, "c")
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.child_modified?(rule, ForeignKeyPreparationSpecFixture.table(session, "c"), nil).should be_true
      end
    end

    context "just past the boundary: only the rowid, which c's key does not name" do
      it "is not modified" do
        session = ForeignKeyPreparationSpecFixture.session
        rule = ForeignKeyPreparationSpecFixture.first_rule(session, "c")
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.child_modified?(rule, ForeignKeyPreparationSpecFixture.table(session, "c"), [-1]).should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ConflictProgram do
  describe ".upsert_update" do
    it "keeps the positions the DO UPDATE assigns" do
      program = Grant::SQLiteEngine::Query::ConflictProgram.upsert_update([2, 0])
      program.kind.should eq(Grant::SQLiteEngine::Query::ConflictProgram::Kind::UpsertUpdate)
      program.list_of_changed.should eq([2, 0])
    end

    context "at the boundary: a DO UPDATE of the rowid only" do
      it "keeps -1" do
        Grant::SQLiteEngine::Query::ConflictProgram.upsert_update([-1]).list_of_changed.should eq([-1])
      end
    end

    context "just past the boundary: a REPLACE delete instead" do
      it "is another kind, assigning no column" do
        program = Grant::SQLiteEngine::Query::ConflictProgram.replace_delete
        program.kind.should_not eq(Grant::SQLiteEngine::Query::ConflictProgram::Kind::UpsertUpdate)
        program.list_of_changed.should eq([] of Int32)
      end
    end
  end

  describe ".replace_delete" do
    it "is the REPLACE delete" do
      Grant::SQLiteEngine::Query::ConflictProgram.replace_delete.kind.should eq(Grant::SQLiteEngine::Query::ConflictProgram::Kind::ReplaceDelete)
    end

    context "at the boundary: an INSERT OR REPLACE into the parent, which codes it" do
      it "records the mismatch of every key naming the table" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.insert(ForeignKeyPreparationSpecFixture.table(session, "p"), false, [Grant::SQLiteEngine::Query::ConflictProgram.replace_delete])
        end.last.should eq(ForeignKeyPreparationSpecFixture::MISMATCH)
      end
    end

    context "just past the boundary: no program at all" do
      it "records nothing for a single-row INSERT" do
        ForeignKeyPreparationSpecFixture.messages do |preparation, session|
          preparation.insert(ForeignKeyPreparationSpecFixture.table(session, "p"), false, [] of Grant::SQLiteEngine::Query::ConflictProgram)
        end.should_not contain(ForeignKeyPreparationSpecFixture::MISMATCH)
      end
    end
  end
end
