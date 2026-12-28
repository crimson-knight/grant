require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

# A SELECT waits between two rows while the same connection writes the
# table it reads. C remembers the key each cursor is on before the write
# (saveAllCursors) and finds it again at the next step, so the SELECT goes
# on with the rows the write left. Each case runs the same steps on C and on
# Grant's engine and compares every row, code and message, and C's
# integrity_check of both files. Each query reads the same tree in both
# engines, so the rows come in one order.
private module PausedRead
  alias Engine = Grant::SQLite3::Engine

  NUMBERS = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<200) "
  SEED    = "PRAGMA page_size=512; PRAGMA foreign_keys=OFF; " \
            "CREATE TABLE t(id INTEGER PRIMARY KEY, b, c); CREATE INDEX tb ON t(b); " \
            "CREATE TABLE w(k TEXT COLLATE NOCASE, a, PRIMARY KEY(k DESC)) WITHOUT ROWID; " \
            "CREATE TABLE o(id INTEGER PRIMARY KEY, v); " \
            "#{NUMBERS}INSERT INTO t SELECT i*2, 'b' || (i*7919%200), zeroblob(30) FROM n; " \
            "#{NUMBERS}INSERT INTO w SELECT CASE i%2 WHEN 0 THEN 'k' ELSE 'K' END || i, i FROM n; " \
            "INSERT INTO o VALUES(1,'one'),(2,'two'),(3,'three')"

  # What the steps gave: each row's columns (NULL as "NULL"), the writes'
  # results, and the code and message the SELECT ended with.
  record Outcome, list_of_rows : Array(String), list_of_writes : Array(String), final_code : Int32, message : String, integrity : String

  # Steps *query* *before* rows, runs *list_of_writes*, one before each of
  # the next steps, and then reads the rest.
  def self.outcome(engine : Symbol, query : String, list_of_writes : Array(String), before : UInt8, prelude : String = "") : Outcome
    directory = File.tempname("grant-paused-read")
    Dir.mkdir_p(directory)
    path = File.join(directory, "test.db")
    code, database = Engine.named(engine).open(path)
    raise "open #{code}" unless code == Engine::OK_CODE
    begin
      {SEED, prelude}.each { |sql| raise "#{sql}: #{database.error_message}" unless database.exec(sql) == Engine::OK_CODE }
      code, statement = database.prepare(query)
      raise "#{query}: #{database.error_message}" unless code == Engine::OK_CODE
      list_of_rows = [] of String
      results = [] of String
      final = Engine::ROW_CODE
      before.times { final = step(statement, list_of_rows) }
      list_of_writes.each do |sql|
        written = database.exec(sql)
        results << "#{written} #{database.error_message unless written == Engine::OK_CODE}"
        final = step(statement, list_of_rows) if final == Engine::ROW_CODE
      end
      while final == Engine::ROW_CODE
        final = step(statement, list_of_rows)
      end
      message = final == Engine::DONE_CODE ? "" : database.error_message
      statement.finalize_statement
      Outcome.new(list_of_rows, results, final, message, integrity(path, database))
    ensure
      database.close
      FileUtils.rm_rf(directory)
    end
  end

  private def self.step(statement : Engine::PreparedStatement, list_of_rows : Array(String)) : Int32
    code = statement.step
    if code == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).join("|") do |index|
        statement.column_type(index).null? ? "NULL" : statement.column_text(index)
      end
    end
    code
  end

  private def self.integrity(path : String, writer : Engine::Database) : String
    writer.exec("ROLLBACK")
    _, reader = Engine.named(:libsqlite3).open(path)
    _, statement = reader.prepare("PRAGMA integrity_check")
    statement.step
    statement.column_text(0)
  ensure
    statement.try &.finalize_statement
    reader.try &.close
  end

  def self.compare(query : String, list_of_writes : Array(String), before : UInt8 = 5_u8, prelude : String = "") : Outcome
    expected = outcome(:libsqlite3, query, list_of_writes, before, prelude)
    actual = outcome(:grant, query, list_of_writes, before, prelude)
    difference(actual, expected).should be_nil
    actual
  end

  # `compare`, for a SELECT that reads to its end.
  def self.compare_to_the_end(query : String, list_of_writes : Array(String), before : UInt8 = 5_u8) : Int32
    compare(query, list_of_writes, before).final_code
  end

  # The first row or result in which Grant's outcome differs from C's.
  private def self.difference(actual : Outcome, expected : Outcome) : String?
    return if actual == expected
    position = (0..expected.list_of_rows.size).find(0) { |index| actual.list_of_rows[index]? != expected.list_of_rows[index]? }
    {actual, expected}.join(" / C: ") do |outcome|
      "row #{position} of #{outcome.list_of_rows.size}: #{outcome.list_of_rows[position]?}, writes #{outcome.list_of_writes}, " \
      "ended #{outcome.final_code} #{outcome.message}, #{outcome.integrity}"
    end
  end

  ROWS     = "SELECT id, b, length(c) FROM t"
  RANGE    = "SELECT id, b, length(c) FROM t WHERE id >= 20 AND id <= 300"
  ENTRIES  = "SELECT b, id FROM t INDEXED BY tb WHERE b > 'b1'"
  THROUGH  = "SELECT b, id, length(c) FROM t INDEXED BY tb WHERE b > 'b1'"
  KEYS     = "SELECT k, a FROM w"
  LIST     = {ROWS, RANGE, ENTRIES, THROUGH}
  EVERYONE = {ROWS, RANGE, ENTRIES, THROUGH, KEYS}
