require "../../../support/sqlite_engine/pattern_comparison"

private module PrefixCases
  alias Engine = Grant::SQLite3::Engine

  BASE = <<-SQL
    CREATE TABLE t (id INTEGER PRIMARY KEY, w);
    INSERT INTO t (w) VALUES ('Apple'), ('apple'), ('App'), ('APP'), ('Apricot'), (x'417070');
    CREATE INDEX tw ON t(w);
    SQL
  SENSITIVE = BASE + " PRAGMA case_sensitive_like = 1;"

  def self.check(setup : String, queries : Array(String)) : Array(String)
    statements = [] of String
    queries.each do |sql|
      statements << sql
      statements << "EXPLAIN QUERY PLAN #{sql}" unless sql.starts_with?("PRAGMA")
    end
    PatternComparison.compare(setup, statements)
  end

  def self.switch_modes(engine : Engine) : Array(String)
    PatternComparison.connect(engine, ":memory:") do |database|
      database.exec(SENSITIVE).should eq(Engine::OK_CODE)
      code, statement = database.prepare("SELECT id FROM t WHERE w LIKE 'App%'")
      code.should eq(Engine::OK_CODE)
      begin
        results = [PatternComparison.read(database, statement)]
        ["0", "1"].each do |mode|
          statement.reset.should eq(Engine::OK_CODE)
          database.exec("PRAGMA case_sensitive_like = #{mode}").should eq(Engine::OK_CODE)
          results << PatternComparison.read(database, statement)
        end
        results
      ensure
        statement.finalize_statement
      end
    end
  end

  def self.one(sql : String, setup : String = SENSITIVE) : String
    PatternComparison.compare(setup, [sql]).first
  end

  # Compile the same query as a standalone SELECT, CTAS and a view.
  def self.copy(pattern : String) : String
    statements = ["CREATE TABLE copied AS SELECT id FROM t WHERE w LIKE '#{pattern}'", "SELECT id FROM copied"]
    PatternComparison.compare(SENSITIVE, statements).last
  end

  def self.view(pattern : String) : String
    setup = SENSITIVE + <<-SQL
      CREATE VIEW matches AS SELECT id FROM t WHERE w LIKE '#{pattern}';
      CREATE TABLE visits(k);
      CREATE TRIGGER visit INSTEAD OF DELETE ON matches BEGIN INSERT INTO visits VALUES (old.id); END;
      SQL
    PatternComparison.compare(setup, ["DELETE FROM matches", "SELECT k FROM visits"]).last
  end

  def self.rebind(engine : Engine, sql : String, number : UInt16 = 1_u16) : Array(String)
    PatternComparison.connect(engine, ":memory:") do |database|
      database.exec(SENSITIVE).should eq(Engine::OK_CODE)
      code, statement = database.prepare(sql)
      code.should eq(Engine::OK_CODE)
      begin
        results = [PatternComparison.read(database, statement)]
        ["App%", "%p%", "Ap%", "A_p%", "App%"].each do |pattern|
          statement.reset.should eq(Engine::OK_CODE)
          statement.bind_text(number.to_i, pattern).should eq(Engine::OK_CODE)
          results << PatternComparison.read(database, statement)
        end
        statement.reset.should eq(Engine::OK_CODE)
        statement.bind_blob(number.to_i, "App%".to_slice).should eq(Engine::OK_CODE)
        results << PatternComparison.read(database, statement)
        statement.reset.should eq(Engine::OK_CODE)
        statement.clear_bindings.should eq(Engine::OK_CODE)
        results << PatternComparison.read(database, statement)
        results
      ensure
        statement.finalize_statement
      end
    end
  end
end

