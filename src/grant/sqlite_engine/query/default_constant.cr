module Grant::SQLiteEngine::Query
  # The value of a DEFAULT clause that is a constant (sqlite3ValueFromExpr).
  # ALTER TABLE ADD COLUMN accepts only such a clause on a table with rows,
  # and the rows older than the column read this value in it.
  struct DefaultConstant
    # The rules the value is made of. The proof leaves one out at a time.
    @[Flags]
    enum Rules : UInt16
      PlusKeepsTheValue
      MinusBelongsToTheNumber
      MinusNegates
      NullHasNoSign
      LongIntegerIsText
      CastConverts
      TypeConverts
      RealComesLast
      FalseEndsAnAnd
      EmptyListIsKnown

      # The rule in plain words, for one rule alone.
      # collar: none, plain words without bounds; default_constant_spec.cr reads the sentence of every rule
      def sentence : String
        case self
        when PlusKeepsTheValue       then "A plus sign changes nothing."
        when MinusBelongsToTheNumber then "A minus sign before a decimal number is a part of that number."
        when MinusNegates            then "A minus sign before anything else negates the number that it spells."
        when NullHasNoSign           then "NULL stays NULL under a minus sign."
        when LongIntegerIsText       then "An integer that 64 bits do not hold is text until the column's type reads it."
        when CastConverts            then "A CAST converts its value before the column's type does."
        when TypeConverts            then "The column's type converts the value."
        when RealComesLast           then "A REAL column keeps a whole number an integer until every sign is read."
        when FalseEndsAnAnd          then "An AND with the number 0 on one side is 0."
        when EmptyListIsKnown        then "Nothing is in an empty list."
        else                              to_s
        end
      end
    end

    getter value : Value

    def initialize(@value : Value)
    end

    # The constant that *expression* stands for in a column of *affinity*, or
    # nil when SQLite has to run it: a call, any other operator, a time of day.
    def self.of(expression : SQL::Expression, affinity : Affinity, rules : Rules = Rules::All) : DefaultConstant?
      return read(expression, affinity, rules) unless affinity.real? && rules.real_comes_last?
      read(expression, Affinity::Integer, rules).try { |constant| typed(constant.value, affinity, rules) }
    end

    private def self.read(expression : SQL::Expression, affinity : Affinity, rules : Rules) : DefaultConstant?
      case expression
      when SQL::Literal         then of_literal(expression, affinity, rules)
      when SQL::UnaryOperation  then of_signed(expression, affinity, rules)
      when SQL::Cast            then of_cast(expression, affinity, rules)
      when SQL::ColumnReference then expression.column.truth_value.try { |truth| typed(truth ? 1_i64 : 0_i64, affinity, rules) }
      when SQL::InList
        return unless expression.values.empty? && rules.empty_list_is_known?
        typed(expression.negated ? 1_i64 : 0_i64, affinity, rules)
      when SQL::BinaryOperation
        typed(0_i64, affinity, rules) if rules.false_ends_an_and? && zero?(expression)
      end
    end

    private def self.typed(value : Value, affinity : Affinity, rules : Rules) : DefaultConstant
      new(rules.type_converts? ? affinity.apply(value) : value)
    end

    private def self.of_literal(literal : SQL::Literal, affinity : Affinity, rules : Rules, sign : String = "") : DefaultConstant?
      case literal.kind
      in .null?    then new(nil)
      in .string?  then typed(SQL::Parser.dequote(literal.text), affinity, rules)
      in .blob?    then new(literal.text[2...-1].hexbytes)
      in .float?   then typed(NumericText.ato_f("#{sign}#{literal.text.delete('_')}").value, affinity, rules)
      in .integer? then typed(integer(literal.text.delete('_'), sign, affinity, rules), affinity, rules)
      in .current_time?, .current_date?, .current_timestamp?
      end
    end

    # An integer literal with its sign. Digits past 64 bits stay text, which a
    # column without a type reads as a number at once.
    private def self.integer(digits : String, sign : String, affinity : Affinity, rules : Rules) : Value
      if hexadecimal?(digits)
        bits = digits[2..].to_u64?(16)
        return bits.to_i64! if bits
      elsif whole = "#{sign}#{digits}".to_i64?
        return whole
      end
      text = "#{sign}#{digits}"
      return NumericText.ato_f(text).value unless rules.long_integer_is_text?
      affinity.blob? ? ValueSemantics.numeric_affinity(text) : text
    end

    private def self.hexadecimal?(digits : String) : Bool
      digits.starts_with?("0x") || digits.starts_with?("0X")
    end

    private def self.of_signed(signed : SQL::UnaryOperation, affinity : Affinity, rules : Rules) : DefaultConstant?
      operand = signed.operand
      case signed.operator
      when .plus?
        read(operand, affinity, rules) if rules.plus_keeps_the_value?
      when .negate?
        # The parser drops a plus sign that follows a minus sign.
        while operand.is_a?(SQL::UnaryOperation) && operand.operator.plus?
          operand = operand.operand
        end
        if rules.minus_belongs_to_the_number? && operand.is_a?(SQL::Literal) &&
           (operand.kind.float? || operand.kind.integer? && !hexadecimal?(operand.text))
          return of_literal(operand, affinity, rules, sign: "-")
        end
        read(operand, affinity, rules).try { |constant| negated(constant.value, affinity, rules) }
      end
    end

    private def self.negated(value : Value, affinity : Affinity, rules : Rules) : DefaultConstant
      return new(nil) if value.nil? && rules.null_has_no_sign?
      return typed(value, affinity, rules) unless rules.minus_negates?
      number = value.nil? ? 0_i64 : ValueSemantics.numerify(value)
      negative = case number
                 when Float64    then -number
                 when Int64::MIN then -number.to_f64
                 when Int64      then -number
                 end
      typed(negative, affinity, rules)
    end

    private def self.of_cast(cast : SQL::Cast, affinity : Affinity, rules : Rules) : DefaultConstant?
      constant = read(cast.operand, Affinity::Blob, rules) || return
      return typed(constant.value, affinity, rules) unless rules.cast_converts?
      typed(ValueSemantics.cast(constant.value, ValueSemantics::CastTarget.for_type(cast.type_name.try(&.declared_type) || "")), affinity, rules)
    end

    # sqlite3ExprAnd: the parser writes 0 for an AND with the number 0, or with
    # such an AND, on either side.
    private def self.zero?(expression : SQL::Expression) : Bool
      case expression
      when SQL::BinaryOperation then expression.operator.and? && (zero?(expression.left) || zero?(expression.right))
      when SQL::Literal         then expression.kind.integer? && expression.text.each_char.all?(&.in?('0', 'x', 'X'))
      when SQL::InList          then expression.values.empty? && !expression.negated
      else                           false
      end
    end
  end
end
