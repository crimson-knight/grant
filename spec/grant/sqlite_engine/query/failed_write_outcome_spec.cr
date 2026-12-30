require "spec"
require "../../../support/sqlite_engine/failed_write_fixture"

# What a write that fails, or skips its row, leaves behind (issue 522, #490,
# #382).
describe FailedWriteFixture do
  describe ".compare" do
    before = ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)"]

    it "accepts the rows a write leaves" do
      FailedWriteFixture.compare(before, "INSERT INTO t VALUES (1, NULL), (2, '7'), (3, 7), (4, 7.0), (5, x'07')", nil,
        {"SELECT v FROM t" => ["NULL", "'7'", "7", "7.0", "x'07'"]}).should eq(5)
    end

    context "at the boundary: the table is empty" do
      it "accepts a query without rows" do
        FailedWriteFixture.compare(before, "DELETE FROM t", nil, {"SELECT v FROM t" => [] of String}).should eq(0)
      end
    end

    # Such a query returns no rows either.
    context "just past the boundary: the query that reads the rows fails" do
      it "fails as well" do
        expect_raises(Spec::AssertionFailed, "no such column: gone") do
          FailedWriteFixture.compare(before, "DELETE FROM t", nil, {"SELECT gone FROM t" => [] of String})
        end
      end
    end
  end
end

describe SQLiteQueryOracle::Outcome do
  describe "#list_of_rows" do
    it "is what the query found" do
      ReplaceDifferential.with_pair { |pair| pair.engine_step("SELECT 1, 'a'").outcome.list_of_rows.should eq([[1_i64, "a"]]) }
    end

    context "at the boundary: the query found nothing" do
      it "is empty" do
        ReplaceDifferential.with_pair { |pair| pair.engine_step("SELECT 1 WHERE 0").outcome.list_of_rows.should be_empty }
      end
    end

    context "just past the boundary: the query failed" do
      it "raises, so nobody takes it for an empty table" do
        ReplaceDifferential.with_pair do |pair|
          outcome = pair.engine_step("SELECT 1 FROM gone").outcome
          expect_raises(Exception, "the query failed: no such table: gone") { outcome.list_of_rows }
        end
      end
    end
  end
end

