module Grant::SQLiteEngine
  # A stored SQLite value, by storage class: NULL, INTEGER, REAL, TEXT
  # (decoded to UTF-8) and BLOB.
  alias Value = Int64 | Float64 | String | Bytes?

  # Column affinity, from datatype3.html §3.
  enum Affinity
    Blob
    Text
    Numeric
    Integer
    Real

    # Returns the affinity of a declared column type, by the five rules of
    # datatype3.html §3.1, applied in order.
    def self.from_declared_type(declared_type : String) : Affinity
      upper = declared_type.upcase
      return Integer if upper.includes?("INT")
      return Text if upper.includes?("CHAR") || upper.includes?("CLOB") || upper.includes?("TEXT")
      return Blob if upper.includes?("BLOB") || upper.empty?
      return Real if upper.includes?("REAL") || upper.includes?("FLOA") || upper.includes?("DOUB")
      Numeric
    end

    # The affinity of CAST's type name, where no name at all means NUMERIC
    # (sqlite3AffinityType).
    def self.from_cast_type(type_name : String) : Affinity
      type_name.empty? ? Numeric : from_declared_type(type_name)
    end

    # Converts a value as SQLite does when it stores it in a column of this
    # affinity (datatype3.html §3). Used for DEFAULT values of columns that a
    # record predates (ALTER TABLE ADD COLUMN).
    def apply(value : Value) : Value
      case self
      when Text
        return value.to_s if value.is_a?(Int64)
        return Affinity.real_to_text(value) if value.is_a?(Float64)
        value
      when Numeric, Integer
        Affinity.numeric_from(value)
      when Real
        converted = Affinity.numeric_from(value)
        converted.is_a?(Int64) ? converted.to_f64 : converted
      else
        value
      end
    end

    # SQLite renders a REAL as text with "%!.17g" (vdbeMemRenderNum in
    # SQLite 3.55.0), always with a decimal point in the mantissa.
    def self.real_to_text(value : Float64) : String
      Query::NumericText.real_text(value)
    end

    # collar: none, only Affinity.apply calls it; new_parent_check_spec.cr covers it against C
    protected def self.numeric_from(value : Value) : Value
      return StoredValue.whole_number(value, from_text: false) if value.is_a?(Float64)
      return value unless value.is_a?(String)
      Query::ValueSemantics.numeric_affinity(value)
    end

    private def self.parse_real(text : String) : Float64?
      return if text.empty?
      return unless text.each_char.all? { |char| char.ascii_number? || char.in?('.', 'e', 'E', '+', '-') }
      Affinity.parse_real_literal(text)
    end

    # Parses a decimal real as SQLite does, where an exponent past the range
    # of a double gives infinity (or zero) instead of an error.
    def self.parse_real_literal(text : String) : Float64?
      if real = text.to_f64?(whitespace: false, strict: true)
        return real
      end
      bytes = text.to_slice
      mantissa_start = TextScan.sign_end(bytes, 0)
      mantissa_end = TextScan.mantissa_end(bytes, mantissa_start)
      return unless mantissa_end && TextScan.exponent_end(bytes, mantissa_end) == bytes.size
      magnitude = bytes[mantissa_end + 1] === '-' ? 0.0 : Float64::INFINITY
      mantissa_start > 0 && bytes[0] === '-' ? -magnitude : magnitude
    end
  end
end
