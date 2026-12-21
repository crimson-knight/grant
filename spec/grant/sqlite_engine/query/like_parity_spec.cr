require "../../../support/sqlite_engine/pattern_comparison"

private module LikeParitySpec
  alias Engine = Grant::SQLite3::Engine

  GENERATED = <<-SQL
    CREATE TABLE g (a TEXT, v AS (a LIKE 'x%'), s AS (a LIKE 'X%') STORED);
    INSERT INTO g(a) VALUES ('xy'), ('Xy');
    SQL
  INDEXED = <<-SQL
    CREATE TABLE h (a TEXT);
    CREATE INDEX h1 ON h (a LIKE 'x%');
    CREATE INDEX h2 ON h (a) WHERE a LIKE 'x%';
    INSERT INTO h(a) VALUES ('xy'), ('Xy');
    SQL

  # macOS and Windows builds each have one pragma of their own.
  PRAGMA_COUNT = {{ flag?(:darwin) || flag?(:win32) ? 67 : 66 }}

  # Three connections check the original schema, the state after the
  # operation, and what survived on disk. The file path stays off the wire.
  def self.reopen(engine : Engine, setup : String, statements : Array(String), attach : Bool) : Array(String)
    directory = File.tempname("like-schema")
    Dir.mkdir_p(directory)
    begin
      path = File.join(directory, "schema.db")
      PatternComparison.connect(engine, path) do |database|
        database.exec(setup).should eq(Engine::OK_CODE)
        [] of String
      end
      results = PatternComparison.connect(engine, attach ? ":memory:" : path) do |database|
        statements.map { |sql| PatternComparison.query(database, sql.gsub("$path", path)) }
      end
      results.concat(PatternComparison.connect(engine, path) do |database|
        [PatternComparison.query(database, "SELECT name FROM sqlite_schema ORDER BY rowid")]
      end)
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  def self.compare(setup : String, statements : Array(String), attach : Bool = false) : Array(String)
    expected = reopen(Engine::LibSQLite3Engine.new, setup, statements, attach)
    actual = reopen(Engine::GrantEngine.new, setup, statements, attach)
    actual.should eq(expected)
    actual
  end
end

