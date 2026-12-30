require "../../../support/sqlite_engine/stated_answers"
require "../../../support/sqlite_engine/rowid_value_walk"

# Each way a statement looks for or writes a rowid, with every value of
# support/sqlite_engine/rowid_value_walk.cr.
private module RowidValueTables
  MISMATCH = "datatype mismatch"
  REFUSED  = "FOREIGN KEY constraint failed"

  ROWS  = "INSERT INTO t(id) VALUES #{RowidValueWalk::ROWIDS.join(", ") { |rowid| "(#{rowid})" }}"
  SETUP = ["PRAGMA foreign_keys = ON", "CREATE TABLE t (id INTEGER PRIMARY KEY, b DEFAULT 'old')", ROWS,
           "CREATE TABLE child (up REFERENCES t(id))", "CREATE TABLE self (id INTEGER PRIMARY KEY, up REFERENCES self(id))",
           "CREATE TABLE w (id INTEGER PRIMARY KEY, b)", "CREATE TABLE plain (b)", "CREATE TABLE v (k)",
           "CREATE TABLE strict_table (id INTEGER PRIMARY KEY, b ANY) STRICT",
           "CREATE TABLE seen (id)", "CREATE TABLE watched (id INTEGER PRIMARY KEY)",
           "CREATE TRIGGER watch BEFORE INSERT ON watched BEGIN INSERT INTO seen VALUES (NEW.id); END"]

  def self.each(answers : StatedAnswers, & : RowidValueWalk::Case, String ->) : Nil
    RowidValueWalk::CASES.each do |test_case|
      answers.about(test_case.to_s)
      yield test_case, test_case.literal
    end
  end

  def self.row(rowid : Int64?) : Array(Array(Int64))
    rowid ? [[rowid]] : [] of Array(Int64)
  end

  # Writes with *sql*, reads the rowid back with *read* and undoes both.
  def self.written(answers : StatedAnswers, sql : String, read : String, rowid : Int64?) : Nil
    answers.run(["BEGIN"])
    answers.expect(sql, rowid ? [] of Array(Int64) : MISMATCH)
    answers.expect(read, row(rowid)) if rowid
    answers.run(["ROLLBACK"])
  end
end

private alias Tables = RowidValueTables

describe "A value as a rowid, next to C SQLite" do
  StatedAnswers.check "finds the row in every lookup", Tables::SETUP do |answers|
    Tables.each(answers) do |test_case, literal|
      found = Tables.row(test_case.sought)
      answers.expect("SELECT id FROM t WHERE id = #{literal}", found)
      answers.expect("SELECT id FROM t WHERE id IN (#{literal}, 7)", found)
      answers.expect("SELECT id FROM t WHERE id IN (SELECT #{literal})", found)
      answers.expect("SELECT count(*) FROM t WHERE rowid = #{literal}", [[found.size.to_i64]])
      answers.run(["DELETE FROM v", "INSERT INTO v VALUES (#{literal})"])
      answers.expect("SELECT t.id FROM v JOIN t ON t.id = v.k", found)
      answers.run(["BEGIN", "UPDATE t SET b = 'new' WHERE id = #{literal}"])
      answers.expect("SELECT id FROM t WHERE b = 'new'", found)
      answers.run(["ROLLBACK"])
    end
  end

  StatedAnswers.check "writes the row in every INSERT and UPDATE", Tables::SETUP do |answers|
    Tables.each(answers) do |test_case, literal|
      # NULL asks an INSERT for a new rowid.
      next if test_case.value.nil?
      rowid = test_case.written
      Tables.written(answers, "INSERT INTO w VALUES (#{literal}, 1)", "SELECT id FROM w", rowid)
      Tables.written(answers, "REPLACE INTO w VALUES (#{literal}, 1)", "SELECT id FROM w", rowid)
      Tables.written(answers, "INSERT INTO w VALUES (#{literal}, 1) ON CONFLICT(id) DO UPDATE SET b = 2", "SELECT id FROM w", rowid)
      Tables.written(answers, "INSERT INTO w SELECT #{literal}, 1", "SELECT id FROM w", rowid)
      Tables.written(answers, "INSERT INTO plain(rowid, b) VALUES (#{literal}, 1)", "SELECT rowid FROM plain", rowid)
      Tables.written(answers, "INSERT INTO strict_table VALUES (#{literal}, 1)", "SELECT id FROM strict_table", rowid)
      Tables.written(answers, "INSERT INTO watched VALUES (#{literal})", "SELECT seen.id FROM seen JOIN watched ON seen.id IS watched.id", rowid)
    end
    answers.run(["INSERT INTO w VALUES (77, 1)", "INSERT INTO plain(rowid, b) VALUES (77, 1)"])
    Tables.each(answers) do |test_case, literal|
      Tables.written(answers, "UPDATE w SET id = #{literal}", "SELECT id FROM w", test_case.written)
      Tables.written(answers, "UPDATE plain SET rowid = #{literal}", "SELECT rowid FROM plain", test_case.written)
    end
  end

  StatedAnswers.check "finds the parent row of a foreign key, the row itself included", Tables::SETUP do |answers|
    Tables.each(answers) do |test_case, literal|
      rowid = test_case.written
      accepted = rowid || test_case.value.nil?
      answers.expect("INSERT INTO child VALUES (#{literal})", accepted ? [] of Array(Int64) : Tables::REFUSED)
      own = rowid || test_case.sought || 1_i64
      answers.run(["DELETE FROM self"])
      answers.expect("INSERT INTO self VALUES (#{own}, #{literal})", accepted ? [] of Array(Int64) : Tables::REFUSED)
    end
  end

  StatedAnswers.check "reads LIMIT and OFFSET as it writes a rowid", Tables::SETUP do |answers|
    Tables.each(answers) do |test_case, literal|
      count = test_case.written
      # A negative LIMIT is none, and a negative OFFSET is 0.
      answers.expect("SELECT 1 LIMIT #{literal}", count ? (count == 0 ? [] of Array(Int64) : [[1_i64]]) : Tables::MISMATCH)
      answers.expect("SELECT 1 LIMIT 1 OFFSET #{literal}", count ? (count > 0 ? [] of Array(Int64) : [[1_i64]]) : Tables::MISMATCH)
      answers.expect("SELECT 1 UNION ALL SELECT 2 LIMIT #{literal}", count ? [[1_i64], [2_i64]].first(count < 0 ? 2 : count.clamp(0, 2).to_i32) : Tables::MISMATCH)
    end
  end
end

# The writer that takes no SQL gives a row the same rowid.
describe Grant::SQLiteEngine::Database do
  {"", " STRICT"}.each do |table_option|
    it "inserts and moves a row to the rowid its INTEGER PRIMARY KEY names#{table_option}" do
      path = File.tempname("grant-rowid", ".db")
      database = Grant::SQLiteEngine::Database.open(path, read_write: true)
      begin
        database.create_table("CREATE TABLE t (id INTEGER PRIMARY KEY, b ANY)#{table_option}")
        RowidValueWalk::CASES.each do |test_case|
          next if test_case.value.nil?
          values = [test_case.value, 1_i64] of Grant::SQLiteEngine::Value
          database.insert("t", 77_i64, [nil, 1_i64] of Grant::SQLiteEngine::Value)
          if rowid = test_case.written
            database.update("t", 77_i64, values).should be_true
            database.delete("t", rowid).should be_true
            database.insert("t", nil, values).should eq(rowid)
            database.delete("t", rowid).should be_true
          else
            expect_raises(Grant::SQLiteEngine::ConstraintViolation, "datatype mismatch") { database.insert("t", nil, values) }
            expect_raises(Grant::SQLiteEngine::ConstraintViolation, "datatype mismatch") { database.update("t", 77_i64, values) }
            database.delete("t", 77_i64).should be_true
          end
        end
      ensure
        database.close
        File.delete?(path)
      end
    end
  end
end
