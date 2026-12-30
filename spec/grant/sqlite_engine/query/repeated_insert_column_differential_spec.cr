require "spec"
require "../../../support/sqlite_engine/replace_differential"

# An INSERT whose column list names a column twice (#405). C SQLite stores the
# first value of an ordinary column and of a view's column, and the last value
# of the rowid under any of its names.

private alias Repeated405 = Grant::SQLiteEngine

private TABLE   = ["CREATE TABLE b(x, y)"]
private KEYED   = ["CREATE TABLE k(id INTEGER PRIMARY KEY, a)"]
private SOURCE  = ["CREATE TABLE a(x, y, z)", "INSERT INTO a VALUES (1, 2, 3)"]
private UNKEYED = ["CREATE TABLE w(p INTEGER PRIMARY KEY, a) WITHOUT ROWID"]
private UNIQUE  = ["CREATE TABLE u(a UNIQUE, b)", "INSERT INTO u VALUES (1, 0)"]
private VIEW    = ["CREATE TABLE b(x, y)", "CREATE VIEW v AS SELECT x, y FROM b",
                   "CREATE TRIGGER vi INSTEAD OF INSERT ON v BEGIN INSERT INTO b VALUES (new.x, new.y); END",
                   "CREATE TRIGGER vu INSTEAD OF UPDATE ON v BEGIN UPDATE b SET x = new.x, y = new.y; END"]
# Fails when it is computed: "integer overflow".
private OVERFLOW = "abs(-9223372036854775808)"

# Runs *statements* after *setup* on both sides. None of them fails, and each
# gives the same rows, changes() and files.
private def same(description : String, setup : Array(String), *statements : String) : Nil
  it description do
    result = ReplaceDifferential.run(setup + statements.to_a)
    result.difference.should be_nil
    result.list_of_named.should be_empty
    result.error_count.should eq(0_u32)
  end
end

# Both sides refuse *statement* after *setup* with *error* and keep the same rows.
private def refused(description : String, error : String, setup : Array(String), statement : String) : Nil
  it description do
    ReplaceDifferential.last_errors(setup + [statement]).should eq({error, error})
    result = ReplaceDifferential.run(setup + [statement])
    result.difference.should be_nil
    result.list_of_named.should be_empty
    result.error_count.should eq(1_u32)
  end
end

# The same for one statement with bound *parameters*.
private def same_bound(description : String, setup : Array(String), sql : String, parameters : Array(ReplaceDifferential::Value), query : String) : Nil
  it description do
    ReplaceDifferential.with_pair do |pair|
      setup.each { |statement| pair.step(statement).should be_nil }
      reference = pair.c_step(sql, parameters)
      engine = pair.engine_step(sql, parameters)
      reference.outcome.error.should be_nil
      engine.outcome.error.should be_nil
      SQLiteWriteOracle::Pair.difference(reference, engine, ordered: true).should be_nil
      pair.step(query).should be_nil
    end
  end
end

# A C connection and an engine session, each on a new database in memory.
private def in_memory(& : SQLiteQueryOracle::Connection, Repeated405::Query::Session -> Nil) : Nil
  pager = Repeated405::Pager.open_read_write(Repeated405::MemoryFileSystem.new, ":memory:")
  session = Repeated405::Query::Session.new(Repeated405::Database.new(pager))
  connection = SQLiteQueryOracle::Connection.new(":memory:")
  yield connection, session
ensure
  connection.close if connection
  session.database.close if session
end

