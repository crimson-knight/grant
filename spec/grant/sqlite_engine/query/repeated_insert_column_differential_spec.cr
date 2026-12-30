require "spec"
require "../../../support/sqlite_engine/replace_differential"

# An INSERT whose column list names a column twice (#405). C SQLite
# keeps the first value of an ordinary column and of a view's column, and the
# last value of the rowid under any of its names. From one VALUES row it never
# codes the ignored expressions; from several rows or a SELECT it computes them.

private TABLE   = ["CREATE TABLE b(x, y)"]
private KEYED   = ["CREATE TABLE k(id INTEGER PRIMARY KEY, a)"]
private SOURCE  = ["CREATE TABLE a(x, y, z)", "INSERT INTO a VALUES (1, 2, 3)"]
private UNKEYED = ["CREATE TABLE w(p PRIMARY KEY, a) WITHOUT ROWID"]
private UNIQUE  = ["CREATE TABLE u(a UNIQUE, b)", "INSERT INTO u VALUES (1, 0)"]
private VIEW    = ["CREATE TABLE b(x, y)", "CREATE VIEW v AS SELECT x, y FROM b",
                   "CREATE TRIGGER vi INSTEAD OF INSERT ON v BEGIN INSERT INTO b VALUES (new.x, new.y); END"]
# Fails when it is computed: "integer overflow".
private OVERFLOW = "abs(-9223372036854775808)"

# Runs *statements* after *setup* on both sides and then reads every row.
private def same(description : String, setup : Array(String), *statements : String) : Nil
  ReplaceDifferential.check(description, setup + statements.to_a)
end

# The same for one statement with bound *parameters*.
private def same_bound(description : String, setup : Array(String), sql : String, parameters : Array(ReplaceDifferential::Value), query : String) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    ReplaceDifferential.with_pair do |pair|
      setup.each { |statement| pair.step(statement).should be_nil }
      pair.step(sql, parameters).should be_nil
      pair.step(query).should be_nil
    end
  end
end

# SQLite 3.51 keeps the two writes on a bad rowid here. SQLite 3.55
# undoes both. Check each connection against the version it implements.
private def check_trigger_failure(description : String, setup : Array(String)) : Nil
  unless SQLiteEngineReferenceLibrary.linked?
    pending SQLiteEngineReferenceLibrary.pending_reason(description)
    return
  end
  it description do
    ReplaceDifferential.with_pair do |pair|
      setup.each { |sql| pair.step(sql).should be_nil }
      pair.step("BEGIN").should be_nil
      insert = "INSERT INTO s VALUES (5)"
      reference = pair.c_step(insert)
      engine = pair.engine_step(insert)
      reference.outcome.error.should eq("datatype mismatch")
      SQLiteWriteOracle::Pair.difference(reference, engine, ordered: true).should be_nil
      pair.autocommit?.should be_false
      pair.session.in_transaction?.should be_true

      read = "SELECT sqlite_version(), changes(), (SELECT count(*) FROM s), (SELECT n FROM s), " \
             "(SELECT count(*) FROM b), (SELECT x FROM b), (SELECT count(*) FROM k)"
      {pair.c_step(read), pair.engine_step(read)}.each do |result|
        result.outcome.error.should be_nil
        rows = result.outcome.list_of_rows
        case rows.first.first
        when "3.51.0"
          rows.should eq([["3.51.0", 0_i64, 1_i64, 5_i64, 1_i64, 1_i64, 0_i64] of ReplaceDifferential::Value])
        when "3.55.0"
          rows.should eq([["3.55.0", 0_i64, 0_i64, nil, 0_i64, nil, 0_i64] of ReplaceDifferential::Value])
        else
          raise "Unknown SQLite journal behavior for #{rows}"
        end
      end
      pair.step("ROLLBACK").should be_nil
      pair.autocommit?.should be_true
      pair.session.in_transaction?.should be_false
      pair.step("SELECT * FROM s").should be_nil
      pair.step("SELECT * FROM b").should be_nil
    end
  end
end

private alias Journal405 = Grant::SQLiteEngine::Query::StatementJournal

