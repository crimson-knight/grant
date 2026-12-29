# Every combination of a value that a database driver can hand over and a
# column declaration, with the answer written down by hand. A program with
# BigDecimal support and one without it both walk it, because the type of an
# undeclared decimal is the one answer that differs (`exact`).
#
# `broken_rules` names the rules a reader breaks, so a wrong reader fails by
# the sentence it violates.
module DecimalReadingWalk
  alias Reading = Grant::Query::DecimalReading
  alias Reader = Proc(Reading::DriverValue, Reading::Declaration, Grant::Columns::Type)

  # The rules, as a reader of the documentation would say them.
  NULL_STAYS        = "NULL is nil"
  AS_GIVEN          = "a value that no decimal column holds stays as the driver gives it"
  EVERY_DIGIT       = "a server's decimal keeps every digit"
  BIG_COLUMN        = "a BigDecimal column gives a BigDecimal, however the database stores it"
  COLUMN_SCALE      = "a Decimal128 column gives a Decimal128 with the digits its scale names"
  COEFFICIENT       = "an integer of a column with up to 18 digits counts the units of the last digit"
  WHOLE_NUMBER      = "an integer of a wider column is a whole number"
  FLOAT_REFUSED     = "a Decimal128 column refuses a floating-point number"
  NO_NUMBER         = "NaN, and a text that is no number, is refused"
  TOO_MANY_DIGITS   = "more digits than the type holds are refused"
  DIGITS_PAST_SCALE = "a digit past the scale of the column is refused"
  LIST_OF_RULES     = [NULL_STAYS, AS_GIVEN, EVERY_DIGIT, BIG_COLUMN, COLUMN_SCALE, COEFFICIENT, WHOLE_NUMBER, FLOAT_REFUSED,
                       NO_NUMBER, TOO_MANY_DIGITS, DIGITS_PAST_SCALE]

  UNDECLARED = Reading::Declaration.new
  BIG        = Reading::Declaration.new(:big)
  # The widest column that SQLite keeps as an integer, and the first it keeps as text.
  NARROW = Reading::Declaration.new(:fixed, 18_u8, 2_u8)
  WIDE   = Reading::Declaration.new(:fixed, 19_u8, 2_u8)

  # What a cell of the table expects: a value of one class, or a refusal.
  record Answer, class_name : String, text : String do
    def self.of(value : Grant::Columns::Type) : self
      new(value.class.to_s, value.is_a?(Bytes) ? value.hexstring : value.to_s)
    end
  end

  record Case, found : Reading::DriverValue, declaration : Reading::Declaration, rule : String, answer : Answer

  # collar: none, a table builder of the specs
  def self.fixed(text : String) : Answer
    Answer.new("Mica::Decimal128", text)
  end

  # collar: none, a table builder of the specs
  def self.big(text : String) : Answer
    {% if Grant::BIG_DECIMAL_SUPPORT %}
      Answer.of(BigDecimal.new(text))
    {% else %}
      fixed(text)
    {% end %}
  end

  # The type of an undeclared decimal: `BigDecimal` with big, else `Decimal128`.
  # collar: none, a table builder of the specs
  def self.exact(text : String) : Answer
    big(text)
  end

  # collar: none, a table builder of the specs
  def self.refused(reason : String) : Answer
    Answer.new("Grant::DecimalReadError", reason)
  end

  # collar: none, the driver value of the table
  def self.server(text : String) : Reading::ServerDecimal
    Reading::ServerDecimal.new(text)
  end

  NOT_A_NUMBER = "it is not a number"
  LOST_DIGITS  = "a Grant::Decimal128 column holds a floating-point number, and its exact digits are lost"
  PAST_38      = "a Grant::Decimal128 holds up to 38 digits"
  PAST_36      = "a Grant::Decimal128 of scale 2 holds up to 36 digits before the point"
  PAST_SCALE   = "the column declares scale 2, and the number has more digits after the point"

  # One row of the table: a driver value, then the rule and the answer for an
  # undeclared column, a BigDecimal column, and a Decimal128 column with 18 and
  # with 19 digits.
  alias Row = Tuple(Reading::DriverValue, Tuple(String, Answer), Tuple(String, Answer), Tuple(String, Answer), Tuple(String, Answer))

  # collar: none, the table of the specs
  def self.table : Array(Row)
    null = Answer.new("Nil", "")
    nines = "9" * 36
    no_number = {NO_NUMBER, refused(NOT_A_NUMBER)}
    moment = Time.utc(2026, 12, 29)
    identifier = UUID.new("00000000-0000-4000-8000-000000000681")
    rows = [] of Row

    rows << {nil, {NULL_STAYS, null}, {NULL_STAYS, null}, {NULL_STAYS, null}, {NULL_STAYS, null}}

    # PostgreSQL and MySQL
    rows << {server("19.99"), {EVERY_DIGIT, exact("19.99")}, {EVERY_DIGIT, big("19.99")}, {EVERY_DIGIT, fixed("19.99")}, {EVERY_DIGIT, fixed("19.99")}}
    rows << {server("-0.01"), {EVERY_DIGIT, exact("-0.01")}, {EVERY_DIGIT, big("-0.01")}, {EVERY_DIGIT, fixed("-0.01")}, {EVERY_DIGIT, fixed("-0.01")}}
    rows << {server("90071992547409931.02"), {EVERY_DIGIT, exact("90071992547409931.02")}, {EVERY_DIGIT, big("90071992547409931.02")},
             {EVERY_DIGIT, fixed("90071992547409931.02")}, {EVERY_DIGIT, fixed("90071992547409931.02")}}
    rows << {server("5"), {EVERY_DIGIT, exact("5")}, {EVERY_DIGIT, big("5")}, {COLUMN_SCALE, fixed("5.00")}, {COLUMN_SCALE, fixed("5.00")}}
    rows << {server("0"), {EVERY_DIGIT, exact("0")}, {EVERY_DIGIT, big("0")}, {COLUMN_SCALE, fixed("0.00")}, {COLUMN_SCALE, fixed("0.00")}}
    rows << {server("1.5000"), {EVERY_DIGIT, exact("1.5000")}, {EVERY_DIGIT, big("1.5000")}, {COLUMN_SCALE, fixed("1.50")}, {COLUMN_SCALE, fixed("1.50")}}
    rows << {server("0.001"), {EVERY_DIGIT, exact("0.001")}, {EVERY_DIGIT, big("0.001")}, {DIGITS_PAST_SCALE, refused(PAST_SCALE)}, {DIGITS_PAST_SCALE, refused(PAST_SCALE)}}
    rows << {server("#{nines}.99"), {EVERY_DIGIT, exact("#{nines}.99")}, {EVERY_DIGIT, big("#{nines}.99")}, {EVERY_DIGIT, fixed("#{nines}.99")}, {EVERY_DIGIT, fixed("#{nines}.99")}}
    rows << {server("#{nines}9"), {EVERY_DIGIT, exact("#{nines}9")}, {EVERY_DIGIT, big("#{nines}9")}, {TOO_MANY_DIGITS, refused(PAST_36)}, {TOO_MANY_DIGITS, refused(PAST_36)}}
    forty = "#{nines}999.9"
    past_38 = {TOO_MANY_DIGITS, refused(PAST_38)}
    {% if Grant::BIG_DECIMAL_SUPPORT %}
      rows << {server(forty), {EVERY_DIGIT, exact(forty)}, {EVERY_DIGIT, big(forty)}, past_38, past_38}
    {% else %}
      rows << {server(forty), past_38, past_38, past_38, past_38}
    {% end %}
    rows << {server("NaN"), no_number, no_number, no_number, no_number}

    # SQLite
    rows << {1999_i64, {AS_GIVEN, Answer.new("Int64", "1999")}, {BIG_COLUMN, big("1999")}, {COEFFICIENT, fixed("19.99")}, {WHOLE_NUMBER, fixed("1999.00")}}
    rows << {Int64::MIN, {AS_GIVEN, Answer.new("Int64", "-9223372036854775808")}, {BIG_COLUMN, big("-9223372036854775808")},
             {COEFFICIENT, fixed("-92233720368547758.08")}, {WHOLE_NUMBER, fixed("-9223372036854775808.00")}}
    rows << {Int64::MAX, {AS_GIVEN, Answer.new("Int64", "9223372036854775807")}, {BIG_COLUMN, big("9223372036854775807")},
             {COEFFICIENT, fixed("92233720368547758.07")}, {WHOLE_NUMBER, fixed("9223372036854775807.00")}}
    rows << {19.99, {AS_GIVEN, Answer.new("Float64", "19.99")}, {BIG_COLUMN, big("19.99")}, {FLOAT_REFUSED, refused(LOST_DIGITS)}, {FLOAT_REFUSED, refused(LOST_DIGITS)}}
    rows << {2.0, {AS_GIVEN, Answer.new("Float64", "2.0")}, {BIG_COLUMN, big("2.0")}, {FLOAT_REFUSED, refused(LOST_DIGITS)}, {FLOAT_REFUSED, refused(LOST_DIGITS)}}
    rows << {Float64::INFINITY, {AS_GIVEN, Answer.new("Float64", "Infinity")}, no_number, {FLOAT_REFUSED, refused(LOST_DIGITS)}, {FLOAT_REFUSED, refused(LOST_DIGITS)}}
    rows << {"19.99", {AS_GIVEN, Answer.new("String", "19.99")}, {BIG_COLUMN, big("19.99")}, {COLUMN_SCALE, fixed("19.99")}, {COLUMN_SCALE, fixed("19.99")}}
    rows << {"7", {AS_GIVEN, Answer.new("String", "7")}, {BIG_COLUMN, big("7")}, {COLUMN_SCALE, fixed("7.00")}, {COLUMN_SCALE, fixed("7.00")}}
    rows << {"", {AS_GIVEN, Answer.new("String", "")}, no_number, no_number, no_number}
    rows << {"seven", {AS_GIVEN, Answer.new("String", "seven")}, no_number, no_number, no_number}
    rows << {"19.99".to_slice, {AS_GIVEN, Answer.new("Slice(UInt8)", "31392e3939")}, {BIG_COLUMN, big("19.99")}, {COLUMN_SCALE, fixed("19.99")}, {COLUMN_SCALE, fixed("19.99")}}
    rows << {Bytes[1, 2], {AS_GIVEN, Answer.new("Slice(UInt8)", "0102")}, no_number, no_number, no_number}

    # The other integers and floats, and one value of every class that a decimal
    # column never holds: a table whose column has another type than the model says.
    rows << {7_i8, {AS_GIVEN, Answer.new("Int8", "7")}, {BIG_COLUMN, big("7")}, {COEFFICIENT, fixed("0.07")}, {WHOLE_NUMBER, fixed("7.00")}}
    rows << {7_i16, {AS_GIVEN, Answer.new("Int16", "7")}, {BIG_COLUMN, big("7")}, {COEFFICIENT, fixed("0.07")}, {WHOLE_NUMBER, fixed("7.00")}}
    rows << {7_i32, {AS_GIVEN, Answer.new("Int32", "7")}, {BIG_COLUMN, big("7")}, {COEFFICIENT, fixed("0.07")}, {WHOLE_NUMBER, fixed("7.00")}}
    rows << {1.5_f32, {AS_GIVEN, Answer.new("Float32", "1.5")}, {BIG_COLUMN, big("1.5")}, {FLOAT_REFUSED, refused(LOST_DIGITS)}, {FLOAT_REFUSED, refused(LOST_DIGITS)}}

    others = [
      true, moment, identifier,
      ["a"], [1_i16], [1_i32], [1_i64], [1.5_f32], [1.5], [true], [identifier], [moment], [Grant::Decimal128.parse("1.5")],
    ] of Reading::DriverValue
    {% if Grant::BIG_DECIMAL_SUPPORT %}
      others << [BigDecimal.new("1.5")]
    {% end %}
    others.each do |value|
      text = value.to_s
      rows << {value, {AS_GIVEN, Answer.new(value.class.to_s, text)}, no_number, no_number, no_number}
    end
    rows
  end

  # The classes of `Grant::Columns::Type` that Grant only binds. No driver
  # returns one.
  NEVER_READ = ["BigDecimal", "Mica::Decimal128", "Mica::Money", "Grant::StoredDecimal"]

  # Every class a driver value can have, from the type itself.
  # collar: none, decimal_reading_spec.cr compares it with the classes of the table
  def self.driver_classes : Array(String)
    {{ Reading::DriverValue.resolve.union_types.map(&.stringify) }} - NEVER_READ
  end

  # collar: none, the table row by row, for .broken_rules and the count in decimal_reading_spec.cr
  def self.cases : Array(Case)
    table.flat_map do |found, undeclared, big, narrow, wide|
      list = [Case.new(found, UNDECLARED, *undeclared), Case.new(found, NARROW, *narrow), Case.new(found, WIDE, *wide)]
      # Without BigDecimal support no column declares one.
      {% if Grant::BIG_DECIMAL_SUPPORT %}
        list << Case.new(found, BIG, *big)
      {% end %}
      list
    end
  end

  # What *reader* gives, in the form of the table.
  # collar: none, .broken_rules and the examples of decimal_reading_spec.cr call it
  def self.answer(reader : Reader, found : Reading::DriverValue, declaration : Reading::Declaration) : Answer
    Answer.of(reader.call(found, declaration))
  rescue error : Grant::DecimalReadError
    Answer.new("Grant::DecimalReadError", error.message.to_s.split(": ", 2)[1].split(". To get it as text").first)
  rescue error
    Answer.new(error.class.to_s, error.message.to_s)
  end

  # Each rule that *reader* breaks, once, with the first combination that shows it.
  # collar: none, a tool of the specs; decimal_reading_spec.cr shows it naming every rule
  def self.broken_rules(reader : Reader) : Hash(String, String)
    broken = {} of String => String
    cases.each do |entry|
      given = answer(reader, entry.found, entry.declaration)
      next if given == entry.answer || broken.has_key?(entry.rule)
      broken[entry.rule] = "#{entry.found.inspect} in #{entry.declaration.inspect} gave #{given.inspect}, expected #{entry.answer.inspect}"
    end
    broken
  end

  # Every declaration a Decimal128 column can have (1 to 38 digits, each scale up
  # to all of them) with its smallest, largest and three middle amounts, in each
  # form a database keeps them. The expected digits are cut from the text, not
  # calculated. Returns the number of readings and those that differ.
  # collar: none, a tool of the specs; decimal_reading_spec.cr and big_decimal_opt_in_spec.cr run it
  def self.every_declaration(reader : Reader) : {UInt32, Array(String)}
    count = 0_u32
    wrong = [] of String
    (1_u8..38_u8).each do |precision|
      (0_u8..precision).each do |scale|
        declaration = Reading::Declaration.new(:fixed, precision, scale)
        ["0", "1", "-1", "9" * precision, "-" + "9" * precision].each do |units|
          negative = units.starts_with?('-')
          digits = units.lchop('-').rjust(scale.to_i32 + 1, '0')
          whole = digits[0, digits.size - scale]
          text = "#{'-' if negative}#{whole}#{'.' if scale > 0}#{digits[(digits.size - scale)..]}"
          forms = [server(text), text, text.to_slice] of Reading::DriverValue
          forms << units.to_i64 if precision <= 18
          forms.each do |form|
            count += 1
            given = answer(reader, form, declaration)
            wrong << "#{form.inspect} as DECIMAL(#{precision}, #{scale}) gave #{given.text}" unless given == fixed(text)
          end
        end
      end
    end
    {count, wrong}
  end
end
