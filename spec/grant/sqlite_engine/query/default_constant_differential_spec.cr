require "../../../support/sqlite_engine/stated_answers"
require "../../../support/sqlite_engine/default_constant_walk"

private alias Walk = DefaultConstantWalk
private alias Value = Grant::SQLiteEngine::Value

# What *value* becomes when an UPDATE stores it again in a column of *type*: a
# whole REAL turns into an INTEGER where the type prefers one, except -0.0.
private def stored_again(value : Value, type : String) : Value
  return value unless value.is_a?(Float64) && type.in?("NUMERIC", "INTEGER")
  return value if value == 0 && value.sign_bit == -1
  whole = value >= -(2.0 ** 63) && value < 2.0 ** 63 && value.floor == value
  whole ? value.to_i64 : value
end

# The cases of the walk in both engines: the rows older and newer than the
# column, an index over both and an UPDATE that writes them again.
describe "The DEFAULT of an added column, for every literal (#522)" do
  Walk::CASES.group_by(&.type).each do |type, cases|
    StatedAnswers.check "fills the older rows of a #{type} column, and stores the default in newer ones" do |answers|
      cases.each do |a_case|
        default = a_case.list_of_defaults.first
        answers.about("#{type} DEFAULT #{default}:")
        answers.run(["CREATE TABLE t(a)", "INSERT INTO t VALUES (1)"])
        if a_case.constant?
          older = Walk.value(a_case.older)
          answers.run(["ALTER TABLE t ADD COLUMN c #{type} DEFAULT #{default}"])
          answers.expect("SELECT c, typeof(c) FROM t", [[older, Grant::SQLiteEngine::Query::ValueSemantics.type_name(older)]])
          rows = [[older] of Value]
          if a_case.newer.starts_with?('!')
            answers.expect("INSERT INTO t(a) VALUES (2)", a_case.newer.lchop('!'))
          else
            answers.run(["INSERT INTO t(a) VALUES (2)"])
            rows << [Walk.value(a_case.newer)] of Value
          end
          answers.expect("SELECT c FROM t ORDER BY a", rows)
          answers.run(["CREATE INDEX i ON t(c)", "UPDATE t SET a = a + 1"])
          answers.expect("SELECT c FROM t ORDER BY a", rows.map { |row| [stored_again(row[0], type)] of Value })
          answers.expect("PRAGMA integrity_check", [["ok"]])
        else
          answers.expect("ALTER TABLE t ADD COLUMN c #{type} DEFAULT #{default}", a_case.older.lchop('!'))
          answers.expect("SELECT * FROM t", [[1_i64]])
          answers.run(["DELETE FROM t", "ALTER TABLE t ADD COLUMN c #{type} DEFAULT #{default}"])
        end
        answers.run(["DROP TABLE t"])
      end
    end
  end

  StatedAnswers.check "refuses NOT NULL and REFERENCES by the constant's value", ["PRAGMA foreign_keys = ON", "CREATE TABLE t(a)", "INSERT INTO t VALUES (1)"] do |answers|
    ["NULL", "(-NULL)", "(+(-(NULL)))", "(CAST(NULL AS TEXT))"].each do |default|
      answers.expect("ALTER TABLE t ADD COLUMN c NOT NULL DEFAULT #{default}", "Cannot add a NOT NULL column with default value NULL")
      answers.run(["ALTER TABLE t ADD COLUMN c REFERENCES t(a) DEFAULT #{default}", "ALTER TABLE t DROP COLUMN c"])
    end
    ["7", "(-(7))", "(5 IN ())", "active"].each do |default|
      answers.expect("ALTER TABLE t ADD COLUMN c REFERENCES t(a) DEFAULT #{default}", "Cannot add a REFERENCES column with non-NULL default value")
      answers.run(["ALTER TABLE t ADD COLUMN c NOT NULL DEFAULT #{default}", "ALTER TABLE t DROP COLUMN c"])
    end
  end

  StatedAnswers.check "checks a STRICT column's constant against its type", ["CREATE TABLE t(a INT) STRICT", "INSERT INTO t VALUES (1)"] do |answers|
    answers.expect("ALTER TABLE t ADD COLUMN c INT DEFAULT (-(7.5))", "type mismatch on DEFAULT")
    answers.expect("ALTER TABLE t ADD COLUMN c TEXT DEFAULT (CAST('a' AS BLOB))", "type mismatch on DEFAULT")
    answers.run(["ALTER TABLE t ADD COLUMN c INT DEFAULT (-(-('7')))", "ALTER TABLE t ADD COLUMN d ANY DEFAULT (+('7'))"])
    answers.expect("SELECT c, d FROM t", [[7_i64, "7"]])
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "gives older rows the same value after reopening, in files that C wrote and that Grant wrote" do
      ReplaceDifferential.with_pair do |pair|
        ["CREATE TABLE t(a)", "INSERT INTO t VALUES (1)", "ALTER TABLE t ADD COLUMN b DEFAULT (-(7))", "ALTER TABLE t ADD COLUMN c TEXT DEFAULT (-(-(1.50)))"].each do |sql|
          pair.step(sql).should be_nil
        end
        pair.file_difference.should be_nil
        pair.copy_c_file_to_engine
        pair.engine_step("SELECT a, b, c FROM t").outcome.list_of_rows.should eq([[1_i64, -7_i64, "1.5"] of Value])
      end
    end

    # Only a schema edited by hand can hold rows older than such a column.
    it "reads NULL in rows older than a column whose DEFAULT is no constant" do
      ReplaceDifferential.with_pair do |pair|
        ["CREATE TABLE t(a)", "INSERT INTO t VALUES (1)", "PRAGMA writable_schema = ON",
         "UPDATE sqlite_schema SET sql = 'CREATE TABLE t(a, b DEFAULT (1 + 1), c DEFAULT 7)' WHERE name = 't'",
         "PRAGMA writable_schema = RESET"].each { |sql| pair.c_step(sql).outcome.error.should be_nil }
        pair.copy_c_file_to_engine
        rows = [[1_i64, nil, 7_i64] of Value]
        pair.c_step("SELECT * FROM t").outcome.list_of_rows.should eq(rows)
        pair.engine_step("SELECT * FROM t").outcome.list_of_rows.should eq(rows)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("the older rows of files that C wrote")
  end
end