private def parse_insert405(sql : String) : Grant::SQLiteEngine::SQL::Insert
  statement = Grant::SQLiteEngine::SQL::Parser.parse(sql)
  return statement if statement.is_a?(Grant::SQLiteEngine::SQL::Insert)
  raise "Expected INSERT for #{sql}"
end

describe "SQLite engine: an INSERT that names a column twice, against C SQLite (#405)" do
  describe "the statements of the issue" do
    same "keeps the first value of x", TABLE, "INSERT INTO b(x, y, x) VALUES (1, 2, 3)", "SELECT rowid, * FROM b"
    same "keeps the first value of x beside a rowid", TABLE, "INSERT INTO b(rowid, x, x) VALUES (9, 8, 7)", "SELECT rowid, * FROM b"
    same "keeps the first value of x from a SELECT", ["CREATE TABLE b(x)"] + SOURCE,
      "INSERT INTO b(x, rowid, x) SELECT * FROM a", "SELECT rowid, * FROM b"
  end

  describe "VALUES and SELECT" do
    same "keeps the first of three", TABLE, "INSERT INTO b(x, X, \"x\") VALUES (1, 2, 3)", "SELECT * FROM b"
    same "keeps the first in every row of several", TABLE, "INSERT INTO b(x, y, x, y) VALUES (1, 2, 3, 4), (5, 6, 7, 8)", "SELECT * FROM b"
    same "keeps the first in every row of a compound", TABLE, "INSERT INTO b(x, x) SELECT 1, 2 UNION ALL SELECT 3, 4", "SELECT * FROM b"
    same "keeps the first from the table itself", TABLE, "INSERT INTO b VALUES (1, 2)", "INSERT INTO b(x, x) SELECT y, x FROM b", "SELECT * FROM b"
    same "keeps the first after WITH", TABLE, "WITH c(n) AS (VALUES (5)) INSERT INTO b(x, x) SELECT n, n + 1 FROM c", "SELECT * FROM b"
    same "uses defaults when the source is absent", ["CREATE TABLE d(x DEFAULT 4, y DEFAULT 5)"],
      "INSERT INTO d DEFAULT VALUES", "SELECT x, y, changes() FROM d"
    same "refuses an unknown target after a repeat", TABLE, "INSERT INTO b(x, x, z) VALUES (1, 2, 3)"
    same "refuses an empty list", TABLE, "INSERT INTO b() VALUES (1)"
    same "refuses a missing expression", TABLE, "INSERT INTO b(x, x) VALUES (1,)"
    same "refuses one extra value after a repeat", TABLE, "INSERT INTO b(x, x) VALUES (1, 2, 3)"
    same "counts every name against the values", TABLE, "INSERT INTO b(x, x) VALUES (1)"
    same "counts every name against a SELECT", TABLE, "INSERT INTO b(x, x) SELECT 1"
    same "applies the column's default to none of them", ["CREATE TABLE d(x DEFAULT 4, y DEFAULT 5)"],
      "INSERT INTO d(x, x) VALUES (NULL, 2)", "SELECT * FROM d"
    same "checks NOT NULL on the value it keeps", ["CREATE TABLE n(x NOT NULL)"], "INSERT INTO n(x, x) VALUES (NULL, 2)"
    same "stores the kept value in an index", ["CREATE TABLE i(x UNIQUE)", "INSERT INTO i VALUES (2)"],
      "INSERT INTO i(x, x) VALUES (1, 2)", "SELECT * FROM i ORDER BY x"
  end

  describe "the rowid" do
    {"rowid", "_rowid_", "oid", "ROWID"}.each do |name|
      same "keeps the last #{name} of a table without an INTEGER PRIMARY KEY", TABLE,
        "INSERT INTO b(#{name}, x, #{name}) VALUES (9, 1, 7)", "SELECT rowid, * FROM b"
      same "keeps the last of id and #{name}", KEYED, "INSERT INTO k(id, #{name}) VALUES (1, 2)", "SELECT * FROM k"
      same "keeps the last of #{name} and id", KEYED, "INSERT INTO k(#{name}, id) VALUES (3, 4)", "SELECT * FROM k"
    end
    same "keeps the last of two names of the rowid", TABLE, "INSERT INTO b(oid, x, _rowid_, rowid) VALUES (3, 1, 4, 5)", "SELECT rowid, * FROM b"
    same "keeps the last INTEGER PRIMARY KEY", KEYED, "INSERT INTO k(id, a, id) VALUES (1, 0, 2)", "SELECT * FROM k"
    same "keeps the last INTEGER PRIMARY KEY of several rows", KEYED, "INSERT INTO k(id, id) VALUES (1, 2), (3, 4)", "SELECT * FROM k"
    same "keeps the last INTEGER PRIMARY KEY of a SELECT", KEYED + SOURCE, "INSERT INTO k(id, id) SELECT x, y FROM a", "SELECT * FROM k"
    same "assigns a rowid when the last is NULL", KEYED, "INSERT INTO k(id, id) VALUES (5, NULL)", "SELECT * FROM k"
    same "reads no earlier value of the rowid as a number", KEYED, "INSERT INTO k(id, id) VALUES ('zz', 5)", "SELECT * FROM k"
    same "refuses a last value that is no number", KEYED, "INSERT INTO k(id, id) VALUES (5, 'zz')"
    same "keeps the column named rowid, first value first", ["CREATE TABLE r(rowid, x)"],
      "INSERT INTO r(rowid, rowid) VALUES (1, 2)", "SELECT _rowid_, * FROM r"
    same "keeps the first value of a PRIMARY KEY that is no rowid", ["CREATE TABLE p(id INT PRIMARY KEY)"],
      "INSERT INTO p(id, id) VALUES (1, 2)", "SELECT rowid, * FROM p"
    same "keeps the first value of a column of a WITHOUT ROWID table", UNKEYED,
      "INSERT INTO w(p, p, a, a) VALUES (1, 2, 3, 4)", "INSERT INTO w(p, p) SELECT 5, 6", "SELECT * FROM w"
    same "refuses rowid in a WITHOUT ROWID table", UNKEYED, "INSERT INTO w(rowid, rowid) VALUES (1, 2)"
  end

  describe "generated columns" do
    generated = ["CREATE TABLE g(s AS (a * 10) STORED, a, v AS (a + 1), c)"]
    same "are computed from the kept value", generated, "INSERT INTO g(a, c, a) VALUES (1, 2, 3)", "SELECT * FROM g"
    same "are refused when named twice", generated, "INSERT INTO g(s, s) VALUES (1, 2)"
    same "are refused after a repeated column", generated, "INSERT INTO g(a, a, v) VALUES (1, 2, 3)"
  end

  describe "UPSERT, RETURNING and REPLACE" do
    same "finds the conflict by the kept value", UNIQUE,
      "INSERT INTO u(a, a, b) VALUES (1, 9, 2) ON CONFLICT(a) DO UPDATE SET b = excluded.b", "SELECT * FROM u"
    same "finds no conflict by the ignored value", UNIQUE,
      "INSERT INTO u(a, a, b) VALUES (9, 1, 2) ON CONFLICT(a) DO NOTHING", "SELECT * FROM u"
    same "gives excluded the last rowid", KEYED + ["INSERT INTO k VALUES (2, 0)"],
      "INSERT INTO k(id, id, a) VALUES (7, 2, 1) ON CONFLICT DO UPDATE SET a = excluded.id", "SELECT * FROM k"
    same "returns the stored row", KEYED, "INSERT INTO k(a, id, a, id) VALUES (1, 2, 3, 4) RETURNING *", "SELECT *, changes() FROM k"
    same "replaces the row of the kept value", UNIQUE, "REPLACE INTO u(a, a, b) VALUES (1, 9, 2)", "SELECT rowid, * FROM u"
    same "replaces the row of the last rowid", KEYED + ["INSERT INTO k VALUES (2, 0)"],
      "INSERT OR REPLACE INTO k(id, id) VALUES (7, 2)", "SELECT * FROM k"
  end

  describe "an open transaction" do
    same "retains the first write after the second fails", UNIQUE,
      "BEGIN", "INSERT INTO u(a, a, b) VALUES (2, 1, 7)", "SELECT *, changes() FROM u ORDER BY a",
      "INSERT INTO u(a, a, b) VALUES (2, 3, 8)", "SELECT *, changes() FROM u ORDER BY a",
      "ROLLBACK", "SELECT *, changes() FROM u ORDER BY a"
  end

  describe "a trigger body" do
    after = ["CREATE TABLE s(n)", "CREATE TABLE b(x)", "CREATE TABLE k(id INTEGER PRIMARY KEY, a)"]
    same "keeps the same values",
      after + ["CREATE TRIGGER r AFTER INSERT ON s BEGIN INSERT INTO b(x, x) VALUES (new.n, new.n + 1); " \
               "INSERT INTO k(id, a, id, a) SELECT 1, new.n, new.n, 0; END"],
      "INSERT INTO s VALUES (5)", "SELECT * FROM b", "SELECT * FROM k"
    same "does not raise from an ignored RAISE",
      after + ["CREATE TRIGGER r AFTER INSERT ON s BEGIN INSERT INTO b(x, x) VALUES (new.n, raise(ABORT, 'no')); END"],
      "INSERT INTO s VALUES (5)", "SELECT * FROM b"
    same "raises from a kept RAISE",
      after + ["CREATE TRIGGER r AFTER INSERT ON s BEGIN INSERT INTO b(x, x) VALUES (raise(ABORT, 'no'), 1); END"],
      "INSERT INTO s VALUES (5)"
    {"INSERT OR IGNORE INTO b(x) VALUES (1)", "INSERT OR IGNORE INTO b(x, x) VALUES (1, abs(1))",
     "INSERT OR IGNORE INTO b(x, x) VALUES (1, 2)"}.each do |step|
      check_trigger_failure "checks the rows after a bad key following #{step}",
        after + ["CREATE TRIGGER r AFTER INSERT ON s BEGIN #{step}; INSERT OR IGNORE INTO k(id) VALUES ('zz'); END"]
    end
    check_trigger_failure "checks the rows after a bad key following a view INSERT",
      after + ["CREATE VIEW v AS SELECT x FROM b", "CREATE TRIGGER vi INSTEAD OF INSERT ON v BEGIN INSERT INTO b VALUES (new.x); END",
               "CREATE TRIGGER r AFTER INSERT ON s BEGIN INSERT INTO v(x, x) VALUES (1, abs(1)); INSERT OR IGNORE INTO k(id) VALUES ('zz'); END"]
  end

  describe "bound parameters" do
    same_bound "keeps the first", TABLE, "INSERT INTO b(x, x) VALUES (?, ?)", [1_i64, 2_i64] of ReplaceDifferential::Value, "SELECT * FROM b"
    same_bound "keeps the last rowid", KEYED, "INSERT INTO k(id, id) VALUES (?, ?)", [1_i64, 2_i64] of ReplaceDifferential::Value, "SELECT * FROM k"
    same_bound "computes nothing from an ignored one", TABLE, "INSERT INTO b(x, x) VALUES (?, abs(?))",
      [1_i64, Int64::MIN] of ReplaceDifferential::Value, "SELECT * FROM b"
  end

  describe "an expression in the ignored place of one VALUES row" do
    {OVERFLOW, "(1, 2)", "(SELECT 1, 2)", "'a' COLLATE nope", "2 IN (SELECT 1, 2)", "raise(ABORT, 'no')",
     "json('{')", "'a' LIKE 'a' ESCAPE 'ab'", "(SELECT #{OVERFLOW})",
     "(1, 2) COLLATE nocase", "(1, 2) IS NULL", "1 IN ((1, 2))", "1 IN b", "1 IN ((SELECT 1, 2))"}.each do |expression|
      same "is not computed: #{expression}", TABLE, "INSERT INTO b(x, x) VALUES (1, #{expression})", "SELECT * FROM b"
    end
    same "is not computed for the rowid", KEYED, "INSERT INTO k(id, id) VALUES (#{OVERFLOW}, 2)", "SELECT * FROM k"
    same "is not computed after WITH", TABLE, "WITH c AS (SELECT 1) INSERT INTO b(x, x) VALUES (1, #{OVERFLOW})", "SELECT * FROM b"
    same "is not computed with RETURNING", TABLE, "INSERT INTO b(x, x) VALUES (1, #{OVERFLOW}) RETURNING *"
    same "is not computed with an UPSERT", UNIQUE, "INSERT INTO u(a, a) VALUES (1, #{OVERFLOW}) ON CONFLICT DO NOTHING"
    {"nope", "nofn()", "(SELECT nope)", "(1, 2) = (1, 2, 3)", "(SELECT x FROM nope)"}.each do |expression|
      same "is still resolved: #{expression}", TABLE, "INSERT INTO b(x, x) VALUES (1, #{expression})"
    end
    same "checks the kept expression after an ignored value", TABLE,
      "INSERT INTO b(x, x, y) VALUES (1, (1, 2) IS NULL, 2 IN (SELECT 1, 2))"
    same "checks the kept row value after an ignored value", TABLE,
      "INSERT INTO b(x, x, y) VALUES (1, 2, (1, 2) COLLATE nocase)"
    same "leaves the kept one computed", TABLE, "INSERT INTO b(x, x) VALUES (#{OVERFLOW}, 1)"
  end

  describe "an expression in the ignored place of several rows or a SELECT" do
    # C writes the first row before it computes the second, and the engine
    # reads them all first, so only the errors are compared.
    it "is computed for several rows" do
      next pending!(SQLiteEngineReferenceLibrary.pending_reason("is computed for several rows")) unless SQLiteEngineReferenceLibrary.linked?
      errors = ReplaceDifferential.last_errors(TABLE + ["INSERT INTO b(x, x) VALUES (1, 2), (3, #{OVERFLOW})"])
      errors.should eq({"integer overflow", "integer overflow"})
    end
    same "is computed for a SELECT", TABLE, "INSERT INTO b(x, x) SELECT 1, #{OVERFLOW}"
    same "is computed for the rowid of a SELECT", KEYED, "INSERT INTO k(id, id) SELECT #{OVERFLOW}, 2"
  end

  describe "a view with an INSTEAD OF trigger" do
    same "keeps the first value", VIEW, "INSERT INTO v(x, x, y, y) VALUES (1, 2, 3, 4)", "SELECT * FROM b"
    same "keeps the first value of several rows", VIEW, "INSERT INTO v(x, x) VALUES (1, 2), (3, 4)", "SELECT * FROM b"
    same "computes no ignored value of one row", VIEW, "INSERT INTO v(x, x) VALUES (1, #{OVERFLOW})", "SELECT * FROM b"
    same "computes the ignored value of a SELECT", VIEW, "INSERT INTO v(x, x) SELECT 1, #{OVERFLOW}"
  end

  describe ".leave_out_repeats" do
    one = parse_insert405("INSERT INTO b VALUES (1)")
    two = parse_insert405("INSERT INTO b VALUES (1), (2)")

    # Each move appends one of three names, through width four. Check every
    # prefix as its own case. The empty mapping represents no assignments.
    # An earlier ordinary name or a later key displaces this slot. Only a
    # single VALUES row can omit evaluation of a displaced slot.
    it "stores the first ordinary value and last key and computes all slots of two rows" do
      cases = 0_u16
      start = GC.stats.total_bytes
      (0_u8..4_u8).each do |width|
        [0, 1, 2].each_repeated_permutation(width) do |positions|
          {nil, 0}.each do |key|
            {one, two}.each_with_index do |statement, mode|
              cases += 1
              raise "INSERT walk exceeded 484 cases" if cases > 484
              raise "INSERT walk exceeded 2 GB" if GC.stats.total_bytes - start > 2_000_000_000_u64
              expected = positions.map_with_index do |position, index|
                neighbors = position == key ? positions[(index + 1)..] : positions[0...index]
                if neighbors.includes?(position)
                  mode == 0 ? Journal405::NOT_READ : Journal405::COMPUTE_ONLY
                else
                  position
                end
              end
              actual = Journal405.leave_out_repeats(positions, key, statement)
              actual.should eq(expected), "first ordinary, last key, skip only one row: #{positions}, key #{key}, rows #{mode + 1}: #{actual} vs #{expected}"
            end
          end
        end
      end
      cases.should eq(484)
    end

    it "keeps the first of a column and the last of the rowid" do
      Journal405.leave_out_repeats([1, -1, 1, -1], -1, one).should eq([1, -2, -2, -1])
    end

    context "at the boundary: each position once" do
      it "changes nothing" do
        Journal405.leave_out_repeats([1, 0], 0, one).should eq([1, 0])
      end
    end

    context "just past the boundary: one position twice" do
      it "does not keep both" do
        positions = [1, 1]
        mapped = Journal405.leave_out_repeats(positions, nil, one)
        mapped.should_not eq(positions)
        mapped.should eq([1, -2])
        Journal405.leave_out_repeats(positions, nil, two).should eq([1, -3])
      end
    end
  end

  describe ".single_row" do
    row = ->(sql : String) do
      Journal405.single_row(parse_insert405(sql))
    end

    it "gives the values of one VALUES row" do
      row.call("INSERT INTO b VALUES (1, 2)").try(&.size).should eq(2)
    end

    context "at the boundary: one row of one value" do
      it "gives that value" do
        row.call("INSERT INTO b VALUES (1)").try(&.size).should eq(1)
      end
    end

    context "just past the boundary: two rows" do
      it "gives nothing" do
        row.call("INSERT INTO b VALUES (1), (2)").should be_nil
        row.call("INSERT INTO b SELECT 1").should be_nil
        row.call("INSERT INTO b DEFAULT VALUES").should be_nil
      end
    end
  end

  describe "#compile_insert_source" do
    it "leaves the ignored value of one row unread" do
      next pending!(SQLiteEngineReferenceLibrary.pending_reason("leaves the ignored value of one row unread")) unless SQLiteEngineReferenceLibrary.linked?
      ReplaceDifferential.last_errors(TABLE + ["INSERT INTO b(x, y, x) VALUES (1, 2, #{OVERFLOW})"]).should eq({nil, nil})
    end

    context "at the boundary: no column named twice" do
      it "computes every value" do
        next pending!(SQLiteEngineReferenceLibrary.pending_reason("computes every value")) unless SQLiteEngineReferenceLibrary.linked?
        errors = ReplaceDifferential.last_errors(TABLE + ["INSERT INTO b(x, y) VALUES (1, #{OVERFLOW})"])
        errors.should eq({"integer overflow", "integer overflow"})
      end
    end

    context "just past the boundary: a subquery's own VALUES at the ignored index" do
      it "computes the subquery, which fails" do
        next pending!(SQLiteEngineReferenceLibrary.pending_reason("computes the subquery, which fails")) unless SQLiteEngineReferenceLibrary.linked?
        errors = ReplaceDifferential.last_errors(KEYED + ["INSERT INTO k(id, id) VALUES (1, (SELECT * FROM (VALUES (#{OVERFLOW}))))"])
        errors[1].should_not be_nil
        errors.should eq({"integer overflow", "integer overflow"})
      end
    end
  end

  describe "#write_rows" do
    it "writes the first value through a view" do
      next pending!(SQLiteEngineReferenceLibrary.pending_reason("writes the first value through a view")) unless SQLiteEngineReferenceLibrary.linked?
      ReplaceDifferential.last_errors(VIEW + ["INSERT INTO v(y, x, Y) VALUES (1, 2, 3)"]).should eq({nil, nil})
    end

    context "at the boundary: a view's columns once each" do
      it "writes each" do
        next pending!(SQLiteEngineReferenceLibrary.pending_reason("writes each")) unless SQLiteEngineReferenceLibrary.linked?
        ReplaceDifferential.last_errors(VIEW + ["INSERT INTO v(y, x) VALUES (1, 2)"]).should eq({nil, nil})
      end
    end

    context "just past the boundary: more values than names" do
      it "is refused" do
        next pending!(SQLiteEngineReferenceLibrary.pending_reason("is refused")) unless SQLiteEngineReferenceLibrary.linked?
        errors = ReplaceDifferential.last_errors(VIEW + ["INSERT INTO v(x, x) VALUES (1, 2, 3)"])
        errors[1].should_not be_nil
        errors.should eq({"3 values for 2 columns", "3 values for 2 columns"})
      end
    end

    same "stores what C stores", VIEW, "INSERT INTO v(y, x, Y) VALUES (1, 2, 3)", "SELECT * FROM b"
  end

  describe "an UPDATE that sets a column twice" do
    same "keeps the last value", TABLE, "INSERT INTO b VALUES (0, 0)", "UPDATE b SET x = 1, x = 2", "SELECT * FROM b"
  end
end