if SQLiteEngineReferenceLibrary.linked?
  describe Grant::SQLiteEngine::Query::Session do
    describe "#load_schema_for" do
      it "refuses a schema first read after either LIKE registration" do
        ["0", "1"].each do |mode|
          LikeParitySpec.compare(LikeParitySpec::GENERATED + LikeParitySpec::INDEXED, [
            "PRAGMA case_sensitive_like = #{mode}", "SELECT * FROM g", "INSERT INTO g(a) VALUES ('xz')",
            "UPDATE h SET a='x'", "REINDEX", "PRAGMA integrity_check", "DROP INDEX h1",
          ])[1].should contain("11 malformed database schema (g)")
        end
      end

      it "checks expression indexes and partial index predicates independently" do
        ["CREATE INDEX h1 ON h (like('x%',a))", "CREATE INDEX h2 ON h(a) WHERE a LIKE 'x%'"].each do |index|
          LikeParitySpec.compare("CREATE TABLE h(a TEXT); #{index}", ["PRAGMA case_sensitive_like=0", "SELECT * FROM h"])[1].should contain("11 malformed database schema (h")
        end
      end

      context "at the boundary" do
        it "keeps a loaded schema and permits CHECK, GLOB and an ordinary column named like" do
          LikeParitySpec.compare(LikeParitySpec::GENERATED, ["SELECT * FROM g", "PRAGMA case_sensitive_like=1", "SELECT * FROM g"])
          LikeParitySpec.compare("CREATE TABLE g(like TEXT CHECK(like LIKE 'x%'), v AS (like GLOB 'x*'));",
            ["PRAGMA case_sensitive_like=1", "SELECT * FROM g", "INSERT INTO g VALUES ('xy')", "SELECT * FROM g"])[3].should end_with(%(["xy|1"]))
        end
      end

      context "just past the boundary" do
        it "distinguishes registration immediately before and after a constant SELECT" do
          loaded = LikeParitySpec.compare(LikeParitySpec::GENERATED, ["SELECT 1", "PRAGMA case_sensitive_like=1", "SELECT * FROM g"])
          loaded[2].should end_with(%(["xy|1|1", "Xy|0|1"]))
          rows = LikeParitySpec.compare(LikeParitySpec::GENERATED, ["PRAGMA case_sensitive_like=1", "SELECT 1", "SELECT * FROM g"])
          rows[1].should_not start_with("101")
          rows[2].should contain("11 malformed database schema (g)")
        end
      end
    end

    describe "#check_like_schema" do
      it "preserves the original table after ALTER fails on a loaded schema" do
        LikeParitySpec.compare(LikeParitySpec::GENERATED + LikeParitySpec::INDEXED, [
          "SELECT * FROM g", "PRAGMA case_sensitive_like=1", "ALTER TABLE h RENAME TO h_renamed",
          "CREATE TABLE other(a)", "SELECT a,v,s FROM g",
        ]).last.should contain(%("h"))
        PatternComparison.compare(LikeParitySpec::GENERATED + LikeParitySpec::INDEXED, [
          "PRAGMA case_sensitive_like=1", "ALTER TABLE h RENAME TO h_renamed",
          "CREATE TABLE other(a)", "SELECT a,v,s FROM g",
        ])[1].should contain("1 error in table g")
      end

      context "at the boundary" do
        it "accepts a deterministic generated column on attach" do
          LikeParitySpec.compare("CREATE TABLE g(a,b AS (a GLOB 'x*'));", [
            "PRAGMA case_sensitive_like=1", "ATTACH '$path' AS aux2", "SELECT * FROM aux2.g",
          ], attach: true)[2].should eq("101  []")
        end
      end

      context "just past the boundary" do
        it "unwinds a failed ATTACH and permits the same alias again" do
          LikeParitySpec.compare(LikeParitySpec::GENERATED, [
            "PRAGMA case_sensitive_like=1", "ATTACH '$path' AS aux2", "SELECT * FROM aux2.g",
            "ATTACH ':memory:' AS aux2", "CREATE TABLE aux2.g(a)", "SELECT * FROM aux2.g",
          ], attach: true)[2].should_not start_with("101")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::PragmaExtras do
    describe ".columns" do
      it "declares the one result column" do
        Grant::SQLiteEngine::Query::PragmaExtras.columns("pragma_list", nil).should eq(%w[name])
      end

      context "at the boundary" do
        it "keeps the result column when a value is supplied" do
          Grant::SQLiteEngine::Query::PragmaExtras.columns("pragma_list", "1").should eq(%w[name])
        end
      end

      context "just past the boundary" do
        it "leaves an unknown pragma without metadata" do
          Grant::SQLiteEngine::Query::PragmaExtras.columns("pragma_listing", nil).should be_nil
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::PragmaExtras do
    describe ".rows" do
      it "reads the set-only pragma through the table-valued form" do
        PatternComparison.compare("", ["SELECT name FROM pragma_pragma_list WHERE name = 'case_sensitive_like'"]).last.should end_with(%(["case_sensitive_like"]))
      end

      context "at the boundary" do
        it "lists exactly the pinned roster" do
          PatternComparison.compare("", ["SELECT count(*) FROM pragma_pragma_list"]).first.should end_with(%(["#{LikeParitySpec::PRAGMA_COUNT}"]))
        end

        it "lists lock_proxy_file on macOS and data_store_directory on Windows only" do
          names = PatternComparison.compare("", ["SELECT name FROM pragma_pragma_list WHERE name IN ('lock_proxy_file', 'data_store_directory')"]).last
          names.should end_with({{ flag?(:darwin) ? %(101  ["lock_proxy_file"]) : flag?(:win32) ? %(101  ["data_store_directory"]) : "101  []" }})
        end
      end

      context "just past the boundary" do
        it "returns no row for the next offset" do
          rows = PatternComparison.compare("", ["SELECT name FROM pragma_pragma_list LIMIT 1 OFFSET #{LikeParitySpec::PRAGMA_COUNT}"])
          rows.first.should end_with("101  []")
          rows.first.should_not contain("writable_schema")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::SchemaAlteration do
    describe "#perform" do
      it "renames a table with deterministic expressions" do
        PatternComparison.compare("CREATE TABLE g(a, v AS (a GLOB 'x*'))", ["PRAGMA case_sensitive_like=1", "ALTER TABLE g RENAME TO moved", "SELECT * FROM moved"]).last.should end_with("101  []")
      end

      context "at the boundary" do
        it "permits a generated LIKE before registration" do
          PatternComparison.compare(LikeParitySpec::GENERATED, ["ALTER TABLE g RENAME TO moved", "SELECT a FROM moved"]).last.should end_with(%(["xy", "Xy"]))
        end
      end

      context "just past the boundary" do
        it "refuses a rename after registration and retains the name" do
          rows = PatternComparison.compare(LikeParitySpec::GENERATED, ["PRAGMA case_sensitive_like=1", "ALTER TABLE g RENAME TO moved", "SELECT name FROM sqlite_schema"])
          rows[1].should contain("1 error in table g")
          rows.last.should_not contain("moved")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::Compiler do
    it "reads stored expression keys until REINDEX refreshes them" do
      probe = "SELECT rowid FROM h INDEXED BY h1 WHERE (a LIKE 'x%') = 0 ORDER BY rowid"
      PatternComparison.compare(LikeParitySpec::INDEXED, [
        probe, "PRAGMA case_sensitive_like=1", probe, "INSERT INTO h(a) VALUES ('xz'),('Xz')", probe,
        "SELECT rowid FROM h INDEXED BY h1 WHERE (a LIKE 'x%') = 1 ORDER BY rowid",
        "SELECT rowid FROM h INDEXED BY h1 WHERE (a LIKE 'x%') = 0 AND rowid < 4",
        "SELECT rowid FROM h NOT INDEXED WHERE (a LIKE 'x%') = 0 ORDER BY rowid", "REINDEX h1", probe,
      ])[4].should end_with(%(["4"]))
    end

    it "refuses MATCH in a generated column and accepts GLOB" do
      PatternComparison.compare("", [
        "CREATE TABLE w(a,g AS (a MATCH 'x'))", "CREATE TABLE w(a,g AS (a GLOB 'x'))",
        "INSERT INTO w(a) VALUES ('x')", "SELECT * FROM w",
      ]).first.should contain("1 non-deterministic functions prohibited in generated columns")
    end

    it "locates a TEMP index target in temp and identifies a missing table by its bare name" do
      create = "CREATE INDEX temp.ti ON g(a) WHERE a LIKE 'x'"
      PatternComparison.compare("", [create]).first.should contain("1 no such table: g")
      PatternComparison.compare("CREATE TABLE g(a)", [
        create, "SELECT name FROM sqlite_temp_schema", "CREATE TEMP TABLE g(a)", create,
        "SELECT name FROM sqlite_temp_schema ORDER BY rowid",
      ]).first.should contain("cannot create a TEMP index on non-TEMP table")
    end

    it "lists the pinned build's pragmas in order, with a missing pragma returning zero rows" do
      PatternComparison.compare("", ["PRAGMA pragma_list", "PRAGMA unknown_pragma", "PRAGMA case_sensitive_like=1", "PRAGMA pragma_list", "SELECT name FROM pragma_pragma_list"]).last.should contain("case_sensitive_like")
    end
  end
else
  pending "needs pinned SQLite 3.51.0, linked #{SQLiteEngineReferenceLibrary.linked_description}"
end
