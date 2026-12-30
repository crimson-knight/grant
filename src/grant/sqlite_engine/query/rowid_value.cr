module Grant::SQLiteEngine::Query
  # Which row of a rowid table a value names. SQLite has two answers: one for
  # a rowid that a statement looks for (OP_SeekRowid) and one for a rowid that
  # a statement writes (OP_MustBeInt). They differ for text alone.
  module RowidValue
    # The rules both answers are made of. The proof leaves one out at a time.
    @[Flags]
    enum Rules : UInt8
      TextIsRead
      WholeRealCounts
      OnlyExactReals
      WrittenTextIsAnInteger

      # The rule in plain words, for one rule alone.
      # collar: none, plain words without bounds; rowid_value_spec.cr reads the sentence of every rule
      def sentence : String
        case self
        when TextIsRead             then "Text names the row of the number it spells."
        when WholeRealCounts        then "A REAL names the row of the integer it equals, and -0.0 names row 0."
        when OnlyExactReals         then "A REAL that no 64-bit integer equals names no row."
        when WrittenTextIsAnInteger then "Text that is written names a row only when its column would store an INTEGER."
        else                             to_s
        end
      end
    end

    # The row a statement looks for with `rowid = value`, or nil when *value*
    # is the rowid of no row.
    def self.sought(value : Value, rules : Rules = Rules::All) : Int64?
      named_row(value, written: false, rules: rules)
    end

    # The rowid that writing *value* gives a row, or nil for a "datatype
    # mismatch". A foreign key finds its parent row by this answer too.
    def self.written(value : Value, rules : Rules = Rules::All) : Int64?
      named_row(value, written: true, rules: rules)
    end

    # `written`, for a statement that fails without a rowid.
    def self.written!(value : Value) : Int64
      written(value) || raise SQLError.new("datatype mismatch", SQLError::MISMATCH)
    end

    @[AlwaysInline]
    private def self.named_row(value : Value, written : Bool, rules : Rules) : Int64?
      return value if value.is_a?(Int64)
      number = value.is_a?(String) && rules.text_is_read? ? ValueSemantics.numeric_affinity(value) : value
      return number if number.is_a?(Int64)
      return unless number.is_a?(Float64) && rules.whole_real_counts?
      return if value.is_a?(String) && written && rules.written_text_is_an_integer?
      integer = NumericText.real_to_i64(number)
      # Every REAL from 2^63 on becomes the largest integer, whose nearest
      # REAL is 2^63, so the round trip alone does not tell it apart.
      integer unless rules.only_exact_reals? && (integer.to_f64 != number || integer == Int64::MAX)
    end
  end
end
