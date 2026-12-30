require "spec"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/column_rename_walk"

# The rules of ALTER TABLE ... RENAME COLUMN, checked over every case of
# ColumnRenameWalk. The move is the rename and the way back.
private module ColumnRenameRules
  alias Case = ColumnRenameWalk::Case
  alias Answer = ColumnRenameWalk::Answer

  # The rules, in words, that *answer* breaks for *facts*.
  def self.broken_by(facts : Case, answer : Answer) : Array(String)
    return broken_by_a_refusal(facts, answer) if facts.place.refused || answer.error
    list_of_rules = [] of String
    renamed = answer.list_of_renamed_texts == facts.list_of_renamed_texts
    if facts.owner.renamed?
      list_of_rules << "Every place that means the column gets the new name" unless renamed
    else
      list_of_rules << "Every place that means something else keeps its name" unless renamed
    end
    list_of_rules << "Renaming back gives the first text" unless answer.list_of_returned_texts == facts.list_of_returned_texts
    list_of_rules << "Views read and triggers write the same rows as before" unless answer.list_of_readings.uniq.size == 1
    list_of_rules
  end

  private def self.broken_by_a_refusal(facts : Case, answer : Answer) : Array(String)
    return ["Only a name the engine does not read stops the rename"] unless facts.place.refused
    message = "unsupported SQL: RENAME COLUMN email, named at byte "
    refused = answer.error.try(&.starts_with?(message)) && answer.error.try(&.ends_with?(" in view x"))
    return ["A name the engine does not read stops the rename and leaves the catalog"] unless refused && answer.list_of_renamed_texts.empty?
    answer.list_of_readings.uniq.size == 1 ? [] of String : ["Views read and triggers write the same rows as before"]
  end
end

describe "SQLite column rename rules" do
  it "finds no counterexample in all 1938 combinations" do
    broken = {} of String => String
    visited = 0_u32
    ColumnRenameWalk.each_case do |facts|
      visited += 1
      begin
        answer = ColumnRenameWalk.in_grant { |run| facts.answer(&run) }
        ColumnRenameRules.broken_by(facts, answer).each { |rule| broken[rule] ||= "#{facts.list_of_statements.last}\n#{answer}" }
      rescue error
        broken["Every statement still runs after the rename"] ||= "#{facts.list_of_statements.last}\n#{error.message}"
      end
    end
    fail broken.map { |rule, example| "#{rule}: #{example}" }.join("\n\n") unless broken.empty?
    visited.should eq(1938_u32)
  end
end