describe "SQLite engine: an INSERT that names a column twice, against C SQLite (#405)" do
  describe "the statements of the issue" do
    same "keeps the first value of x", TABLE, "INSERT INTO b(x, y, x) VALUES (1, 2, 3)", "SELECT rowid, * FROM b"
    same "keeps the first value of x beside a rowid", TABLE, "INSERT INTO b(rowid, x, x) VALUES (9, 8, 7)", "SELECT rowid, * FROM b"
    same "keeps the first value of x from a SELECT", ["CREATE TABLE b(x)"] + SOURCE,
      "INSERT INTO b(x, rowid, x) SELECT * FROM a", "SELECT rowid, * FROM b"
  end

  # Every column list of one to four names, for each kind of target, from one
  # VALUES row, two rows and a SELECT. Each slot holds a value of its own, so
  # the stored row tells which slot was read.
  describe "every list of up to four names" do
    {
      {"a table with an INTEGER PRIMARY KEY", ["CREATE TABLE t(a, id INTEGER PRIMARY KEY)"], {"id", "a", "rowid"}, "SELECT id, a FROM t"},
      {"a table with a hidden rowid", ["CREATE TABLE t(a, b)"], {"a", "B", "oid"}, "SELECT rowid, a, b FROM t"},
      {"a WITHOUT ROWID table", ["CREATE TABLE t(id INTEGER PRIMARY KEY, a) WITHOUT ROWID"], {"id", "a", "ID"}, "SELECT id, a FROM t"},
      {"a view", ["CREATE TABLE b(p, q)", "CREATE VIEW t AS SELECT p, q FROM b",
                  "CREATE TRIGGER ti INSTEAD OF INSERT ON t BEGIN INSERT INTO b VALUES (new.p, new.q); END"], {"p", "q", "P"}, "SELECT rowid, p, q FROM b"},
    }.each do |target, setup, names, read|
      it "stores what C stores in #{target}" do
        in_memory do |connection, session|
          both = ->(sql : String) do
            reference = connection.query(sql)
            engine = SQLiteQueryOracle.engine_query(session, sql)
            engine.error.should eq(reference.error), sql
            engine.list_of_rows.should eq(reference.list_of_rows), sql
            reference
          end
          setup.each { |sql| both.call(sql).error.should be_nil }
          cases = 0_u16
          (1_u8..4_u8).each do |width|
            first = (1..width).join(", ")
            second = (11..10 + width).join(", ")
            names.to_a.each_repeated_permutation(width) do |list|
              {"VALUES (#{first})", "VALUES (#{first}), (#{second})", "SELECT #{first}"}.each do |source|
                sql = "INSERT INTO t(#{list.join(", ")}) #{source}"
                both.call("BEGIN")
                error = both.call(sql).error
                # Without a key the WITHOUT ROWID table refuses the row.
                error.should be_nil, sql unless error == "NOT NULL constraint failed: t.id" && !list.any?(&.in?("id", "ID"))
                both.call("SELECT changes()")
                both.call(read).list_of_rows.empty?.should eq(!error.nil?), sql
                both.call("ROLLBACK")
                cases += 1
              end
            end
          end
          cases.should eq(360)
        end
      end
    end
  end

  describe "VALUES and SELECT" do
    same "keeps the first in every row of a compound", TABLE, "INSERT INTO b(x, x) SELECT 1, 2 UNION ALL SELECT 3, 4", "SELECT * FROM b"
    same "keeps the first from the table itself", TABLE, "INSERT INTO b VALUES (1, 2)", "INSERT INTO b(x, x) SELECT y, x FROM b", "SELECT * FROM b"
    same "keeps the first after WITH", TABLE, "WITH c(n) AS (VALUES (5)) INSERT INTO b(x, x) SELECT n, n + 1 FROM c", "SELECT * FROM b"
    same "keeps a first NULL and applies no default", ["CREATE TABLE d(x DEFAULT 4, y DEFAULT 5)"],
      "INSERT INTO d(x, x) VALUES (NULL, 2)", "INSERT INTO d DEFAULT VALUES", "SELECT * FROM d"
    refused "checks NOT NULL on the value it keeps", "NOT NULL constraint failed: n.x", ["CREATE TABLE n(x NOT NULL)"],
      "INSERT INTO n(x, x) VALUES (NULL, 2)"
    refused "refuses an empty list", "near \")\": syntax error", TABLE, "INSERT INTO b() VALUES (1)"
    refused "refuses an unknown name after a repeat", "table b has no column named z", TABLE, "INSERT INTO b(x, x, z) VALUES (1, 2, 3)"
    refused "counts every name against one value too few", "1 values for 2 columns", TABLE, "INSERT INTO b(x, x) VALUES (1)"
    refused "counts every name against one value too many", "3 values for 2 columns", TABLE, "INSERT INTO b(x, x) VALUES (1, 2, 3)"
    refused "counts every name against a SELECT", "1 values for 2 columns", TABLE, "INSERT INTO b(x, x) SELECT 1"
    refused "computes the value a SELECT gives for the later name", "integer overflow", TABLE, "INSERT INTO b(x, x) SELECT 1, #{OVERFLOW}"

    # C skips a value that one VALUES row does not store. The engine computes
    # every value of the row, as it did before #405.
    it "computes the later value of one VALUES row, which C skips" do
      ReplaceDifferential.last_errors(TABLE + ["INSERT INTO b(x, x) VALUES (1, #{OVERFLOW})"]).should eq({nil, "integer overflow"})
    end
  end

  describe "the rowid" do
    same "keeps the last of three names", TABLE, "INSERT INTO b(oid, x, _rowid_, ROWID) VALUES (3, 1, 4, 5)", "SELECT rowid, * FROM b"
    same "assigns a rowid when the last is NULL", KEYED, "INSERT INTO k(id, id) VALUES (5, NULL)", "SELECT * FROM k"
    same "reads no earlier value of the rowid as a number", KEYED, "INSERT INTO k(id, id) VALUES ('zz', 5)", "SELECT * FROM k"
    refused "refuses a last value that is no number", "datatype mismatch", KEYED, "INSERT INTO k(id, id) VALUES (5, 'zz')"
    same "keeps the first value of a column that is itself named rowid", ["CREATE TABLE r(rowid, x)"],
      "INSERT INTO r(rowid, rowid) VALUES (1, 2)", "SELECT _rowid_, * FROM r"
    same "keeps the first value of a PRIMARY KEY that is no rowid", ["CREATE TABLE p(id INT PRIMARY KEY)"],
      "INSERT INTO p(id, id) VALUES (1, 2)", "SELECT rowid, * FROM p"
    same "keeps the first value of an INTEGER PRIMARY KEY DESC column", ["CREATE TABLE p(id INTEGER PRIMARY KEY DESC)"],
      "INSERT INTO p(id, id) VALUES (1, 2)", "SELECT rowid, * FROM p"
    refused "refuses rowid in a WITHOUT ROWID table", "table w has no column named rowid", UNKEYED, "INSERT INTO w(rowid, rowid) VALUES (1, 2)"
  end

  describe "generated columns" do
    generated = ["CREATE TABLE g(s AS (a * 10) STORED, a, v AS (a + 1), c)"]
    same "are computed from the kept value", generated, "INSERT INTO g(a, c, a) VALUES (1, 2, 3)", "SELECT * FROM g"
    refused "are refused after a repeated column", "cannot INSERT into generated column \"v\"", generated, "INSERT INTO g(a, a, v) VALUES (1, 2, 3)"
  end

  describe "UPSERT, RETURNING and REPLACE" do
    same "finds the conflict by the kept value", UNIQUE,
      "INSERT INTO u(a, a, b) VALUES (1, 9, 2) ON CONFLICT(a) DO UPDATE SET b = excluded.b", "SELECT * FROM u"
    same "finds no conflict by the later value", UNIQUE,
      "INSERT INTO u(a, a, b) VALUES (9, 1, 2) ON CONFLICT(a) DO NOTHING", "SELECT * FROM u"
    same "gives excluded the last rowid", KEYED + ["INSERT INTO k VALUES (2, 0)"],
      "INSERT INTO k(id, id, a) VALUES (7, 2, 1) ON CONFLICT DO UPDATE SET a = excluded.id", "SELECT * FROM k"
    same "returns the stored row", KEYED, "INSERT INTO k(a, id, a, id) VALUES (1, 2, 3, 4) RETURNING *", "SELECT *, changes() FROM k"
    same "replaces the row of the kept value", UNIQUE, "REPLACE INTO u(a, a, b) VALUES (1, 9, 2)", "SELECT rowid, * FROM u"
    same "replaces the row of the last rowid", KEYED + ["INSERT INTO k VALUES (2, 0)"],
      "INSERT OR REPLACE INTO k(id, id) VALUES (7, 2)", "SELECT * FROM k"
    refused "refuses the kept value when it is taken", "UNIQUE constraint failed: u.a", UNIQUE, "INSERT INTO u(a, a) VALUES (1, 2)"
  end

  describe "a trigger body" do
    same "keeps the same values",
      TABLE + KEYED + ["CREATE TABLE s(n)",
                       "CREATE TRIGGER r AFTER INSERT ON s BEGIN INSERT INTO b(x, x) VALUES (new.n, new.n + 1); " \
                       "INSERT INTO k(id, a, id, a) SELECT 1, new.n, new.n, 0; END"],
      "INSERT INTO s VALUES (5)", "SELECT * FROM b", "SELECT * FROM k"
  end

  describe "bound parameters" do
    same_bound "keep the first", TABLE, "INSERT INTO b(x, x) VALUES (?, ?)", [1_i64, 2_i64] of ReplaceDifferential::Value, "SELECT * FROM b"
    same_bound "keep the last rowid", KEYED, "INSERT INTO k(id, id) VALUES (?, ?)", [1_i64, 2_i64] of ReplaceDifferential::Value, "SELECT * FROM k"
  end

  # The other statements that can name a column twice keep the last value in C.
  describe "a SET list that names a column twice" do
    same "keeps the last value", TABLE, "INSERT INTO b VALUES (0, 0)", "UPDATE b SET x = 1, x = 2", "SELECT * FROM b"
    same "keeps the last value of a row value", TABLE, "INSERT INTO b VALUES (0, 0)", "UPDATE b SET (x, x) = (1, 2)", "SELECT * FROM b"
    same "keeps the last rowid", KEYED, "INSERT INTO k VALUES (1, 0)", "UPDATE k SET id = 5, rowid = 6", "SELECT * FROM k"
    same "keeps the last value in an UPSERT", UNIQUE, "INSERT INTO u VALUES (1, 5) ON CONFLICT(a) DO UPDATE SET b = 1, b = 2", "SELECT * FROM u"
    same "keeps the last value through a view", VIEW, "INSERT INTO b VALUES (0, 0)", "UPDATE v SET x = 1, x = 2", "SELECT * FROM b"
  end

  describe ".stored_sources" do
    # Each step appends one of three positions, through width five. The rowid
    # is hidden (-1) or an INTEGER PRIMARY KEY (0 or 1).
    it "gives the first slot of a column and the last slot of the rowid, for every list" do
      cases = 0_u16
      (0_u8..5_u8).each do |width|
        [-1, 0, 1].each_repeated_permutation(width) do |positions|
          {-1, 0, 1}.each do |rowid|
            stored = Repeated405::Query::InsertPlan.stored_sources(positions, rowid)
            stored.keys.sort!.should eq(positions.uniq.sort!)
            stored.each do |position, source|
              expected = position == rowid ? positions.rindex(position) : positions.index(position)
              source.should eq(expected), "first of a column, last of the rowid: #{positions}, rowid #{rowid}, position #{position}"
            end
            cases += 1
          end
        end
      end
      cases.should eq(1092)
    end

    it "keeps the first of a column and the last of the rowid" do
      Repeated405::Query::InsertPlan.stored_sources([1, -1, 1, -1], -1).should eq({1 => 0, -1 => 3})
    end

    context "at the boundary: each position once" do
      it "gives every slot" do
        Repeated405::Query::InsertPlan.stored_sources([1, 0], 0).should eq({1 => 0, 0 => 1})
      end
    end

    context "just past the boundary: one position twice" do
      it "leaves the later slot out" do
        stored = Repeated405::Query::InsertPlan.stored_sources([1, 1], -1)
        stored.values.should_not contain(1)
        stored.should eq({1 => 0})
      end
    end
  end

  describe "#write_rows" do
    rows = ->(insert : String) do
      ReplaceDifferential.with_pair do |pair|
        VIEW.each { |sql| pair.step(sql).should be_nil }
        reference = pair.c_step(insert).outcome.error
        engine = pair.engine_step(insert).outcome.error
        engine.should eq(reference)
        read = "SELECT x, y FROM b"
        stored = pair.engine_step(read).outcome.list_of_rows
        stored.should eq(pair.c_step(read).outcome.list_of_rows)
        {engine, stored}
      end
    end

    it "gives NEW the first value" do
      rows.call("INSERT INTO v(y, x, Y) VALUES (1, 2, 3)").should eq({nil, [[2, 1]]})
    end

    context "at the boundary: each column once" do
      it "gives NEW each value" do
        rows.call("INSERT INTO v(y, x) VALUES (1, 2)").should eq({nil, [[2, 1]]})
      end
    end

    context "just past the boundary: more values than names" do
      it "refuses the row" do
        error, stored = rows.call("INSERT INTO v(x, x) VALUES (1, 2, 3)")
        error.should_not be_nil
        error.should eq("3 values for 2 columns")
        stored.should be_empty
      end
    end
  end
end
