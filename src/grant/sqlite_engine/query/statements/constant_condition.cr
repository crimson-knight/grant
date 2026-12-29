module Grant::SQLiteEngine::Query
  # The conditions C settles before the statement runs: beside a plain
  # number, TRUE, FALSE or an empty IN list, one side of an AND or OR is never computed.
  module ConstantCondition
    # What C computes of *value* (sqlite3ExprSimplifiedAndOr): the side that
    # decides an AND or OR, or *value* itself.
    def self.simplified(value : SQL::Expression) : SQL::Expression
      return value unless value.is_a?(SQL::BinaryOperation) && (value.operator.and? || value.operator.or?)
      left = simplified(value.left)
      right = simplified(value.right)
      if always?(left, true) || always?(right, false)
        value.operator.and? ? right : left
      elsif always?(right, true) || always?(left, false)
        value.operator.and? ? left : right
      else
        value
      end
    end

    # Whether C's parser replaces *value* with 0 before it looks at a name
    # (sqlite3ExprAnd): an AND with a 0 in it that calls no function.
    def self.dropped_by_parser?(value : SQL::BinaryOperation) : Bool
      value.operator.and? && parsed_as_zero?(value)
    end

    private def self.parsed_as_zero?(value : SQL::Expression) : Bool
      return always?(value, false) if value.is_a?(SQL::Literal) || value.is_a?(SQL::InList)
      value.is_a?(SQL::BinaryOperation) && value.operator.and? &&
        (parsed_as_zero?(value.left) || parsed_as_zero?(value.right)) && !calls_function?(value)
    end

    # EP_HasFunc. The parser drops what stands before an empty IN list.
    private def self.calls_function?(value : SQL::Expression) : Bool
      case value
      when SQL::FunctionCall, SQL::LikeOperation then return true
      when SQL::BinaryOperation                  then return true if value.operator.extract? || value.operator.extract_text?
      when SQL::InList                           then return false if value.values.empty?
      when SQL::Literal                          then return value.kind.current_time? || value.kind.current_date? || value.kind.current_timestamp?
      end
      ParameterScan::Walker.children(value).any? { |child| calls_function?(child) }
    end

    # sqlite3ExprAlwaysTrue and sqlite3ExprAlwaysFalse, which *expected*
    # chooses: a plain number of 32 bits, or the word TRUE or FALSE.
    private def self.always?(value : SQL::Expression, expected : Bool) : Bool
      case value
      when SQL::Literal
        number = value.text.to_i32?(prefix: true) if value.kind.integer?
        !number.nil? && (number != 0) == expected
      when SQL::ColumnReference
        value.table.nil? && value.column.text.compare(expected ? "true" : "false", case_insensitive: true) == 0
      when SQL::InList
        value.values.empty? && value.negated == expected
      else
        false
      end
    end
  end
end
