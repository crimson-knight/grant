require "../../../src/grant/sqlite_engine"

# Every call of concat() and concat_ws() with up to three arguments out of
# ten, next to a limit of 30 bytes, the smallest that C SQLite 3.55.0 takes
# (SQLITE_MIN_LENGTH).
module JoinedTextWalk
  alias Value = Grant::SQLiteEngine::Value
  alias JoinedText = Grant::SQLiteEngine::Query::JoinedText

  LIMIT   = 30_u32
  TOO_BIG = "string or blob too big"

  # Texts of 0, 14, 15, 16, 20 and 30 bytes, two of them with characters of
  # more than one byte, a number, and BLOBs.
  ARGUMENTS = [nil, "", "a" * 14, "b" * 15, "c" * 16, "é" * 10, "€" * 10, -123_456_789_012_345_i64,
               ("d" * 15).to_slice, Bytes.empty] of Value

  # concat() has no separator. The one of 16 bytes passes the limit alone
  # once it stands twice.
  SEPARATORS = [nil, "", "-", "é", "s" * 15, "s" * 16, "s" * 30]

  record Call, separator : String?, arguments : Array(Value) do
    # The text of the call, or TOO_BIG, spelled out as SQL text and `||`
    # would join it.
    def expected : String
      texts = arguments.compact_map do |argument|
        case argument
        when Bytes then String.new(argument)
        when Nil   then nil
        else            argument.to_s
        end
      end
      joined = texts.join(separator || "")
      joined.bytesize > LIMIT ? TOO_BIG : joined
    end

    def to_s(io : IO) : Nil
      io << (separator ? "concat_ws(" : "concat(")
      ([separator] of Value).concat(arguments).skip(separator ? 0 : 1).join(io, ", ") { |argument, output| argument.inspect(output) }
      io << ')'
    end
  end

  def self.each_call(& : Call ->) : Nil
    SEPARATORS.each do |separator|
      {1, 2, 3}.each do |count|
        ARGUMENTS.each_repeated_permutation(count) { |arguments| yield Call.new(separator, arguments.dup) }
      end
    end
  end

  # What Grant answers: the text, or its error.
  def self.answer(call : Call, rules : JoinedText::Rules = JoinedText::Rules::All) : String
    JoinedText.of(call.arguments, call.separator || "", LIMIT, rules)
  rescue error : Grant::SQLiteEngine::SQLError
    raise error unless error.result_code == Grant::SQLiteEngine::SQLError::TOO_BIG
    error.message || ""
  end

  # The calls answered another way than expected, the missing rule named first.
  def self.list_of_faults(without missing : JoinedText::Rules = JoinedText::Rules::None) : Array(String)
    title = missing.none? ? "" : "Without \"#{missing.sentence}\" "
    faults = [] of String
    each_call do |call|
      given = answer(call, JoinedText::Rules::All & ~missing)
      faults << "#{title}#{call} gives #{given.inspect}, not #{call.expected.inspect}" if given != call.expected
    end
    faults
  end
end
