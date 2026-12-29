require "spec"
require "../../../support/sqlite_engine/joined_text_walk"
require "../../../support/sqlite_engine/journal_flags"
require "../../../support/sqlite_engine/query_oracle"
require "../../../support/sqlite_engine/stated_answers"

private alias JoinedText = Grant::SQLiteEngine::Query::JoinedText
private alias SQLError = Grant::SQLiteEngine::SQLError
private alias Value = Grant::SQLiteEngine::Value

private def join(arguments : Array(Value), separator : String = "") : String
  JoinedText.of(arguments, separator, JoinedTextWalk::LIMIT)
end

private def refuse(arguments : Array(Value), separator : String = "") : Nil
  error = expect_raises(SQLError, /\Astring or blob too big\z/) { join(arguments, separator) }
  error.result_code.should eq(SQLError::TOO_BIG)
end

# *value* as a SQL literal.
private def literal(value : Value) : String
  case value
  when Nil    then "NULL"
  when Bytes  then "x'#{value.hexstring}'"
  when String then "'#{value}'"
  else             value.to_s
  end
end

describe Grant::SQLiteEngine::Query::JoinedText do
  it "gives or refuses every joined text at a limit of 30 bytes" do
    count = 0_u32
    JoinedTextWalk.each_call { count += 1 }
    count.should eq(7770)
    JoinedTextWalk.list_of_faults.should eq([] of String)
  end

  # A rule that is left out has to change an answer, or it proves nothing.
  JoinedText::Rules.values.each do |rule|
    it "gives a wrong answer without the rule: #{rule.sentence}" do
      faults = JoinedTextWalk.list_of_faults(without: rule)
      faults.should_not be_empty
      faults.each(&.should(start_with("Without \"#{rule.sentence}\" ")))
    end
  end

  it "answers as C SQLite does with its length limit at 30 bytes" do
    next pending!("needs the C SQLite 3.55.0 reference") unless SQLiteEngineReferenceLibrary.linked?
    connection = SQLiteQueryOracle::Connection.new(":memory:")
    begin
      JournalFlags::LibFlags.limit(connection.handle, JournalFlags::LIMIT_LENGTH, JoinedTextWalk::LIMIT.to_i32)
      JoinedTextWalk.each_call do |call|
        separator = call.separator
        parameters = separator ? ([separator] of Value).concat(call.arguments) : call.arguments
        sql = "SELECT #{separator ? "concat_ws" : "concat"}(#{Array.new(parameters.size, "?").join(", ")})"
        outcome = connection.query(sql, parameters)
        {call.to_s, outcome.error || outcome.list_of_rows.first.first}.should eq({call.to_s, call.expected})
      end
    ensure
      connection.close
    end
  end

  StatedAnswers.check "is what concat() and concat_ws() give in a query", [] of String do |answers|
    JoinedTextWalk.each_call do |call|
      next if call.arguments.size > 2
      separator = call.separator
      text = call.arguments.compact_map { |argument| argument.is_a?(Bytes) ? String.new(argument) : argument.try(&.to_s) }.join(separator || "")
      list = call.arguments.join(", ") { |argument| literal(argument) }
      answers.expect(separator ? "SELECT concat_ws(#{literal(separator)}, #{list})" : "SELECT concat(#{list})", [[text]])
      answers.expect("SELECT concat_ws(NULL, #{list})", [[nil]]) if separator.nil?
    end
  end

  describe ".of" do
    it "joins the arguments and passes over NULL" do
      join(["a", nil, 5_i64, 1.5, "b".to_slice] of Value, "-").should eq("a-5-1.5-b")
    end

    it "gives an empty text for no argument, NULLs and empty texts" do
      join([] of Value, "-").should eq("")
      join([nil, nil] of Value, "-").should eq("")
      join([nil, "", nil] of Value, "-").should eq("")
    end

    context "at the boundary: a text of exactly 30 bytes" do
      it "gives it, whether texts, characters of several bytes or separators fill it" do
        join(["a" * 30] of Value).should eq("a" * 30)
        join(["€" * 5, "€" * 5] of Value).should eq("€" * 10)
        join(["a" * 14, nil, "b" * 15] of Value, "-").should eq("#{"a" * 14}-#{"b" * 15}")
        join(["", "", ""] of Value, "s" * 15).should eq("s" * 30)
      end
    end

    context "just past the boundary: a text of 31 bytes" do
      it "refuses it, whether texts, characters of several bytes or separators pass 30" do
        refuse(["a" * 31] of Value)
        refuse(["€" * 10, "a"] of Value)
        refuse(["a" * 15, "b" * 15] of Value, "-")
        refuse(["", "", ""] of Value, "s" * 16)
      end
    end
  end
end
