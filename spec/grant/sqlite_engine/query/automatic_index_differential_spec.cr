require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# Compare every intermediate result, then have C check the physical indexes.
private def compare_automatic_indexes(create : String, list_of_steps : Array(String), from_c : Bool = false) : Nil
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
    list_of_differences.should be_empty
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
        compare_automatic_indexes("CREATE TABLE p(a, #{keys})", [
          "INSERT INTO p VALUES ('a')",
          "INSERT INTO p VALUES ('A')",
          "SELECT * FROM p",
          "INSERT INTO p VALUES (NULL),(NULL),('b')",
          "UPDATE p SET a='A' WHERE a='b'",
          "SELECT rowid,a FROM p ORDER BY rowid",
        ], from_c)
      end
    end

    it "selects the first eligible UPSERT target for #{keys}" do
      compare_automatic_indexes("CREATE TABLE p(a, b, #{keys})", [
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
      ])
    end
  end

  it "shares the first order, promotes the key and inherits the explicit action" do
    compare_automatic_indexes("CREATE TABLE p(a TEXT COLLATE NOCASE UNIQUE, PRIMARY KEY(A COLLATE NOCASE DESC) ON CONFLICT IGNORE)", [
      "INSERT INTO p VALUES ('x'),('X')",
      "SELECT * FROM p",
      "CREATE TABLE bad(a COLLATE NOCASE UNIQUE ON CONFLICT FAIL, UNIQUE(a COLLATE NOCASE) ON CONFLICT IGNORE)",
      "CREATE TABLE missing(a, UNIQUE(b))",
      "CREATE TABLE invalid(a, UNIQUE(a+1))",
      "SELECT name FROM sqlite_schema ORDER BY name",
    ])
  end

  it "checks IGNORE before REPLACE for separate collations" do
    compare_automatic_indexes("CREATE TABLE p(a COLLATE NOCASE UNIQUE ON CONFLICT IGNORE, b, UNIQUE(a COLLATE BINARY) ON CONFLICT REPLACE)", [
      "INSERT INTO p VALUES ('a',1),('a',2),('A',3)",
      "SELECT * FROM p",
      "INSERT OR REPLACE INTO p VALUES ('A',4)",
      "SELECT * FROM p",
    ])
  end

  it "uses every term and removes both rows conflicting under different collations" do
    compare_automatic_indexes("CREATE TABLE p(a,b, UNIQUE(a,b COLLATE RTRIM), UNIQUE(a,b COLLATE NOCASE DESC))", [
      "INSERT INTO p VALUES (1,'a '),(1,'A'),(2,'a')",
      "SELECT * FROM p ORDER BY rowid",
      "REPLACE INTO p VALUES (1,'a')",
      "SELECT * FROM p ORDER BY rowid",
    ])
  end

  it "distinguishes non-ASCII column names and folds ASCII letters" do
    compare_automatic_indexes("CREATE TABLE p(é,É,A, UNIQUE(é), UNIQUE(É), UNIQUE(a), UNIQUE(A))", [
      "INSERT INTO p VALUES (1,2,3),(2,1,4)",
      "INSERT INTO p VALUES (3,1,5)",
      "SELECT * FROM p ORDER BY rowid",
      "CREATE TABLE bad(é, UNIQUE(É))",
    ])
  end

  {"", " WITHOUT ROWID"}.each do |mode|
    {"PRIMARY KEY(a COLLATE NOCASE DESC), UNIQUE(a)", "UNIQUE(a), PRIMARY KEY(a COLLATE NOCASE DESC)"}.each do |keys|
      it "distinguishes explicit and implicit parents for #{keys}#{mode}" do
        compare_automatic_indexes("CREATE TABLE p(a TEXT, b, #{keys})#{mode}", [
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
        ])
      end
    end

    it "numbers the integer key and its separate UNIQUE index#{mode}" do
      compare_automatic_indexes("CREATE TABLE p(a INTEGER PRIMARY KEY, UNIQUE(a COLLATE RTRIM))#{mode}", [
        "INSERT INTO p VALUES (1)",
        "INSERT INTO p VALUES (1)",
        "SELECT * FROM p",
      ])
    end
  end
end
