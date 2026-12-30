require "../../../support/sqlite_engine/compound_stream_walk"
require "../../../support/sqlite_engine/stated_answers"

private alias Q = Grant::SQLiteEngine::Query

describe Q::CompoundProducer do
  it "opens each SELECT of a UNION ALL when its first row is asked for, and gives every row once" do
    session = JournalFlags::Engine.new([] of String).session
    faults, case_count = CompoundStreamWalk.list_of_faults(session.frame_without_parameters)
    faults.should eq([] of String)
    # Two or three of six SELECTs, with every number of rows up to one past all.
    case_count.should eq(1_224)
  ensure
    session.try &.database.close
  end

  StatedAnswers.check "a SELECT that LIMIT never reaches does not run", [
    "CREATE TABLE a(x)", "INSERT INTO a VALUES (1), (2)",
    "CREATE TABLE empty(x)",
  ] do |answers|
    overflow = "SELECT abs(-9223372036854775808)"
    list = "SELECT x FROM a UNION ALL SELECT x FROM empty UNION ALL SELECT x + 10 FROM a UNION ALL #{overflow}"
    one = [1_i64] of Grant::SQLiteEngine::Value
    two = [2_i64] of Grant::SQLiteEngine::Value
    eleven = [11_i64] of Grant::SQLiteEngine::Value
    twelve = [12_i64] of Grant::SQLiteEngine::Value
    answers.expect("#{list} LIMIT 0", StatedAnswers::Rows.new)
    answers.expect("#{list} LIMIT 1", [one])
    answers.expect("#{list} LIMIT 3", [one, two, eleven])
    answers.expect("#{list} LIMIT 4", [one, two, eleven, twelve])
    answers.expect("#{list} LIMIT 5", "integer overflow")
    answers.expect(list, "integer overflow")
    # One LIMIT 1 reads the same list again for each outer row.
    answers.expect("SELECT (SELECT x FROM a WHERE a.x > o.x UNION ALL SELECT o.x * 10 UNION ALL #{overflow} LIMIT 1) FROM a AS o",
      [two, [20_i64] of Grant::SQLiteEngine::Value])
    answers.expect("SELECT count(*) FROM a AS o WHERE EXISTS (SELECT 1 FROM empty UNION ALL SELECT 1 UNION ALL #{overflow})", [two])
  end
end
