require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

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

# sqlite3GetBoolean reads the value as getSafetyLevel does: a leading digit
# is read by sqlite3Atoi and compared to zero, a name is looked up, and
# anything else is off.
private module LikeSpellings
  ON  = ["'0x10'", "1.5", "'1abc'", "2", "256", "'yes'", "'on'"]
  OFF = ["'full'", "-1", "'  1'", "4294967296", "0.5", "''"]

  def self.queries(list_of_values : Array(String)) : Array(String)
    list_of_values.flat_map { |value| ["PRAGMA case_sensitive_like = #{value}", "SELECT 'a' LIKE 'A'"] }
  end

  def self.answers(outcomes : Array(String)) : Array(String)
    outcomes.select(&.starts_with?("SELECT")).map(&.split(" => ").last)
  end
end

describe Grant::SQLiteEngine::Query::PragmaValue do
  describe ".boolean" do
    context "with every spelling, on and off" do
      it_with_the_reference_library "reads every spelling of PRAGMA case_sensitive_like as C's sqlite3GetBoolean does" do
        grant, c = LikeDifferential.both(LikeSpellings.queries(LikeSpellings::ON + LikeSpellings::OFF))
        grant.should eq(c)
        LikeSpellings.answers(grant).should eq(["101  [\"0\"]"] * LikeSpellings::ON.size + ["101  [\"1\"]"] * LikeSpellings::OFF.size)
      end
    end

    context "at the boundary: spellings C reads as on" do
      it_with_the_reference_library "turns case-sensitive LIKE on, as C does" do
        grant, c = LikeDifferential.both(LikeSpellings.queries(LikeSpellings::ON))
        grant.should eq(c)
        LikeSpellings.answers(grant).uniq.should eq(["101  [\"0\"]"])
      end
    end

    context "just past the boundary: spellings C reads as off ('full', a sign, a leading space, overflow)" do
      it "leaves LIKE folding case, as C does" do
        grant, c = LikeDifferential.both(["PRAGMA case_sensitive_like = 1"] + LikeSpellings.queries(LikeSpellings::OFF))
        grant.should eq(c)
        LikeSpellings.answers(grant).should_not contain("101  [\"0\"]")
      end
    end
  end
end