describe "a write that fails or skips its row (issue 522)" do
  on = "PRAGMA foreign_keys = ON"
  refused = FailedWriteFixture::REFUSED
  orphans = "PRAGMA foreign_key_check"

  # fkParentChildEq: the parent key's own type decides.
  describe "when a number in a typeless column refers to a TEXT key" do
    tables = [on, "CREATE TABLE p(k TEXT UNIQUE)", "CREATE TABLE c(x REFERENCES p(k))", "INSERT INTO p VALUES ('1042'), ('7')", "INSERT INTO c VALUES (1042)"]

    FailedWriteFixture.check("a DELETE of every parent is refused", tables, "DELETE FROM p", refused,
      {"SELECT k FROM p ORDER BY k" => ["'1042'", "'7'"], "SELECT x FROM c" => ["1042"], orphans => [] of String})
    FailedWriteFixture.check("at the boundary: a DELETE of that parent alone is refused", tables, "DELETE FROM p WHERE k = '1042'", refused,
      {"SELECT k FROM p ORDER BY k" => ["'1042'", "'7'"], orphans => [] of String})
    FailedWriteFixture.check("just past the boundary: a parent without a child may go", tables, "DELETE FROM p WHERE k = '7'", nil,
      {"SELECT k FROM p" => ["'1042'"], orphans => [] of String})
    FailedWriteFixture.check("a new name for the parent is refused", tables, "UPDATE p SET k = k || 'x'", refused,
      {"SELECT k FROM p ORDER BY k" => ["'1042'", "'7'"], orphans => [] of String})
    FailedWriteFixture.check("a WITHOUT ROWID parent is found the same way",
      [on, "CREATE TABLE p(k TEXT PRIMARY KEY) WITHOUT ROWID", tables[2], tables[3], tables[4]], "DELETE FROM p", refused,
      {"SELECT k FROM p ORDER BY k" => ["'1042'", "'7'"], orphans => [] of String})
    {"CASCADE" => [] of String, "SET NULL" => ["NULL"]}.each do |action, left|
      FailedWriteFixture.check("ON DELETE #{action} reaches the child",
        [on, tables[1], "CREATE TABLE c(x REFERENCES p(k) ON DELETE #{action})", tables[3], tables[4]], "DELETE FROM p", nil,
        {"SELECT k FROM p" => [] of String, "SELECT x FROM c" => left, orphans => [] of String})
    end
  end

  # sqlite3Insert: OP_MustBeInt aborts, so the program and all above it do.
  describe "when a trigger inside a cascade fails and the transaction is committed (#490)" do
    before = ->(value : String) do
      [on, "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id) ON DELETE CASCADE)",
       "CREATE TABLE log(id INTEGER PRIMARY KEY)", "CREATE TRIGGER z BEFORE DELETE ON c WHEN old.id = 2 BEGIN INSERT OR IGNORE INTO log VALUES (#{value}); END",
       "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1, 1), (2, 1), (3, 2)", "BEGIN"]
    end
    everything = {"SELECT id FROM p" => ["1", "2"], "SELECT id, x FROM c" => ["1|1", "2|1", "3|2"], "SELECT id FROM log" => [] of String, orphans => [] of String}

    FailedWriteFixture.check("at the boundary: the trigger's rowid is text, and every row stays", before.call("'abc'"), "DELETE FROM p", "datatype mismatch", everything, ["COMMIT"])
    FailedWriteFixture.check("just past the boundary: its rowid is text that is a number, and every row goes", before.call("'12'"), "DELETE FROM p", nil,
      {"SELECT id FROM p" => [] of String, "SELECT id, x FROM c" => [] of String, "SELECT id FROM log" => ["12"], orphans => [] of String}, ["COMMIT"])
    FailedWriteFixture.check("a DELETE of one parent keeps its first child too", before.call("'abc'"), "DELETE FROM p WHERE id = 1", "datatype mismatch", everything, ["COMMIT"])
    FailedWriteFixture.check("a second DELETE that meets no such child then works", before.call("'abc'") + ["DELETE FROM p WHERE id = 2"], "DELETE FROM p", "datatype mismatch",
      {"SELECT id FROM p" => ["1"], "SELECT id, x FROM c" => ["1|1", "2|1"], orphans => [] of String}, ["COMMIT"])
  end

  # sqlite3GenerateConstraintChecks: the rowid's REPLACE waits for the last key.
  describe "when a key that skips the row comes after a rowid that replaces" do
    tables = ->(action : String) do
      [on, "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT IGNORE, b UNIQUE)", "CREATE TABLE c(x REFERENCES t(id) #{action})",
       "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)", "INSERT INTO c VALUES (1)"]
    end
    both = {"SELECT * FROM t" => ["1|1|1", "2|2|2"], "SELECT x FROM c" => ["1"], orphans => [] of String}

    {"ON DELETE RESTRICT", "ON DELETE CASCADE", "ON DELETE SET NULL", ""}.each do |action|
      {"DO NOTHING", "DO UPDATE SET b = 5"}.each do |clause|
        FailedWriteFixture.check("at the boundary: another row holds a, so the new row is skipped (#{action.presence || "no action"}, #{clause})",
          tables.call(action), "INSERT INTO t VALUES (1, 2, 9) ON CONFLICT(b) #{clause}", nil, both)
      end
    end
    FailedWriteFixture.check("just past the boundary: no row holds a, so the rowid's row must go, and RESTRICT refuses it",
      tables.call("ON DELETE RESTRICT"), "INSERT INTO t VALUES (1, 7, 9) ON CONFLICT(b) DO NOTHING", refused, both)
    FailedWriteFixture.check("the same, and the child goes with ON DELETE CASCADE",
      tables.call("ON DELETE CASCADE"), "INSERT INTO t VALUES (1, 7, 9) ON CONFLICT(b) DO NOTHING", nil,
      {"SELECT * FROM t" => ["1|7|9", "2|2|2"], "SELECT x FROM c" => [] of String, orphans => [] of String})
  end

  # sqlite3VdbeHalt: SQLITE_TOOBIG undoes the statement when it has a journal,
  # and otherwise ends the transaction.
  describe "when a value is too long" do
    before = ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)", "BEGIN", "INSERT INTO t VALUES (1, 'kept')"]
    too_big = "string or blob too big"

    FailedWriteFixture.check("at the boundary: an INSERT of several rows undoes itself alone", before, "INSERT INTO t SELECT 2, zeroblob(1000000001)", too_big,
      {"SELECT id FROM t" => ["1"]}, ["COMMIT"])
    FailedWriteFixture.check("just past the boundary: an INSERT of one row ends the transaction", before, "INSERT INTO t VALUES (2, zeroblob(1000000001))", too_big,
      {"SELECT id FROM t" => [] of String}, ["BEGIN", "COMMIT"])
  end

  # sqlite3CompleteInsertion codes OP_IdxInsert ahead of OP_Insert, which sets
  # the rowid before it looks for room.
  describe "when a new row finds the database full, last_insert_rowid()" do
    before = ->(type : String) { ["CREATE TABLE t(id INTEGER PRIMARY KEY, v#{type})", "INSERT INTO t VALUES (1, 'kept')", "PRAGMA max_page_count = 1"] }
    insert = "INSERT INTO t VALUES (9, zeroblob(20000))"

    FailedWriteFixture.check("at the boundary: names the new row when the table had no room", before.call(""), insert, "database or disk is full",
      {"SELECT last_insert_rowid()" => ["9"], "SELECT id FROM t" => ["1"]})
    FailedWriteFixture.check("just past the boundary: names the row before when an index had no room", before.call(" UNIQUE"), insert, "database or disk is full",
      {"SELECT last_insert_rowid()" => ["1"], "SELECT id FROM t" => ["1"]})
  end

  # sqlite3FkCheck: the immediate keys before the deferred ones, and in each
  # group the one declared last comes first.
  describe "when two parents lack the key" do
    parents = [on, "CREATE TABLE p(x)", "CREATE TABLE q(y)"]
    mismatch = %(foreign key mismatch - "c" referencing "%s")

    FailedWriteFixture.check("at the boundary: both keys are immediate, and the later one is named", parents + ["CREATE TABLE c(a REFERENCES p(x), b REFERENCES q(y))"],
      "INSERT INTO c VALUES (1, 1)", mismatch % "q", {"SELECT * FROM c" => [] of String})
    FailedWriteFixture.check("just past the boundary: the later key is deferred, and the earlier one is named",
      parents + ["CREATE TABLE c(a REFERENCES p(x), b REFERENCES q(y) DEFERRABLE INITIALLY DEFERRED)"],
      "INSERT INTO c VALUES (1, 1)", mismatch % "p", {"SELECT * FROM c" => [] of String})
    FailedWriteFixture.check("both keys are deferred, and the later one is named",
      parents + ["CREATE TABLE c(a REFERENCES p(x) DEFERRABLE INITIALLY DEFERRED, b REFERENCES q(y) DEFERRABLE INITIALLY DEFERRED)"],
      "INSERT INTO c VALUES (1, 1)", mismatch % "q", {"SELECT * FROM c" => [] of String})
  end

  # The trigger's program is compiled after the row was written.
  describe "when a trigger deletes the parents of a SET NULL key" do
    referring = [on, "CREATE TABLE t (a)", "CREATE TABLE c (z REFERENCES p(x) ON DELETE SET NULL)", "CREATE TRIGGER clears AFTER INSERT ON t BEGIN DELETE FROM p; END"]

    FailedWriteFixture.check("at the boundary: the parent has no key, and the row that fired the trigger is gone",
      referring + ["CREATE TABLE p (x)", "BEGIN", "INSERT INTO p VALUES (1)"], "INSERT INTO t VALUES (1)", %(foreign key mismatch - "c" referencing "p"),
      {"SELECT * FROM t" => [] of String, "SELECT * FROM p" => ["1"]}, ["COMMIT"])
  end

  # sqlite3FkRequired: a changed key of a table that refers to itself deletes
  # the old row first, so every key is checked (#386).
  describe "when an UPDATE changes a key of a table that refers to itself" do
    before = [on, "CREATE TABLE t(a INTEGER PRIMARY KEY, b REFERENCES t(a))", "INSERT INTO t VALUES (1, NULL)"]

    FailedWriteFixture.check("at the boundary: the row refers to the key it gives up", before, "UPDATE t SET a = 21, b = 1", refused,
      {"SELECT a, b FROM t" => ["1|NULL"], orphans => [] of String})
    FailedWriteFixture.check("just past the boundary: it refers to the key it takes", before, "UPDATE t SET a = 21, b = 21", nil,
      {"SELECT a, b FROM t" => ["21|21"], orphans => [] of String})
  end
