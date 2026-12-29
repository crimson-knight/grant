module Grant::SQLiteEngine::Query
  # The text of concat() and concat_ws() (concatFuncCore of func.c): the
  # length is known, and refused, before anything is joined.
  module JoinedText
    # What a call's text and length follow.
    @[Flags]
    enum Rules
      NullAddsNothing
      EmptyTextIsJoined
      SeparatorsCount
      LengthIsInBytes
      FullLengthFits

      # The rule in plain words.
      # collar: none, plain words without bounds; joined_text_spec.cr reads the sentence of every rule
      def sentence : String
        case self
        when NullAddsNothing   then "a NULL adds no text and no separator"
        when EmptyTextIsJoined then "an empty text keeps its separators"
        when SeparatorsCount   then "separators count toward the length"
        when LengthIsInBytes   then "the length counts bytes, not characters"
        when FullLengthFits    then "a text exactly as long as the limit is given"
        else                        to_s
        end
      end
    end

    # The arguments joined by *separator*, or SQLITE_TOOBIG past *limit*
    # bytes (SQLITE_LIMIT_LENGTH).
    def self.of(arguments : Array(Value), separator : String = "", limit : UInt32 = Limits::MAX_VALUE_BYTES.to_u32,
                rules : Rules = Rules::All) : String
      pieces = pieces_of(arguments, rules)
      size = size_of(pieces, separator, rules)
      if size > limit || (size == limit && !rules.full_length_fits?)
        raise SQLError.new("string or blob too big", SQLError::TOO_BIG)
      end
      pieces.join(separator)
    end

    private def self.pieces_of(arguments : Array(Value), rules : Rules) : Array(String)
      arguments.compact_map do |argument|
        piece = ValueSemantics.text(argument)
        piece = "" if piece.nil? && !rules.null_adds_nothing?
        piece unless piece && piece.empty? && !rules.empty_text_is_joined?
      end
    end

    private def self.size_of(pieces : Array(String), separator : String, rules : Rules) : UInt64
      size = 0_u64
      pieces.each { |piece| size += rules.length_is_in_bytes? ? piece.bytesize : piece.size }
      size += (pieces.size - 1).to_u64 * separator.bytesize if pieces.size > 1 && rules.separators_count?
      size
    end
  end
end
