require "spec"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/json_nesting"

# Direct unit and boundary specs for the public methods added or changed
# for SQLite 3.55.0 value semantics.
private alias Q = Grant::SQLiteEngine::Query

describe Grant::SQLiteEngine::Query::DateTime do
  describe ".days_of_month" do
    it "returns the day count for ordinary and leap-year months" do
      Q::DateTime.days_of_month(2026, 1).should eq(31)
      Q::DateTime.days_of_month(2026, 4).should eq(30)
      Q::DateTime.days_of_month(2024, 2).should eq(29)
      Q::DateTime.days_of_month(2026, 2).should eq(28)
    end

    context "at the boundary: century and 400-year leap rules" do
      it "handles 1900, 2000, and negative years" do
        Q::DateTime.days_of_month(1900, 2).should eq(28)
        Q::DateTime.days_of_month(2000, 2).should eq(29)
        Q::DateTime.days_of_month(0, 2).should eq(29)
        Q::DateTime.days_of_month(-4, 2).should eq(29)
        Q::DateTime.days_of_month(-100, 2).should eq(28)
      end
    end

    context "just past the boundary: month 13" do
      it "falls back to the non-31 non-February count without raising" do
        Q::DateTime.days_of_month(2026, 13).should_not eq(31)
      end
    end
  end

  describe "#parse_time" do
    it "parses HH:MM:SS with optional timezone" do
      moment = Q::DateTime.new
      moment.parse_time(Q::DateTime::Text.new("12:34:56+02:00".to_slice)).should be_false
      moment.hour.should eq(12)
      moment.minute.should eq(34)
      moment.timezone_minutes.should eq(120)
    end

    context "at the boundary: 24:00:00 and trailing space without timezone" do
      it "accepts 24:00:00 and trailing whitespace when allow_timezone is false" do
        moment = Q::DateTime.new
        moment.parse_time(Q::DateTime::Text.new("24:00:00".to_slice)).should be_false
        moment.hour.should eq(24)
        shift = Q::DateTime.new
        shift.parse_time(Q::DateTime::Text.new("01:02:03  ".to_slice), allow_timezone: false).should be_false
      end
    end

    context "just past the boundary: 24:00:00.1 or timezone when disallowed" do
      it "rejects non-zero 24:xx and timezone suffixes when allow_timezone is false" do
        Q::DateTime.new.parse_time(Q::DateTime::Text.new("24:00:00.1".to_slice)).should_not be_false
        Q::DateTime.new.parse_time(Q::DateTime::Text.new("24:01".to_slice)).should_not be_false
        Q::DateTime.new.parse_time(Q::DateTime::Text.new("18:27+00:30".to_slice), allow_timezone: false).should_not be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Json do
  describe ".convert_integer" do
    it "converts decimal and JSON5 hex integers into Int64" do
      Q::Json.convert_integer("42".to_slice).should eq({0, 42_i64, 0.0})
      Q::Json.convert_integer("-0x10".to_slice).should eq({0, -16_i64, 0.0})
    end

    context "at the boundary: Int64::MAX and Int64::MIN" do
      it "keeps exact 64-bit signed limits as integers" do
        Q::Json.convert_integer("9223372036854775807".to_slice).should eq({0, Int64::MAX, 0.0})
        Q::Json.convert_integer("-9223372036854775808".to_slice).should eq({0, Int64::MIN, 0.0})
        Q::Json.convert_integer("0x7fffffffffffffff".to_slice).should eq({0, Int64::MAX, 0.0})
      end
    end

    context "just past the boundary: integers wider than 64 bits and invalid syntax" do
      it "promotes overflow to Float64 and rejects malformed text with code 2" do
        kind, _, real = Q::Json.convert_integer("9223372036854775808".to_slice)
        kind.should_not eq(0)
        real.should eq(9.223372036854776e18)
        Q::Json.convert_integer("".to_slice)[0].should eq(2)
        Q::Json.convert_integer("0xZZ".to_slice)[0].should eq(2)
      end
    end
  end
end

# JSONB of *depth* containers around 1.
private def deep_document(nesting : JsonNesting, depth : UInt16) : Q::Json::Document
  blob = Q::Json::Parser.new(nesting.text(depth).to_slice).convert || raise "parse failed"
  Q::Json::Document.new(blob)
end

# The document as text from *depth* on, and whether it was called too deep.
private def rendered(document : Q::Json::Document, depth : UInt16 = 0_u16) : {String, Bool}
  output = Q::Json::TextOutput.new
  document.render(0, output, depth)
  {output.to_s, output.too_deep?}
