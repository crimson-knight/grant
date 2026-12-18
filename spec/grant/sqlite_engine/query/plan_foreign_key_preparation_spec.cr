require "spec"
require "../../../../src/grant/sqlite_engine"

# The write plans run their foreign key preparation when they are built
# (#255): a plan for a statement whose program C would refuse while
# preparing it is never built. foreign_key_preparation_differential_spec.cr
# compares the same statements with C SQLite 3.51.0.
module PlanForeignKeyPreparationFixture
  # c's key names p.b, which has no UNIQUE index; k's names p's rowid.
  SCHEMA = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a INTEGER PRIMARY KEY, b, d UNIQUE)",
    "CREATE TABLE c(x REFERENCES p(b))",
    "CREATE TABLE k(y REFERENCES p)",
  ]

  MISMATCH = %(foreign key mismatch - "c" referencing "p")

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

  def self.insert(session : Grant::SQLiteEngine::Query::Session, sql : String) : Grant::SQLiteEngine::Query::InsertPlan
    Grant::SQLiteEngine::Query::InsertPlan.new(session, Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Insert))
  end

  def self.update(session : Grant::SQLiteEngine::Query::Session, sql : String) : Grant::SQLiteEngine::Query::UpdatePlan
    Grant::SQLiteEngine::Query::UpdatePlan.new(session, Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Update))
  end

  def self.delete(session : Grant::SQLiteEngine::Query::Session, sql : String) : Grant::SQLiteEngine::Query::DeletePlan
    Grant::SQLiteEngine::Query::DeletePlan.new(session, Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Delete))
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe ".new" do
    it "builds a single-row INSERT into the parent, whose parent side C skips" do
      PlanForeignKeyPreparationFixture.insert(PlanForeignKeyPreparationFixture.session, "INSERT INTO p VALUES (1, 2, 3)").should be_a(Grant::SQLiteEngine::Query::InsertPlan)
    end

    context "at the boundary: an upsert DO UPDATE of a column no key names" do
      it "builds the plan" do
        sql = "INSERT INTO p VALUES (1, 2, 3) ON CONFLICT(a) DO UPDATE SET d = 5"
        PlanForeignKeyPreparationFixture.insert(PlanForeignKeyPreparationFixture.session, sql).should be_a(Grant::SQLiteEngine::Query::InsertPlan)
      end
    end

    context "just past the boundary: INSERT OR REPLACE, whose REPLACE delete locates every key naming the table" do
      it "raises C's mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          PlanForeignKeyPreparationFixture.insert(PlanForeignKeyPreparationFixture.session, "INSERT OR REPLACE INTO p VALUES (1, 2, 3)")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdatePlan do
  describe ".new" do
    it "builds an UPDATE of a column no key names (sqlite3FkRequired 0)" do
      PlanForeignKeyPreparationFixture.update(PlanForeignKeyPreparationFixture.session, "UPDATE p SET d = 1 WHERE 0").should be_a(Grant::SQLiteEngine::Query::UpdatePlan)
    end

    context "at the boundary: a child's key column, whose parent key exists" do
      it "builds the plan" do
        PlanForeignKeyPreparationFixture.update(PlanForeignKeyPreparationFixture.session, "UPDATE k SET y = 1 WHERE 0").should be_a(Grant::SQLiteEngine::Query::UpdatePlan)
      end
    end

    context "just past the boundary: the rowid, which k's key names, so every key naming p is located" do
      it "raises C's mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          PlanForeignKeyPreparationFixture.update(PlanForeignKeyPreparationFixture.session, "UPDATE p SET a = 2 WHERE 0")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::DeletePlan do
  describe ".new" do
    it "builds a DELETE from a child whose key has a parent key" do
      PlanForeignKeyPreparationFixture.delete(PlanForeignKeyPreparationFixture.session, "DELETE FROM k WHERE 0").should be_a(Grant::SQLiteEngine::Query::DeletePlan)
    end

    context "at the boundary: foreign keys off" do
      it "builds a DELETE from the parent" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0").should be_a(Grant::SQLiteEngine::Query::DeletePlan)
      end
    end

    context "just past the boundary: foreign keys on, a DELETE from the parent" do
      it "raises C's mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          PlanForeignKeyPreparationFixture.delete(PlanForeignKeyPreparationFixture.session, "DELETE FROM p WHERE 0")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementPlan do
  describe "#prepare_foreign_keys" do
    it "passes once for the session's settings" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM k WHERE 0")
      plan.prepare_foreign_keys(session).should be_nil
    end

    context "at the boundary: a plan built with foreign keys off, run with them still off" do
      it "checks nothing" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0")
        plan.prepare_foreign_keys(session).should be_nil
      end
    end

    context "just past the boundary: foreign keys turned on after the plan was built" do
      it "prepares again and raises C's mismatch, as C's expired statement does" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0")
        session.prepare("PRAGMA foreign_keys = ON").step
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          plan.prepare_foreign_keys(session)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe "#prepare_foreign_keys_with" do
    it "records nothing for a single-row INSERT into the parent" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.insert(session, "INSERT INTO p VALUES (1, 2, 3)")
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([] of String)
    end

    context "at the boundary: an upsert DO UPDATE on the rowid, of a column no key names" do
      it "records nothing" do
        session = PlanForeignKeyPreparationFixture.session
        plan = PlanForeignKeyPreparationFixture.insert(session, "INSERT INTO p VALUES (1, 2, 3) ON CONFLICT(a) DO UPDATE SET d = 5")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should eq([] of String)
      end
    end

    context "just past the boundary: the same INSERT inside a trigger body, where no single-row INSERT skips its parent side" do
      it "records the mismatch" do
        session = PlanForeignKeyPreparationFixture.session
        plan = PlanForeignKeyPreparationFixture.insert(session, "INSERT INTO p VALUES (1, 2, 3)")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, true)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should_not eq([] of String)
        preparation.list_of_messages.should eq([PlanForeignKeyPreparationFixture::MISMATCH])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdatePlan do
  describe "#prepare_foreign_keys_with" do
    it "records nothing for an UPDATE of a column no key names" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.update(session, "UPDATE p SET d = 1 WHERE 0")
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([] of String)
    end

    context "at the boundary: a child's key column, whose parent key exists" do
      it "records nothing" do
        session = PlanForeignKeyPreparationFixture.session
        plan = PlanForeignKeyPreparationFixture.update(session, "UPDATE k SET y = 1 WHERE 0")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should eq([] of String)
      end
    end

    context "just past the boundary: built with foreign keys off, then prepared with c's key naming the assigned column" do
      it "records the mismatch" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.update(session, "UPDATE p SET b = 2 WHERE 0")
        session.prepare("PRAGMA foreign_keys = ON").step
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should_not be_empty
        preparation.list_of_messages.last.should eq(PlanForeignKeyPreparationFixture::MISMATCH)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::DeletePlan do
  describe "#prepare_foreign_keys_with" do
    it "records nothing for a DELETE from a child whose key has a parent key" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM k WHERE 0")
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([] of String)
    end

    context "at the boundary: a DELETE from the child whose key has no parent key" do
      it "records the child-side mismatch once" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM c WHERE 0")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should eq([PlanForeignKeyPreparationFixture::MISMATCH])
      end
    end

    context "just past the boundary: a DELETE from the parent, with the old-row mask and the check" do
      it "records the mismatch twice" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, false)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should_not eq([PlanForeignKeyPreparationFixture::MISMATCH])
        preparation.list_of_messages.should eq([PlanForeignKeyPreparationFixture::MISMATCH, PlanForeignKeyPreparationFixture::MISMATCH])
      end
    end
  end
end
