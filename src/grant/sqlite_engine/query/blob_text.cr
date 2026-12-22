# What C SQLite makes of a blob read as text, and of text read as a blob, in a
# database whose text is stored as UTF-16: the bytes are the same in both, so a
# blob's bytes are UTF-16 text and a text's bytes are its UTF-16 form. The
# compiler puts these expressions around an operand there. A UTF-8 database,
# whose text Grant holds as it is stored, has none of them.
module Grant::SQLiteEngine::Query
  # An operand read as text (sqlite3_value_text) or as a number: a blob becomes
  # the text its bytes spell, and every other value stays.
  class BlobAsTextExpr < Expr
    getter operand : Expr

    # With *real* a blob becomes a REAL (sqlite3_value_double), for sum().
    def initialize(@operand : Expr, @encoding : TextEncoding, @real : Bool = false)
      mark_collate_from({@operand})
    end

    def evaluate(frame : Frame) : Value
      value = @operand.evaluate(frame)
      return value unless value.is_a?(Bytes)
      text = Record.decode_text(value, @encoding)
      @real ? ValueSemantics.real_value(text) : text
    end

    def affinity : ExpressionAffinity
      @operand.affinity
    end

    def collation_sequence : Collation?
      @operand.collation_sequence
    end

    def collation_children : Array(Expr)
      [@operand] of Expr
    end

    def constant? : Bool
      @operand.constant?
    end

    def column_name? : String?
      @operand.column_name?
    end
  end

  # An operand read as a blob (sqlite3_value_blob): text becomes its bytes. With
  # *numbers* a number becomes the bytes of its text as well, as in a CAST; hex()
  # reads those as UTF-8.
  class TextAsBlobExpr < Expr
    def initialize(@operand : Expr, @encoding : TextEncoding, @numbers : Bool)
      mark_collate_from({@operand})
    end

    def evaluate(frame : Frame) : Value
      TextAsBlobExpr.bytes(@operand.evaluate(frame), @encoding, @numbers)
    end

    def self.bytes(value : Value, encoding : TextEncoding, numbers : Bool) : Value
      case value
      when String         then RecordEncoder.text_bytes(value, encoding)
      when Int64, Float64 then numbers ? RecordEncoder.text_bytes(ValueSemantics.text_of_number(value), encoding) : value
      else                     value
      end
    end

    def collation_children : Array(Expr)
      [@operand] of Expr
    end

    def constant? : Bool
      @operand.constant?
    end
  end

  # `||` where a side may be a blob: OP_Concat joins the bytes of both sides, and
  # the result is text. So two blobs of one byte each make one character.
  class ByteConcatExpr < ConcatExpr
    def initialize(left : Expr, right : Expr, @encoding : TextEncoding)
      super(left, right)
    end

    def evaluate(frame : Frame) : Value
      left = @left.evaluate(frame)
      return if left.nil?
      right = @right.evaluate(frame)
      return if right.nil?
      return "#{ValueSemantics.text(left)}#{ValueSemantics.text(right)}" unless left.is_a?(Bytes) || right.is_a?(Bytes)
      joined = IO::Memory.new
      {left, right}.each { |side| joined.write(TextAsBlobExpr.bytes(side, @encoding, numbers: true).as(Bytes)) }
      Record.decode_text(joined.to_slice, @encoding)
    end
  end
end
