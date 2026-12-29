require "spec"
require "../../../support/sqlite_engine/replace_differential"

# SQLite's own tests of REPLACE whose triggers write the table, ported from
# the public domain Tcl suite of release 3.51.0 (#371). Each example is named
# after the case it ports and checks the result the .test file writes as well
# as C's own.
#
# Source: https://www.sqlite.org/2025/sqlite-src-3510000.zip, sha256
# 5330719b8b80bf563991ff7a373052943f5357aae76cd1f3367eab845d3a75b7. Its
# manifest without its last line, which says to remove it, has the SHA3-256
# sqlite.org publishes as 3.51.0's check-in,
# fb2c931ae597f8d00a37574ff67aeed3eced4e5547f9120744ae4bfa8e74527b, and gives
# these files' SHA3-256:
#   test/insert.test    97cfb30b83ca1622b9422a1e4c4831b4cb767cf5d654660945036d1e72067e70
#   test/conflict3.test 81865d9599609aca394fb3b9cd5f561d4729ea5b176bece3644f6ecb540f88ac
module ReplaceSQLiteSuiteFixture
  alias Value = Grant::SQLiteEngine::Value

  # One case: its SQL and the rows (flattened and as text, NULL empty, as
  # Tcl's db eval returns them) or the error the .test file expects. An
  # integrity_check case has no SQL.
  record Case, number : String, sql : String?, list_of_values : Array(String), error : String? = nil

  def self.returns(number : String, values : String, sql : String) : Case
    Case.new(number, sql, values.split.map { |value| value == "{}" ? "" : value })
  end

  def self.fails(number : String, error : String, sql : String) : Case
    Case.new(number, sql, [] of String, error)
  end

  def self.integrity(number : String) : Case
    Case.new(number, nil, [] of String)
  end

  # insert.test, from the "sqlite3 db :memory:" before insert-16.1.
  # insert-16.6 ends with a stray "2" after its last statement, which Tcl
  # never reaches because that statement fails; it is left out.
  INSERT = [
    fails("insert-16.1", "UNIQUE constraint failed: t0.c0", <<-SQL),
      PRAGMA recursive_triggers = true;
      CREATE TABLE t0(c0,c1);
      CREATE UNIQUE INDEX i0 ON t0(c0);
      INSERT INTO t0(c0,c1) VALUES(123,1);
      CREATE TRIGGER tr0 AFTER DELETE ON t0
      BEGIN
        INSERT INTO t0 VALUES(123,2);
      END;
      REPLACE INTO t0(c0,c1) VALUES(123,3);
      SQL
    returns("insert-16.2", "123 1", "SELECT * FROM t0;"),
    integrity("insert-16.3"),
    fails("insert-16.4", "UNIQUE constraint failed: t1.a", <<-SQL),
      CREATE TABLE t1(a INTEGER PRIMARY KEY, b);
      CREATE INDEX t1b ON t1(b);
      INSERT INTO t1 VALUES(1, 'one');
      CREATE TRIGGER tr3 AFTER DELETE ON t1 BEGIN
        INSERT INTO t1 VALUES(1, 'three');
      END;
      REPLACE INTO t1 VALUES(1, 'two');
      SQL
    integrity("insert-16.5"),
    fails("insert-16.6", "UNIQUE constraint failed: p1.b", <<-SQL),
      PRAGMA foreign_keys = 1;
      CREATE TABLE p1(a, b UNIQUE);
      CREATE TABLE c1(c, d REFERENCES p1(b) ON DELETE CASCADE);
      CREATE TRIGGER tr6 AFTER DELETE ON c1 BEGIN
        INSERT INTO p1 VALUES(4, 1);
      END;
      INSERT INTO p1 VALUES(1, 1);
      INSERT INTO c1 VALUES(2, 1);
      REPLACE INTO p1 VALUES(3, 1);
      SQL
    integrity("insert-16.7"),
    fails("insert-17.1", "UNIQUE constraint failed: t0.rowid", <<-SQL),
      PRAGMA temp.recursive_triggers = true;
      DROP TABLE IF EXISTS t0;
      CREATE TABLE t0(aa, bb);
      CREATE UNIQUE INDEX t0bb ON t0(bb);
      CREATE TRIGGER "r17.1" BEFORE DELETE ON t0
        BEGIN INSERT INTO t0(aa,bb) VALUES(99,1);
      END;
      INSERT INTO t0(aa,bb) VALUES(10,20);
      REPLACE INTO t0(aa,bb) VALUES(30,20);
      SQL
    integrity("insert-17.2"),
    fails("insert-17.3", "UNIQUE constraint failed: t1.c", <<-SQL),
      DROP TABLE IF EXISTS t1;
      CREATE TABLE t1(a, b UNIQUE, c UNIQUE);
      INSERT INTO t1(a,b,c) VALUES(1,1,1),(2,2,2),(3,3,3),(4,4,4);
      CREATE TRIGGER "r17.3" AFTER DELETE ON t1 WHEN OLD.c<>3 BEGIN
        INSERT INTO t1(rowid,a,b,c) VALUES(100,100,100,3);
      END;
      REPLACE INTO t1(rowid,a,b,c) VALUES(200,1,2,3);
      SQL
    integrity("insert-17.4"),
    returns("insert-17.5", "2 2 x 4 3 x", <<-SQL),
      CREATE TABLE t2(a INTEGER PRIMARY KEY, b);
      CREATE UNIQUE INDEX t2b ON t2(b);
      INSERT INTO t2(a,b) VALUES(1,1),(2,2),(3,3),(4,4);
      CREATE TABLE fire(x);
      CREATE TRIGGER t2r1 AFTER DELETE ON t2 BEGIN
        INSERT INTO fire VALUES(old.a);
      END;
      UPDATE OR REPLACE t2 SET a=4, b=3 WHERE a=1;
      SELECT *, 'x' FROM t2 ORDER BY a;
      SQL
    returns("insert-17.6", "3 4", "SELECT x FROM fire ORDER BY x;"),
    returns("insert-17.7", "1 3 x 2 2 x 4 4 x", <<-SQL),
      DELETE FROM t2;
      DELETE FROM fire;
      INSERT INTO t2(a,b) VALUES(1,1),(2,2),(3,3),(4,4);
      UPDATE OR REPLACE t2 SET a=1, b=3 WHERE a=1;
      SELECT *, 'x' FROM t2 ORDER BY a;
      SQL
    returns("insert-17.8", "3", "SELECT x FROM fire ORDER BY x;"),
    returns("insert-17.10", "", <<-SQL),
      CREATE TABLE t3(a INTEGER PRIMARY KEY, b INT, c INT, d INT);
      CREATE UNIQUE INDEX t3bpi ON t3(b) WHERE c<=d;
      CREATE UNIQUE INDEX t3d ON t3(d);
      INSERT INTO t3(a,b,c,d) VALUES(1,1,1,1),(2,1,3,2),(3,4,5,6);
      CREATE TRIGGER t3r1 AFTER DELETE ON t3 BEGIN
        SELECT 'hi';
      END;
      REPLACE INTO t3(a,b,c,d) VALUES(4,4,8,9);
      SQL
    returns("insert-17.11", "1 1 1 1 x 2 1 3 2 x 4 4 8 9 x", "SELECT *, 'x' FROM t3 ORDER BY a;"),
    returns("insert-17.12", "1 1 1 1 x 4 4 8 9 x 5 1 11 2 x", <<-SQL),
      REPLACE INTO t3(a,b,c,d) VALUES(5,1,11,2);
      SELECT *, 'x' FROM t3 ORDER BY a;
      SQL
    returns("insert-17.13", "", <<-SQL),
      DELETE FROM t3;
      INSERT INTO t3(a,b,c,d) VALUES(1,1,1,1),(2,1,3,2),(3,4,5,6);
      DROP TRIGGER t3r1;
      CREATE TRIGGER t3r1 AFTER DELETE ON t3 BEGIN
        INSERT INTO t3(b,c,d) VALUES(old.b,old.c,old.d);
      END;
      SQL
    fails("insert-17.14", "UNIQUE constraint failed: t3.b", "REPLACE INTO t3(a,b,c,d) VALUES(4,4,8,9);"),
    fails("insert-17.15", "UNIQUE constraint failed: t3.d", "REPLACE INTO t3(a,b,c,d) VALUES(5,1,11,2);"),
  ]

  # conflict3.test, from the reset_db before 13.1.0.
  CONFLICT3 = [
    returns("conflict3-13.1.0", "", <<-SQL),
      PRAGMA recursive_triggers = true;
      CREATE TABLE t0 (c0 UNIQUE, c1 UNIQUE);
      CREATE TRIGGER tr0 AFTER DELETE ON t0 BEGIN
        DELETE FROM t0;
      END;
      INSERT INTO t0 VALUES(1, NULL);
      INSERT INTO t0 VALUES(0, NULL);
      SQL
    fails("conflict3-13.1.1", "constraint failed", "UPDATE OR REPLACE t0 SET c1 = 1;"),
    integrity("conflict3-13.1.2"),
    returns("conflict3-13.1.3", "1 {} 0 {}", "SELECT * FROM t0"),
    returns("conflict3-13.2.0", "", <<-SQL),
      CREATE TABLE t2 (a PRIMARY KEY, b UNIQUE, c UNIQUE) WITHOUT ROWID;
      CREATE TRIGGER tr3 AFTER DELETE ON t2 BEGIN
        DELETE FROM t2;
      END;
      INSERT INTO t2 VALUES(1, 1, 1);
      INSERT INTO t2 VALUES(2, 2, 2);
      SQL
    fails("conflict3-13.2.1", "constraint failed", "UPDATE OR REPLACE t2 SET c = 0;"),
    integrity("conflict3-13.2.2"),
    returns("conflict3-13.2.3", "1 1 1 2 2 2", "SELECT * FROM t2"),
    returns("conflict3-13.3.0", "", <<-SQL),
      CREATE TABLE t1(a, b);
      CREATE TABLE log(x);
      CREATE INDEX i1 ON t1(a);
      INSERT INTO t1 VALUES(1, 2);
      CREATE TRIGGER tb BEFORE UPDATE ON t1 BEGIN
        DELETE FROM t1;
      END;
      CREATE TRIGGER ta AFTER UPDATE ON t1 BEGIN
        INSERT INTO log VALUES('fired!');
      END;
      UPDATE t1 SET b=3;
      SQL
    returns("conflict3-13.3.1", "", "SELECT * FROM t1;"),
    returns("conflict3-13.3.2", "", "SELECT * FROM log;"),
  ]

  # Runs *list* in order on one pair of files, as the .test file does, and
  # returns the first case whose result is neither C's nor the one written
  # there, or that leaves the files unequal or the engine's refused by C's
  # integrity_check; nil when all hold. The last case is the one the example
  # is named after.
  def self.first_failure(list : Array(Case)) : String?
    ReplaceDifferential.with_pair do |pair|
      list.each do |suite_case|
        sql = suite_case.sql
        found = statement_failure(pair, suite_case, sql) if sql
        found ||= pair.file_difference
        return "#{suite_case.number}: #{found}" if found
      end
      nil
    end
  end

  # Runs *sql* up to its first error, as db eval does.
  private def self.statement_failure(pair : SQLiteWriteOracle::Pair, suite_case : Case, sql : String) : String?
    values = [] of String
    error = nil.as(String?)
    SQLiteSQLOracle.split_statements(sql).each do |statement|
      next if statement.strip.empty? || error
      expected, expected_code = ReplaceDifferential.c_step(pair, statement)
      actual, actual_code = ReplaceDifferential.engine_step(pair, statement)
      found = SQLiteWriteOracle::Pair.difference(expected, actual, ordered: true)
      return "#{statement.strip}: #{found}" if found
      return "#{statement.strip}: result code C #{expected_code}, engine #{actual_code}" if expected_code != actual_code
      error = actual.outcome.error
      actual.outcome.list_of_rows.each { |row| values.concat(row.map(&.to_s)) } unless error
    end
    return "error #{error.inspect}, the .test file has #{suite_case.error.inspect}" if error != suite_case.error
    "rows #{values}, the .test file has #{suite_case.list_of_values}" if error.nil? && values != suite_case.list_of_values
  end
end

describe "REPLACE in SQLite's own test suite, release 3.51.0 (#352)" do
  {ReplaceSQLiteSuiteFixture::INSERT, ReplaceSQLiteSuiteFixture::CONFLICT3}.each do |list|
    list.each_with_index do |suite_case, position|
      if SQLiteEngineReferenceLibrary.linked?
        it suite_case.number do
          ReplaceSQLiteSuiteFixture.first_failure(list[0..position]).should be_nil
        end
      else
        pending SQLiteEngineReferenceLibrary.pending_reason(suite_case.number)
      end
    end
  end
end
