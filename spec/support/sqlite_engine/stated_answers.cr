require "spec"
require "./reference_library"
require "./replace_differential"

# Runs statements on C SQLite and on Grant's engine, each on its own file,
# and holds both to the answer the example states: the rows a statement
# returns, or its error. The answer is written from the rule in plain words,
# so neither side is taken as right because the other one agrees with it.
class StatedAnswers
  alias Value = Grant::SQLiteEngine::Value
  alias Rows = Array(Array(Value))

  # At most this many differences are written out; the count holds the rest.
  SHOWN = 12

  # What each difference is, up to `SHOWN` of them.
  getter list_of_differences = [] of String
  # How many answers were compared.
  getter answer_count = 0_u32
  @difference_count = 0_u32
  @subject = ""

  def initialize(@pair : SQLiteWriteOracle::Pair)
  end

  # Registers one example on new files: *setup* runs on both, the block
  # states the answers, and at the end C reads both files alike.
  def self.check(description : String, setup : Array(String) = [] of String, &block : StatedAnswers ->) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      ReplaceDifferential.with_pair do |pair|
        answers = new(pair)
        answers.run(setup)
        block.call(answers)
        answers.report.should eq([] of String)
        answers.answer_count.should be > 0
        pair.file_difference.should be_nil
      end
    end
  end

  # Names what the next answers are about, for a difference's text.
  def about(@subject : String) : Nil
  end

  # Runs statements that return no rows and succeed.
  def run(list_of_statements : Array(String)) : Nil
    list_of_statements.each { |sql| expect(sql, Rows.new) }
  end

  # Runs *sql* on both sides and holds each to *answer*: the rows, or the
  # message it fails with. Rows compare in order, with their storage classes.
  def expect(sql : String, answer : Array | String) : Nil
    @answer_count += 1
    stated = StatedAnswers.text(answer)
    from_c = StatedAnswers.text(@pair.c_step(sql).outcome)
    from_grant = StatedAnswers.text(@pair.engine_step(sql).outcome)
    return if from_c == stated && from_grant == stated
    @difference_count += 1
    return if @list_of_differences.size >= SHOWN
    @list_of_differences << "#{@subject} #{sql}: the rule says #{stated}, C #{from_c}, Grant #{from_grant}"
  end

  # The differences, and how many more there are than the ones written out.
  def report : Array(String)
    return @list_of_differences if @difference_count <= SHOWN
    @list_of_differences + ["#{@difference_count} of #{@answer_count} answers differ"]
  end

  # *answer* as one line that keeps each value's storage class.
  def self.text(answer : Array | String) : String
    return "error: #{answer}" if answer.is_a?(String)
    "[#{answer.join(", ") { |row| SQLiteQueryOracle.row_token(row.map(&.as(Value))) }}]"
  end

  # :ditto:
  def self.text(outcome : SQLiteQueryOracle::Outcome) : String
    text(outcome.error || outcome.list_of_rows)
  end
end
