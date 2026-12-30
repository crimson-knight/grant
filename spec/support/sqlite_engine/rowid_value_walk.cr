require "../../../src/grant/sqlite_engine"

# Every kind of value next to every edge of a rowid, with the row that C
# SQLite 3.55.0 takes it for: once looked up (OP_SeekRowid), once written
# (OP_MustBeInt). The answers are read from vdbe.c, not from Grant's engine.
module RowidValueWalk
  alias Value = Grant::SQLiteEngine::Value
  alias RowidValue = Grant::SQLiteEngine::Query::RowidValue

  record Case, value : Value, sought : Int64?, written : Int64? do
    # The value as a SQL literal.
    def literal : String
      value = @value
      case value
      when Nil     then "NULL"
      when Float64 then value.finite? ? value.to_s : "#{"-" if value < 0}1e999"
      when String  then "'#{value}'"
      when Bytes   then "x'#{value.hexstring}'"
      else              value.to_s
      end
    end

    def to_s(io : IO) : Nil
      io << literal
    end
  end

  # The last REAL below 2^63, and the integer it equals.
  LAST_REAL    =   9223372036854774784.0
  LAST_INTEGER = 9223372036854774784_i64

  private def self.both(value : Value, rowid : Int64?) : Case
    Case.new(value, rowid, rowid)
  end

  CASES = [
    both(Int64::MIN, Int64::MIN), both(-1_i64, -1_i64), both(0_i64, 0_i64), both(5_i64, 5_i64), both(Int64::MAX, Int64::MAX),
    # REAL: every whole one inside 64 bits is its integer.
    both(-Float64::INFINITY, nil), both(-9223372036854777856.0, nil), both(-9223372036854775808.0, Int64::MIN),
    both(-9223372036854774784.0, -9223372036854774784_i64), both(-1.0, -1_i64), both(-0.5, nil), both(-0.0, 0_i64),
    both(0.0, 0_i64), both(5e-324, nil), both(0.5, nil), both(5.0, 5_i64), both(5.5, nil), both(4503599627370496.0, 4503599627370496_i64),
    both(LAST_REAL, LAST_INTEGER), both(9223372036854775808.0, nil), both(Float64::INFINITY, nil),
    # Text that spells an integer is that integer.
    both("-9223372036854775808", Int64::MIN), both("-1", -1_i64), both("-0", 0_i64), both("0", 0_i64), both("5", 5_i64),
    both(" 5 ", 5_i64), both("+5", 5_i64), both("9223372036854775807", Int64::MAX),
    # Text that spells a REAL, whole and small enough: an INTEGER when stored.
    both("-1.0", -1_i64), both("0.0", 0_i64), both("5.0", 5_i64), both("5e0", 5_i64), both("50e-1", 5_i64),
    both("9223372036854774784.0", LAST_INTEGER),
    # Text whose number a column stores as REAL: found, and refused.
    Case.new("-0.0", 0_i64, nil), Case.new("-0e5", 0_i64, nil), Case.new("-9223372036854775808.0", Int64::MIN, nil),
    Case.new("-9223372036854775809", Int64::MIN, nil),
    # Text that names no row.
    both("-9223372036854777856.0", nil), both("9223372036854775808", nil), both("9223372036854775807.0", nil), both("5.5", nil),
    both("1e999", nil), both("Inf", nil), both("5x", nil), both("0x5", nil), both("", nil), both("-", nil),
    # NULL and a BLOB name none, whatever the bytes spell.
    both(nil, nil), both("5".to_slice, nil), both(Bytes.empty, nil),
  ]

  # The rowids the cases name, for the tables of the comparison with C.
  ROWIDS = CASES.compact_map(&.sought).uniq!.sort!

  # The cases Grant answers another way than C, the missing rule named first.
  def self.list_of_faults(without missing : RowidValue::Rules = RowidValue::Rules::None) : Array(String)
    rules = RowidValue::Rules::All & ~missing
    title = missing.none? ? "" : "Without \"#{missing.sentence}\" "
    CASES.flat_map do |test_case|
      sought = RowidValue.sought(test_case.value, rules)
      written = RowidValue.written(test_case.value, rules)
      faults = [] of String
      faults << "#{title}looking for #{test_case} finds #{sought.inspect}, not #{test_case.sought.inspect}" if sought != test_case.sought
      faults << "#{title}writing #{test_case} gives #{written.inspect}, not #{test_case.written.inspect}" if written != test_case.written
      faults
    end
  end
end
