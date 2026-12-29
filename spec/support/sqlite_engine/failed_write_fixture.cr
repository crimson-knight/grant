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
