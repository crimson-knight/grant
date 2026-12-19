require "spec"
require "../../../../src/grant/sqlite_engine"

# The limits a session keeps: attached databases, the parameters of one
# statement, and the finalized SAVEPOINT statements it keeps for reuse.

private alias Engine = Grant::SQLiteEngine

# A session on a new database held in memory.
private def empty_session : Engine::Query::Session
  Engine::Query::Session.new(Engine::Database.open(":memory:", read_write: true, file_system: Engine::MemoryFileSystem.new))
end

# Runs *sql* to the end on *session*.
private def run(session : Engine::Query::Session, sql : String) : Nil
  query = session.prepare(sql)
  while query.step
  end
end

# A SELECT naming *count* distinct named parameters.
private def named_parameters(count : Int32) : String
  "SELECT " + (1..count).join(", ") { |number| ":p#{number}" }
end

# *count* SAVEPOINT statements, prepared and finalized back to *session*.
private def finalized_savepoints(session : Engine::Query::Session, count : Int32) : Array(Engine::Query::PreparedQuery)
  list_of_queries = (1..count).map { |number| session.prepare("SAVEPOINT taken_#{number}") }
  list_of_queries.each { |query| session.take_back_finalized(query) }
  list_of_queries
end

# How many of *count* new SAVEPOINT statements reuse one of *list_of_kept*.
private def reused_count(session : Engine::Query::Session, list_of_kept : Array(Engine::Query::PreparedQuery), count : Int32) : Int32
  (1..count).count do |number|
    query = session.prepare("SAVEPOINT given_#{number}")
    list_of_kept.any?(&.same?(query))
  end
end

describe Engine::Query::Session do
  describe "#attach" do
    context "at the upper edge of attached databases (MAX_ATTACHED, 10)" do
      it "attaches ten databases" do
        session = empty_session
        (1..10).each { |number| run(session, "ATTACH ':memory:' AS side_#{number}") }
        session.list_of_attached.size.should eq(Engine::Query::Session::MAX_ATTACHED)
      end
    end

    context "just past the upper edge of attached databases" do
      it "refuses an eleventh with SQLite's message" do
        session = empty_session
        (1..10).each { |number| run(session, "ATTACH ':memory:' AS side_#{number}") }
        expect_raises(Engine::SQLError, /\Atoo many attached databases - max 10\z/) { run(session, "ATTACH ':memory:' AS side_11") }
        session.list_of_attached.size.should eq(10)
      end
    end
  end

  describe "#prepare" do
    context "at the upper edge of a statement's parameters (32,766)" do
      it "prepares a statement with 32,766 parameters" do
        empty_session.prepare(named_parameters(32_766)).parameter_count.should eq(32_766)
        empty_session.prepare("SELECT ?32766").parameter_count.should eq(32_766)
      end
    end

    context "just past the upper edge of a statement's parameters" do
      it "refuses a 32,767th parameter with SQLite's message" do
        expect_raises(Engine::SQLError, /\Atoo many SQL variables\z/) { empty_session.prepare(named_parameters(32_767)) }
        expect_raises(Engine::SQLError, /\Avariable number must be between \?1 and \?32766\z/) { empty_session.prepare("SELECT ?32767") }
      end
    end
  end

  describe "#take_back_finalized" do
    context "at the upper edge of kept SAVEPOINT statements (SPARE_SAVEPOINT_QUERY_LIMIT, 4)" do
      it "keeps four and gives each back to a later SAVEPOINT" do
        session = empty_session
        list_of_kept = finalized_savepoints(session, 4)
        reused_count(session, list_of_kept, 4).should eq(4)
      end
    end

    context "just past the upper edge of kept SAVEPOINT statements" do
      it "drops a fifth, so the fifth later SAVEPOINT is new" do
        session = empty_session
        list_of_kept = finalized_savepoints(session, 5)
        reused_count(session, list_of_kept, 5).should eq(4)
      end
    end
  end
end