if SQLiteEngineReferenceLibrary.linked?
  describe Grant::SQLiteEngine::Query::IndexLookupSource do
    describe "#advance" do
      it "visits text before blobs in the original untyped #277 fixture" do
        rows = PatternComparison.compare(PrefixCases::SENSITIVE, [
          "SELECT id FROM t WHERE w LIKE 'App%'",
          "SELECT id FROM t WHERE w LIKE 'Ap%'",
          "SELECT id, typeof(w), w FROM t WHERE w LIKE 'App%'",
        ])
        rows.first.should end_with(%(["3", "1", "6"]))
      end

      it "reports the actual covering range and all four EQP columns" do
        plans = PatternComparison.compare(PrefixCases::SENSITIVE, ["EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE 'App%'"])
        plans.first.should contain("2|0|156|SEARCH t USING COVERING INDEX tw (w>? AND w<?)")
      end

      it "uses NOCASE for default LIKE and BINARY for GLOB, including bracket and single-character wildcards" do
        setup = PrefixCases::BASE + <<-SQL
          CREATE TABLE n (id INTEGER PRIMARY KEY, w TEXT COLLATE NOCASE);
          INSERT INTO n SELECT * FROM t;
          INSERT INTO n(w) VALUES (x'415050'), (x'615050'), (x'4261'), ('Appz'), ('AppA');
          CREATE INDEX nw ON n(w);
          SQL
        PrefixCases.check(setup, [
          "SELECT id, w FROM n WHERE w LIKE 'app%'",
          "SELECT id FROM n WHERE w LIKE 'ap__e'",
          "SELECT id FROM n WHERE w LIKE 'ap%' ORDER BY id",
          "SELECT id FROM n WHERE w GLOB 'App*'",
          "SELECT id FROM t WHERE w GLOB 'Ap[pr]*'",
          "SELECT id FROM t WHERE glob('Ap?*', w)",
          "SELECT id FROM n WHERE like('aPp%', w)",
          "SELECT id FROM t WHERE w LIKE 'App%'",
          "PRAGMA case_sensitive_like = 1",
          "SELECT id FROM n WHERE w LIKE 'App%'",
          "SELECT id FROM t WHERE w GLOB 'App*'",
          "PRAGMA case_sensitive_like = 0",
          "SELECT id FROM n WHERE w LIKE 'app%'",
        ]).last.should contain("SEARCH n USING COVERING INDEX nw")
      end

      it "seeks literal and escaped prefixes, leaving the remaining predicate active" do
        setup = PrefixCases::SENSITIVE + "INSERT INTO t(w) VALUES ('A%z'), ('A%a'), ('A_a'), ('A!a'), ('%a'), ('%');"
        PrefixCases.check(setup, [
          "SELECT id FROM t WHERE w LIKE 'A'",
          "SELECT id FROM t WHERE w LIKE 'A_p%'",
          "SELECT id FROM t WHERE w LIKE 'A!%%' ESCAPE '!'",
          "SELECT id FROM t WHERE w LIKE '!%%' ESCAPE '!'",
          "SELECT id FROM t WHERE w LIKE 'A!_%' ESCAPE '!'",
          "SELECT id FROM t WHERE w LIKE 'A!!%' ESCAPE '!'",
          "SELECT id FROM t WHERE w LIKE 'App%' ESCAPE 'é'",
          "SELECT id FROM t WHERE w LIKE 'App%' ESCAPE '%'",
          "SELECT id FROM t WHERE w LIKE 'App%' ESCAPE '_'",
          "SELECT id FROM t WHERE w LIKE '!' ESCAPE '!'",
          "SELECT id FROM t WHERE w LIKE 'App%' ESCAPE '!!'",
        ]).last.should contain("216|SCAN t")
      end

      it "rejects missing, computed, leading wildcard, negated and unindexed ranges" do
        PrefixCases.check(PrefixCases::SENSITIVE, [
          "SELECT id FROM t WHERE w LIKE NULL",
          "SELECT id FROM t WHERE w LIKE ''",
          "SELECT id FROM t WHERE w LIKE '%pp%'",
          "SELECT id FROM t WHERE w LIKE '_pp%'",
          "SELECT id FROM t WHERE w GLOB '[Aa]pp*'",
          "SELECT id FROM t WHERE w LIKE ('A' || 'pp%')",
          "SELECT id FROM t WHERE w NOT LIKE 'A%'",
          "SELECT id FROM t NOT INDEXED WHERE w LIKE 'App%'",
        ]).last.should contain("216|SCAN t")
      end

      it "checks both numeric boundaries and a lone minus outside TEXT affinity" do
        setup = PrefixCases::SENSITIVE + <<-SQL
          INSERT INTO t(w) VALUES (12), ('12'), ('12B'), ('12A'), (12.5), (-1), ('/b'), ('/a');
          CREATE TABLE s (w TEXT);
          INSERT INTO s SELECT w FROM t;
          CREATE INDEX sw ON s(w);
          SQL
        PrefixCases.check(setup, ["1%", "-%", "/%", "12/%", "12A%", "1e+2%", ".5%", " 1 %"].map { |pattern| "SELECT rowid FROM t WHERE w LIKE '#{pattern}'" })
        PrefixCases.check(setup, ["1%", "-%", "/%", "12/%"].map { |pattern| "SELECT rowid FROM s WHERE w LIKE '#{pattern}'" }).last.should contain("SEARCH s USING COVERING INDEX sw")
      end

      it "handles UTF-8 carry, replacement characters and a NOCASE upper bound crossing into letters" do
        setup = PrefixCases::BASE + <<-SQL
          INSERT INTO t(w) VALUES ('¿B'), ('¿A'), ('À'), ('@z'), ('@a'), ('_'), ('�a');
          CREATE INDEX tn ON t(w COLLATE NOCASE);
          SQL
        PrefixCases.check(setup, [
          "SELECT id FROM t WHERE w LIKE '¿%'",
          "SELECT id FROM t WHERE w LIKE '�%'",
          "SELECT id FROM t WHERE w LIKE '@%'",
          "SELECT id FROM t WHERE w LIKE 'Ap�%'",
        ]).last.should contain("SEARCH t USING COVERING INDEX tn")
      end

      it "restarts each pass, even for empty ranges, a descending key and explicit ordering" do
        setup = PrefixCases::SENSITIVE + "DROP INDEX tw; CREATE INDEX tw ON t(w DESC); INSERT INTO t(w) VALUES (x'5A'), ('App'), (x'41707061');"
        PrefixCases.check(setup, [
          "SELECT id FROM t WHERE w LIKE 'App%'",
          "SELECT id FROM t WHERE w LIKE 'Apr%'",
          "SELECT id FROM t WHERE w LIKE 'Z%'",
          "SELECT id FROM t WHERE w LIKE 'Q%'",
          "SELECT id FROM t WHERE w LIKE 'App%' ORDER BY w DESC",
          "SELECT id FROM t WHERE w LIKE 'App%' ORDER BY w",
        ]).last.should contain("SEARCH t USING COVERING INDEX tw")
        PrefixCases.check(setup, ["SELECT id FROM t WHERE w LIKE 'App%' ORDER BY id", "SELECT id, w FROM t WHERE w LIKE 'App%' ORDER BY id LIMIT 1",
                                  "SELECT id FROM t WHERE w LIKE 'A_p%' ORDER BY id", "SELECT id FROM t WHERE w LIKE 'App%' LIMIT 2"])
      end

      it "uses a range after an equality and fetches uncovered columns" do
        setup = <<-SQL
          CREATE TABLE n (id INTEGER PRIMARY KEY, w TEXT COLLATE NOCASE, x TEXT);
          CREATE INDEX nw ON n(w);
          INSERT INTO n(w,x) VALUES ('az','x'), ('aa','y'), ('aB','x'), ('bc','y'), (x'4142','x');
          SQL
        PrefixCases.check(setup, ["SELECT id,w FROM n WHERE w LIKE 'a%'", "SELECT * FROM n WHERE w LIKE 'a%'",
                                  "SELECT * FROM n WHERE w LIKE 'a%' ORDER BY id",
                                  "SELECT id FROM n WHERE w GLOB 'a*'", "SELECT id FROM n WHERE w LIKE '%'"])
        PrefixCases.check(setup + "CREATE INDEX n2 ON n(x,w);", ["SELECT id FROM n WHERE x='x' AND w LIKE 'a%'"]).last.should contain("x=? AND w>? AND w<?")
      end

      it "crosses interior index keys in reverse, then resets the same statement across a pragma change" do
        setup = PrefixCases::SENSITIVE + <<-SQL
          WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<600)
          INSERT INTO t(w) SELECT printf('App%04d', i) FROM seq;
          SQL
        PrefixCases.check(setup, ["SELECT id FROM t WHERE w LIKE 'App%' ORDER BY w DESC",
                                  "SELECT id FROM t WHERE w LIKE 'App03%' ORDER BY w DESC"])
        PrefixCases.switch_modes(Grant::SQLite3::Engine::GrantEngine.new).should eq(PrefixCases.switch_modes(Grant::SQLite3::Engine::LibSQLite3Engine.new))
      end

      it "replans the largest parameter number and refuses both adjacent invalid numbers" do
        sql = "SELECT id FROM t WHERE w LIKE ?32766"
        grant = PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, sql, 32_766_u16)
        grant.should eq(PrefixCases.rebind(Grant::SQLite3::Engine::LibSQLite3Engine.new, sql, 32_766_u16))
        grant[1].should end_with(%(["3", "1", "6"]))
        ["?0", "?32767"].each do |number|
          PrefixCases.one("SELECT id FROM t WHERE w LIKE #{number}").should contain("1 variable number must be between ?1 and ?32766")
        end
      end

      it "replans a bound pattern after reset, blob binding and clear to NULL" do
        ["SELECT id FROM t WHERE w LIKE ?1", "EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE ?1",
         "EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE ?", "EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE :word"].each do |sql|
          actual = PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, sql)
          actual.should eq(PrefixCases.rebind(Grant::SQLite3::Engine::LibSQLite3Engine.new, sql))
        end
      end
      context "at the boundary with only the blob pass populated" do
        it "finds the first matching blob after the empty text pass" do
          setup = PrefixCases::SENSITIVE + "DELETE FROM t WHERE typeof(w) = 'text'"
          PatternComparison.compare(setup, ["SELECT id FROM t WHERE w LIKE 'App%'"]).last.should end_with(%(["6"]))
        end
      end

      context "just past the boundary with neither storage class in range" do
        it "stops without returning the neighbor" do
          rows = PatternComparison.compare(PrefixCases::SENSITIVE, ["SELECT id FROM t WHERE w LIKE 'Apq%'"])
          rows.last.should end_with("101  []")
          rows.last.should_not contain(%("3"))
        end
      end
    end
  end
  describe Grant::SQLiteEngine::Query::IndexCursor do
    describe "#seek_before" do
      it "starts below the exclusive successor" do
        PrefixCases.one("SELECT id FROM t WHERE w LIKE 'App%' ORDER BY w DESC").should end_with(%(["6", "1", "3"]))
      end

      context "at the boundary" do
        it "lands on an exact text key after an empty blob range" do
          PrefixCases.one("SELECT id FROM t WHERE w LIKE 'Apricot' ORDER BY w DESC").should end_with(%(["5"]))
        end
      end

      context "just past the boundary" do
        it "stops below the first key" do
          PrefixCases.one("SELECT id FROM t WHERE w LIKE '0%' ORDER BY w DESC").should end_with(%([]))
          PrefixCases.one("SELECT id FROM t WHERE w LIKE '0%' ORDER BY w DESC").should_not contain(%("3"))
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::IndexCursor do
    describe "#previous" do
      it "walks through the last matching text from a blob" do
        PrefixCases.one("SELECT id FROM t WHERE w GLOB 'Ap*' ORDER BY w DESC").should end_with(%(["6", "5", "1", "3"]))
      end

      context "at the boundary" do
        it "returns the smallest text key once" do
          PrefixCases.one("SELECT id FROM t WHERE w GLOB 'APP*' ORDER BY w DESC").should end_with(%(["4"]))
        end
      end

      context "just past the boundary" do
        it "exhausts the text and blob passes" do
          PrefixCases.one("SELECT id FROM t WHERE w GLOB 'AA*' ORDER BY w DESC").should end_with(%([]))
          PrefixCases.one("SELECT id FROM t WHERE w GLOB 'AA*' ORDER BY w DESC").should_not contain(%("3"))
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::IndexLookupSource do
    describe "#open" do
      it "starts at the first folded key" do
        PrefixCases.one("SELECT id FROM t WHERE w LIKE 'Ap%'").should end_with(%(["3", "1", "5", "6"]))
      end

      context "at the boundary" do
        it "reopens the same statement after the mode switches back" do
          PrefixCases.switch_modes(Grant::SQLite3::Engine::GrantEngine.new).last.should end_with(%(["3", "1", "6"]))
        end
      end

      context "just past the boundary" do
        it "drops the previous key after clearing bindings" do
          PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, "SELECT id FROM t WHERE w LIKE ?1").last.should_not contain(%("6"))
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::Compiler do
    describe "#compile" do
      it "resolves a binary range" do
        PrefixCases.one("EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE 'App%'").should contain("156|SEARCH")
      end

      context "at the boundary" do
        it "accepts one literal byte before a wildcard" do
          PrefixCases.one("EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE 'A%'").should contain("156|SEARCH")
        end
      end

      context "just past the boundary" do
        it "keeps a leading wildcard on the scan" do
          PrefixCases.one("EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE '%A%'").should_not contain("SEARCH")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::Compiler do
    describe "#compile_plan" do
      it "preserves index order in the derived rows" do
        PrefixCases.copy("App%").should end_with(%(["3", "1", "6"]))
      end

      context "at the boundary" do
        it "retains the exact key and its blob" do
          PrefixCases.copy("App").should end_with(%(["3", "6"]))
        end
      end

      context "just past the boundary" do
        it "rejects keys beyond the prefix" do
          PrefixCases.copy("Apq%").should_not contain(%("3"))
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::Compiler do
    describe "#view_plan" do
      it "preserves index order in the derived rows" do
        PrefixCases.view("App%").should end_with(%(["3", "1", "6"]))
      end

      context "at the boundary" do
        it "retains the exact key and its blob" do
          PrefixCases.view("App").should end_with(%(["3", "6"]))
        end
      end

      context "just past the boundary" do
        it "rejects keys beyond the prefix" do
          PrefixCases.view("Apq%").should_not contain(%("3"))
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::PreparedQuery do
    describe ".new" do
      it "compiles a prefix before its first step" do
        PrefixCases.one("SELECT id FROM t WHERE w LIKE 'App%'").should end_with(%(["3", "1", "6"]))
      end

      context "at the boundary" do
        it "retains a parameter until its first binding" do
          PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, "SELECT id FROM t WHERE w LIKE ?1")[1].should end_with(%(["3", "1", "6"]))
        end
      end

      context "just past the boundary" do
        it "returns no rows for an unbound parameter" do
          PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, "SELECT id FROM t WHERE w LIKE ?1").first.should_not contain(%("3"))
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::PreparedQuery do
    describe "#clear_bindings" do
      it "clears a previously bound pattern" do
        PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, "SELECT id FROM t WHERE w LIKE ?1").last.should end_with("101  []")
      end

      context "at the boundary" do
        it "keeps a blob binding on the table scan until cleared" do
          PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, "SELECT id FROM t WHERE w LIKE ?1")[-2].should end_with(%(["1", "3", "6"]))
        end
      end

      context "just past the boundary" do
        it "removes the previous search plan" do
          PrefixCases.rebind(Grant::SQLite3::Engine::GrantEngine.new, "EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE ?1").last.should_not contain("SEARCH")
        end
      end
    end
  end

  describe Grant::SQLiteEngine::Query::ExplainPlan do
    describe "#run" do
      it "prints the actual range bounds" do
        PrefixCases.one("EXPLAIN QUERY PLAN SELECT id FROM t WHERE w LIKE 'App%'").should contain("tw (w>? AND w<?)")
      end

      context "at the boundary" do
        it "shows a seek for the first literal in GLOB" do
          PrefixCases.one("EXPLAIN QUERY PLAN SELECT id FROM t WHERE w GLOB 'A*'").should contain("156|SEARCH")
        end
      end

      context "just past the boundary" do
        it "reports a scan when the index is disabled" do
          PrefixCases.one("EXPLAIN QUERY PLAN SELECT id FROM t NOT INDEXED WHERE w LIKE 'App%'").should_not contain("SEARCH")
        end
      end
    end
  end
else
  pending "needs pinned SQLite 3.51.0, linked #{SQLiteEngineReferenceLibrary.linked_description}"
end
