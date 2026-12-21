module Grant::SQLiteEngine::Query
  # Virtual GE/LT terms from whereexpr.c. They travel together: the
  # executor needs both endpoints again, as blobs, on the second pass.
  # complete means a single trailing wildcard consumes the rest. named
  # identifies the parameter whose name C retains with OP_Variable.
  record PatternRange, lower : String, upper : String, complete : Bool, named : Bool, no_case : Bool

  module PatternMatch
    # isLikeOrGlob and exprAnalyze in SQLite 3.51.0. The matching cursor
    # consumes complete UTF-8 characters, but escapes quote one ASCII byte.
    def self.index_range(text : String, rules : Rules, escape : UInt8, numeric_possible : Bool,
                         encoding : TextEncoding, named : Bool) : PatternRange?
      bytes = terminated(text)
      cursor = Cursor.new(bytes)
      length = 0_u32
      complete = false
      loop do
        byte = cursor.peek
        if byte == rules.match_all
          complete = bytes[cursor.position + 1] == 0 && encoding != TextEncoding::UTF16LE
          break
        end
        break if byte == 0 || byte == rules.match_one || byte == rules.match_set
        start = cursor.position
        break if byte == 0xff || (byte >= 0x80 && encoding == TextEncoding::UTF16LE)
        break if cursor.read == 0xfffd
        if byte == escape
          break if cursor.peek == 0
          if cursor.peek < 0x80
            start += 1
            cursor.skip_character
          else
            next
          end
        end
        while start < cursor.position
          bytes[length] = bytes[start]
          length += 1
          start += 1
        end
      end
      return if length == 0
      prefix = bytes[0, length]
      if numeric_possible
        # A non-TEXT key could otherwise compare a number to text. The
        # successor matters too, e.g. '/' increments to '0'.
        return if (length == 1 && prefix[0] == '-'.ord) || NumericText.ato_f(prefix).kind > 0
        prefix[-1] += 1
        return if NumericText.ato_f(prefix).kind > 0
        prefix[-1] -= 1
      end
      # NOCASE only folds ASCII; blob comparisons always compare bytes.
      if rules.no_case
        prefix.each_with_index { |byte, index| prefix[index] = upper(byte.to_u32).to_u8 }
      end
      lower_bound = String.new(prefix)
      if rules.no_case
        prefix.each_with_index { |byte, index| prefix[index] = lower(byte.to_u32).to_u8 }
      end
      last = length - 1
      while last > 0 && prefix[last] == 0xbf
        prefix[last] = 0x80_u8
        last -= 1
      end
      prefix[last] += 1
      PatternRange.new(lower_bound, String.new(prefix), complete, named, rules.no_case)
    end
  end

  class Compiler
    # The select must be replanned when LIKE changes mode or a pattern
    # parameter is rebound, as sqlite3VdbeSetVarmask requests.
    getter? pattern_sensitive = false

    private def pattern_range(terms : Array(Expr), entry : FromEntry, position : UInt16, key : KeyColumn,
                              table : TableInfo) : PatternRange?
      terms.each do |term|
        if term.is_a?(LikeExpr)
          next if term.negated?
          operand, pattern, escape, glob = term.operand, term.pattern, term.escape, term.glob?
        elsif term.is_a?(FunctionExpr) && (term.function_name == "like" || term.function_name == "glob")
          arguments = term.children
          operand, pattern, escape, glob = arguments[1], arguments[0], arguments[2]?, term.function_name == "glob"
        else
          next
        end
        plain_column = operand.is_a?(ColumnExpr)
        while operand.is_a?(CollateExpr)
          operand = operand.operand
        end
        next unless column_of(operand, entry) == position
        @pattern_sensitive = true
        rules = if glob
                  PatternMatch::GLOB_RULES
                elsif @session.case_sensitive_like?
                  PatternMatch::CASE_SENSITIVE_LIKE_RULES
                else
                  PatternMatch::LIKE_RULES
                end
        next unless key.collation == (rules.no_case ? Collation::NoCase : Collation::Binary)
        escape_byte = 0_u8
        if escape
          next unless escape.is_a?(ConstantExpr)
          literal = escape.value
          next unless literal.is_a?(String) && literal.bytesize == 1
          escape_byte = literal.byte_at(0)
          next if escape_byte == 0 || escape_byte == rules.match_all || escape_byte == rules.match_one
        end
        while pattern.is_a?(CollateExpr)
          pattern = pattern.operand
        end
        text = case pattern
               when ConstantExpr  then pattern.value
               when ParameterExpr then @pattern_parameters.try(&.[pattern.index - 1]?)
               end
        next unless text.is_a?(String)
        numeric_possible = !plain_column || !table.list_of_affinities[position].text?
        named = pattern.is_a?(ParameterExpr) && pattern.named?
        if bounds = PatternMatch.index_range(text, rules, escape_byte, numeric_possible, table.database.text_encoding, named)
          return bounds
        end
      end
      nil
    end
  end
end