# Once PRAGMA case_sensitive_like is given a value, C registers like() again
# without SQLITE_FUNC_CONSTANT (sqlite3RegisterLikeFunctions), and for the
# rest of the connection LIKE is refused where only deterministic functions
# may appear: generated columns, index expressions and partial-index WHERE.
private module LikeDeterminism
  TABLE = "CREATE TABLE t (a TEXT, b TEXT)"

  DEFINITIONS = [
    "CREATE TABLE g1 (a TEXT, g AS (a LIKE 'x%'))",
    "CREATE TABLE g2 (a TEXT, g AS (like('x%', a)) STORED)",
    "CREATE TABLE g3 (a TEXT, g AS (a NOT LIKE 'x\\%' ESCAPE '\\'))",
    "ALTER TABLE t ADD COLUMN g AS (b LIKE 'x%')",
    "CREATE INDEX i1 ON t (a LIKE 'x%')",
    "CREATE INDEX i2 ON t (like('x%', a, '\\'))",
    "CREATE INDEX i3 ON t (a) WHERE a LIKE 'x%'",
    "CREATE INDEX i4 ON t (a) WHERE b = 'y' AND like('x%', a)",
  ]

  GENERATED = DEFINITIONS.first(4)
  INDEXES   = DEFINITIONS.last(4)

  # The definitions C accepts after the PRAGMA all the same.
  STILL_DETERMINISTIC = [
    "CREATE TABLE k1 (a TEXT, g AS (a GLOB 'x*'))",
    "CREATE INDEX k2 ON t (a) WHERE a GLOB 'x*'",
    "CREATE TABLE k3 (a TEXT CHECK (a LIKE 'x%'))",
    "CREATE INDEX k4 ON t (like('x%', a, 'b', 'c'))",
  ]

  # Each definition on a table of its own, after *pragmas*. An error keeps
  # its code and message and drops the rows: C reports these when the
  # statement is prepared and the engine when it is stepped (#271).
  def self.outcomes(pragmas : Array(String), list_of_definitions : Array(String)) : {Array(String), Array(String)}
    grant = [] of String
    c = [] of String
    list_of_definitions.each do |definition|
      one_grant, one_c = LikeDifferential.both([TABLE] + pragmas + [definition, "INSERT INTO t (a, b) VALUES ('xy', 'z')"])
      grant.concat(one_grant.last(2).map { |outcome| without_error_rows(outcome) })
      c.concat(one_c.last(2).map { |outcome| without_error_rows(outcome) })
    end
    {grant, c}
  end

  def self.without_error_rows(outcome : String) : String
    outcome.includes?(" => 1 ") ? outcome.chomp(" []") : outcome
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#nondeterministic_like?" do
    it "refuses LIKE and like() in generated columns, index expressions and partial-index WHERE once the PRAGMA is set, with C's messages" do
      grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1"], LikeDeterminism::DEFINITIONS)
      grant.should eq(c)
      grant.count(&.includes?("non-deterministic functions prohibited in")).should eq(LikeDeterminism::DEFINITIONS.size)
    end

    context "at the boundary: set and then turned off again" do
      it "still refuses LIKE in those places, as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1", "PRAGMA case_sensitive_like = 0"], LikeDeterminism::DEFINITIONS)
        grant.should eq(c)
        grant.count(&.includes?("non-deterministic functions prohibited in")).should eq(LikeDeterminism::DEFINITIONS.size)
      end

      it "refuses LIKE after a value of 0 alone, and accepts GLOB, CHECK and a like() of the wrong arity as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 0"], LikeDeterminism::DEFINITIONS.first(1) + LikeDeterminism::STILL_DETERMINISTIC)
        grant.should eq(c)
        grant.count(&.includes?("non-deterministic functions prohibited in")).should eq(1)
      end
    end

    context "just past the boundary: the PRAGMA only read, or never named" do
      it "accepts LIKE in those places, as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like"], LikeDeterminism::DEFINITIONS)
        grant.should eq(c)
        grant.join("\n").should_not contain("non-deterministic functions prohibited in")
        untouched, c_untouched = LikeDeterminism.outcomes(Array(String).new, LikeDeterminism::DEFINITIONS)
        untouched.should eq(c_untouched)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CheckGeneratedColumnsOfTable do
  describe "#parse_error" do
    it "refuses a generated column that calls LIKE once the PRAGMA is set, with C's message" do
      grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1"], LikeDeterminism::GENERATED)
      grant.should eq(c)
      grant.count(&.includes?("non-deterministic functions prohibited in generated columns")).should eq(LikeDeterminism::GENERATED.size)
    end

    context "at the boundary: turned off again" do
      it "still refuses it, as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1", "PRAGMA case_sensitive_like = off"], LikeDeterminism::GENERATED)
        grant.should eq(c)
        grant.count(&.includes?("non-deterministic functions prohibited in generated columns")).should eq(LikeDeterminism::GENERATED.size)
      end
    end

    context "just past the boundary: GLOB after the PRAGMA" do
      it "accepts the column, as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1"], LikeDeterminism::STILL_DETERMINISTIC.first(1))
        grant.should eq(c)
        grant.join("\n").should_not contain("non-deterministic")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#check_index_expressions" do
    it "refuses LIKE in an index expression or a partial-index WHERE once the PRAGMA is set, with C's messages" do
      grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1"], LikeDeterminism::INDEXES)
      grant.should eq(c)
      grant.count(&.includes?("non-deterministic functions prohibited in")).should eq(LikeDeterminism::INDEXES.size)
    end

    context "at the boundary: turned off again" do
      it "still refuses it, as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1", "PRAGMA case_sensitive_like = off"], LikeDeterminism::INDEXES)
        grant.should eq(c)
        grant.count(&.includes?("non-deterministic functions prohibited in")).should eq(LikeDeterminism::INDEXES.size)
      end
    end

    context "just past the boundary: GLOB, or like() of the wrong arity, after the PRAGMA" do
      it "is not refused as non-deterministic, as C does" do
        grant, c = LikeDeterminism.outcomes(["PRAGMA case_sensitive_like = 1"], [LikeDeterminism::STILL_DETERMINISTIC[1], LikeDeterminism::STILL_DETERMINISTIC[3]])
        grant.should eq(c)
        grant.join("\n").should_not contain("non-deterministic")
      end
    end
  end
