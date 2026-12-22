module Grant::SQLiteEngine
  # Comparison with the built-in collating sequences, for the query
  # executor: BINARY compares bytes, NOCASE folds the 26 ASCII letters,
  # RTRIM ignores trailing spaces. Ported from main.c `binCollFunc`,
  # `nocaseCollatingFunc` and `rtrimCollFunc`.
  enum Collation
    # The collation named *name* (case-insensitive), or nil when SQLite has
    # no built-in collation of that name.
    def self.named?(name : String) : Collation?
      case name.downcase
      when "binary" then Binary
      when "nocase" then NoCase
      when "rtrim"  then RTrim
      end
    end

    # What decides which of two texts comes first in a database of this
    # *encoding*: C compares BINARY text as it is stored, and converts text
    # to UTF-8 for NOCASE and RTRIM.
    def ordered_in(encoding : TextEncoding) : Collation
      return self if encoding.utf8? || !binary?
      encoding.utf16_le? ? BinaryUTF16LE : BinaryUTF16BE
    end

    # collar: none, ValueSemantics.compare calls it; utf16_order_differential_spec.cr covers it through .compare_utf16 and SQL
    def compare(left : String, right : String) : Int32
      case self
      when BinaryUTF16LE then Collation.compare_utf16(left, right, low_byte_first: true)
      when BinaryUTF16BE then Collation.compare_utf16(left, right, low_byte_first: false)
      else                    compare(left.to_slice, right.to_slice)
      end
    end

    # Orders two texts by the bytes of their UTF-16 form, without building it:
    # the first character that differs decides, and its first code unit that
    # differs within it.
    def self.compare_utf16(left : String, right : String, low_byte_first : Bool) : Int32
      left_characters = Char::Reader.new(left)
      right_characters = Char::Reader.new(right)
      while left_characters.has_next? && right_characters.has_next?
        left_character = left_characters.current_char
        right_character = right_characters.current_char
        if left_character != right_character
          left_first, left_second = utf16_units(left_character)
          right_first, right_second = utf16_units(right_character)
          return compare_units(left_first, right_first, low_byte_first) if left_first != right_first
          return compare_units(left_second, right_second, low_byte_first)
        end
        left_characters.next_char
        right_characters.next_char
      end
      (left_characters.has_next? ? 1 : 0) - (right_characters.has_next? ? 1 : 0)
    end

    # The code units of *character*; the second is 0 outside a surrogate pair.
    private def self.utf16_units(character : Char) : {UInt16, UInt16}
      code = character.ord.to_u32
      return {code.to_u16!, 0_u16} if code < 0x10000
      code -= 0x10000
      {(0xd800_u32 + (code >> 10)).to_u16!, (0xdc00_u32 + (code & 0x3ff)).to_u16!}
    end

    private def self.compare_units(left : UInt16, right : UInt16, low_byte_first : Bool) : Int32
      low_byte_first ? left.byte_swap <=> right.byte_swap : left <=> right
    end

    def compare(left : Bytes, right : Bytes) : Int32
      case self
      when NoCase
        Collation.compare_nocase(left, right)
      when RTrim
        left_size = left.size
        right_size = right.size
        while left_size > 0 && left.unsafe_fetch(left_size - 1) == 0x20_u8
          left_size -= 1
        end
        while right_size > 0 && right.unsafe_fetch(right_size - 1) == 0x20_u8
          right_size -= 1
        end
        Collation.compare_binary(left[0, left_size], right[0, right_size])
      else
        Collation.compare_binary(left, right)
      end
    end

    def self.compare_binary(left : Bytes, right : Bytes) : Int32
      shorter = Math.min(left.size, right.size)
      result = shorter == 0 ? 0 : LibC.memcmp(left.to_unsafe, right.to_unsafe, shorter)
      return result.sign if result != 0
      (left.size - right.size).sign
    end

    # sqlite3StrNICmp over the shorter length (stopping at a zero byte), then
    # the lengths.
    def self.compare_nocase(left : Bytes, right : Bytes) : Int32
      remaining = Math.min(left.size, right.size)
      index = 0
      while remaining > 0
        left_byte = left.unsafe_fetch(index)
        break if left_byte == 0
        break unless fold(left_byte) == fold(right.unsafe_fetch(index))
        index += 1
        remaining -= 1
      end
      if remaining > 0
        difference = fold(left.unsafe_fetch(index)).to_i32 - fold(right.unsafe_fetch(index)).to_i32
        return difference.sign if difference != 0
      end
      (left.size - right.size).sign
    end

    @[AlwaysInline]
    def self.fold(byte : UInt8) : UInt8
      byte >= 0x41_u8 && byte <= 0x5a_u8 ? byte + 32 : byte
    end

    # A key that is equal for two strings exactly when this collation calls
    # them equal, for hashing (DISTINCT, GROUP BY, IN sets).
    def equality_key(text : String) : String
      case self
      when NoCase
        bytes = text.to_slice
        return text unless bytes.any? { |byte| (byte >= 0x41_u8 && byte <= 0x5a_u8) || byte == 0_u8 }
        # Bytes after a zero byte are not compared, only counted.
        cut = bytes.index(0_u8) || bytes.size
        folded = String.new(Bytes.new(cut) { |index| Collation.fold(bytes[index]) })
        cut == bytes.size ? folded : "#{folded}\0#{bytes.size}"
      when RTrim
        text.rstrip(' ')
      else
        text
      end
    end
  end
end
