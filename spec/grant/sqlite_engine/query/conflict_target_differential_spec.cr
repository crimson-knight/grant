require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/write_oracle"

# The reference resolves every target and predicate before selecting a key.
# Each move changes one input of the INSERT. Updating the same row makes
# acceptance visible even after an earlier move failed.
private module ConflictTargetWalk
  alias Engine = Grant::SQLiteEngine
  KEYS       = {"(a UNIQUE,b)", "(a INTEGER PRIMARY KEY,b)", "(a PRIMARY KEY,b) WITHOUT ROWID", "(a,b)"}
  QUALIFIERS = {"", "p.", "q.", "bogus.", "main.p.", "other.p."}
  COLLATIONS = {"", " COLLATE BINARY", " COLLATE NOCASE COLLATE BINARY"}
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
                raise "target walk exceeded 1008 steps" if count > 1008_u16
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

describe "Conflict target resolution against C SQLite" do
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason("conflict target resolution")
    next
  end

  ConflictTargetWalk::KEYS.each do |key|
    it "resolves the list and predicate before choosing a key on p#{key}" do
      ConflictTargetWalk.walk(key).should eq(1008_u16)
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
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(unknownfn(zzz)) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(b) WHERE lower(bogus) DO NOTHING",
      "INSERT INTO p VALUES (1,'y') ON CONFLICT(a) WHERE excluded.a DO NOTHING",
      "CREATE UNIQUE INDEX folded ON p(lower(b))",
      "INSERT INTO p AS q VALUES (2,'X') ON CONFLICT(LOWER(q.b)) DO NOTHING",
      "INSERT INTO p VALUES (2,'X') ON CONFLICT(upper(b)) DO NOTHING",
    ],
    "clause order" => [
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
