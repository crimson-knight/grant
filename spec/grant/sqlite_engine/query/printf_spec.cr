require "spec"
require "file_utils"
require "digest/sha256"
require "../../../support/sqlite_engine/query_oracle"

# printf() and format() compared with C SQLite 3.51.0 byte for byte: every
# conversion with its flags, widths and precisions (fixed and from an
# argument), the quoting conversions, the argument rules (missing, NULL,
# blob, text read as a number, real read as an integer) and C's limits.
# The forms the engine refuses raise UnsupportedSQL naming the form.
module PrintfSpecFixture
  alias V = Grant::SQLiteEngine::Value
  alias SumResult = Grant::SQLiteEngine::Query::AggregateFunctions::SumAccumulator::Result

  # The pinned reference (#232): 3.51.0 as scripts/build_reference_sqlite.sh
  # builds it from the amalgamation with sha256
  # 1caf7116f2910600d04473ad69d37ec538fa62fa36adccd37b5e0e43647c98be.
  REFERENCE = "3.51.0 2025-11-04 19:38:17 fb2c931ae597f8d00a37574ff67aeed3eced4e5547f9120744ae4bfa8e74527b"

  # Every database file the spec creates lives here and is deleted after
  # the run.
  SCRATCH = Path[Dir.tempdir] / "grant-printf-spec-#{Process.pid}"

  @[Link("sqlite3")]
  lib LibLengthLimit
    # sqlite3_limit(db, SQLITE_LIMIT_LENGTH, value).
    fun limit = sqlite3_limit(database : SQLiteSQLOracle::LibOracle::Database, id : Int32, value : Int32) : Int32
  end

  SQLITE_LIMIT_LENGTH = 0

  # Whether the linked C reports exactly its 8-byte-rounded requests (the
  # Linux reference build), so allocator-decided edges compare with C.
  EXACT_ALLOCATOR_SIZES = {{ flag?(:linux) }}

  # Lowered length limits for the limit's edges: a power of two (a whole
  # number of pages and of 8-byte units) and one that is neither, so the
  # allocator's rounding lets text past the limit and the finished text is
  # refused. Both are past macOS malloc's medium range, as the default is.
  LOWERED_LIMITS = [33_554_432_u32, 33_554_532_u32]

  # One call at the edge of a lowered limit. *allocator_decides* marks a
  # text that reaches the limit through appends: whether C drops it (NULL),
  # keeps it, or refuses it as too big depends on how much the allocator
  # gave beyond the request. The Linux reference reports exactly the 8-byte
  # request, as the engine models; macOS asks malloc_size, which depends on
  # what the process freed before. Those calls are compared with C on Linux
  # and checked against the engine's own model elsewhere.
  struct LimitCall
    getter arguments : Array(V)
    getter? allocator_decides : Bool
    # The engine's outcome under its 8-byte model, for an allocator-decided call.
    getter engine_outcome : String?

    def initialize(@arguments : Array(V), @allocator_decides : Bool, @engine_outcome : String? = nil)
    end
  end

  # Calls at the edges of *limit*. Each step that grows the text, asks for
  # scratch or copies the %c tail is put just under, at and just past the
  # limit.
  def self.limit_calls(limit : UInt32) : Array(LimitCall)
    edge = limit.to_i64
    text = ->(size : Int64, byte : Char) { byte.to_s * size }
    exact = ->(arguments : Array(V)) { LimitCall.new(arguments, false) }
    modeled = ->(arguments : Array(V), outcome : String) { LimitCall.new(arguments, true, outcome) }
    # A text of exactly *limit* bytes whose last allocation was asked for
    # near the limit: the 8-byte rounding leaves room for it unless the
    # limit is itself a multiple of 8.
    at_limit = edge % 8 == 0 ? "NULL" : "text #{edge}"
    # The largest precision whose separated scratch (p + 10 + p / 3) fits.
    separated = (edge - 10) * 3 // 4
    while separated + 1 + 10 + (separated + 1) // 3 <= edge
      separated += 1
    end
    while separated + 10 + separated // 3 > edge
      separated -= 1
    end
    [
      # One append of padding, then the digit.
      exact.call(call_of("%#{edge - 1}d", 1_i64)),
      modeled.call(call_of("%#{edge}d", 1_i64), at_limit),
      exact.call(call_of("%#{edge + 1}d", 1_i64)),
      # A third append after the padding and the digit.
      exact.call(call_of("%#{edge - 4}d%s", 1_i64, "abc")),
      modeled.call(call_of("%#{edge - 3}d%s", 1_i64, "abc"), edge % 8 == 0 ? "NULL" : "text #{edge}"),
      modeled.call(call_of("%#{edge - 2}d%s", 1_i64, "abc"), edge % 8 == 0 ? "NULL" : "error: string or blob too big"),
      # Two halves: the second append reallocates near the limit.
      exact.call(call_of("%s%s", text.call(edge // 2, 'a'), text.call(edge // 2 - 1, 'b'))),
      modeled.call(call_of("%s%s", text.call(edge // 2, 'a'), text.call(edge // 2, 'b')), "NULL"),
      modeled.call(call_of("%s%s", text.call(edge // 2, 'a'), text.call(edge // 2 + 1, 'b')), "NULL"),
      # Many small appends that double the buffer up to the limit.
      exact.call((["%s" * 64] of V) + Array(V).new(64) { text.call(edge // 64 - 1, 'c') }),
      modeled.call((["%s" * 64] of V) + Array(V).new(63) { text.call(edge // 64, 'c') } + [text.call(edge - 63 * (edge // 64), 'c')] of V, "NULL"),
      # %c's doubling tail copy, one- and two-byte characters.
      exact.call(call_of("%.*c", edge - 1, "x")),
      modeled.call(call_of("%.*c", edge, "x"), at_limit),
      modeled.call(call_of("%.*c", edge + 1, "x"), "NULL"),
      exact.call(call_of("%.*c", edge // 2 - 1, "é")),
      modeled.call(call_of("%.*c", edge // 2, "é"), at_limit),
      modeled.call(call_of("%.*c", edge // 2 + 1, "é"), "NULL"),
      # Integer scratch: precision + 10, and a third more with separators.
      exact.call(call_of("%.*d", edge - 11, 7_i64)), exact.call(call_of("%.*d", edge - 10, 7_i64)),
      exact.call(call_of("%.*d", edge - 9, 7_i64)),
      exact.call(call_of("%,.*d", separated, 7_i64)), exact.call(call_of("%,.*d", separated + 1, 7_i64)),
      # Float scratch: width + precision + 15.
      exact.call(call_of("%*f", edge - 22, 1.5)), exact.call(call_of("%*f", edge - 21, 1.5)),
      exact.call(call_of("%*f", edge - 20, 1.5)),
      # Quoting scratch: the text, its doubled quotes and 3.
      exact.call(call_of("%q", text.call(edge - 4, 'q'))), exact.call(call_of("%q", text.call(edge - 3, 'q'))),
      exact.call(call_of("%q", text.call(edge - 2, 'q'))),
      exact.call(call_of("%Q", text.call(edge - 5, 'q') + "'")), exact.call(call_of("%Q", text.call(edge - 4, 'q') + "'")),
      # A refused form after the text is gone: C gives NULL.
      exact.call(call_of("%*d%n", edge + 1, 1_i64)),
    ]
  end

  def self.call_of(*values : V) : Array(V)
    list = [] of V
    values.each { |value| list << value }
    list
  end

  # The outcome of one call as a short comparable text: NULL, the error,
  # or the text's size and digest.
  def self.outcome_token(value : V, error : String?) : String
    return "error: #{error}" if error
    case value
    when Nil    then "NULL"
    when String then "text #{value.bytesize} #{Digest::SHA256.hexdigest(value)}"
    else             "other #{value.inspect}"
    end
  end

  INTEGERS = ["0", "1", "-1", "7", "-42", "1234567", "-1234567", "9223372036854775807", "-9223372036854775808",
              "4294967296", "255", "8"]
  REALS = ["0.0", "-0.0", "1.0", "-1.0", "0.5", "1.5", "2.5", "-2.5", "3.14159265358979", "0.000123456", "-0.0001",
           "123456789.987654321", "1e300", "-1e300", "1e-300", "5e-324", "1.7976931348623157e308", "9.5", "0.05",
           "99999.95", "1e15", "1e16", "1e17", "123456.789e3", "1e999", "-1e999", "0.1", "2.2250738585072014e-308"]
  TEXTS = ["'abc'", "''", "NULL", "'it''s'", "'a\"b'", "'héllo'", "'😀 face'", "x'414243'", "x''", "x'610062'",
           "zeroblob(2)", "'12abc'", "' 12'", "'1e3'", "'0x10'", "'-7.9'", "'abc' || char(1) || 'd' || char(10)",
           "'back\\slash'", "char(31) || 'x' || char(16)", "42", "-1.5", "1e300"]

  INTEGER_FORMATS = ["%d", "%i", "%u", "%x", "%X", "%o", "%5d", "%-5d|", "%05d", "%+d", "% d", "%+05d", "%-+8d|",
                     "%,d", "%,u", "%,012d", "%,.10d", "%.0d", "%.3d", "%8.3d", "%-8.3d|", "%#x", "%#X", "%#o",
                     "%#010x", "%#10x", "%#.6o", "%,x", "%+u", "%+x", "% o", "%ld", "%lld", "%lu", "%lx",
                     "%.36d", "%.37d", "%.40x", "%,.40d", "%025d", "%-025d|", "%0,15d", "%30d"]
  REAL_FORMATS = ["%f", "%e", "%E", "%g", "%G", "%.0f", "%.0e", "%.0g", "%.1f", "%.2f", "%.3e", "%.10g", "%.15g",
                  "%.16g", "%.17g", "%.20f", "%.20e", "%.30g", "%.50f", "%10.2f", "%-10.2f|", "%010.2f", "%+f",
                  "% f", "%+e", "%+010.3e", "%#.0f", "%#.0e", "%#g", "%#.3g", "%#.2f", "%#+.2f", "%,f", "%,.2f",
                  "%,.0f", "%,g", "%,e", "%015f", "%-015f|", "%0+15.4g", "%G", "%.0G", "%#G", "%30.20e", "%.3f",
                  "%5.1f", "%.100f", "%.330f"]
  TEXT_FORMATS = ["%s", "%z", "%.0s", "%.2s", "%10s", "%-10s|", "%10.2s", "%c", "%5c", "%-5c|", "%.3c", "%5.3c",
                  "%-5.3c|", "%.0c", "%.1c", "%.10c", "%2.10c", "%q", "%Q", "%w", "%.2q", "%.3Q", "%10q", "%-10Q|",
                  "%#q", "%#Q", "%#w", "%#.4q", "%,s", "%+s", "%05s"]

  # Whole calls: missing arguments, odd formats, `*` widths and
  # precisions, and C's caps.
  CALLS = [
    "printf()", "format()", "printf(NULL)", "printf(NULL, 1)", "printf('')", "printf(x'')", "printf('plain')",
    "printf('%')", "printf('a%')", "printf('%5')", "printf('%-')", "printf('%l')", "printf('%5l')",
    "printf('ab%ycd%d', 1)", "printf('%5.2-d', 1)", "printf('%.5.3d', 1)", "printf('%5*d', 1)",
    "printf('%**d', 1, 2)", "printf('%*')", "printf('%.*')", "printf('a' || char(0) || '%d', 1)",
    "printf(5)", "printf(1.5)", "printf(x'2564', 7)", "printf('%d %s %f %c %q %Q %w %x %%')",
    "printf('%s and %s', 'one')", "printf('%d', 1, 2, 3)", "printf('%%')", "printf('%5%|')", "printf('%-5%|')",
    "printf('%05%')", "printf('%*d', 6, 42)", "printf('%-*d|', 6, 42)", "printf('%*d|', -6, 42)",
    "printf('%*.*f', 12, 3, 3.14159)", "printf('%.*s', 2, 'abcdef')", "printf('%.*f', -3, 2.5)",
    "printf('%.*d', -3, 7)", "printf('%.*f', -2147483648, 2.5)", "printf('%*d|', -2147483648, 5)",
    "printf('%*d|', 4294967301, 5)", "printf('%.*f', 4294967298, 1.5)", "printf('%4294967301d|', 5)",
    "printf('%2147483648d|', 5)", "printf('%.4294967298f', 1.5)", "printf('%*.*d', 8, 3, 7)",
    "printf('%*s|', '3', 'x')", "printf('%.*f', '2abc', 1.23456)", "printf('%*d', NULL, 5)",
    "printf('%d-%d', 9223372036854775807, -9223372036854775808)", "printf('%x', -9223372036854775808)",
    "format('%s=%d', 'answer', 42)", "printf('%.*c', 3, 'ab')", "printf('%c%c%c', 'é', '', NULL)",
    "printf('%q', 'a' || char(0) || 'b')", "printf('%Q%Q', 'x')", "printf('%5.3c|', '😀')", "printf('%-5.3c|', '😀')",
    "printf('%,30.2f', 1e20)", "printf('%,f', 1e300)", "printf('%,d', 999)", "printf('%,d', 1000)",
    "printf('%,.4d', 7)", "printf('%,06d', -1234)", "printf('%#,o', 64)",
    # C's limits: the width is kept to 31 bits; past SQLITE_LIMIT_LENGTH the
    # text is NULL. Float precision stops at 100,000,000.
    "printf('%2147483647d', 1)", "printf('%*d', 2147483647, 1)", "printf('%.2147483647d', 1)",
    "printf('%.999999991d', 1)", "printf('%,.749999999d', 1)", "printf('%.*c', 1000000001, 'x')",
    "printf('%1000000000f', 1.5)", "length(printf('%.100000000f', 1.5))",
    "length(printf('%.100000001f', 1.5))", "length(printf('%.2147483647f', 0.25))", "length(printf('%.*c', 1000000, 'é'))",
    "length(printf('%1000000d', 7))", "length(printf('%-1000000s|', 'x'))", "substr(printf('%.1000f', 1e-300), -20)",
    "printf('%.*q', 2147483647, 'it''s')",
    # A refused form after a step where C stops (a scratch buffer past the
    # limit): C gives NULL.
    "printf('%.1000000000d%n', 1)", "printf('%.1000000000d%T', 1)", "printf('%,.749999999d%p', 1)",
    "printf('%*d%!s', 2147483647, 1, 'x')",
    # sum(), total() and avg() of +Inf and -Inf: NaN, which C stores as NULL.
    "printf('%f|%s|%d|%q|%e|%g|%020f|%c', s, s, s, s, s, s, s, s) FROM (SELECT sum(x) s FROM (SELECT 9e999 x UNION ALL SELECT -9e999))",
    "printf('%f|%s', s, typeof(s)) FROM (SELECT total(x) s FROM (SELECT 9e999 x UNION ALL SELECT -9e999))",
    "printf('%f|%s', s, typeof(s)) FROM (SELECT avg(x) s FROM (SELECT 9e999 x UNION ALL SELECT -9e999 UNION ALL SELECT 1))",
    "typeof(sum(x)) || typeof(total(x)) || typeof(avg(x)) FROM (SELECT 9e999 x UNION ALL SELECT -9e999)",
  ]

  # The values a bound parameter can carry that SQL text cannot write.
  BOUND = [
    # C binds a NaN as NULL (sqlite3VdbeMemSetDouble), so printf never sees one.
    {"printf('%f|%e|%g|%d|%s|%5.1f|%s', ?1, ?1, ?1, ?1, ?1, ?1, typeof(?1))", Float64::NAN},
    {"printf('%f|%e|%g|%d|%s', ?1, ?1, ?1, ?1, ?1)", Float64::INFINITY},
    {"printf('%f|%e|%g|%d|%s', ?1, ?1, ?1, ?1, ?1)", (-Float64::INFINITY)},
    {"printf('%d|%u|%x|%o|%s|%f', ?1, ?1, ?1, ?1, ?1, ?1)", Int64::MIN},
    {"printf('%d|%u|%x|%o|%s|%f', ?1, ?1, ?1, ?1, ?1, ?1)", Int64::MAX},
    {"printf('%s|%q|%Q|%w|%c|%d|%f', ?1, ?1, ?1, ?1, ?1, ?1, ?1)", Bytes[0xff, 0xc3, 0x28, 0x00, 0x41]},
    {"printf('%s|%.2s|%c|%d', ?1, ?1, ?1, ?1)", "a\u0000b"},
    {"printf(?1, 5)", "%d%%"},
  ] of {String, V}

  # The refused forms, each with the exact error.
  REFUSED = [
    {"printf('%!d', 1)", "unsupported SQL: printf() flag !"},
    {"format('%!.3s', 'abc')", "unsupported SQL: format() flag !"},
    {"printf('ok %n', 1)", "unsupported SQL: printf() conversion %n"},
    {"printf('%p', 1)", "unsupported SQL: printf() conversion %p"},
    {"printf('%5r', 1)", "unsupported SQL: printf() conversion %r"},
    {"printf('%T')", "unsupported SQL: printf() conversion %T"},
    {"printf('%S')", "unsupported SQL: printf() conversion %S"},
  ]

  # A session on a new database file C SQLite created.
  def self.empty_session(name : String) : Grant::SQLiteEngine::Query::Session
    Dir.mkdir_p(SCRATCH)
    path = (SCRATCH / "#{name}.db").to_s
    connection = SQLiteQueryOracle::Connection.new(path)
    if message = connection.exec("CREATE TABLE t(x)")
      raise "fixture setup failed: #{message}"
    end
    connection.close
    Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path))
  end

  # A seeded mix of flags, widths, precisions and conversions over values
  # of every storage class, as SQL text.
  def self.random_calls(seed : UInt64, count : Int32) : Array(String)
    random = Random::PCG32.new(seed)
    flags = ['-', '+', ' ', '#', '0', ',']
    conversions = "diuxXofeEgGcszqQw%".chars
    # Values whose integer reading, cut to 32 bits as a `*` width or
    # precision is, stays small, so no call builds a huge text.
    values = ["0", "1", "-1", "7", "-42", "255", "9223372036854775807", "-9223372036854775808", "4294967296",
              "0.0", "-0.0", "0.5", "1.5", "-2.5", "3.14159265358979", "0.000123456", "1e300", "-1e300", "1e-300",
              "5e-324", "1.7976931348623157e308", "99999.95", "1e999", "-1e999", "0.1"] + TEXTS
    Array(String).new(count) do
      format = String.build do |io|
        io << '%'
        random.rand(0..3).times { io << flags.sample(random) }
        case random.rand(0..3)
        when 1 then io << random.rand(1..40)
        when 2 then io << '*'
        end
        case random.rand(0..3)
        when 1 then io << '.' << random.rand(0..40)
        when 2 then io << ".*"
        end
        io << conversions.sample(random)
        io << '|'
      end
      arguments = Array(String).new(3) do
        random.rand(0..9) == 0 ? random.rand(-50..50).to_s : values.sample(random)
      end
      "printf('#{format.gsub('\'', "''")}', #{arguments.join(", ")})"
    end
  end
end

Spec.after_suite { FileUtils.rm_rf(PrintfSpecFixture::SCRATCH) }

describe Grant::SQLiteEngine::Query::PrintfFunction do
  Dir.mkdir_p(PrintfSpecFixture::SCRATCH)
  path = (PrintfSpecFixture::SCRATCH / "fixture.db").to_s
  oracle = SQLiteQueryOracle::Connection.new(path)
  if message = oracle.exec("CREATE TABLE formats(id INTEGER PRIMARY KEY, format TEXT); INSERT INTO formats VALUES (1, 'x%ny'), (2, '%d!')")
    raise "fixture setup failed: #{message}"
  end
  session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path))

  describe ".format_arguments" do
    it "formats each argument in turn and gives NULL without a format" do
      arguments = ["%5.2f|%-4s|%,d|%#x|%Q", 3.14159, "ab", 1234567_i64, 255_i64, "it's"] of PrintfSpecFixture::V
      Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(arguments, "printf").should eq(" 3.14|ab  |1,234,567|0xff|'it''s'")
      Grant::SQLiteEngine::Query::PrintfFunction.format_arguments([nil] of PrintfSpecFixture::V, "printf").should be_nil
      Grant::SQLiteEngine::Query::PrintfFunction.format_arguments([] of PrintfSpecFixture::V, "format").should be_nil
    end

    context "at the boundary of the float precision cap (0 and 100,000,000 digits)" do
      it "writes no fraction digit at precision 0" do
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%.0f", 1.5] of PrintfSpecFixture::V, "printf").should eq("2")
      end

      it "writes every digit" do
        text = Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%.100000000f", 1.5] of PrintfSpecFixture::V, "printf").to_s
        text.bytesize.should eq(100_000_002)
        text[0, 4].should eq("1.50")
      end
    end

    context "just past the boundary of C's limits" do
      it "stops float precision at the cap, gives NULL past the length limit and refuses %n" do
        text = Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%.100000001f", 1.5] of PrintfSpecFixture::V, "printf").to_s
        text.bytesize.should eq(100_000_002)
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%.999999991d", 1_i64] of PrintfSpecFixture::V, "printf").should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%2147483647d", 1_i64] of PrintfSpecFixture::V, "printf").should be_nil
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, "unsupported SQL: printf() conversion %n") do
          Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%d%n", 1_i64] of PrintfSpecFixture::V, "printf")
        end
      end
    end

    context "at the boundary: a lowered length limit (0 bytes, and 1,003 and 1,000 bytes)" do
      it "builds empty text under a lowered limit" do
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%s", ""] of PrintfSpecFixture::V, "printf", 1003_u32).should eq("")
      end

      it "builds text of exactly the limit when the limit is not a multiple of 8" do
        text = Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%1003d", 1_i64] of PrintfSpecFixture::V, "printf", 1003_u32)
        text.should eq(" " * 1002 + "1")
      end

      it "builds text one byte under a limit that is a multiple of 8, and gives NULL at it, as C's 8-byte rounding does" do
        text = Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%999d", 1_i64] of PrintfSpecFixture::V, "printf", 1000_u32)
        text.should eq(" " * 998 + "1")
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%1000d", 1_i64] of PrintfSpecFixture::V, "printf", 1000_u32).should be_nil
      end
    end

    context "just past the boundary: a lowered length limit (one byte more)" do
      it "gives NULL for one byte more" do
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%1004d", 1_i64] of PrintfSpecFixture::V, "printf", 1003_u32).should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(["%1001d", 1_i64] of PrintfSpecFixture::V, "printf", 1000_u32).should be_nil
      end
    end

    context "against the pinned C SQLite" do
      differences = ->(calls : Array(String)) do
        calls.compact_map do |call|
          sql = "SELECT #{call}"
          expected = oracle.query(sql)
          actual = SQLiteQueryOracle.engine_query(session, sql)
          found = SQLiteQueryOracle.difference(expected, actual, ordered: true)
          "#{call}: #{found}" if found
        end
      end

      linked = SQLiteSQLOracle.version
      unless linked == PrintfSpecFixture::REFERENCE
        pending "matches the pinned C SQLite #{PrintfSpecFixture::REFERENCE} (the linked libsqlite3 is #{linked})"
        next
      end

      it "matches every integer conversion" do
        calls = PrintfSpecFixture::INTEGER_FORMATS.flat_map do |format|
          (PrintfSpecFixture::INTEGERS + ["3.99", "-3.99", "1e19", "-1e19", "1e999", "-1e999", "'12abc'", "NULL", "x'3132'"]).map { |value| "printf('#{format}', #{value})" }
        end
        differences.call(calls).should eq([] of String)
      end

      it "matches every real conversion" do
        calls = PrintfSpecFixture::REAL_FORMATS.flat_map do |format|
          (PrintfSpecFixture::REALS + ["7", "-9223372036854775808", "'1e3'", "'  2.5x'", "NULL", "x'3132'"]).map { |value| "printf('#{format}', #{value})" }
        end
        differences.call(calls).should eq([] of String)
      end

      it "matches every text, character and quoting conversion" do
        calls = PrintfSpecFixture::TEXT_FORMATS.flat_map do |format|
          PrintfSpecFixture::TEXTS.map { |value| "printf('#{format}', #{value})" }
        end
        differences.call(calls).should eq([] of String)
      end

      it "matches whole calls, argument rules and C's limits" do
        differences.call(PrintfSpecFixture::CALLS).should eq([] of String)
      end

      it "matches values only a bound parameter carries" do
        found = PrintfSpecFixture::BOUND.compact_map do |(call, value)|
          sql = "SELECT #{call}"
          expected = oracle.query(sql, [value])
          actual = SQLiteQueryOracle.engine_query(session, sql, [value])
          difference = SQLiteQueryOracle.difference(expected, actual, ordered: true)
          "#{call} with #{value.inspect}: #{difference}" if difference
        end
        found.should eq([] of String)
      end

      it "matches a refused form C never reaches (after an unknown conversion)" do
        differences.call(["printf('ab%y%n')", "printf('%5.2!f')", "printf('%d%k%p', 1)"]).should eq([] of String)
      end

      it "matches 4,000 seeded random calls" do
        differences.call(PrintfSpecFixture.random_calls(235_u64, 4_000)).should eq([] of String)
      end

      PrintfSpecFixture::LOWERED_LIMITS.each do |limit|
        it "matches C at the edges of a #{limit}-byte length limit" do
          PrintfSpecFixture::LibLengthLimit.limit(oracle.handle, PrintfSpecFixture::SQLITE_LIMIT_LENGTH, limit.to_i32)
          begin
            found = PrintfSpecFixture.limit_calls(limit).compact_map do |call|
              arguments = call.arguments
              actual_error = nil
              begin
                actual = Grant::SQLiteEngine::Query::PrintfFunction.format_arguments(arguments, "printf", limit)
              rescue error : Grant::SQLiteEngine::SQLError | Grant::SQLiteEngine::UnsupportedSQL
                actual_error = error.message
              end
              actual_token = PrintfSpecFixture.outcome_token(actual, actual_error)
              label = "#{arguments[0].to_s[0, 24]} (#{arguments[1..].map { |argument| argument.is_a?(String) ? argument.bytesize : argument }.join(", ")})"
              outcome = call.engine_outcome
              if outcome && !actual_token.starts_with?(outcome)
                "#{label}: engine #{actual_token}, model #{outcome}"
              elsif !call.allocator_decides? || PrintfSpecFixture::EXACT_ALLOCATOR_SIZES
                placeholders = (1..arguments.size).join(", ") { |index| "?#{index}" }
                expected = oracle.query("SELECT printf(#{placeholders})", arguments)
                expected_token = PrintfSpecFixture.outcome_token(expected.list_of_rows.first?.try(&.first?), expected.error)
                "#{label}: C #{expected_token}, engine #{actual_token}" unless expected_token == actual_token
              end
            end
            found.should eq([] of String)
          ensure
            PrintfSpecFixture::LibLengthLimit.limit(oracle.handle, PrintfSpecFixture::SQLITE_LIMIT_LENGTH, 1_000_000_000)
          end
        end
      end
    end
  end

  describe ".refuse_unsupported_forms" do
    it "passes every implemented conversion and flag" do
      Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%-+ #0,5.2d %*.*f %c %s %z %q %Q %w %x %X %o %u %i %e %E %g %G %%".to_slice, "printf").should be_nil
    end

    it "refuses a format read from a row when the call runs" do
      query = session.prepare("SELECT printf(format, 1) FROM formats ORDER BY id")
      error = expect_raises(Grant::SQLiteEngine::UnsupportedSQL) { query.step }
      error.message.should eq("unsupported SQL: printf() conversion %n")
    end

    it "refuses a bound format when the call runs" do
      query = session.prepare("SELECT format(?1)")
      query.bind(1, "%!5.2f")
      error = expect_raises(Grant::SQLiteEngine::UnsupportedSQL) { query.step }
      error.message.should eq("unsupported SQL: format() flag !")
    end

    context "at the boundary: a refused form after a conversion C stops at" do
      it "is never reached, so the format passes" do
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("ab%y%n".to_slice, "printf").should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%5.2!f".to_slice, "printf").should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%d".to_slice + Bytes[0] + "%n".to_slice, "printf").should be_nil
        # Where C might stop or drop the text first, the call decides.
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%.1000000000d%n".to_slice, "printf").should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%s%n".to_slice, "printf").should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%*d%n".to_slice, "printf").should be_nil
        Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%99999999d%n".to_slice, "printf", 100_000_039_u32).should be_nil
      end
    end

    context "just past the boundary: the same form one conversion earlier" do
      it "refuses it" do
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, "unsupported SQL: printf() conversion %n") do
          Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("ab%n%y".to_slice, "printf")
        end
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, "unsupported SQL: format() flag !") do
          Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%!5.2f".to_slice, "format")
        end
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, "unsupported SQL: printf() conversion %n") do
          Grant::SQLiteEngine::Query::PrintfFunction.refuse_unsupported_forms("%99999999d%n".to_slice, "printf", 100_000_040_u32)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ExpressionCompiler do
  session = PrintfSpecFixture.empty_session("compile")

  # The printf() and format() calls: a literal format is checked when the
  # statement is prepared.
  describe "#compile_expression" do
    it "prepares printf() and format() with a literal format" do
      session.prepare("SELECT printf('%d', 1), format('%s', 'x')").column_count.should eq(2)
    end

    PrintfSpecFixture::REFUSED.each do |(call, message)|
      it "refuses #{call} at prepare with #{message.inspect}" do
        error = expect_raises(Grant::SQLiteEngine::UnsupportedSQL) { session.prepare("SELECT #{call}") }
        error.message.should eq(message)
      end
    end

    context "at the boundary: a refused form after a conversion C stops at" do
      it "prepares" do
        session.prepare("SELECT printf('ab%y%n')").column_count.should eq(1)
      end
    end

    context "just past the boundary: a refused form C reaches" do
      it "refuses the prepare" do
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, "unsupported SQL: printf() conversion %n") do
          session.prepare("SELECT printf('ab%n%y')")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PreparedQuery do
  session = PrintfSpecFixture.empty_session("bind")

  describe "#bind" do
    it "binds a NaN as NULL, as sqlite3_bind_double does" do
      query = session.prepare("SELECT typeof(?1), printf('%f', ?1)")
      query.bind(1, Float64::NAN)
      query.step.should be_true
      query.row.should eq(["null", "0.000000"] of PrintfSpecFixture::V)
    end

    context "at the boundary: the first parameter" do
      it "binds it" do
        query = session.prepare("SELECT ?1 + ?2")
        query.bind(1, 1.5)
        query.step.should be_true
        query.row.should eq([nil] of PrintfSpecFixture::V)
      end
    end

    context "just past the boundary: parameter 0" do
      it "raises SQLITE_RANGE's error" do
        query = session.prepare("SELECT ?1 + ?2")
        error = expect_raises(Grant::SQLiteEngine::SQLError, /\Acolumn index out of range\z/) { query.bind(0, 1.5) }
        error.result_code.should eq(Grant::SQLiteEngine::SQLError::RANGE)
      end
    end

    context "at the boundary: the last parameter" do
      it "binds it" do
        query = session.prepare("SELECT ?1 + ?2")
        query.bind(2, 1.5)
        query.step.should be_true
        query.row.should eq([nil] of PrintfSpecFixture::V)
      end
    end

    context "just past the boundary: one past the last parameter" do
      it "raises SQLITE_RANGE's error" do
        query = session.prepare("SELECT ?1 + ?2")
        error = expect_raises(Grant::SQLiteEngine::SQLError, "column index out of range") { query.bind(3, Float64::NAN) }
        error.result_code.should eq(Grant::SQLiteEngine::SQLError::RANGE)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ValueSemantics do
  describe ".double_result" do
    it "keeps a real result" do
      Grant::SQLiteEngine::Query::ValueSemantics.double_result(1.5).should eq(1.5)
    end

    context "at the boundary: the extreme reals" do
      it "keeps the largest finite real, the infinities and negative zero" do
        Grant::SQLiteEngine::Query::ValueSemantics.double_result(Float64::MAX).should eq(Float64::MAX)
        Grant::SQLiteEngine::Query::ValueSemantics.double_result(Float64::INFINITY).should eq(Float64::INFINITY)
        Grant::SQLiteEngine::Query::ValueSemantics.double_result(-Float64::INFINITY).should eq(-Float64::INFINITY)
        Grant::SQLiteEngine::Query::ValueSemantics.double_result(-0.0).should eq(-0.0)
      end
    end

    context "just past the boundary: NaN" do
      it "stores it as NULL, as sqlite3_result_double does" do
        Grant::SQLiteEngine::Query::ValueSemantics.double_result(Float64::NAN).should be_nil
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::AggregateFunctions::SumAccumulator do
  summed = ->(result : Grant::SQLiteEngine::Query::AggregateFunctions::SumAccumulator::Result, values : Array(PrintfSpecFixture::V)) do
    accumulator = Grant::SQLiteEngine::Query::AggregateFunctions::SumAccumulator.new(result)
    values.each { |value| accumulator.step_one(value) }
    accumulator.finish
  end

  describe "#finish" do
    it "adds integers and reals" do
      summed.call(PrintfSpecFixture::SumResult::Sum, [1_i64, 2.5] of PrintfSpecFixture::V).should eq(3.5)
      summed.call(PrintfSpecFixture::SumResult::Total, [1_i64, 2_i64] of PrintfSpecFixture::V).should eq(3.0)
      summed.call(PrintfSpecFixture::SumResult::Average, [1_i64, 2_i64] of PrintfSpecFixture::V).should eq(1.5)
    end

    context "at the boundary: one infinity" do
      it "gives infinity" do
        values = [Float64::INFINITY, 1_i64] of PrintfSpecFixture::V
        summed.call(PrintfSpecFixture::SumResult::Sum, values).should eq(Float64::INFINITY)
        summed.call(PrintfSpecFixture::SumResult::Total, values).should eq(Float64::INFINITY)
        summed.call(PrintfSpecFixture::SumResult::Average, values).should eq(Float64::INFINITY)
      end
    end

    context "just past the boundary: +Inf and -Inf" do
      it "gives NULL for the NaN sum, as C does" do
        values = [Float64::INFINITY, -Float64::INFINITY, 1_i64] of PrintfSpecFixture::V
        summed.call(PrintfSpecFixture::SumResult::Sum, values).should be_nil
        summed.call(PrintfSpecFixture::SumResult::Total, values).should be_nil
        summed.call(PrintfSpecFixture::SumResult::Average, values).should be_nil
      end
    end
  end
end