end

# Indexes built while LIKE folded case go stale once case_sensitive_like is
# on: h1's key and h2's WHERE call LIKE. REINDEX rebuilds the indexes it
# names (sqlite3RefillIndex), and integrity_check reports what is stale.
# The pinned integrity_check also counts surplus entries in h2.
private module LikeReindex
  SETUP = [
    "CREATE TABLE h (a TEXT)",
    "CREATE INDEX h1 ON h (a LIKE 'x%')",
    "CREATE INDEX h2 ON h (a) WHERE a LIKE 'x%'",
    "INSERT INTO h (a) VALUES ('xy'), ('Xy')",
    "PRAGMA case_sensitive_like = 1",
    "INSERT INTO h (a) VALUES ('xz'), ('Xz')",
  ]

  AFTER = [
    "PRAGMA integrity_check",
    "SELECT a FROM h INDEXED BY h2 WHERE a LIKE 'x%' ORDER BY a",
    "SELECT changes()",
    "PRAGMA schema_version",
  ]

  # Grant's outcomes and C's of *statements* and AFTER, after SETUP.
  def self.outcomes(statements : Array(String)) : {Array(String), Array(String)}
    grant, c = LikeDifferential.both(SETUP + statements + AFTER)
    {grant.last(statements.size + AFTER.size), c.last(statements.size + AFTER.size)}
  end

  def self.integrity(outcomes : Array(String)) : String
    outcomes.find!(&.starts_with?("PRAGMA integrity_check"))
  end
end

describe Grant::SQLiteEngine::Query::ReindexPlan do
  describe "#run" do
    it "rebuilds every index for a bare REINDEX, so integrity_check is ok, as in C" do
      grant, c = LikeReindex.outcomes(["REINDEX"])
      grant.should eq(c)
      LikeReindex.integrity(grant).should end_with(%(["ok"]))
    end

    context "at the boundary: REINDEX by table, by index and by collation" do
      it_with_the_reference_library "rebuilds the set C's sqlite3Reindex resolves" do
        ["REINDEX h", "REINDEX main.h2", "REINDEX BINARY"].each do |reindex|
          grant, c = LikeReindex.outcomes([reindex])
          grant.should eq(c)
        end
        # collationMatch includes the expression and the appended rowid.
        grant, _ = LikeReindex.outcomes(["REINDEX BINARY"])
        LikeReindex.integrity(grant).should end_with(%(["ok"]))
      end

      it "rebuilds a table's newest index first, so of two UNIQUE indexes that now collide the newer one fails, as in C" do
        setup = ["CREATE TABLE pair (a TEXT, b TEXT)", "INSERT INTO pair (a, b) VALUES ('Xy', 'Xy'), ('zz', 'zz')",
                 "CREATE UNIQUE INDEX pair_older ON pair (a LIKE 'x%')", "CREATE UNIQUE INDEX pair_newer ON pair (b LIKE 'x%')",
                 "PRAGMA case_sensitive_like = 1"]
        grant, c = LikeDifferential.both(setup + ["REINDEX", "REINDEX pair"])
        grant.should eq(c)
        grant.last(2).should eq(["REINDEX => 19 UNIQUE constraint failed: index 'pair_newer' []",
                                 "REINDEX pair => 19 UNIQUE constraint failed: index 'pair_newer' []"])
      end
    end

    context "just past the boundary: a collation no index uses, and REINDEX under query_only" do
      it "rebuilds nothing, as C does" do
        grant, c = LikeReindex.outcomes(["DROP INDEX h2", "REINDEX NOCASE"])
        grant.should eq(c)
        LikeReindex.integrity(grant).should_not end_with(%(["ok"]))
        grant, c = LikeReindex.outcomes(["DROP INDEX h2", "PRAGMA query_only = 1", "REINDEX", "PRAGMA query_only = 0"])
        grant.should eq(c)
        grant[2].should eq("REINDEX => 8 attempt to write a readonly database []")
        LikeReindex.integrity(grant).should_not end_with(%(["ok"]))
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::IntegrityCheck do
  describe "#rows" do
    it "finds a row whose expression-index entry is stale, comparing the rowid too, as C does" do
      grant, c = LikeReindex.outcomes(["DROP INDEX h2"])
      grant.should eq(c)
      LikeReindex.integrity(grant).should end_with(%(["row 2 missing from index h1"]))
    end

    context "at the boundary: after REINDEX h1" do
      it "reports the surplus in h2 after h1 is repaired" do
        pending!(SQLiteEngineReferenceLibrary.pending_reason("partial index entry count")) unless SQLiteEngineReferenceLibrary.linked?
        grant, c = LikeReindex.outcomes(["REINDEX h1"])
        grant.should eq(c)
        LikeReindex.integrity(grant).should end_with(%(["wrong # of entries in index h2"]))
      end
    end

    context "just past the boundary: a partial index holding an entry its WHERE now refuses" do
      it "counts the entries even when there is no expression index" do
        pending!(SQLiteEngineReferenceLibrary.pending_reason("partial index entry count")) unless SQLiteEngineReferenceLibrary.linked?
        grant, c = LikeReindex.outcomes(["DROP INDEX h1"])
        grant.should eq(c)
        LikeReindex.integrity(grant).should_not end_with(%(["ok"]))
        LikeReindex.integrity(grant).should end_with(%(["wrong # of entries in index h2"]))
      end
    end
  end
