require "spec"
require "../../../../src/grant/sqlite_engine"

# A main parent with either a local child or a same-named parent and child
# in temp. A temp child can refer only to temp.p.
private module ForeignKeyJournalFixture
  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  # Yields the session and main parent after creating the specified child.
  def self.with_parent(schema : String, & : Query::Session, Query::WriteTable ->) : Nil
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    session.prepare("PRAGMA foreign_keys = ON").step
    session.prepare("CREATE TABLE p(id INT PRIMARY KEY, v)").step
    session.prepare("CREATE TEMP TABLE p(id INT PRIMARY KEY, v)").step
    session.prepare("CREATE TABLE #{schema}.c(x REFERENCES p(id) ON DELETE CASCADE)").step
    parent = session.write_table("p", "main") || raise "missing main.p"
    yield session, parent
  ensure
    session.database.close if session
  end

  # Returns whether changing a referenced key in DO UPDATE makes the INSERT a multi-write.
  def self.multi_write?(session : Query::Session, parent : Query::WriteTable) : Bool
    sql = "INSERT INTO main.p VALUES (1, 1) ON CONFLICT(id) DO UPDATE SET id = 2"
    statement = SQL::Parser.parse(sql)
    raise "expected INSERT" unless statement.is_a?(SQL::Insert)
    Query::StatementJournal.for_insert(session, parent, statement, Query::ConflictAction::Default, [0, 1], false)[0]
  end

  # Isolates the foreign key's abort path: the key is no rowid, whose type
  # check can fail, and OR IGNORE settles its conflicts.
  def self.journals_update?(session : Query::Session, parent : Query::WriteTable) : Bool
    statement = SQL::Parser.parse("UPDATE OR IGNORE main.p SET id = 2")
    raise "expected UPDATE" unless statement.is_a?(SQL::Update)
    Query::StatementJournal.for_update(session, parent, statement, Query::ConflictAction::Ignore, [0])
  end

  # Returns the visit order decision for a non-key update.
  def self.orders_update?(session : Query::Session, parent : Query::WriteTable) : Bool
    statement = SQL::Parser.parse("UPDATE main.p SET v = 3")
    raise "expected UPDATE" unless statement.is_a?(SQL::Update)
    Query::StatementJournal.update_in_rowid_order?(session, parent, statement, Query::ConflictAction::Default, [1], nil)
  end
end

describe Grant::SQLiteEngine::Query::StatementJournal do
  describe ".for_insert" do
    it "uses multi-write checks for a local child" do
      ForeignKeyJournalFixture.with_parent("main") do |session, parent|
        ForeignKeyJournalFixture.multi_write?(session, parent).should be_true
      end
    end

    context "at the boundary: a second schema also has the child" do
      it "keeps the local relationship" do
        ForeignKeyJournalFixture.with_parent("main") do |session, parent|
          session.prepare("CREATE TEMP TABLE c(y)").step
          ForeignKeyJournalFixture.multi_write?(session, parent).should be_true
        end
      end
    end

    context "just past the boundary: only temp has the child" do
      it "ignores the relationship to temp.p" do
        ForeignKeyJournalFixture.with_parent("temp") do |session, parent|
          ForeignKeyJournalFixture.multi_write?(session, parent).should be_false
        end
      end
    end
  end

  describe ".for_update" do
    it "uses a statement journal for a local child" do
      ForeignKeyJournalFixture.with_parent("main") do |session, parent|
        ForeignKeyJournalFixture.journals_update?(session, parent).should be_true
      end
    end

    context "at the boundary: a second schema also has the child" do
      it "keeps the local relationship" do
        ForeignKeyJournalFixture.with_parent("main") do |session, parent|
          session.prepare("CREATE TEMP TABLE c(y)").step
          ForeignKeyJournalFixture.journals_update?(session, parent).should be_true
        end
      end
    end

    context "just past the boundary: only temp has the child" do
      it "ignores the relationship to temp.p" do
        ForeignKeyJournalFixture.with_parent("temp") do |session, parent|
          ForeignKeyJournalFixture.journals_update?(session, parent).should be_false
        end
      end
    end
  end

  describe ".update_in_rowid_order?" do
    it "uses rowid order for a local child" do
      ForeignKeyJournalFixture.with_parent("main") do |session, parent|
        ForeignKeyJournalFixture.orders_update?(session, parent).should be_true
      end
    end

    context "at the boundary: a second schema also has the child" do
      it "keeps the local relationship" do
        ForeignKeyJournalFixture.with_parent("main") do |session, parent|
          session.prepare("CREATE TEMP TABLE c(y)").step
          ForeignKeyJournalFixture.orders_update?(session, parent).should be_true
        end
      end
    end

    context "just past the boundary: only temp has the child" do
      it "ignores the relationship to temp.p" do
        ForeignKeyJournalFixture.with_parent("temp") do |session, parent|
          ForeignKeyJournalFixture.orders_update?(session, parent).should be_false
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteTable do
  describe "#has_writing_foreign_key_actions?" do
    it "uses the DELETE action for a local child" do
      ForeignKeyJournalFixture.with_parent("main") do |session, parent|
        parent.has_writing_foreign_key_actions?(session).should be_true
      end
    end

    context "at the boundary: a second schema also has the child" do
      it "keeps the local relationship" do
        ForeignKeyJournalFixture.with_parent("main") do |session, parent|
          session.prepare("CREATE TEMP TABLE c(y)").step
          parent.has_writing_foreign_key_actions?(session).should be_true
        end
      end
    end

    context "just past the boundary: only temp has the child" do
      it "ignores the relationship to temp.p" do
        ForeignKeyJournalFixture.with_parent("temp") do |session, parent|
          parent.has_writing_foreign_key_actions?(session).should be_false
        end
      end
    end
  end
end
