require "spec"
require "../../../../src/grant/sqlite_engine"

# DROP TABLE turns off the triggers of the rows it deletes itself. The rows a
# foreign key action deletes or updates for it fire theirs (item 3 of #355).
# `foreign_key_drop_differential_spec.cr` compares whole statements with C SQLite.
private module DropTableTriggerFixture
  alias Engine = Grant::SQLiteEngine

  NO_VALUES = [] of Grant::SQLiteEngine::Value

  # A session with a parent p, whose DELETE trigger writes to log, and a child c,
  # whose DELETE trigger refuses the delete.
  def self.session : Engine::Query::Session
    pager = Engine::Pager.open_read_write(Engine::MemoryFileSystem.new, ":memory:")
    session = Engine::Query::Session.new(Engine::Database.new(pager))
    ["PRAGMA foreign_keys = ON", "CREATE TABLE log(x)", "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id) ON DELETE CASCADE)",
     "CREATE TRIGGER pd AFTER DELETE ON p BEGIN INSERT INTO log VALUES (old.id); END",
     "CREATE TRIGGER cd AFTER DELETE ON c BEGIN SELECT RAISE(ABORT, 'the child refuses'); END",
     "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (2)"].each { |sql| rows(session, sql) }
    session
  end

  def self.rows(session : Engine::Query::Session, sql : String) : Array(String)
    query = session.prepare(sql)
    rows = [] of String
    while query.step
      rows << query.row.join('|')
    end
    rows
  end

  def self.table(session : Engine::Query::Session, name : String) : Engine::Query::WriteTable
    session.write_table(name) || raise "no table #{name}"
  end

  # Runs the block on p as DROP TABLE does, with p's own triggers off.
  def self.dropping(session : Engine::Query::Session, & : Engine::Query::WriteRun, Engine::Query::WriteTable ->) : Nil
    parent = table(session, "p")
    session.run_write([session.database], NO_VALUES) do |run|
      run.triggers_disabled = true
      begin
        yield run, parent
      ensure
        run.triggers_disabled = false
      end
    end
  end

  # Deletes the row *id* of p, as DROP TABLE does.
  def self.drop_row(session : Engine::Query::Session, id : Int64) : Nil
    dropping(session) { |run, parent| run.delete_row(parent, id, [id] of Grant::SQLiteEngine::Value) }
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  fixture = DropTableTriggerFixture
  delete = Grant::SQLiteEngine::SQL::TriggerEvent::Delete

  describe "#triggers_for?" do
    it "finds the triggers of a table" do
      session = fixture.session
      parent = fixture.table(session, "p")
      session.run_write([session.database], DropTableTriggerFixture::NO_VALUES) do |run|
        run.triggers_for?(parent, delete).should be_true
        run.triggers_for?(parent, Grant::SQLiteEngine::SQL::TriggerEvent::Update).should be_false
      end
    end

    context "at the boundary: a row DROP TABLE deletes itself" do
      it "finds none" do
        fixture.dropping(fixture.session) { |run, parent| run.triggers_for?(parent, delete).should be_false }
      end
    end

    context "just past the boundary: a row a foreign key action deletes for it" do
      it "finds them, and one can refuse the DROP" do
        session = fixture.session
        expect_raises(Grant::SQLiteEngine::Error, "the child refuses") { fixture.rows(session, "DROP TABLE p") }
        fixture.rows(session, "SELECT id FROM p ORDER BY id").should eq(["1", "2"])
      end
    end
  end

  describe "#triggers_fire?" do
    it "finds the triggers of a table for their time" do
      session = fixture.session
      parent = fixture.table(session, "p")
      session.run_write([session.database], DropTableTriggerFixture::NO_VALUES) do |run|
        run.triggers_fire?(parent, delete, before: false).should be_true
        run.triggers_fire?(parent, delete, before: true).should be_false
      end
    end

    context "at the boundary: a row DROP TABLE deletes itself" do
      it "finds none" do
        fixture.dropping(fixture.session) { |run, parent| run.triggers_fire?(parent, delete, before: false).should be_false }
      end
    end

    context "just past the boundary: a row a foreign key action deletes for it" do
      it "finds them, and one can refuse the delete" do
        session = fixture.session
        expect_raises(Grant::SQLiteEngine::Error, "the child refuses") { fixture.drop_row(session, 2_i64) }
      end
    end
  end

  describe "#fire_table_triggers" do
    it "fires the triggers of a deleted row" do
      session = fixture.session
      fixture.rows(session, "DELETE FROM p WHERE id = 1")
      fixture.rows(session, "SELECT x FROM log").should eq(["1"])
    end

    context "at the boundary: a row DROP TABLE deletes itself" do
      it "fires none" do
        session = fixture.session
        fixture.drop_row(session, 1_i64)
        fixture.rows(session, "SELECT id FROM p").should eq(["2"])
        fixture.rows(session, "SELECT x FROM log").should be_empty
      end
    end

    context "just past the boundary: a row a foreign key action deletes for it" do
      it "fires them, and a refusal keeps both rows" do
        session = fixture.session
        expect_raises(Grant::SQLiteEngine::Error, "the child refuses") { fixture.drop_row(session, 2_i64) }
        fixture.rows(session, "SELECT x FROM c").should eq(["2"])
        fixture.rows(session, "SELECT x FROM log").should be_empty
      end
    end
  end
end