end

# Keys of `a LIKE 'x%'`: over q ('xy', 'Xy') 1 and 1 while LIKE folds
# case; over r ('Xy', 'zz') 1 and 0 while it folds, 0 and 0 while
# case_sensitive_like is on; over s ('xy', 'zz') 1 and 0 either way.
private module LikeUniqueIndex
  SETUP = [
    "CREATE TABLE q (a TEXT)", "INSERT INTO q (a) VALUES ('xy'), ('Xy')",
    "CREATE TABLE r (a TEXT)", "INSERT INTO r (a) VALUES ('Xy'), ('zz')",
    "CREATE TABLE s (a TEXT)", "INSERT INTO s (a) VALUES ('xy'), ('zz')",
  ]

  def self.outcomes(statements : Array(String)) : {Array(String), Array(String)}
    grant, c = LikeDifferential.both(SETUP + statements + ["PRAGMA integrity_check"])
    {grant.last(statements.size + 1), c.last(statements.size + 1)}
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#create_index_from" do
    it "fills a UNIQUE expression index from the table's rows, as C does" do
      grant, c = LikeUniqueIndex.outcomes(["CREATE UNIQUE INDEX u ON r (a LIKE 'x%')"])
      grant.should eq(c)
      grant.last.should end_with(%(["ok"]))
    end

    context "at the boundary: a partial index whose WHERE calls LIKE" do
      it "holds the rows its WHERE accepts, as C does" do
        grant, c = LikeUniqueIndex.outcomes(["CREATE INDEX p ON r (a) WHERE a LIKE 'x%'", "SELECT a FROM r INDEXED BY p WHERE a LIKE 'x%' ORDER BY a"])
        grant.should eq(c)
        grant[1].should end_with(%(["Xy"]))
      end
    end

    context "just past the boundary: two rows whose keys LIKE folds together" do
      it "refuses the UNIQUE index with C's message" do
        grant, c = LikeUniqueIndex.outcomes(["CREATE UNIQUE INDEX u ON q (a LIKE 'x%')"])
        grant.should eq(c)
        grant.first.should_not start_with("CREATE UNIQUE INDEX u ON q (a LIKE 'x%') => 101")
      end
    end
  end

  describe "#rebuild_index" do
    it "rebuilds an expression index under the current PRAGMA, as C's REINDEX does" do
      grant, c = LikeReindex.outcomes(["DROP INDEX h2", "REINDEX h1"])
      grant.should eq(c)
      LikeReindex.integrity(grant).should end_with(%(["ok"]))
    end

    context "at the boundary: a UNIQUE index whose keys stay distinct" do
      it "rebuilds it, as C does" do
        grant, c = LikeUniqueIndex.outcomes(["CREATE UNIQUE INDEX u ON s (a LIKE 'x%')", "PRAGMA case_sensitive_like = 1", "REINDEX u"])
        grant.should eq(c)
        grant[2].should eq("REINDEX u => 101  []")
      end
    end

    context "just past the boundary: a UNIQUE index whose keys the PRAGMA makes equal" do
      it "fails with C's message and keeps the index as it was" do
        grant, c = LikeUniqueIndex.outcomes(["CREATE UNIQUE INDEX u ON r (a LIKE 'x%')", "PRAGMA case_sensitive_like = 1", "REINDEX u"])
        grant.should eq(c)
        grant[2].should_not eq("REINDEX u => 101  []")
      end
    end
  end

  describe "#index_holds?" do
    it "finds every row's entry in a fresh index, as C's integrity_check does" do
      grant, c = LikeUniqueIndex.outcomes(["CREATE INDEX v ON q (a)"])
      grant.should eq(c)
      grant.last.should end_with(%(["ok"]))
    end

    context "at the boundary: NULL keys" do
      it "finds the entries of rows whose key is NULL, as C does" do
        grant, c = LikeUniqueIndex.outcomes(["INSERT INTO q (a) VALUES (NULL), (NULL)", "CREATE INDEX v ON q (a)", "CREATE INDEX w ON q (a LIKE 'x%', a)"])
        grant.should eq(c)
        grant.last.should end_with(%(["ok"]))
      end
    end

    context "just past the boundary: an entry whose key matches another row's but not its own rowid" do
      it "reports the row missing, as C does" do
        grant, c = LikeUniqueIndex.outcomes(["CREATE INDEX v ON q (a LIKE 'x%')", "PRAGMA case_sensitive_like = 1", "INSERT INTO q (a) VALUES ('Xz')"])
        grant.should eq(c)
        grant.last.should_not end_with(%(["ok"]))
      end
    end
  end
