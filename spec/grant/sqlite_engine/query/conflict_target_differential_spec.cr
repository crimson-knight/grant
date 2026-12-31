require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# The reference resolves every target and predicate before selecting a key.
# Each move runs one INSERT. Updating the same row makes
# acceptance visible even after an earlier move failed.
private module ConflictTargetWalk
  alias Engine = Grant::SQLiteEngine
  KEYS       = {"(a UNIQUE,b)", "(a INTEGER PRIMARY KEY,b)", "(a PRIMARY KEY,b) WITHOUT ROWID", "(a,b)"}
  QUALIFIERS = {"", "p.", "q.", "bogus.", "main.p.", "other.p."}
  COLLATIONS = {"", " COLLATE BINARY", " COLLATE NOCASE", " COLLATE BINARY COLLATE BINARY", " COLLATE NOCASE COLLATE BINARY"}
  PREDICATES = {"", " WHERE b>0", " WHERE bogus=1", " WHERE q.b>0"}

  def self.walk(key : String) : UInt16
    pager = Engine::Pager.open_read_write(Engine::MemoryFileSystem.new, ":memory:")
    session = Engine::Query::Session.new(Engine::Database.new(pager))
    reference = SQLiteQueryOracle::Connection.new(":memory:")
    count = 0_u16
    begin
      setup = ["CREATE TABLE p#{key}", "INSERT INTO p VALUES(1,1)"]
      setup << "CREATE UNIQUE INDEX part ON p(a) WHERE b>0" if key == "(a,b)"
      setup.each do |sql|
        reference.query(sql).error.should be_nil
        SQLiteQueryOracle.engine_query(session, sql).error.should be_nil
      end
      {"", " AS q"}.each do |as_clause|
        QUALIFIERS.each do |prefix|
          {"#{prefix}a", %(#{prefix}"A"), "#{prefix}zzz", %(#{prefix}"zzz"), "#{prefix}rowid", "lower(#{prefix}a)", "#{prefix}a+zzz"}.each do |target|
            COLLATIONS.each do |collation|
              PREDICATES.each do |predicate|
                count += 1_u16
                raise "target walk exceeded 1680 steps" if count > 1680_u16
                sql = "INSERT INTO p#{as_clause} VALUES(1,2) ON CONFLICT(#{target}#{collation})#{predicate} DO UPDATE SET b=b+1"
                compare(reference, session, sql, sql)
                compare(reference, session, "SELECT a,b FROM p ORDER BY a,b", sql)
              end
            end
          end
          raise "target walk exceeded 2 GB" if GC.stats.heap_size > 2_000_000_000_u64
        end
      end
      count
    ensure
      reference.close
      session.database.close
    end
  end

  private def self.compare(reference : SQLiteQueryOracle::Connection, session : Engine::Query::Session, sql : String, move : String) : Nil
    expected = reference.query(sql)
    actual = SQLiteQueryOracle.engine_query(session, sql)
    if difference = SQLiteQueryOracle.difference(expected, actual, ordered: true)
      raise "Resolve the target before choosing a key: #{move} -> #{sql}: #{difference}"
    end
  end
end

private def with_target_session(& : Grant::SQLiteEngine::Query::Session ->) : Nil
  pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
  session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
  begin
    session.prepare("CREATE TABLE p(a INTEGER PRIMARY KEY, b UNIQUE)").step
    session.prepare("INSERT INTO p VALUES(1,'x')").step
    yield session
  ensure
    session.database.close
  end
end

describe Grant::SQLiteEngine::Query::Compiler do
  describe "#conflict_target_context" do
    it "exposes only the INSERT alias and its database" do
      with_target_session do |session|
        table = session.write_table("p") || raise "missing p"
        context = Grant::SQLiteEngine::Query::Compiler.new(session).conflict_target_context(table.table_info, "q")
        context.list_of_entries.map(&.match_name).should eq(["q"])
        context.list_of_entries.first.database.should be(session.database)
        context.parent.should be_nil
      end
    end
    context "at the boundary of the target database" do
      it "finds the main table through its alias" do
        with_target_session do |session|
          session.prepare("INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(main.q.a) DO NOTHING").step.should be_false
        end
      end
    end

    context "just past the boundary of the target database" do
      it "names the full reference on an unknown schema" do
        with_target_session do |session|
          expect_raises(Grant::SQLiteEngine::SQLError, "no such column: other.q.a") do
            session.prepare("INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(other.q.a) DO NOTHING")
          end
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpsertPlan do
  describe ".compile" do
    it "chooses the named unique key, then the integer primary key" do
      with_target_session do |session|
        table = session.write_table("p") || raise "missing p"
        sql = "INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(q.b) DO NOTHING ON CONFLICT(main.q.a) DO NOTHING"
        statement = Grant::SQLiteEngine::SQL::Parser.parse(sql)
        raise "expected an INSERT" unless statement.is_a?(Grant::SQLiteEngine::SQL::Insert)
        plan = Grant::SQLiteEngine::Query::UpsertPlan.compile(session, table, statement.upserts, "q") || raise "missing plan"
        plan.list_of_clauses.map(&.targets_rowid?).should eq([false, true])
        plan.list_of_clauses.first.index_rule.should be(table.list_of_indexes.first)
      end
    end

    context "at the boundary of the target alias" do
      it "accepts a schema-qualified mixed-case alias and resolves its predicate" do
        with_target_session do |session|
          session.prepare("INSERT INTO p AS q VALUES(1,'y') ON CONFLICT(main.Q.A) WHERE q.b DO UPDATE SET b='z'").step
          SQLiteQueryOracle.engine_query(session, "SELECT b FROM p").list_of_rows.should eq([["z"]])
        end
      end
    end

    context "just past the boundary of the target alias" do
      it "refuses the hidden table, then the missing predicate, before changing the row" do
        with_target_session do |session|
          {"p.a" => "p.a", "q.zzz" => "q.zzz", "q.a" => "bogus"}.each do |term, missing|
            sql = "INSERT INTO p AS q VALUES(1,'y') ON CONFLICT(#{term}) WHERE bogus=1 DO UPDATE SET b='z'"
            error = expect_raises(Grant::SQLiteEngine::SQLError, "no such column: #{missing}") { session.prepare(sql) }
            error.message.should eq("no such column: #{missing}")
            SQLiteQueryOracle.engine_query(session, "SELECT b FROM p").list_of_rows.should eq([["x"]])
          end
        end
      end
    end
  end
end

describe "Conflict target resolution against C SQLite" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("conflict target resolution")
    next
  end

  ConflictTargetWalk::KEYS.each do |key|
    it "resolves the list and predicate before choosing a key on p#{key}" do
      ConflictTargetWalk.walk(key).should eq(1680_u16)
    end
  end

  {
    "qualified names" => [
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(bogus.a) DO UPDATE SET b='z'",
      "INSERT INTO p AS q VALUES (1,'y') ON CONFLICT(p.a) DO UPDATE SET b='z'",
      "INSERT INTO p AS q VALUES (1,'y') ON CONFLICT(q.a) DO UPDATE SET b='z'",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(other.p.a) DO UPDATE SET b='z'",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(main.p.a) DO UPDATE SET b='z'",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(p.zzz) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(main.p.zzz) DO NOTHING",
      %(INSERT INTO p AS q VALUES (1,'y') ON CONFLICT("MaIn"."Q"."A") DO NOTHING),
    ],
    "expression and predicate error order" => [
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(zzz COLLATE NOCASE COLLATE BINARY) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) WHERE bogus=1 DO UPDATE SET b='z'",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(lower(a),missing) WHERE bogus DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(abs(p.zzz)) WHERE bogus DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(unknownfn(a)) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(abs(a,b)) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(sum(a)) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) WHERE (SELECT zzz) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) WHERE (SELECT p.b) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(unknownfn(zzz)) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(b) WHERE lower(bogus) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) WHERE excluded.a DO NOTHING",
      "CREATE UNIQUE INDEX folded ON p(lower(b))",
      "INSERT INTO p AS q VALUES (2,'X') ON CONFLICT(LOWER(q.b)) DO NOTHING",
      "INSERT INTO p VALUES (2,'X') ON CONFLICT(upper(b)) DO NOTHING",
    ],
    "partial expressions" => [
      "CREATE UNIQUE INDEX live ON p(lower(b)) WHERE a IS NOT NULL",
      "INSERT INTO p AS q VALUES(2,'X') ON CONFLICT(lower(q.b)) WHERE q.a IS NOT NULL DO NOTHING",
      "INSERT INTO p AS q VALUES(2,'X') ON CONFLICT(lower(q.b)) WHERE q.a IS NULL DO NOTHING",
      "INSERT INTO p AS q VALUES(2,'X') ON CONFLICT(lower(q.b)) WHERE q.zzz IS NOT NULL DO NOTHING",
      "CREATE UNIQUE INDEX expr ON p(a+1, lower(b COLLATE NOCASE))",
      "INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(q.a+1,LOWER(q.b COLLATE nocase)) DO NOTHING",
      "INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(q.a+2,LOWER(q.b COLLATE nocase)) DO NOTHING",
      "INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(q.a+1,LOWER(q.b COLLATE binary)) DO NOTHING",
      "CREATE UNIQUE INDEX neg ON p(-a) WHERE b NOTNULL",
      "INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(-q.a) WHERE q.b NOTNULL DO NOTHING",
      "INSERT INTO p AS q VALUES(1,'x') ON CONFLICT(+q.a) WHERE q.b NOTNULL DO NOTHING",
    ],
    "clause order" => [
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) DO UPDATE SET missing=1 ON CONFLICT(p.zzz) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) DO NOTHING ON CONFLICT(p.zzz) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) DO NOTHING ON CONFLICT(a) WHERE bogus DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(b) DO NOTHING ON CONFLICT(zzz) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) DO NOTHING ON CONFLICT(b) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) DO NOTHING ON CONFLICT DO NOTHING",
    ],
    "INSERT SELECT and view" => [
      "INSERT INTO p AS q SELECT 1,'y' WHERE 1 ON CONFLICT(q.a) DO UPDATE SET b='z'",
      "INSERT INTO p SELECT 1,'y' WHERE 0 ON CONFLICT(p.a) WHERE bogus DO NOTHING",
      "CREATE VIEW v AS SELECT * FROM p",
      "INSERT INTO v VALUES (1,'y') ON CONFLICT(bogus.a) DO NOTHING",
      "CREATE TRIGGER vi INSTEAD OF INSERT ON v BEGIN SELECT 1; END",
      "INSERT INTO v VALUES (1,'y') ON CONFLICT(a) DO NOTHING",
    ],
    "trigger step" => [
      "CREATE TABLE t(a)",
      "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO p VALUES(new.a,'y') ON CONFLICT(p.a) DO UPDATE SET b='z'; END",
      "INSERT INTO t VALUES(1)",
      "DROP TRIGGER ti",
      "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO p VALUES(new.a,'y') ON CONFLICT(a) WHERE bogus DO NOTHING; END",
      "INSERT INTO t VALUES(2)",
      "SELECT * FROM t ORDER BY a",
    ],
    "attached file" => [
      "CREATE TABLE aux.p(a UNIQUE,b)",
      "INSERT INTO aux.p VALUES(1,'x')",
      "INSERT INTO aux.p VALUES(1,'y') ON CONFLICT(aux.p.a) DO UPDATE SET b='z'",
      "INSERT INTO aux.p VALUES(1,'y') ON CONFLICT(main.p.a) DO UPDATE SET b='bad'",
      "INSERT INTO p VALUES(1,'y') ON CONFLICT(aux.p.a) DO UPDATE SET b='bad'",
      "SELECT * FROM aux.p",
    ],
  }.each do |rule, statements|
    it "resolves #{rule} in the target scope and preserves rows on refusal" do
      directory = File.tempname("target-scope")
      pair = SQLiteWriteOracle::Pair.new(directory)
      begin
        if rule == "attached file"
          pair.c_step("ATTACH '#{directory}/c.db' AS aux").outcome.error.should be_nil
          pair.engine_step("ATTACH '#{directory}/engine.db' AS aux").outcome.error.should be_nil
        end
        pair.step("CREATE TABLE p(a,b,UNIQUE(a))").should be_nil
        pair.step("INSERT INTO p VALUES(1,'x')").should be_nil
        differences = [] of String
        statements.each do |sql|
          if error = pair.step(sql)
            differences << "#{sql}: #{error}"
          end
          if error = pair.step("SELECT a,b FROM p ORDER BY a,b")
            differences << "rows after #{sql}: #{error}"
          end
        end
        differences.should be_empty
      ensure
        pair.close
        FileUtils.rm_rf(directory)
      end
    end
  end
end
