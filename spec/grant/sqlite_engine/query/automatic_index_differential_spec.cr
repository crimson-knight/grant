require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Compare every intermediate result, then have C check the physical indexes.
private def automatic_index_differences(create : String, list_of_steps : Array(String), from_c : Bool = false) : Array(String)
  directory = File.tempname("automatic-index")
  pair = SQLiteWriteOracle::Pair.new(directory)
  begin
    pair.c_step(create).outcome.error.should be_nil
    if from_c
      pair.copy_c_file_to_engine
    else
      pair.engine_step(create).outcome.error.should be_nil
    end
    list_of_differences = [] of String
    (["PRAGMA index_list(p)", "PRAGMA index_xinfo(sqlite_autoindex_p_1)",
      "PRAGMA index_xinfo(sqlite_autoindex_p_2)"] + list_of_steps).each do |sql|
      if difference = pair.step(sql)
        list_of_differences << "#{sql}: #{difference}"
      end
    end
    if difference = pair.file_difference
      list_of_differences << difference
    end
    list_of_differences
  ensure
    pair.close
    FileUtils.rm_rf(directory)
  end
end

describe "Automatic indexes against the SQLite reference library" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("automatic indexes")
    next
  end

  {"UNIQUE(a), UNIQUE(a COLLATE NOCASE)", "UNIQUE(a COLLATE NOCASE), UNIQUE(a)"}.each do |keys|
    {false, true}.each do |from_c|
      it "enforces #{keys} in a file created by #{from_c ? "C" : "Grant"}" do
        automatic_index_differences("CREATE TABLE p(a, #{keys})", [
          "INSERT INTO p VALUES ('a')",
          "INSERT INTO p VALUES ('A')",
          "SELECT * FROM p",
          "INSERT INTO p VALUES (NULL),(NULL),('b')",
          "UPDATE p SET a='A' WHERE a='b'",
          "SELECT rowid,a FROM p ORDER BY rowid",
        ], from_c).should be_empty
      end
    end

    it "selects the first eligible UPSERT target for #{keys}" do
      automatic_index_differences("CREATE TABLE p(a, b, #{keys})", [
        "INSERT INTO p VALUES ('a',1)",
        "INSERT INTO p VALUES ('A',2) ON CONFLICT(a) DO UPDATE SET b=2",
        "SELECT * FROM p",
        "INSERT INTO p VALUES ('A',3) ON CONFLICT(a COLLATE BINARY) DO NOTHING",
        "INSERT INTO p VALUES ('A',4) ON CONFLICT(a COLLATE NOCASE) DO UPDATE SET b=4",
        "INSERT INTO p VALUES ('A',5) ON CONFLICT(a COLLATE RTRIM) DO NOTHING",
        "SELECT * FROM p",
        "ALTER TABLE p DROP COLUMN a",
        "ALTER TABLE p DROP COLUMN b",
        "SELECT * FROM p",
      ]).should be_empty
    end
  end

  it "shares the first order, promotes the key and inherits the explicit action" do
    automatic_index_differences("CREATE TABLE p(a TEXT COLLATE NOCASE UNIQUE, PRIMARY KEY(A COLLATE NOCASE DESC) ON CONFLICT IGNORE)", [
      "INSERT INTO p VALUES ('x'),('X')",
      "SELECT * FROM p",
      "CREATE TABLE bad(a COLLATE NOCASE UNIQUE ON CONFLICT FAIL, UNIQUE(a COLLATE NOCASE) ON CONFLICT IGNORE)",
      "CREATE TABLE missing(a, UNIQUE(b))",
      "CREATE TABLE malformed(a, UNIQUE(a COLLATE))",
      "CREATE TABLE unknown_key(a, UNIQUE(a COLLATE nonexistent))",
      "ALTER TABLE p DROP COLUMN a",
      "CREATE TABLE invalid(a, UNIQUE(a+1))",
      "SELECT name FROM sqlite_schema ORDER BY name",
    ]).should be_empty
  end

  it "preserves collation spelling and first order on a promoted primary tree" do
    automatic_index_differences("CREATE TABLE p(a COLLATE nocase UNIQUE, b, UNIQUE(a COLLATE rtrim), PRIMARY KEY(a COLLATE NOCASE DESC)) WITHOUT ROWID", [
      "PRAGMA index_xinfo(p)",
      "INSERT INTO p VALUES ('a',1)",
      "INSERT INTO p VALUES ('A',2)",
      "INSERT INTO p VALUES ('a ',3)",
      "SELECT * FROM p",
    ]).should be_empty
  end

  {"a PRIMARY KEY, b TEXT COLLATE NOCASE, c TEXT COLLATE rtrim",
   "a TEXT COLLATE nocase UNIQUE, b TEXT COLLATE rtrim, c, PRIMARY KEY(a DESC), UNIQUE(b)",
   "a, b TEXT COLLATE NOCASE, c TEXT COLLATE rtrim, PRIMARY KEY(c, a COLLATE NOCASE)"}.each do |columns|
    it "reports BINARY for the columns outside the primary key of (#{columns})" do
      automatic_index_differences("CREATE TABLE p(#{columns}) WITHOUT ROWID", [
        "PRAGMA index_xinfo(p)",
        "PRAGMA index_info(p)",
        "PRAGMA index_info(sqlite_autoindex_p_1)",
      ]).should be_empty
    end
  end

  # Each target meets each table: the rowid by its names, every key with
  # and without a collation, one term too many, and a WHERE.
  {
    "a INTEGER PRIMARY KEY, b)", "a INTEGER PRIMARY KEY, b, UNIQUE(a COLLATE NOCASE))",
    "a INTEGER PRIMARY KEY, b, UNIQUE(a,b))", "a UNIQUE, b)", "a UNIQUE, b, UNIQUE(b COLLATE NOCASE, a))",
    "a INT PRIMARY KEY, b, UNIQUE(a COLLATE NOCASE)) WITHOUT ROWID",
    "a INTEGER PRIMARY KEY, b, UNIQUE(a,b)) WITHOUT ROWID", "a, rowid UNIQUE, b)",
  }.each do |table|
    it "finds or refuses each UPSERT target of p(#{table}" do
      steps = ["INSERT INTO p(a,b) VALUES (1,'x')"]
      {"a", "(a)", "a COLLATE BINARY", "a COLLATE NOCASE", "a COLLATE RTRIM", "a COLLATE nonexistent",
       "a COLLATE NOCASE COLLATE BINARY", "a COLLATE BINARY COLLATE BINARY", "rowid", "oid", "_ROWID_",
       "rowid COLLATE BINARY", "a,b", "b,a", "a,b COLLATE NOCASE", "a COLLATE BINARY,b", "a,rowid",
       "a,a", "b", "zzz", "a,zzz", "\"zzz\"", "\"rowid\"", "true", "zzz COLLATE NOCASE"}.each do |target|
        {"", " WHERE b='x'"}.each do |where|
          steps << "INSERT INTO p(a,b) VALUES (1,'x') ON CONFLICT(#{target})#{where} DO UPDATE SET b='x'"
          steps << "INSERT INTO p(a,b) VALUES (1,'x') ON CONFLICT(#{target})#{where} DO NOTHING"
          steps << "SELECT a,b FROM p ORDER BY a,b"
        end
      end
      automatic_index_differences("CREATE TABLE p(#{table}", steps).should be_empty
    end
  end

  it "compares the WHERE of an UPSERT target with a partial index only" do
    automatic_index_differences("CREATE TABLE p(a, b, UNIQUE(b))", [
      "CREATE UNIQUE INDEX part ON p(a) WHERE b > 1",
      "INSERT INTO p VALUES (1,2)",
      "INSERT INTO p VALUES (1,3) ON CONFLICT(a) WHERE b > 1 DO UPDATE SET b=4",
      "INSERT INTO p VALUES (1,5) ON CONFLICT(a) WHERE b > 2 DO UPDATE SET b=6",
      "INSERT INTO p VALUES (1,5) ON CONFLICT(a) DO UPDATE SET b=6",
      "INSERT INTO p VALUES (7,4) ON CONFLICT(b) WHERE b > 9 DO UPDATE SET a=8",
      "SELECT * FROM p",
    ]).should be_empty
  end

  {"", ", c TEXT COLLATE NOCASE UNIQUE"}.each do |more|
    it "analyzes, reindexes and searches a promoted primary key with its own collation#{" beside another key" unless more.empty?}" do
      automatic_index_differences("CREATE TABLE p(a TEXT UNIQUE, b#{more}, PRIMARY KEY(a COLLATE NOCASE DESC)) WITHOUT ROWID", [
        "INSERT INTO p(a,b) VALUES ('b',1),('A',2),('c ',3)",
        "INSERT INTO p(a,b) VALUES ('a',4)",
        "ANALYZE",
        "SELECT * FROM sqlite_stat1 ORDER BY tbl,idx",
        "REINDEX NOCASE",
        "REINDEX p",
        "SELECT a,b FROM p ORDER BY a COLLATE NOCASE DESC",
        "SELECT a,b FROM p WHERE a='A' COLLATE NOCASE",
        "SELECT * FROM p",
      ]).should be_empty
    end
  end

  it "checks the actions of a converted integer key after the column constraints" do
    automatic_index_differences("CREATE TABLE p(a INTEGER COLLATE NOCASE, b, PRIMARY KEY(a COLLATE BINARY DESC) ON CONFLICT IGNORE, UNIQUE(a COLLATE BINARY)) WITHOUT ROWID", [
      "CREATE TABLE bad(a INTEGER PRIMARY KEY ON CONFLICT REPLACE UNIQUE ON CONFLICT ABORT) WITHOUT ROWID",
      "INSERT INTO p VALUES ('a',1),('A',2)",
      "SELECT * FROM p",
    ]).should be_empty
  end

  it "distinguishes a column UNIQUE from a table key when dropping a column" do
    automatic_index_differences("CREATE TABLE p(a UNIQUE, b, UNIQUE(a COLLATE NOCASE))", [
      "ALTER TABLE p DROP COLUMN a",
      "INSERT INTO p VALUES ('a',1)",
      "INSERT INTO p VALUES ('A',2)",
      "SELECT * FROM p",
    ]).should be_empty
  end

  it "checks IGNORE before REPLACE for separate collations" do
    automatic_index_differences("CREATE TABLE p(a COLLATE NOCASE UNIQUE ON CONFLICT IGNORE, b, UNIQUE(a COLLATE BINARY) ON CONFLICT REPLACE)", [
      "INSERT INTO p VALUES ('a',1),('a',2),('A',3)",
      "SELECT * FROM p",
      "INSERT OR REPLACE INTO p VALUES ('A',4)",
      "SELECT * FROM p",
    ]).should be_empty
  end

  it "uses every term and removes both rows conflicting under different collations" do
    automatic_index_differences("CREATE TABLE p(a,b, UNIQUE(a,b COLLATE RTRIM), UNIQUE(a,b COLLATE NOCASE DESC))", [
      "INSERT INTO p VALUES (1,'a '),(1,'A'),(2,'a')",
      "SELECT * FROM p ORDER BY rowid",
      "REPLACE INTO p VALUES (1,'a')",
      "SELECT * FROM p ORDER BY rowid",
    ]).should be_empty
  end

  it "distinguishes non-ASCII column names and folds ASCII letters" do
    automatic_index_differences("CREATE TABLE p(é,É,A, UNIQUE(é), UNIQUE(É), UNIQUE(a), UNIQUE(A))", [
      "INSERT INTO p VALUES (1,2,3),(2,1,4)",
      "INSERT INTO p VALUES (3,1,5)",
      "SELECT * FROM p ORDER BY rowid",
      "CREATE TABLE bad(é, UNIQUE(É))",
    ]).should be_empty
  end

  it "matches both terms of a repeated column in an UPSERT target" do
    automatic_index_differences("CREATE TABLE p(a,b, UNIQUE(a,a COLLATE NOCASE), UNIQUE(a COLLATE RTRIM,a))", [
      "INSERT INTO p VALUES ('a',1)",
      "INSERT INTO p VALUES ('a',2) ON CONFLICT(a COLLATE NOCASE,a COLLATE BINARY) DO UPDATE SET b=2",
      "SELECT * FROM p",
    ]).should be_empty
  end

  # SQLite 3.51.0 accepts this target although no key holds b. SQLite 3.55.0
  # refuses it, so the answer stands here in words for either library.
  it "refuses an UPSERT target with a column outside the repeated key" do
    directory = File.tempname("automatic-index")
    pair = SQLiteWriteOracle::Pair.new(directory)
    begin
      pair.engine_step("CREATE TABLE p(a,b, UNIQUE(a,a COLLATE NOCASE), UNIQUE(a COLLATE RTRIM,a))").outcome.error.should be_nil
      refused = pair.engine_step("INSERT INTO p VALUES ('a',3) ON CONFLICT(a,b) DO NOTHING")
      refused.outcome.error.should eq("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")
      pair.engine_step("SELECT * FROM p").outcome.list_of_rows.should be_empty
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
  end

  {"", " WITHOUT ROWID"}.each do |mode|
    {"PRIMARY KEY(a COLLATE NOCASE DESC), UNIQUE(a)", "UNIQUE(a), PRIMARY KEY(a COLLATE NOCASE DESC)"}.each do |keys|
      it "distinguishes explicit and implicit parents for #{keys}#{mode}" do
        automatic_index_differences("CREATE TABLE p(a TEXT, b, #{keys})#{mode}", [
          "PRAGMA index_xinfo(p)",
          "PRAGMA foreign_keys=ON",
          "INSERT INTO p VALUES ('a',1),('b',2)",
          "CREATE TABLE implicit_child(x REFERENCES p)",
          "CREATE TABLE named_child(x REFERENCES p(a))",
          "INSERT INTO implicit_child VALUES ('A')",
          "INSERT INTO named_child VALUES ('A')",
          "INSERT INTO named_child VALUES ('a')",
          "SELECT * FROM implicit_child",
          "SELECT * FROM named_child",
          "INSERT INTO p VALUES ('A',3) ON CONFLICT(a COLLATE NOCASE) DO UPDATE SET b=3",
          "INSERT INTO p VALUES ('A',4) ON CONFLICT(a) DO UPDATE SET b=4",
          "SELECT * FROM p ORDER BY a",
        ]).should be_empty
      end
    end

    it "numbers the integer key and its separate UNIQUE index#{mode}" do
      automatic_index_differences("CREATE TABLE p(a INTEGER PRIMARY KEY, UNIQUE(a COLLATE RTRIM))#{mode}", [
        "INSERT INTO p VALUES (1)",
        "INSERT INTO p VALUES (1)",
        "SELECT * FROM p",
      ]).should be_empty
    end
  end

  it "refuses writes through an older single tree and leaves the original rows readable" do
    directory = File.tempname("missing-automatic-index")
    pair = SQLiteWriteOracle::Pair.new(directory)
    begin
      # Reproduce the old file shape with the two original rows and only
      # the BINARY tree. Reopen it in both readers before checking it.
      pair.c_step("CREATE TABLE p(a UNIQUE)").outcome.error.should be_nil
      pair.c_step("INSERT INTO p VALUES ('a'),('A')").outcome.error.should be_nil
      pair.c_step("PRAGMA writable_schema=ON").outcome.error.should be_nil
      pair.c_step("UPDATE sqlite_schema SET sql='CREATE TABLE p(a UNIQUE, UNIQUE(a COLLATE NOCASE))' WHERE name='p'").outcome.error.should be_nil
      pair.c_step("PRAGMA writable_schema=OFF").outcome.error.should be_nil
      pair.copy_c_file_to_engine
      database = pair.session.database
      database.rows("p").map(&.values.first).should eq(["a", "A"])
      message = "database disk image is malformed: page 1: missing automatic index for p"
      expect_raises(Grant::SQLiteEngine::CorruptDatabase, message) do
        database.insert("p", nil, ["b"] of Grant::SQLiteEngine::Value)
      end
      database.rows("p").map(&.values.first).should eq(["a", "A"])
      pair.engine_step("PRAGMA integrity_check").outcome.list_of_rows.should eq([[message]])
      SQLiteWriteOracle::Pair.checked_dump(pair.engine_path).first.should contain("integrity_check of the engine's file")
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
  end

  it "reads a WITHOUT ROWID table that lacks a tree and refuses each write to it" do
    directory = File.tempname("missing-automatic-index")
    pair = SQLiteWriteOracle::Pair.new(directory)
    begin
      pair.c_step("CREATE TABLE p(a PRIMARY KEY, b) WITHOUT ROWID").outcome.error.should be_nil
      pair.c_step("INSERT INTO p VALUES ('a',1),('A',2)").outcome.error.should be_nil
      pair.c_step("PRAGMA writable_schema=ON").outcome.error.should be_nil
      pair.c_step("UPDATE sqlite_schema SET sql='CREATE TABLE p(a PRIMARY KEY, b, UNIQUE(a COLLATE NOCASE)) WITHOUT ROWID' WHERE name='p'").outcome.error.should be_nil
      pair.c_step("PRAGMA writable_schema=OFF").outcome.error.should be_nil
      pair.copy_c_file_to_engine
      rows = [["A", 2_i64], ["a", 1_i64]]
      pair.engine_step("SELECT * FROM p").outcome.list_of_rows.should eq(rows)
      pair.engine_step("SELECT * FROM p WHERE a>='a'").outcome.list_of_rows.should eq([rows[1]])
      ["INSERT INTO p VALUES ('b',3)", "UPDATE p SET b=3", "DELETE FROM p"].each do |write|
        error = expect_raises(Grant::SQLiteEngine::CorruptDatabase) { pair.engine_step(write) }
        error.message.should eq("database disk image is malformed: page 1: missing automatic index for p")
      end
      pair.engine_step("SELECT * FROM p").outcome.list_of_rows.should eq(rows)
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
  end
end