end

describe "Boolean names in a failed UPDATE" do
  oversized = "CASE id WHEN 2 THEN zeroblob(1000000001) ELSE 7 END"
  {"false" => "false", "t.false" => "false", %("false") => "false", "true" => "true"}.each do |term, column|
    before = ["CREATE TABLE t(id INTEGER PRIMARY KEY, #{column} INTEGER, v)",
              "INSERT INTO t VALUES (1,0,1), (2,1,2)", "BEGIN", "INSERT INTO t VALUES (3,0,3)"]
    FailedWriteFixture.check("#{term} names the column and preserves the earlier INSERT", before,
      "UPDATE t SET v = #{oversized} WHERE #{term} OR id = 1", "string or blob too big",
      {"SELECT * FROM t ORDER BY id" => ["1|0|1", "2|1|2", "3|0|3"]}, ["COMMIT"])
  end

  before = ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)", "INSERT INTO t VALUES (1,1),(2,2)", "BEGIN", "INSERT INTO t VALUES (3,3)"]
  FailedWriteFixture.check("false leaves one key when the name is missing", before,
    "UPDATE t SET v = zeroblob(1000000001) WHERE false OR id = 1", "string or blob too big",
    {"SELECT * FROM t ORDER BY id" => ["1|1", "2|2"]}, ["BEGIN", "COMMIT"])
  FailedWriteFixture.check("true admits both keys when the name is missing", before,
    "UPDATE t SET v = #{oversized} WHERE true OR id = 1", "string or blob too big",
    {"SELECT * FROM t ORDER BY id" => ["1|1", "2|2", "3|3"]}, ["COMMIT"])
end

describe "a single VALUES row that exceeds the length limit" do
  before = ["CREATE TABLE t(v)", "BEGIN", "INSERT INTO t VALUES (1)"]
  insert = "INSERT INTO t(v) VALUES (zeroblob(1000000001))"
  FailedWriteFixture.check("RETURNING keeps the transaction", before, "#{insert} RETURNING v", "string or blob too big",
    {"SELECT v FROM t" => ["1"]}, ["COMMIT"])
  FailedWriteFixture.check("the plain INSERT ends the transaction", before, insert, "string or blob too big",
    {"SELECT v FROM t" => [] of String}, ["BEGIN", "COMMIT"])
end
