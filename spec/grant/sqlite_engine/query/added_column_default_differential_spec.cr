require "../../../support/sqlite_engine/stated_answers"

# What a row written before ALTER TABLE ... ADD COLUMN reads in the new column:
# the DEFAULT, as the column's type stores it. A row written afterward reads
# the same value. An integer past 64 bits differs between the two, since the
# older row takes it as text: a TEXT column keeps its digits as written, and a
# NUMERIC or INTEGER column keeps -2^63 a REAL, which a newer row stores as an
# INTEGER.
#
# C SQLite before 3.55.0 kept a literal with a fraction or an exponent as written
# in a TEXT column, so `DEFAULT 1.50` read '1.50' in older rows and '1.5' in
# newer ones. In 3.55.0 it is a number first (valueFromExpr).
module AddedColumnDefault
  alias Value = Grant::SQLiteEngine::Value

  # A literal and what each kind of column stores of it: *any* in a
  # column without a type, *whole* in NUMERIC and INTEGER. *long_digits* is what
  # the TEXT column of an older row holds of an integer past 64 bits.
  record Literal, sql : String, text : String, real : Float64, any : Value, whole : Value, long_digits : String? = nil

  LITERALS = [
    Literal.new("1.50", "1.5", 1.5, 1.5, 1.5),
    Literal.new("7.0", "7.0", 7.0, 7.0, 7_i64),
    Literal.new("007.250", "7.25", 7.25, 7.25, 7.25),
    Literal.new("1e3", "1000.0", 1000.0, 1000.0, 1000_i64),
    Literal.new("1_000.50", "1000.5", 1000.5, 1000.5, 1000.5),
    Literal.new("0.1234567890123456789", "0.12345678901234568", 0.12345678901234568, 0.12345678901234568, 0.12345678901234568),
    Literal.new("5e-324", "4.9406564584124654e-324", 5e-324, 5e-324, 5e-324),
    Literal.new("9e999", "Inf", Float64::INFINITY, Float64::INFINITY, Float64::INFINITY),
    Literal.new("42", "42", 42.0, 42_i64, 42_i64),
    Literal.new("9223372036854775807", "9223372036854775807", 2.0 ** 63, Int64::MAX, Int64::MAX),
    Literal.new("9223372036854775809", "9.2233720368547758e+18", 2.0 ** 63, 2.0 ** 63, 2.0 ** 63, long_digits: "9223372036854775809"),
    Literal.new("99999999999999999999", "1.0e+20", 1e20, 1e20, 1e20, long_digits: "99999999999999999999"),
  ]

  SIGNS = {"" => false, "+" => false, "-" => true}
  TYPES = ["TEXT", "VARCHAR(20)", "REAL", "", "BLOB", "NUMERIC", "INTEGER"]

  # Both kinds of table, each created anew for every literal.
  TABLES = {
    "a rowid table"         => "CREATE TABLE t(id INTEGER PRIMARY KEY, n)",
    "a WITHOUT ROWID table" => "CREATE TABLE t(id INTEGER PRIMARY KEY, n) WITHOUT ROWID",
  }

  # What the older and the newer row hold in a column of *type*.
  def self.stored(literal : Literal, type : String, negative : Bool) : {Value, Value}
    case type
    when "TEXT", "VARCHAR(20)"
      minus = negative ? "-" : ""
      {minus + (literal.long_digits || literal.text), minus + literal.text}
    when "REAL"
      value = negated(literal.real, negative)
      {value, value}
    when "", "BLOB"
      value = negated(literal.any, negative)
      {value, value}
    else
      value = negated(literal.whole, negative)
      {value, value.is_a?(Float64) && value == -(2.0 ** 63) ? Int64::MIN : value}
    end
  end

  private def self.negated(value : Value, negative : Bool) : Value
    return value unless negative
    value.is_a?(Int64 | Float64) ? -value : value
  end
end

describe "The DEFAULT of an added column next to C SQLite (#522)" do
  AddedColumnDefault::TABLES.each do |name, create|
    StatedAnswers.check "reads each literal as the column's type stores it, in rows older and newer than the column of #{name}" do |answers|
      AddedColumnDefault::LITERALS.cartesian_product(AddedColumnDefault::SIGNS.to_a, AddedColumnDefault::TYPES).each do |literal, (sign, negative), type|
        older, newer = AddedColumnDefault.stored(literal, type, negative)
        [sign + literal.sql, "(#{sign}#{literal.sql})"].each do |default|
          answers.about("#{type} DEFAULT #{default}:")
          answers.run([create, "INSERT INTO t VALUES (1, 0)", "ALTER TABLE t ADD COLUMN c #{type} DEFAULT #{default}", "INSERT INTO t(id, n) VALUES (2, 0)"])
          answers.expect("SELECT c FROM t ORDER BY id", [[older], [newer]])
          answers.expect("SELECT count(*) FROM t WHERE c = (SELECT c FROM t WHERE id = 1)", [[older == newer ? 2_i64 : 1_i64]])
          answers.run(["CREATE INDEX i ON t(c)", "UPDATE t SET n = 1"])
          # The UPDATE stores the older row's value as its column's type stores
          # it: the digits stay text, and a REAL -2^63 becomes an INTEGER.
          answers.expect("SELECT c FROM t ORDER BY id", [[older.is_a?(String) ? older : newer], [newer]])
          answers.expect("PRAGMA integrity_check", [["ok"]])
          answers.run(["DROP TABLE t"])
        end
      end
    end
  end
end