end

# PRAGMA quick_check (C's isQuick) counts each index's entries and skips the
# per-row lookup that integrity_check makes. A file C built and then
# rewrote through writable_schema is checked by both engines.
# Apple's library refuses the rewrite (defensive mode) and 3.45's
# quick_check counts differently, so those rows run only against the
# pinned build.
private module QuickCheck
  alias Engine = Grant::SQLite3::Engine

  # Grant's outcomes and C's of *checks* on copies of one file C built
  # with *setup*.
  def self.on_file_built_by_c(setup : Array(String), checks : Array(String)) : {Array(String), Array(String)}
    directory = File.tempname("quick-check")
    Dir.mkdir_p(directory)
    begin
      built = File.join(directory, "built.db")
      LikeDifferential.outcomes(Engine::LibSQLite3Engine.new, built, setup)
      copy = File.join(directory, "copy.db")
      FileUtils.cp(built, copy)
      {LikeDifferential.outcomes(Engine::GrantEngine.new, built, checks), LikeDifferential.outcomes(Engine::LibSQLite3Engine.new, copy, checks)}
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # An index on t (a) whose schema row C rewrote to name *rewritten*.
  def self.rewritten(rows : String, index : String, rewritten : String) : Array(String)
    ["CREATE TABLE t (a, b)", "INSERT INTO t VALUES #{rows}", index,
     "PRAGMA writable_schema = 1", "UPDATE sqlite_schema SET sql = '#{rewritten}' WHERE name = 'i'"]
  end

  CHECKS = ["PRAGMA quick_check", "PRAGMA quick_check(t)", "PRAGMA integrity_check"]
end

