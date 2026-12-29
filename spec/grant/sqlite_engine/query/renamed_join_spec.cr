require "spec"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/renamed_join_walk"
require "../../../support/sqlite_engine/write_oracle"

# RENAME COLUMN beside USING and NATURAL joins (alter.c, renameColumnJoinCheck),
# over every case of RenamedJoinWalk.
private def expect_no_broken_rule(expected_error : RenamedJoinWalk::Case -> String?, &answer : RenamedJoinWalk::Case -> RenamedJoinWalk::Answer) : Nil
  broken = {} of String => String
  visited = 0_u32
  RenamedJoinWalk.each_case do |facts|
    visited += 1
    begin
      given = answer.call(facts)
      RenamedJoinWalk.broken_by(facts, given, expected_error.call(facts)).each { |rule| broken[rule] ||= "#{facts.list_of_texts("x").join("; ")}\n#{given}" }
    rescue error
      broken["Every statement still runs after the rename"] ||= "#{facts.list_of_texts("x").join("; ")}\n#{error.message}"
    end
  end
  fail broken.map { |rule, example| "#{rule}: #{example}" }.join("\n\n") unless broken.empty?
  visited.should eq(1188_u32)
end

describe "RENAME COLUMN of a joined column" do
  it "keeps every rule in all 1188 combinations" do
    expect_no_broken_rule(->(facts : RenamedJoinWalk::Case) { facts.error_of_grant }) do |facts|
      ColumnRenameWalk.in_grant { |run| facts.answer(&run) }
    end
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "has the rules of C SQLite 3.55.0 in all 1188 combinations" do
      expect_no_broken_rule(->(facts : RenamedJoinWalk::Case) { facts.error_of_c }) do |facts|
        ColumnRenameWalk.in_c { |run| facts.answer(&run) }
      end
    end

    it "gives the same rows after the file is opened again, in Grant and in C" do
      path = File.tempname("renamed-join", ".db")
      begin
        session = SQLiteWriteOracle::Pair.open_session(path)
        ["CREATE TABLE t(k, x)", "CREATE TABLE u(k, x)", "INSERT INTO t VALUES (1, 'a'), (2, 'b')", "INSERT INTO u VALUES (1, 'a'), (3, 'b')",
         "CREATE VIEW v AS WITH c(k, x) AS (SELECT k, x FROM t) SELECT * FROM u JOIN c USING(x)", "CREATE VIEW o AS SELECT t.x FROM t JOIN u USING(k)",
         RenamedJoinWalk::RENAME].each { |sql| session.prepare(sql).step }
        session.database.close
        session = SQLiteWriteOracle::Pair.open_session(path)
        rows = [] of Array(Grant::SQLiteEngine::Value)
        query = session.prepare("SELECT v.k, v.x, z FROM v JOIN o")
        while query.step
          rows << query.row.dup
        end
        session.database.close
        rows.should eq([[1_i64, "a", "a"], [3_i64, "b", "a"]])
        connection = SQLiteQueryOracle::Connection.new(path)
        begin
          connection.query("SELECT v.k, v.x, z FROM v JOIN o").list_of_rows.should eq(rows)
        ensure
          connection.close
        end
      ensure
        File.delete?(path)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("the joins of the rename walk")
  end
end
