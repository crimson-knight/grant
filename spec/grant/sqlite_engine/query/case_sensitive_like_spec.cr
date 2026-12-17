require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"

# PRAGMA case_sensitive_like (#243): on, C SQLite registers its
# case-sensitive like() (sqlite3RegisterLikeFunctions), so LIKE and like()
# compare ASCII letters by case; off again, they fold ASCII case. Each list
# runs on Grant's engine and on libsqlite3, each in a connection of its own
# on a new file, and every statement's code, message and rows are compared.
private module LikeDifferential
  alias Engine = Grant::SQLite3::Engine

  def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_rows = [] of String
    step = Engine::ROW_CODE
    loop do
      step = statement.step
      break unless step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
    end
    message = step == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "#{step} #{message} #{list_of_rows}"
  end

  def self.outcomes(engine : Engine, path : String, list_of_statements : Array(String)) : Array(String)
    code, database = engine.open(path)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    begin
      list_of_statements.map { |sql| "#{sql} => #{outcome(database, sql)}" }
    ensure
      database.close
    end
  end

  # Grant's outcomes and C's, statement by statement, each on a new file.
  def self.both(list_of_statements : Array(String)) : {Array(String), Array(String)}
    {run(Engine::GrantEngine.new, list_of_statements), run(Engine::LibSQLite3Engine.new, list_of_statements)}
  end

  def self.run(engine : Engine, list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("case-sensitive-like")
    Dir.mkdir_p(directory)
    begin
      outcomes(engine, File.join(directory, "main.db"), list_of_statements)
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Grant's outcomes and C's of QUERIES after SETUP and *pragmas*.
  def self.queries_after(pragmas : Array(String)) : {Array(String), Array(String)}
    grant, c = both(SETUP + pragmas + QUERIES)
    {grant.last(QUERIES.size), c.last(QUERIES.size)}
  end

  SETUP = [
    "CREATE TABLE words (id INTEGER PRIMARY KEY, word TEXT)",
    "INSERT INTO words (word) VALUES ('apple'), ('Apple'), ('APPLE'), ('banana'), ('Banana'), ('a_b'), ('A_B'), ('ab%'), ('Ab%'), (NULL), (42)",
    "CREATE INDEX words_word ON words (word)",
    "CREATE TABLE nocase (word TEXT COLLATE NOCASE)",
    "INSERT INTO nocase SELECT word FROM words",
    "CREATE INDEX nocase_word ON nocase (word)",
  ]

  QUERIES = [
    "SELECT 'a' LIKE 'A', 'a' LIKE 'a', 'A' LIKE 'a', like('A', 'a'), like('a', 'a'), 'abc' LIKE 'A%', 'abc' NOT LIKE 'A%'",
    "SELECT 'ä' LIKE 'Ä', 'é' LIKE 'é', 'xyz' LIKE 'X_Z', 'x%z' LIKE 'X\\%Z' ESCAPE '\\', 'X%Z' LIKE 'X\\%z' ESCAPE '\\'",
    "SELECT id FROM words WHERE word LIKE 'app%' ORDER BY id",
    "SELECT id FROM words WHERE word LIKE 'App%' ORDER BY id",
    "SELECT id FROM words WHERE word LIKE 'APPLE' ORDER BY id",
    "SELECT id FROM words WHERE word NOT LIKE 'a%' ORDER BY id",
    "SELECT id FROM words WHERE word LIKE 'a\\_b' ESCAPE '\\' ORDER BY id",
    "SELECT id FROM words WHERE word LIKE '%B%' ORDER BY id",
    "SELECT id FROM words WHERE like('B%', word) ORDER BY id",
    "SELECT word FROM words WHERE word LIKE 'b%'",
    "SELECT word FROM nocase WHERE word LIKE 'B%' ORDER BY word",
    "SELECT count(*) FROM words WHERE word LIKE 4",
  ]
end

describe Grant::SQLiteEngine::Query::LikeExpr do
  describe "#evaluate" do
    it "compares ASCII case in LIKE, like() and the indexed prefix scan once case_sensitive_like is on, as C does" do
      grant, c = LikeDifferential.queries_after(["PRAGMA case_sensitive_like = 1"])
      grant.should eq(c)
      grant.first.should end_with(%(["0|1|0|0|1|0|1"]))
    end

    context "at the boundary: turned on and then off again" do
      it "folds ASCII case again, as C does" do
        grant, c = LikeDifferential.queries_after(["PRAGMA case_sensitive_like = on", "PRAGMA case_sensitive_like = off"])
        grant.should eq(c)
        grant.first.should end_with(%(["1|1|1|1|1|1|0"]))
      end
    end

    context "just past the boundary: never set" do
      it "folds ASCII case, as C's default like() does" do
        grant, c = LikeDifferential.queries_after([] of String)
        grant.should eq(c)
        grant.first.should_not end_with(%(["0|1|0|0|1|0|1"]))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe "#run" do
    it "answers PRAGMA case_sensitive_like = 1 as C does" do
      grant, c = LikeDifferential.both(["PRAGMA case_sensitive_like = 1", "PRAGMA case_sensitive_like"])
      grant.should eq(c)
    end

    context "at the boundary: a value of 0" do
      it "answers as C does" do
        grant, c = LikeDifferential.both(["PRAGMA case_sensitive_like = 0", "PRAGMA case_sensitive_like"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: a value that is no boolean" do
      it "turns it off, as C's sqlite3GetBoolean does" do
        grant, c = LikeDifferential.both(["PRAGMA case_sensitive_like = 1", "PRAGMA case_sensitive_like = maybe", "SELECT 'a' LIKE 'A'"])
        grant.should eq(c)
        grant.last.should_not end_with(%(["0"]))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ScalarFunctions do
  describe ".like" do
    it "folds ASCII case by default" do
      Grant::SQLiteEngine::Query::ScalarFunctions.like(["A%", "abc"] of Grant::SQLiteEngine::Value, glob: false).should eq(1_i64)
    end

    context "at the boundary: case_sensitive" do
      it "matches only the same case" do
        Grant::SQLiteEngine::Query::ScalarFunctions.like(["a%", "abc"] of Grant::SQLiteEngine::Value, glob: false, case_sensitive: true).should eq(1_i64)
        Grant::SQLiteEngine::Query::ScalarFunctions.like(["A%", "abc"] of Grant::SQLiteEngine::Value, glob: false, case_sensitive: true).should eq(0_i64)
      end
    end

    context "just past the boundary: GLOB" do
      it "never folds case, whatever case_sensitive says" do
        Grant::SQLiteEngine::Query::ScalarFunctions.like(["A*", "abc"] of Grant::SQLiteEngine::Value, glob: true, case_sensitive: false).should_not eq(1_i64)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::LikeExpr do
  describe "#prefix_verdict" do
    it "matches an indexed column's literal prefix by case once case_sensitive_like is on, as C does" do
      list = LikeDifferential::SETUP + ["PRAGMA case_sensitive_like = 1", "SELECT id FROM words WHERE word LIKE 'App%' ORDER BY id"]
      grant, c = LikeDifferential.both(list)
      grant.should eq(c)
      grant.last.should end_with(%(["2"]))
    end

    context "at the boundary: off" do
      it "folds case in the prefix, as C does" do
        list = LikeDifferential::SETUP + ["SELECT id FROM words WHERE word LIKE 'App%' ORDER BY id"]
        grant, c = LikeDifferential.both(list)
        grant.should eq(c)
        grant.last.should end_with(%(["1", "2", "3"]))
      end
    end

    context "just past the boundary: a prefix holding a wildcard" do
      it "is matched by the full pattern, by case, as C does" do
        list = LikeDifferential::SETUP + ["PRAGMA case_sensitive_like = 1", "SELECT id FROM words WHERE word LIKE 'A_p%' ORDER BY id"]
        grant, c = LikeDifferential.both(list)
        grant.should eq(c)
        grant.last.should_not end_with(%(["1", "2", "3"]))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe ".new" do
    it "gives PRAGMA case_sensitive_like = 1 no columns, as C does" do
      grant, c = LikeDifferential.both(["PRAGMA case_sensitive_like = 1"])
      grant.should eq(c)
    end

    context "at the boundary: PRAGMA main.case_sensitive_like = 1" do
      it "is accepted, as C accepts it" do
        grant, c = LikeDifferential.both(["PRAGMA main.case_sensitive_like = 1", "SELECT 'a' LIKE 'A'"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: an unknown schema" do
      it "is refused with C's error" do
        grant, c = LikeDifferential.both(["PRAGMA nowhere.case_sensitive_like = 1"])
        grant.should eq(c)
        grant.first.should_not end_with("101  []")
      end
    end
  end
end