describe Grant::SQLiteEngine::Query::IntegrityCheck do
  describe ".new" do
    it "runs quick_check without the per-row lookup, so an index built before the PRAGMA passes it, as in C" do
      grant, c = LikeDifferential.both(["CREATE TABLE h (a TEXT)", "CREATE INDEX h1 ON h (a LIKE 'x%')", "INSERT INTO h VALUES ('xy'), ('Xy')",
                                        "PRAGMA case_sensitive_like = 1", "PRAGMA quick_check", "INSERT INTO h VALUES ('Xz')",
                                        "PRAGMA quick_check", "PRAGMA integrity_check"])
      grant.should eq(c)
      grant[4].should end_with(%(["ok"]))
      grant[-2].should end_with(%(["ok"]))
      grant.last.should end_with(%(["row 2 missing from index h1"]))
    end

    it "checks WITHOUT ROWID primary key order even in quick_check" do
      pending!(SQLiteEngineReferenceLibrary.pending_reason("a file C rewrote through writable_schema")) unless SQLiteEngineReferenceLibrary.linked?
      setup = ["CREATE TABLE t(k TEXT PRIMARY KEY, v) WITHOUT ROWID", "INSERT INTO t VALUES ('a',1),('b',2)"]
      grant, reference = QuickCheck.on_file_built_by_c(setup, QuickCheck::CHECKS)
      grant.should eq(reference)
      grant.each(&.should(end_with(%(["ok"]))))
      setup << "PRAGMA writable_schema=1" << "UPDATE sqlite_schema SET sql='CREATE TABLE t(k TEXT PRIMARY KEY DESC, v) WITHOUT ROWID' WHERE name='t'"
      grant, reference = QuickCheck.on_file_built_by_c(setup, QuickCheck::CHECKS)
      grant.should eq(reference)
      grant.each(&.should(end_with(%(["row not in PRIMARY KEY order for t"]))))
    end

    context "at the boundary: index keys that match another row's (keys swapped, and NULL keys swapped)" do
      it "passes quick_check, which integrity_check fails, as in C" do
        pending!(SQLiteEngineReferenceLibrary.pending_reason("a file C rewrote through writable_schema")) unless SQLiteEngineReferenceLibrary.linked?
        [{"('x', 'y'), ('y', 'x')", "row 1 missing from index i"}, {"(NULL, 5), (5, NULL)", "row 1 missing from index i"}].each do |(rows, problem)|
          grant, c = QuickCheck.on_file_built_by_c(QuickCheck.rewritten(rows, "CREATE INDEX i ON t (a)", "CREATE INDEX i ON t (b)"), QuickCheck::CHECKS)
          grant.should eq(c)
          grant[0].should end_with(%(["ok"]))
          grant[1].should end_with(%(["ok"]))
          grant[2].should contain(problem)
        end
      end
    end

    context "just past the boundary: an index holding fewer entries than its table has rows" do
      it "fails quick_check with C's entry count message" do
        pending!(SQLiteEngineReferenceLibrary.pending_reason("a file C rewrote through writable_schema")) unless SQLiteEngineReferenceLibrary.linked?
        grant, c = QuickCheck.on_file_built_by_c(QuickCheck.rewritten("('x', 'y'), ('y', 'x')", "CREATE INDEX i ON t (a) WHERE a = 'x'", "CREATE INDEX i ON t (a)"),
          QuickCheck::CHECKS)
        # integrity_check lists the same problems in another order (#285).
        grant.first(2).should eq(c.first(2))
        grant[0].should_not end_with(%(["ok"]))
        grant[0].should contain("wrong # of entries in index i")
      end
    end
  end
end

describe "REINDEX expressions resolves a name in Grant" do
  {"expressions", "ExPrEsSiOnS"}.each do |word|
    {"h" => "expressions", "expressions" => "h", "h_missing" => "other"}.each do |table, index|
      it "resolves #{word} with table #{table} and index #{index}" do
        setup = ["CREATE TABLE #{table}(a TEXT)", "CREATE INDEX #{index} ON #{table}(a LIKE 'x%')",
                 "INSERT INTO #{table} VALUES ('Xy')", "PRAGMA case_sensitive_like = 1"]
        check = "PRAGMA integrity_check"
        reindex = "REINDEX #{word}"
        results = LikeDifferential.run(LikeDifferential::Engine::GrantEngine.new, setup + [check, reindex, check])
        stale = %(#{check} => 101  ["row 1 missing from index #{index}"])
        results[-3].should eq(stale)
        if index == "other"
          results[-2].should eq("#{reindex} => 1 unable to identify the object to be reindexed")
          results.last.should eq(stale)
        else
          results[-2].should eq("#{reindex} => 101  []")
          results.last.should eq(%(#{check} => 101  ["ok"]))
        end
      end
    end

    it "refuses the unknown collation #{word} and leaves no object by that name" do
      sql = "SELECT 'x' = 'X' COLLATE #{word}"
      results = LikeDifferential.run(LikeDifferential::Engine::GrantEngine.new, [sql, "REINDEX #{word}"])
      results.should eq(["#{sql} => 1 no such collation sequence: #{word}", "REINDEX #{word} => 1 unable to identify the object to be reindexed"])
    end
  end
end