end

describe "a SELECT paused while its connection writes" do
  if SQLiteEngineReferenceLibrary.linked?
    describe "a table cleared" do
      PausedRead::LIST.each do |query|
        it "ends #{query} after the rows already read" do
          PausedRead.compare(query, ["DELETE FROM t"]).list_of_rows.size.should eq(5)
        end

        it "gives #{query} the rows added after the clear" do
          PausedRead.compare(query, ["DELETE FROM t; INSERT INTO t VALUES(150,'zz',2),(200,'q',3)"]).list_of_rows.size.should eq(7)
        end

        it "ends #{query} with secure_delete on" do
          PausedRead.compare(query, ["DELETE FROM t"], prelude: "PRAGMA secure_delete=1").list_of_rows.size.should eq(5)
        end
      end

      it "ends the scan of a WITHOUT ROWID table" do
        PausedRead.compare(PausedRead::KEYS, ["DELETE FROM w"]).list_of_rows.size.should eq(5)
      end

      it "goes on when another table is cleared" do
        PausedRead.compare(PausedRead::ROWS, ["DELETE FROM w"]).list_of_rows.size.should eq(200)
      end

      it "returns every row once after the clear is rolled back" do
        PausedRead::LIST.each do |query|
          untouched = PausedRead.outcome(:grant, query, [] of String, 5_u8).list_of_rows
          PausedRead.compare(query, ["BEGIN; DELETE FROM t; ROLLBACK"]).list_of_rows.should eq(untouched)
          PausedRead.compare(query, ["BEGIN; SAVEPOINT s; DELETE FROM t; ROLLBACK TO s; COMMIT"]).list_of_rows.should eq(untouched)
        end
      end
    end

    describe "an index rebuilt" do
      PausedRead::EVERYONE.each do |query|
        it "returns each row of #{query} once" do
          untouched = PausedRead.outcome(:grant, query, [] of String, 5_u8).list_of_rows
          PausedRead.compare(query, ["REINDEX t"]).list_of_rows.should eq(untouched)
        end
      end
    end

    describe "#restore_row" do
      # The tenth step is on id 20 of the table's order.
      {
        "stays"                              => "DELETE FROM t WHERE id > 1000",
        "goes"                               => "DELETE FROM t WHERE id = 20",
        "goes with the next one"             => "DELETE FROM t WHERE id IN (20, 22)",
        "goes with every later one"          => "DELETE FROM t WHERE id >= 20",
        "goes and a row takes the gap"       => "DELETE FROM t WHERE id = 20; INSERT INTO t VALUES(21, 'b21', 'x')",
        "stays and a row follows it"         => "INSERT INTO t VALUES(21, 'b21', 'x')",
        "stays while its pages split"        => "UPDATE t SET c = zeroblob(400)",
        "stays while its pages merge"        => "DELETE FROM t WHERE id % 8 <> 4",
        "moves to a later key"               => "UPDATE t SET id = 1001, b = 'zzz' WHERE id = 20",
        "goes and comes back"                => "DELETE FROM t WHERE id = 20; INSERT INTO t VALUES(20, 'b20', 'again')",
        "stays while the row before it goes" => "DELETE FROM t WHERE id = 18",
        "stays while the rest of it is new"  => "REPLACE INTO t SELECT id, b, 'new' FROM t",
      }.each do |name, write|
        it "goes on in order when it #{name}" do
          PausedRead::LIST.each { |query| PausedRead.compare_to_the_end(query, [write], 10_u8).should eq(101) }
        end
      end

      it "goes on in a WITHOUT ROWID table's own key order" do
        ["DELETE FROM w WHERE a % 3 = 0", "DELETE FROM w WHERE a > 90", "UPDATE w SET a = hex(zeroblob(150))", "UPDATE w SET a = a - 1",
         "INSERT INTO w VALUES('K95x', 1), ('k94X', 2)"].each { |write| PausedRead.compare_to_the_end(PausedRead::KEYS, [write], 10_u8).should eq(101) }
      end

      # C compares one column past the primary key when it finds the row
      # again: `a` growing makes it another row, a change of `b` does not.
      it "tells a WITHOUT ROWID row by its key and its next column" do
        prelude = "CREATE TABLE x(k TEXT PRIMARY KEY, a, b) WITHOUT ROWID; INSERT INTO x SELECT k, a, a FROM w"
        PausedRead.compare("SELECT k, a, b FROM x", ["UPDATE x SET a = a + 500"], prelude: prelude).list_of_rows.size.should eq(201)
        PausedRead.compare("SELECT k, a, b FROM x", ["UPDATE x SET b = b + 500"], prelude: prelude).list_of_rows.size.should eq(200)
      end

      it "goes on through a write before every step" do
        writes = (0..12).map { |index| "DELETE FROM t WHERE id = #{20 + index * 4}; INSERT INTO t VALUES(#{21 + index * 4}, 'b1#{index}', 'x')" }
        PausedRead::LIST.each { |query| PausedRead.compare_to_the_end(query, writes, 9_u8).should eq(101) }
      end

      context "at the boundary of the first and the last row" do
        it "goes on from the first and ends after the last" do
          PausedRead.compare(PausedRead::ROWS, ["DELETE FROM t WHERE id = 2"], before: 1_u8).list_of_rows.size.should eq(200)
          PausedRead.compare(PausedRead::ROWS, ["DELETE FROM t WHERE id = 400"], before: 200_u8).list_of_rows.size.should eq(200)
          PausedRead.compare(PausedRead::ROWS, ["INSERT INTO t VALUES(401, 'last', 1)"], before: 200_u8).list_of_rows.size.should eq(201)
        end
      end

      context "just past the boundary of the last row" do
        it "stays ended when a row is added" do
          PausedRead.compare(PausedRead::ROWS, ["INSERT INTO t VALUES(401, 'last', 1)"], before: 201_u8).list_of_rows[200]?.should be_nil
        end
      end
    end

    describe "#add_table_source" do
      join = "SELECT o.id, o.v, t.id, t.b, length(t.c) FROM o CROSS JOIN t"
      {
        "the outer row goes"       => "DELETE FROM o WHERE id = 1",
        "the outer row changes"    => "UPDATE o SET v = 'changed'",
        "the outer table is empty" => "DELETE FROM o",
        "the inner table is empty" => "DELETE FROM t",
        "both tables are empty"    => "DELETE FROM o; DELETE FROM t",
        "the inner rows are fewer" => "DELETE FROM t WHERE id > 40",
      }.each do |name, write|
        it "reads the current rows again when #{name}" do
          PausedRead.compare_to_the_end(join, [write]).should eq(101)
        end
      end

      it "keeps a LEFT JOIN's NULL row" do
        query = "SELECT o.id, o.v, t.id, t.b FROM o LEFT JOIN t ON t.id = o.id"
        ["UPDATE o SET v = 'changed'", "DELETE FROM t", "INSERT INTO t VALUES(1, 'now', 1), (3, 'now', 3)"].each do |write|
          PausedRead.compare_to_the_end(query, [write], 1_u8).should eq(101)
          PausedRead.compare_to_the_end(query, [write], 2_u8).should eq(101)
        end
      end

      context "at the boundary of one source" do
        it "goes on in the only table" do
          PausedRead.compare("SELECT v FROM o", ["DELETE FROM o WHERE id = 2"], before: 1_u8).list_of_rows.should eq(["one", "three"])
        end
      end

      context "just past the boundary with no source" do
        it "goes on through the rows of VALUES" do
          list_of_rows = PausedRead.compare("VALUES(1),(2),(3)", ["DELETE FROM t"], before: 1_u8).list_of_rows
          list_of_rows.should eq(["1", "2", "3"])
          list_of_rows[3]?.should be_nil
        end
      end
    end

    describe "a statement run again" do
      it "starts from the first row after a write between two runs" do
        directory = File.tempname("grant-paused-read")
        Dir.mkdir_p(directory)
        begin
          list = {:libsqlite3, :grant}.map do |engine|
            _, database = PausedRead::Engine.named(engine).open(File.join(directory, engine.to_s))
            database.exec(PausedRead::SEED)
            _, statement = database.prepare("SELECT id, (SELECT total(inside.id) FROM t AS inside WHERE inside.id < t.id), length(c) FROM t")
            7.times { statement.step }
            statement.reset
            database.exec("DELETE FROM t WHERE id < 390")
            statement.step
            database.exec("DELETE FROM t WHERE id = 392")
            rows = [statement.column_text(0)]
            while statement.step == PausedRead::Engine::ROW_CODE
              rows << "#{statement.column_text(0)}|#{statement.column_text(1)}"
            end
            statement.finalize_statement
            database.close
            rows
          end
          list[1].should eq(list[0])
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end

    describe "#add_open_read" do
      it "keeps the place of a SELECT that has returned a row" do
        PausedRead.compare(PausedRead::ROWS, ["DELETE FROM t WHERE id < 100"], before: 1_u8).list_of_rows.size.should eq(152)
      end

      context "at the boundary of the first step" do
        it "reads only what a write before it left" do
          PausedRead.compare(PausedRead::ROWS, ["DELETE FROM t WHERE id < 100"], before: 0_u8).list_of_rows.size.should eq(151)
        end
      end

      context "just past the boundary of the last step" do
        it "stays ended after a write" do
          PausedRead.compare("SELECT id, v FROM o", ["INSERT INTO o VALUES(9, 'nine')"], before: 4_u8).list_of_rows[3]?.should be_nil
        end
      end
    end

    describe "#forget_open_read" do
      it "lets a later DROP through" do
        PausedRead.compare("SELECT id, v FROM o", ["DROP TABLE t", "DROP TABLE o"], before: 4_u8).list_of_writes.should eq(["0 ", "0 "])
      end

      context "at the boundary of the step that ends the SELECT" do
        it "drops the table" do
          PausedRead.compare("SELECT id, v FROM o", ["DROP TABLE t"], before: 4_u8).list_of_writes.should eq(["0 "])
        end
      end

      context "just past the boundary, one step earlier" do
        it "refuses the DROP after the last row" do
          list_of_writes = PausedRead.compare("SELECT id, v FROM o", ["DROP TABLE t"], before: 3_u8).list_of_writes
          list_of_writes.should eq(["6 database table is locked"])
          list_of_writes.find(&.starts_with?("0")).should be_nil
        end
      end
    end

    describe "#check_no_other_statement_reads" do
      context "at the boundary of no other statement" do
        it "drops the table a finished SELECT read" do
          PausedRead.compare("SELECT id, v FROM o", ["DROP TABLE o"], before: 4_u8).list_of_writes.should eq(["0 "])
        end
      end

      context "just past the boundary, with one other statement" do
        it "fails to drop a table no SELECT reads" do
          list_of_writes = PausedRead.compare("SELECT id, v FROM o", ["DROP TABLE t"], before: 1_u8).list_of_writes
          list_of_writes.should eq(["6 database table is locked"])
          list_of_writes.find(&.starts_with?("0")).should be_nil
        end
      end

      ["DROP TABLE t", "DROP INDEX tb", "DROP TABLE w"].each do |write|
        it "is refused with SQLITE_LOCKED for #{write}, and the rows go on" do
          outcome = PausedRead.compare(PausedRead::ROWS, [write])
          outcome.list_of_writes.should eq(["6 database table is locked"])
          outcome.list_of_rows.size.should eq(200)
        end
      end

      it "drops a view and a trigger at once" do
        PausedRead.compare(PausedRead::ROWS, ["DROP VIEW v; DROP TRIGGER g"],
          prelude: "CREATE VIEW v AS SELECT 1; CREATE TRIGGER g AFTER INSERT ON o BEGIN SELECT 1; END").list_of_writes.should eq(["0 "])
      end
    end

    describe "a schema change rolled back" do
      {"BEGIN; CREATE TABLE n(x); ROLLBACK", "BEGIN; SAVEPOINT s; CREATE TABLE n(x); ROLLBACK TO s"}.each do |write|
        it "ends the SELECT with SQLITE_ABORT after #{write}" do
          outcome = PausedRead.compare(PausedRead::ROWS, [write])
          outcome.final_code.should eq(4)
          outcome.message.should eq("abort due to ROLLBACK")
        end
      end

      # C remembers that a statement wrote the schema cookie until the
      # transaction ends, including a DROP TABLE that removed a trigger before refusal.
      trigger = "CREATE TRIGGER g AFTER INSERT ON t BEGIN SELECT 1; END"
      {
        "a refused DROP INDEX"                      => {["BEGIN; DROP INDEX tb", "ROLLBACK"], "", 101},
        "a refused DROP INDEX, to a savepoint"      => {["BEGIN; DROP INDEX tb", "SAVEPOINT s; ROLLBACK TO s"], "", 101},
        "a refused DROP TABLE"                      => {["BEGIN; DROP TABLE t", "ROLLBACK"], "", 101},
        "a refused DROP TABLE with a trigger"       => {["BEGIN; DROP TABLE t", "ROLLBACK"], trigger, 4},
        "a change before the savepoint"             => {["BEGIN; CREATE TABLE n(x); SAVEPOINT s; DELETE FROM t; ROLLBACK TO s"], "", 4},
        "a change committed before the transaction" => {["CREATE TABLE n(x); BEGIN; DELETE FROM t; ROLLBACK"], "", 101},
        "a change and INSERT OR ROLLBACK"           => {["BEGIN; CREATE TABLE n(x); INSERT OR ROLLBACK INTO o VALUES(1, 'x')"], "", 4},
        "no change and INSERT OR ROLLBACK"          => {["BEGIN; DELETE FROM t; INSERT OR ROLLBACK INTO o VALUES(1, 'x')"], "", 101},
      }.each do |name, (writes, prelude, code)|
        it "ends the SELECT with #{code} after #{name}" do
          PausedRead.compare(PausedRead::ROWS, writes, prelude: prelude).final_code.should eq(code)
        end
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("reads paused across a write")
  end
end