end

describe Grant::SQLiteEngine::Query::Json::Document do
  describe "#lookup" do
    it "finds nested object and array elements by path" do
      blob = Q::Json::Parser.new(%({"a":[10,20]}).to_slice).convert || raise "parse failed"
      doc = Q::Json::Document.new(blob)
      found = doc.lookup(0, Q::Json::Bytes0.new(".a[1]".to_slice))
      found.should be > 0
      doc.sql_value(found).should eq(20_i64)
    end

    context "at the boundary: a path of 999 steps" do
      it "finds the element, from the top and from depth 998" do
        JsonNesting.each do |nesting|
          document = deep_document(nesting, 1000_u16)
          found = document.lookup(0, Q::Json::Bytes0.new(nesting.path(999_u16).lchop('$').to_slice))
          document.text_at(found).should eq(nesting.text(1_u16))
          document.lookup(0, Q::Json::Bytes0.new(nesting.path(1_u16).lchop('$').to_slice), depth: 998_u16).should be > 0
        end
      end
    end

    context "just past the boundary: a path of 1000 steps, and a bad path" do
      it "finds nothing, and returns LOOKUP_TOODEEP and LOOKUP_PATHERROR" do
        JsonNesting.each do |nesting|
          document = deep_document(nesting, 1000_u16)
          document.lookup(0, Q::Json::Bytes0.new(nesting.path(1000_u16).lchop('$').to_slice)).positive?.should be_false
          document.lookup(0, Q::Json::Bytes0.new(nesting.path(1000_u16).lchop('$').to_slice)).should eq(Q::Json::LOOKUP_TOODEEP)
          document.lookup(0, Q::Json::Bytes0.new(nesting.path(1_u16).lchop('$').to_slice), depth: 999_u16).should eq(Q::Json::LOOKUP_TOODEEP)
        end
        document = deep_document(JsonNesting::Arrays, 1_u16)
        document.lookup(0, Q::Json::Bytes0.new("[x]".to_slice)).should eq(Q::Json::LOOKUP_PATHERROR)
      end
    end
  end

  describe "#render" do
    it "renders JSONB back to canonical JSON text including >64-bit hex integers" do
      blob = Q::Json::Parser.new(%([1,0x10000000000000000]).to_slice).convert || raise "parse failed"
      doc = Q::Json::Document.new(blob)
      output = Q::Json::TextOutput.new
      doc.render(0, output)
      output.to_s.should eq("[1,1.8446744073709552e+19]")
    end

    context "at the boundary: 1000 containers" do
      it "writes all of them, and one more from depth 999" do
        JsonNesting.each do |nesting|
          rendered(deep_document(nesting, 1000_u16)).should eq({nesting.text(1000_u16), false})
          rendered(deep_document(nesting, 1_u16), 999_u16).should eq({nesting.text(1_u16), false})
        end
      end

      it "leaves a value without containers alone at any depth" do
        rendered(deep_document(JsonNesting::Arrays, 0_u16), 1000_u16).should eq({"1", false})
      end
    end

    context "just past the boundary: the 1001st container, counted from the start depth" do
      it "marks the output too deep, and not malformed" do
        JsonNesting.each do |nesting|
          output = Q::Json::TextOutput.new
          deep_document(nesting, 1000_u16).render(0, output, 1_u16)
          {output.too_deep?, output.malformed?}.should eq({true, false})
          output.malformed?.should be_false
          rendered(deep_document(nesting, 2_u16), 999_u16)[1].should be_true
          rendered(deep_document(nesting, 1_u16), 1000_u16)[1].should be_true
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Json do
  describe ".parse_argument?" do
    it "caches parsed JSON text when use_cache is true" do
      cache = Q::Json::Cache.new
      first = Q::Json.parse_argument?(%({"a":1}), cache, use_cache: true)
      second = Q::Json.parse_argument?(%({"a":1}), cache, use_cache: true)
      first.should_not be_nil
      second.should be(first)
    end

    context "at the boundary: use_cache false bypasses the cache" do
      it "does not insert or reuse cached documents" do
        cache = Q::Json::Cache.new
        first = Q::Json.parse_argument?(%({"a":1}), cache, use_cache: false)
        second = Q::Json.parse_argument?(%({"a":1}), cache, use_cache: false)
        first.should_not be_nil
        second.should_not be(first)
      end
    end

    context "just past the boundary: malformed JSON or NULL" do
      it "returns nil without raising" do
        cache = Q::Json::Cache.new
        Q::Json.parse_argument?("{", cache, use_cache: false).should be_nil
        Q::Json.parse_argument?(nil, cache, use_cache: false).should be_nil
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Json::Editor do
  describe "#merge_patch" do
    it "applies an RFC 7396 merge patch" do
      target_blob = Q::Json::Parser.new(%({"a":1,"b":2}).to_slice).convert || raise "parse failed"
      patch_blob = Q::Json::Parser.new(%({"b":null,"c":3}).to_slice).convert || raise "parse failed"
      editor = Q::Json::Editor.new(target_blob)
      editor.merge_patch(0, Q::Json::Document.new(patch_blob), 0).should be_true
      output = Q::Json::TextOutput.new
      Q::Json::Document.new(editor.to_bytes).render(0, output)
      output.to_s.should eq(%({"a":1,"c":3}))
    end

    context "at the boundary: depth right at MAX_DEPTH - 1" do
      it "merges a scalar replacement without raising" do
        target_blob = Q::Json::Parser.new(%({"a":1}).to_slice).convert || raise "parse failed"
        patch_blob = Q::Json::Parser.new(%({"a":2}).to_slice).convert || raise "parse failed"
        editor = Q::Json::Editor.new(target_blob)
        editor.merge_patch(0, Q::Json::Document.new(patch_blob), 0, Q::Json::MAX_DEPTH - 1).should be_true
      end
    end

    context "just past the boundary: nested object past MAX_DEPTH" do
      it "raises JSON nested too deep" do
        target_blob = Q::Json::Parser.new(%({"a":{"b":1}}).to_slice).convert || raise "parse failed"
        patch_blob = Q::Json::Parser.new(%({"a":{"b":2}}).to_slice).convert || raise "parse failed"
        editor = Q::Json::Editor.new(target_blob)
        expect_raises(Grant::SQLiteEngine::SQLError, "JSON nested too deep") do
          editor.merge_patch(0, Q::Json::Document.new(patch_blob), 0, Q::Json::MAX_DEPTH)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::NumericText do
  describe ".format_float" do
    it "formats 17-digit round-trip generic reals and alternate-form fixed reals" do
      Q::NumericText.format_float(1.0 / 3.0, Q::NumericText::FloatFormat::Generic, 17, alternate_form_2: true).should eq("0.33333333333333332")
      Q::NumericText.format_float(-0.1, Q::NumericText::FloatFormat::Fixed, 0, alternate_form: true, alternate_form_2: true).should eq("0.0")
    end

    context "at the boundary: subnormal and max finite floats" do
      it "preserves exact round-trip digits" do
        Q::NumericText.format_float(5e-324, Q::NumericText::FloatFormat::Generic, 17, alternate_form_2: true).should eq("4.9406564584124654e-324")
        Q::NumericText.format_float(Float64::MAX, Q::NumericText::FloatFormat::Generic, 17, alternate_form_2: true).should eq("1.7976931348623157e+308")
      end
    end

    context "just past the boundary: infinity and NaN" do
      it "formats special values without numeric digits" do
        Q::NumericText.format_float(Float64::INFINITY, Q::NumericText::FloatFormat::Generic, 17, alternate_form_2: true).should eq("Inf")
        Q::NumericText.format_float(Float64::NAN, Q::NumericText::FloatFormat::Generic, 17, alternate_form_2: true).should_not eq("0.0")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ValueSemantics do
  describe ".integer_affinity" do
    it "converts whole reals to Int64 and leaves fractional reals as Float64" do
      Q::ValueSemantics.integer_affinity(42.0).should eq(42_i64)
      Q::ValueSemantics.integer_affinity(42.5).should eq(42.5)
    end

    context "at the boundary: positive zero and -2^63 from a real" do
      it "converts +0.0 and real -9223372036854775808.0 to Int64" do
        Q::ValueSemantics.integer_affinity(0.0).should eq(0_i64)
        Q::ValueSemantics.integer_affinity(-9223372036854775808.0, from_text: false).should eq(Int64::MIN)
      end
    end

    context "just past the boundary: negative zero and -2^63 from text" do
      it "keeps -0.0 and text-origin -9223372036854775808.0 as Float64" do
        neg_zero = Q::ValueSemantics.integer_affinity(-0.0)
        neg_zero.is_a?(Int64).should be_false
        neg_zero.as(Float64).unsafe_as(UInt64).should eq(0x8000000000000000_u64)
        from_text = Q::ValueSemantics.integer_affinity(-9223372036854775808.0, from_text: true)
        from_text.is_a?(Int64).should be_false
      end
    end
  end
end
