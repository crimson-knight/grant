require "spec"
require "../../../../src/grant/sqlite_engine"

# unistr() by itself. integrity_check_differential_spec.cr compares it with C.
describe Grant::SQLiteEngine::Query::ScalarFunctions do
  describe ".unistr" do
    unistr = ->(text : Grant::SQLiteEngine::Value) { Grant::SQLiteEngine::Query::ScalarFunctions.unistr(text) }

    it "replaces an escape by its character and keeps the text around it" do
      unistr.call("ab\\00e9c").should eq("ab\u00e9c")
      unistr.call("a\\\\b").should eq("a\\b")
    end

    context "at the boundary: the smallest and the largest number of each form" do
      it "gives the character" do
        {"\\0001" => "\u{1}", "\\FFFD" => "\u{fffd}", "\\u0001" => "\u{1}", "\\uFFFD" => "\u{fffd}",
         "\\+000001" => "\u{1}", "\\+10FFFF" => "\u{10ffff}", "\\U00000001" => "\u{1}", "\\U0010FFFF" => "\u{10ffff}"}.each do |source, text|
          unistr.call(source).should eq(text)
        end
      end
    end

    it "keeps an empty text and NULL" do
      unistr.call("").should eq("")
      unistr.call(nil).should be_nil
    end

    it "ends the search at a zero byte" do
      unistr.call("a\u0000\\0041").should eq("a\u0000\\0041")
    end

    context "just past the boundary: an escape that is one digit short, or has another character" do
      it "raises C's error" do
        ["\\", "\\004", "\\u004", "\\+00004", "\\U0000004", "\\00g1", "\\x41"].each do |source|
          expect_raises(Grant::SQLiteEngine::Query::SQLError, "invalid Unicode escape") { unistr.call(source) }
        end
      end
    end
  end
end
