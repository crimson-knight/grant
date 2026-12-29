module Grant::SQLiteEngine::Query
  # The conditions C settles before the statement runs: beside a plain
  # number, TRUE, FALSE or an empty IN list, one side of an AND or OR is never computed.
  module ConstantCondition
    # Returns the operand C retains. The journal walks the immediate
    # operand so that even a nested discarded branch contributes its names.
    def self.simplified(value : SQL::Expression, immediate : Bool = false, &bound : SQL::ColumnReference -> Bool) : SQL::Expression
      return value unless value.is_a?(SQL::BinaryOperation) && (value.operator.and? || value.operator.or?)
      left = simplified(value.left, &bound)
      right = simplified(value.right, &bound)
      left_truth = truth_value(left, &bound)
      right_truth = truth_value(right, &bound)
      if left_truth == true || right_truth == false
        keep_left = value.operator.or?
      elsif right_truth == true || left_truth == false
        keep_left = value.operator.and?
      else
        return value
      end
      return keep_left ? value.left : value.right if immediate
      keep_left ? left : right
    end

    private def self.truth_value(value : SQL::Expression, &bound : SQL::ColumnReference -> Bool) : Bool?
      return literal_truth(value) unless value.is_a?(SQL::ColumnReference)
      return if value.table
      truth = value.column.truth_value
      truth unless truth.nil? || bound.call(value)
    end

    # Whether C's parser replaces *value* with 0 before it looks at a name
    # (sqlite3ExprAnd): an AND with a 0 in it that calls no function.
    def self.dropped_by_parser?(value : SQL::BinaryOperation) : Bool
      value.operator.and? && parsed_as_zero?(value)
    end

    private def self.parsed_as_zero?(value : SQL::Expression) : Bool
      return literal_truth(value) == false if value.is_a?(SQL::Literal) || value.is_a?(SQL::InList)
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

    # Literal constants are known before names resolve.
    private def self.literal_truth(value : SQL::Expression) : Bool?
      case value
      when SQL::Literal
        number = value.text.to_i32?(prefix: true) if value.kind.integer?
        number != 0 if number
      when SQL::InList
        value.negated if value.values.empty?
      end
    end
  end
end
