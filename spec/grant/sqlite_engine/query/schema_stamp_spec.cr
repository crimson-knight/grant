require "spec"
require "../../../../src/grant/sqlite_engine"

# The stamp by which a prepared statement and the schema cache see that the
# schema is another one. own_schema_change_differential_spec.cr compares the
# statements themselves with C SQLite 3.51.0.
private module SchemaStampFixture
  alias Session = Grant::SQLiteEngine::Query::Session

  def self.database : Grant::SQLiteEngine::Database
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    Grant::SQLiteEngine::Database.new(pager)
  end

  # A session with the table t.
  def self.session : Session
    session = Session.new(database)
    run(session, "CREATE TABLE t(a)")
    session
  end

  def self.run(session : Session, *list_of_sql : String) : Nil
    list_of_sql.each do |sql|
      query = session.prepare(sql)
      while query.step
      end
    end
  end

  # Whether *list_of_sql* leaves *session* with another stamp.
  def self.changes_the_stamp?(session : Session, *list_of_sql : String) : Bool
    before = session.schema_stamp
    run(session, *list_of_sql)
    session.schema_stamp != before
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#schema_stamp" do
    it "is another one after each schema change of the open transaction, and after its COMMIT" do
      session = SchemaStampFixture.session
      SchemaStampFixture.run(session, "BEGIN")
      SchemaStampFixture.changes_the_stamp?(session, "CREATE TABLE u(a)").should be_true
      SchemaStampFixture.changes_the_stamp?(session, "DROP TABLE u").should be_true
      SchemaStampFixture.changes_the_stamp?(session, "INSERT INTO t VALUES (1)").should be_false
      SchemaStampFixture.changes_the_stamp?(session, "COMMIT").should be_true
    end

    it "is another one after ROLLBACK TO and after ROLLBACK of a schema change" do
      session = SchemaStampFixture.session
      SchemaStampFixture.run(session, "BEGIN", "SAVEPOINT s", "CREATE TABLE u(a)")
      SchemaStampFixture.changes_the_stamp?(session, "ROLLBACK TO s").should be_true
      SchemaStampFixture.changes_the_stamp?(session, "ROLLBACK").should be_true
    end

    it "sees a change of a TEMP table and of an attached database" do
      session = SchemaStampFixture.session
      session.attach(":memory:", "aux")
      SchemaStampFixture.run(session, "BEGIN", "CREATE TEMP TABLE v(a)", "CREATE TABLE aux.w(a)")
      SchemaStampFixture.changes_the_stamp?(session, "DROP TABLE temp.v").should be_true
      SchemaStampFixture.changes_the_stamp?(session, "DROP TABLE aux.w").should be_true
    end

    it "stays the same when a statement outside a transaction fails" do
      session = SchemaStampFixture.session
      SchemaStampFixture.run(session, "CREATE UNIQUE INDEX one_a ON t(a)", "INSERT INTO t VALUES (1)")
      before = session.schema_stamp
      expect_raises(Grant::SQLiteEngine::SQLError) { SchemaStampFixture.run(session, "INSERT INTO t VALUES (1)") }
      session.schema_stamp.should eq(before)
    end

    context "at the boundary: a transaction that changes only rows" do
      it "stays the same, also after COMMIT, ROLLBACK TO and ROLLBACK" do
        session = SchemaStampFixture.session
        SchemaStampFixture.changes_the_stamp?(session, "BEGIN", "INSERT INTO t VALUES (1)", "SAVEPOINT s", "DELETE FROM t", "ROLLBACK TO s", "COMMIT").should be_false
        SchemaStampFixture.changes_the_stamp?(session, "BEGIN", "INSERT INTO t VALUES (2)", "ROLLBACK").should be_false
      end
    end

    context "just past the boundary: a schema change that is refused" do
      it "stays the same" do
        session = SchemaStampFixture.session
        before = session.schema_stamp
        expect_raises(Grant::SQLiteEngine::SQLError, "table t already exists") { SchemaStampFixture.run(session, "BEGIN", "CREATE TABLE t(b)") }
        session.schema_stamp.should eq(before)
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#own_schema_changes" do
    it "counts each change" do
      database = SchemaStampFixture.database
      database.own_schema_changes.should eq(0)
      database.create_table("CREATE TABLE t(a)")
      database.create_index("CREATE INDEX i ON t(a)")
      database.drop("t")
      database.own_schema_changes.should eq(3)
    end

    context "at the boundary: a CREATE TABLE IF NOT EXISTS that finds its table" do
      it "counts nothing" do
        database = SchemaStampFixture.database
        database.create_table("CREATE TABLE t(a)")
        database.create_table("CREATE TABLE IF NOT EXISTS t(a)")
        database.own_schema_changes.should eq(1)
      end
    end

    context "just past the boundary: a CREATE TABLE refused for its name" do
      it "counts nothing" do
        database = SchemaStampFixture.database
        database.create_table("CREATE TABLE t(a)")
        expect_raises(Grant::SQLiteEngine::SchemaError, "table t already exists") { database.create_table("CREATE TABLE t(b)") }
        database.own_schema_changes.should eq(1)
      end
    end
  end

  describe "#count_undone_schema_change" do
    it "counts each rollback once a change wrote the schema cookie" do
      database = SchemaStampFixture.database
      database.create_table("CREATE TABLE t(a)")
      2.times { database.count_undone_schema_change }
      database.own_schema_changes.should eq(3)
    end

    context "at the boundary: the schema cookie was not written since BEGIN" do
      it "counts nothing" do
        database = SchemaStampFixture.database
        database.create_table("CREATE TABLE t(a)")
        database.schema_cookie_written = false
        database.count_undone_schema_change
        database.own_schema_changes.should eq(1)
      end
    end

    context "just past the boundary: the only change since BEGIN was refused" do
      it "counts nothing" do
        database = SchemaStampFixture.database
        expect_raises(Grant::SQLiteEngine::SchemaError, "no such table: t") { database.create_index("CREATE INDEX i ON t(a)") }
        database.count_undone_schema_change
        database.own_schema_changes.should eq(0)
      end
    end
  end
end
