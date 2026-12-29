require "../strict_annotations"

# :nodoc:
# The text SQLite gives for the sum of a decimal column.
#
# SQLite keeps a decimal as an 8-byte REAL, which holds 15 significant digits.
# Through 3.52 it wrote a REAL with 15 digits, from 3.53 it writes up to 17, so
# 10.10 + 19.99 + 30.00 changed from `60.09` to `60.089999999999996`. Digits 16
# and 17 belong to the binary number, not to the amounts, so Grant reads such a
# sum at 15 digits with every release.
module Grant::Query::RealSumText
  # The significant digits every decimal keeps in a REAL (`DBL_DIG`).
  DIGITS = 15_u8

  # Whether a sum read with *cast* is one of decimals that SQLite wrote. *kind* is
  # the declared kind of the column; a float column keeps every digit, also in
  # the sums of its chunks, which are added up afterward.
  @[TypeOnce]
  # collar: none, Builder#aggregate_rows alone calls it; real_sum_text_spec.cr covers it at and past its boundary
  def self.sum_of_decimals?(cast : Symbol, kind : Symbol, on_sqlite : Bool) : Bool
    on_sqlite && cast == :text && kind != :float
  end

  # The sum *value* with a text read at 15 digits. A sum of no rows is `nil`.
  @[TypeOnce]
  # collar: none, Builder#aggregate_rows alone calls it; real_sum_text_spec.cr covers it at and past its boundary
  def self.at_fifteen_digits(value : Grant::Columns::Type) : Grant::Columns::Type
    value.is_a?(String) ? at_fifteen_digits(value) : value
  end

  # *text* as SQLite wrote a sum, with a REAL of more than 15 significant digits
  # rounded to 15. An integer, a shorter REAL and an infinity stay as they are, and
  # so do the few largest REALs, which 15 digits would round up past every REAL.
  @[TypeOnce]
  # collar: none, the value form calls it; real_sum_text_spec.cr covers it at and past its boundary
  def self.at_fifteen_digits(text : String) : String
    return text unless significant_digits(text) > DIGITS && (value = text.to_f64?)

    rounded = "%.#{DIGITS}g" % value
    return text unless rounded.to_f64?

    mantissa, exponent_mark, exponent = rounded.partition('e')
    mantissa += ".0" unless mantissa.includes?('.')
    "#{mantissa}#{exponent_mark}#{exponent}"
  end

  # The digits of a REAL's *text* from its first nonzero digit on, without the
  # exponent; 0 for the text of an integer.
  @[TypeOnce]
  # collar: none, at_fifteen_digits alone calls it, whose boundary is this count
  private def self.significant_digits(text : String) : UInt32
    mantissa, _, _ = text.partition('e')
    return 0_u32 unless mantissa.includes?('.')
    mantissa.delete("-.").lstrip('0').size.to_u32
  end
end
