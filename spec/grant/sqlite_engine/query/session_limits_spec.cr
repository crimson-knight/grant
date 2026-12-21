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
private def named_parameters(count : UInt16) : String
  "SELECT " + (1_u16..count).join(", ") { |number| ":p#{number}" }
end

# *count* SAVEPOINT statements, prepared and finalized back to *session*.
private def finalized_savepoints(session : Engine::Query::Session, count : UInt8) : Array(Engine::Query::PreparedQuery)
  list_of_queries = (1_u8..count).map { |number| session.prepare("SAVEPOINT taken_#{number}") }
  list_of_queries.each { |query| session.take_back_finalized(query) }
  list_of_queries
end

# How many of *count* new SAVEPOINT statements reuse one of *list_of_kept*.
# Enumerable#count declares Int32, so the result is Int32.
private def reused_count(session : Engine::Query::Session, list_of_kept : Array(Engine::Query::PreparedQuery), count : UInt8) : Int32
  (1_u8..count).count do |number|
    query = session.prepare("SAVEPOINT given_#{number}")
    list_of_kept.any?(&.same?(query))
  end
end

# A session with *count* in-memory databases attached as side_1 onward.
private def session_with_attached(count : UInt8) : Engine::Query::Session
  session = empty_session
  (1_u8..count).each { |number| run(session, "ATTACH ':memory:' AS side_#{number}") }
  session
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#attach" do
    it "attaches a typical second database and writes a table in it" do
      session = session_with_attached(1_u8)
      run(session, "CREATE TABLE side_1.t (x)")
      run(session, "INSERT INTO side_1.t VALUES (7)")
      session.list_of_attached.size.should eq(1)
    end

    context "at the boundary: attached databases (0 and MAX_ATTACHED, 10)" do
      it "starts with none attached" do
        empty_session.list_of_attached.should be_empty
      end

      it "attaches ten databases" do
        session_with_attached(10_u8).list_of_attached.size.should eq(Engine::Query::Session::MAX_ATTACHED)
      end
    end

    context "just past the boundary: attached databases (an eleventh)" do
      it "refuses an eleventh with SQLite's message and keeps the ten" do
        session = session_with_attached(10_u8)
        expect_raises(Engine::SQLError, /\Atoo many attached databases - max 10\z/) { run(session, "ATTACH ':memory:' AS side_11") }
        session.list_of_attached.size.should eq(10)
        run(session, "DETACH side_10")
        run(session, "ATTACH ':memory:' AS side_11")
        session.list_of_attached.size.should eq(10)
      end
    end
  end

  describe "#prepare" do
    it "prepares a typical statement with two parameters" do
      empty_session.prepare("SELECT :a + ?2").parameter_count.should eq(2)
    end

    context "at the boundary: statement parameters (0 and 32,766)" do
      it "prepares a statement with no parameter" do
        empty_session.prepare("SELECT 1").parameter_count.should eq(0)
      end

      it "prepares a statement with 32,766 parameters" do
        empty_session.prepare(named_parameters(32_766_u16)).parameter_count.should eq(32_766)
        empty_session.prepare("SELECT ?32766").parameter_count.should eq(32_766)
      end
    end

    context "just past the boundary: statement parameters (32,767)" do
      it "refuses a 32,767th parameter with SQLite's message, and the session still prepares" do
        session = empty_session
        expect_raises(Engine::SQLError, /\Atoo many SQL variables\z/) { session.prepare(named_parameters(32_767_u16)) }
        expect_raises(Engine::SQLError, /\Avariable number must be between \?1 and \?32766\z/) { session.prepare("SELECT ?32767") }
        session.prepare("SELECT ?1").parameter_count.should eq(1)
      end
    end
  end

  describe "#take_back_finalized" do
    it "gives a typical finalized SAVEPOINT back to the next one" do
      session = empty_session
      list_of_kept = finalized_savepoints(session, 1_u8)
      reused_count(session, list_of_kept, 1_u8).should eq(1)
    end

    context "at the boundary: kept SAVEPOINT statements (0 and SPARE_SAVEPOINT_QUERY_LIMIT, 4)" do
      it "reuses nothing when none was taken back" do
        session = empty_session
        reused_count(session, [] of Engine::Query::PreparedQuery, 2_u8).should eq(0)
      end

      it "keeps four and gives each back to a later SAVEPOINT" do
        session = empty_session
        list_of_kept = finalized_savepoints(session, 4_u8)
        reused_count(session, list_of_kept, 4_u8).should eq(4)
      end
    end

    context "just past the boundary: kept SAVEPOINT statements (a fifth)" do
      it "drops a fifth, so the fifth later SAVEPOINT is new" do
        session = empty_session
        list_of_kept = finalized_savepoints(session, 5_u8)
        reused_count(session, list_of_kept, 4_u8).should eq(4)
        session.prepare("SAVEPOINT given_5").should_not be(list_of_kept[4])
      end
    end
  end
end
