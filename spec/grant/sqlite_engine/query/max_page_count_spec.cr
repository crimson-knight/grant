require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"

# PRAGMA max_page_count (#244): C SQLite refuses a write that needs a page
# past the limit with SQLITE_FULL, "database or disk is full", and rolls
# the statement back; a limit below the page count becomes the page count.
# Each list runs on Grant's engine and on libsqlite3, each in a connection
# of its own on a new file, and every statement's code, message and rows
# are compared.
private module MaxPageCountDifferential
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
    directory = File.tempname("max-page-count")
    Dir.mkdir_p(directory)
    begin
      outcomes(engine, File.join(directory, "main.db"), list_of_statements)
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  SETUP = ["CREATE TABLE t (x)"]
  # A row needing one overflow page beside its leaf cell (4,096-byte pages).
  BIG_ROW = "INSERT INTO t VALUES (zeroblob(5000))"
  FULL    = "13 database or disk is full []"
end

describe Grant::SQLiteEngine::Pager do
  describe "#max_page_count" do
    it "refuses the write that needs a page past the limit, as C does, keeping the rows before it" do
      list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 3", MaxPageCountDifferential::BIG_ROW,
                                                MaxPageCountDifferential::BIG_ROW, "PRAGMA page_count", "SELECT count(*) FROM t", "PRAGMA max_page_count"]
      grant, c = MaxPageCountDifferential.both(list)
      grant.should eq(c)
      grant.should contain("#{MaxPageCountDifferential::BIG_ROW} => #{MaxPageCountDifferential::FULL}")
    end

    context "at the boundary: the write that ends exactly at the limit" do
      it "is allowed, as C allows it" do
        list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 3", MaxPageCountDifferential::BIG_ROW, "PRAGMA page_count"]
        grant, c = MaxPageCountDifferential.both(list)
        grant.should eq(c)
        grant.last.should eq(%(PRAGMA page_count => 101  ["3"]))
      end
    end

    context "just past the boundary: a limit below the page count" do
      it "becomes the page count, so the next new page is refused, as C does" do
        list = MaxPageCountDifferential::SETUP + [MaxPageCountDifferential::BIG_ROW, "PRAGMA max_page_count = 1",
                                                  "PRAGMA max_page_count", MaxPageCountDifferential::BIG_ROW, "SELECT count(*) FROM t"]
        grant, c = MaxPageCountDifferential.both(list)
        grant.should eq(c)
        grant.should_not contain("#{MaxPageCountDifferential::BIG_ROW} => 101  []\n")
        grant.should contain("#{MaxPageCountDifferential::BIG_ROW} => #{MaxPageCountDifferential::FULL}")
      end
    end
  end

  describe "#allocate_page" do
    it "rolls back the whole statement that runs out of pages, as C does" do
      list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 4",
                                                "INSERT INTO t SELECT zeroblob(5000) FROM (SELECT 1 UNION ALL SELECT 2)", "SELECT count(*) FROM t", "PRAGMA page_count"]
      grant, c = MaxPageCountDifferential.both(list)
      grant.should eq(c)
    end

    context "at the boundary: inside a transaction, a one-row INSERT" do
      it "rolls back the whole transaction, as C does without a statement journal" do
        list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 3", "BEGIN", MaxPageCountDifferential::BIG_ROW,
                                                  MaxPageCountDifferential::BIG_ROW, "COMMIT", "SELECT count(*) FROM t"]
        grant, c = MaxPageCountDifferential.both(list)
        grant.should eq(c)
        grant.last.should eq(%(SELECT count(*) FROM t => 101  ["0"]))
      end

      it "undoes only the statement when it has a statement journal, as C does" do
        list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 4", "BEGIN", MaxPageCountDifferential::BIG_ROW,
                                                  "INSERT INTO t SELECT zeroblob(5000) FROM (SELECT 1 UNION ALL SELECT 2)", "COMMIT", "SELECT count(*) FROM t"]
        grant, c = MaxPageCountDifferential.both(list)
        grant.should eq(c)
      end
    end

    context "just past the boundary: the limit survives a rollback" do
      it "still refuses after ROLLBACK, as C keeps mxPgno" do
        list = MaxPageCountDifferential::SETUP + ["BEGIN", "PRAGMA max_page_count = 2", "ROLLBACK", MaxPageCountDifferential::BIG_ROW]
        grant, c = MaxPageCountDifferential.both(list)
        grant.should eq(c)
        grant.last.should_not end_with("101  []")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe ".page_limit" do
    it "reads decimal and hex as sqlite3DecOrHexToI64 does" do
      {"10" => 10_u32, " 7 " => 7_u32, "+5" => 5_u32, "0x10" => 16_u32, "0x00000000000000000005" => 5_u32}.each do |text, limit|
        Grant::SQLiteEngine::Query::PragmaPlan.page_limit(text).should eq(limit)
      end
    end

    context "at the boundary: 1, 4294967294 and above" do
      it "reads 1 page" do
        Grant::SQLiteEngine::Query::PragmaPlan.page_limit("1").should eq(1_u32)
      end

      it "clamps to 4294967294" do
        Grant::SQLiteEngine::Query::PragmaPlan.page_limit("4294967294").should eq(4_294_967_294_u32)
        Grant::SQLiteEngine::Query::PragmaPlan.page_limit("99999999999").should eq(4_294_967_294_u32)
      end
    end

    context "just past the boundary: text that is not wholly a number, or below 1" do
      it "is 0, which only reads the limit" do
        {"1e3", "12abc", "-5", "0", "", "0xfffffffffffffffff", "0xffffffffffffffff", "0x00010000000000000000", "0x000"}.each do |text|
          Grant::SQLiteEngine::Query::PragmaPlan.page_limit(text).should eq(0_u32)
        end
        Grant::SQLiteEngine::Query::PragmaPlan.page_limit("1e3").should_not eq(1000_u32)
      end
    end
  end

  describe "#run" do
    it "caps the temp database when set before the temp database exists, as C does" do
      list = ["PRAGMA temp.max_page_count = 2", "CREATE TEMP TABLE tt (x)", "INSERT INTO tt VALUES (zeroblob(30000))",
              "PRAGMA temp.max_page_count", "SELECT count(*) FROM tt"]
      grant, c = MaxPageCountDifferential.both(list)
      grant.should eq(c)
      grant[2].should end_with(MaxPageCountDifferential::FULL)
    end

    it "reads a hex limit with leading zeros past 16 digits as its value, as C does" do
      list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = '0x00000000000000000005'", "PRAGMA max_page_count"]
      grant, c = MaxPageCountDifferential.both(list)
      grant.should eq(c)
      grant.last.should end_with(%(["5"]))
    end

    it "answers each spelling of PRAGMA max_page_count as C does" do
      list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 10", "PRAGMA max_page_count = 0x20", "PRAGMA max_page_count = 1e3",
                                                "PRAGMA max_page_count = -5", "PRAGMA max_page_count = 0", "PRAGMA main.max_page_count = 50", "SELECT * FROM pragma_max_page_count",
                                                "PRAGMA max_page_count = '12'", "PRAGMA max_page_count"]
      grant, c = MaxPageCountDifferential.both(list)
      grant.should eq(c)
    end

    context "at the boundary: the largest limit" do
      it "reads back 4294967294, as C does" do
        list = MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 4294967294", "PRAGMA max_page_count = 4294967295"]
        grant, c = MaxPageCountDifferential.both(list)
        grant.should eq(c)
      end
    end

    context "just past the boundary: an unknown schema" do
      it "is refused with C's error" do
        grant, c = MaxPageCountDifferential.both(["PRAGMA nowhere.max_page_count = 5"])
        grant.should eq(c)
        grant.first.should_not end_with(%(["5"]))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe ".new" do
    it "names the max_page_count column when it sets the limit, as C does" do
      grant, c = MaxPageCountDifferential.both(["PRAGMA max_page_count = 5"])
      grant.should eq(c)
    end

    context "at the boundary: a read without a value" do
      it "names the same column, as C does" do
        grant, c = MaxPageCountDifferential.both(MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 9", "PRAGMA max_page_count"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: an unknown schema" do
      it "is refused when prepared, as C refuses it" do
        grant, c = MaxPageCountDifferential.both(["PRAGMA nowhere.max_page_count"])
        grant.should eq(c)
        grant.first.should_not contain("101")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PlanProducer do
  describe "#open" do
    it "reports SQLITE_FULL for a write past the limit with C's code and message" do
      grant, c = MaxPageCountDifferential.both(MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 2", MaxPageCountDifferential::BIG_ROW])
      grant.should eq(c)
      grant.last.should end_with(MaxPageCountDifferential::FULL)
    end

    context "at the boundary: a write that needs no new page" do
      it "succeeds, as C does" do
        grant, c = MaxPageCountDifferential.both(MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 2", "INSERT INTO t VALUES (1)"])
        grant.should eq(c)
        grant.last.should end_with("101  []")
      end
    end

    context "just past the boundary: a CREATE TABLE that needs a new root page" do
      it "is refused with C's error" do
        grant, c = MaxPageCountDifferential.both(MaxPageCountDifferential::SETUP + ["PRAGMA max_page_count = 2", "CREATE TABLE u (y)"])
        grant.should eq(c)
        grant.last.should_not end_with("101  []")
      end
    end
  end
end
