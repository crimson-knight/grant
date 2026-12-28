module Grant::SQLiteEngine::Query
  # A PRAGMA's value read as C SQLite reads it (util.c and pragma.c):
  # sqlite3GetInt32, sqlite3Atoi, getSafetyLevel and sqlite3GetBoolean.
  # The PRAGMA text arrives as C's zRight does: unquoted, with a leading
  # minus sign kept.
  module PragmaValue
    # getSafetyLevel's words and their levels; C compares the whole text
    # with each, ignoring ASCII case.
    WORD_LEVELS = {
      "on" => 1_u8, "no" => 0_u8, "off" => 0_u8, "false" => 0_u8,
      "yes" => 1_u8, "true" => 1_u8, "extra" => 3_u8, "full" => 2_u8,
    }

    # sqlite3GetInt32: an optional sign and decimal digits (whatever
    # follows them is ignored), or unsigned hex with 0x, that fit in 31
    # bits and a sign; nil when the text does not start so.
    def self.int32(text : String) : Int32?
      bytes = text.to_slice
      first = bytes[0]?
      if first == '0'.ord && (bytes[1]? == 'x'.ord || bytes[1]? == 'X'.ord) && hex_digit(bytes[2]?)
        return hex_value(bytes)
      end
      negative = first == '-'.ord
      position = negative || first == '+'.ord ? 1_u32 : 0_u32
      decimal_value(bytes, position, negative)
    end

    private def self.decimal_value(bytes : Bytes, position : UInt32, negative : Bool) : Int32?
      byte = bytes[position]?
      return unless byte && byte.chr.ascii_number?
      while bytes[position]? == '0'.ord
        position += 1
      end
      number = 0_i64
      count = 0_u8
      while count < 11 && (byte = bytes[position + count]?) && byte.chr.ascii_number?
        number = number * 10 + (byte - '0'.ord)
        count += 1
      end
      return if count > 10 || number - (negative ? 1 : 0) > Int32::MAX
      (negative ? -number : number).to_i32
    end

    private def self.hex_value(bytes : Bytes) : Int32?
      position = 2_u32
      while bytes[position]? == '0'.ord
        position += 1
      end
      hex = 0_u32
      count = 0_u8
      while count < 8 && (digit = hex_digit(bytes[position + count]?))
        hex = hex &* 16 &+ digit
        count += 1
      end
      return if (hex & 0x80000000_u32) != 0 || hex_digit(bytes[position + count]?)
      hex.to_i32
    end

    private def self.hex_digit(byte : UInt8?) : UInt32?
      return unless byte
      byte.chr.to_u32?(16)
    end

    # sqlite3Atoi: sqlite3GetInt32's value, or 0 when the text does not
    # start as a 32-bit integer.
    def self.atoi(text : String) : Int32
      int32(text) || 0
    end

    # getSafetyLevel: text starting with a digit is its sqlite3Atoi value
    # compared to zero for flags, or the numeric synchronous level; otherwise one of WORD_LEVELS (with *omit_full*, only
    # levels 0 and 1); anything else is *default*.
    def self.safety_level(text : String, omit_full : Bool, default : UInt8) : UInt8
      first = text.to_slice[0]?
      if first && first.chr.ascii_number?
        number = atoi(text)
        return number.to_u8! unless omit_full
        return number == 0 ? 0_u8 : 1_u8
      end
      level = WORD_LEVELS[text.downcase(Unicode::CaseOptions::ASCII)]?
      return default unless level
      return default if omit_full && level > 1_u8
      level
    end

    # sqlite3GetBoolean: getSafetyLevel without full and extra, nonzero
    # for true; *default* for text that is no boolean.
    def self.boolean(text : String, default : Bool) : Bool
      safety_level(text, true, default ? 1_u8 : 0_u8) != 0_u8
    end
  end
end
