require "spec"
require "./replace_differential"

# Examples of what a write that fails, or skips its row, leaves behind: the
# message and every row are stated in the example, and asked of Grant's engine
# and of C SQLite 3.55.0.
module FailedWriteFixture
  REFUSED = "FOREIGN KEY constraint failed"

  # Registers one example. Every statement of *before* and *after* succeeds,
  # *statement* ends with *error*, and each query of *rows* then succeeds and
  # returns exactly the rows beside it, each value written as in SQL.
  def self.check(description : String, before : Array(String), statement : String, error : String?, rows : Hash(String, Array(String)),
                 after : Array(String) = [] of String) : Nil
    it(description) { compare(before, statement, error, rows, after).should eq(rows.sum(0, &.last.size)) }
  end

  # Asks Grant's engine and C whether they behave as `check` describes, and
  # counts the rows it compared for each.
  def self.compare(before : Array(String), statement : String, error : String?, rows : Hash(String, Array(String)),
                   after : Array(String) = [] of String) : Int32
    ReplaceDifferential.with_pair do |pair|
      steps = {"Grant" => ->(sql : String) { pair.engine_step(sql).outcome }}
      steps["C"] = ->(sql : String) { pair.c_step(sql).outcome } if SQLiteEngineReferenceLibrary.linked?
      steps.each do |side, step|
        list_of_errors = (before + [statement] + after).map { |sql| {side, sql, step.call(sql).error} }
        list_of_errors.should eq(before.map { |sql| {side, sql, nil} } + [{side, statement, error}] + after.map { |sql| {side, sql, nil} })
        rows.each do |query, expected|
          outcome = step.call(query)
          {side, query, outcome.error}.should eq({side, query, nil})
          {side, query, outcome.list_of_rows.map(&.join('|') { |value| literal(value) })}.should eq({side, query, expected})
        end
      end
    end
    rows.sum(0, &.last.size)
  end

  # A value as SQL writes it, so that 1, 1.0 and '1' differ.
  private def self.literal(value : ReplaceDifferential::Value) : String
    case value
    when Nil    then "NULL"
    when String then "'#{value}'"
    when Bytes  then "x'#{value.hexstring}'"
    else             value.to_s
    end
  end
end

module FailedWriteFixture
  private def self.recovery_error(action : String, grant : Bool) : String?
    if action == "BEGIN"
      "cannot start a transaction within a transaction" if grant
    elsif !grant
      "cannot commit - no transaction is active"
    end
  end

  # Exercises both recovery paths from a fresh transaction on each engine.
  def self.recovery(description : String, setup : Array(String), statement : String) : Nil
    {"COMMIT", "BEGIN"}.each do |action|
      it "#{description} followed by #{action}" do
        ReplaceDifferential.with_pair do |pair|
          {true, false}.each do |grant|
            next unless grant || SQLiteEngineReferenceLibrary.linked?
            step = ->(sql : String) { grant ? ReplaceDifferential.engine_step(pair, sql) : ReplaceDifferential.c_step(pair, sql) }
            (setup + ["PRAGMA max_page_count = 1", "BEGIN", "INSERT INTO kept VALUES (1)"]).each do |sql|
              {sql, step.call(sql).first.outcome.error}.should eq({sql, nil})
            end
            failed, code = step.call(statement)
            open = grant ? pair.session.in_transaction? : !pair.autocommit?
            {grant, code, failed.outcome.error, open}.should eq({grant, 13, "database or disk is full", grant})
            result, status = step.call(action)
            error = recovery_error(action, grant)
            {status, result.outcome.error}.should eq({error ? 1 : 0, error})
            if action == "BEGIN"
              step.call("INSERT INTO kept VALUES (2)").first.outcome.error.should be_nil unless grant
              step.call("COMMIT").first.outcome.error.should be_nil
            end
            (grant ? pair.session.in_transaction? : !pair.autocommit?).should be_false
            kept = grant ? ["1"] : (action == "BEGIN" ? ["2"] : [] of String)
            {"SELECT a FROM kept" => kept, "SELECT * FROM t ORDER BY id" => ["1|1|1", "2|2|2"],
             "SELECT * FROM s ORDER BY a" => ["1|'abc'", "2|'abd'"], "PRAGMA integrity_check" => ["'ok'"]}.each do |sql, expected|
              outcome = step.call(sql).first.outcome
              outcome.error.should be_nil
              outcome.list_of_rows.map(&.join('|') { |value| literal(value) }).should eq(expected)
            end
          end
        end
      end
    end
  end
end
