require "../../spec_helper"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class LengthLimitRecord < Grant::Base
    connection {{ adapter_literal }}
    table length_limit_records

    column id : Int64, primary: true
    column nickname : String?
    column headline : String?
    column pin : String?
    column zone : String?
    column level_code : String?

    validates_length_of :nickname, minimum: 3, allow_nil: true
    validates_length_of :headline, maximum: 6, allow_nil: true
    validates_length_of :pin, is: 4, allow_nil: true
    validates_length_of :zone, in: 2..4, allow_nil: true
    validates_length_of :level_code, in: 2...5, allow_nil: true
  end

  # The same rules without allow_nil, so nil is measured as empty text.
  class LengthStrictRecord < Grant::Base
    connection {{ adapter_literal }}
    table length_strict_records

    column id : Int64, primary: true
    column nickname : String?
    column headline : String?
    column pin : String?
    column zone : String?
    column level_code : String?

    validates_length_of :nickname, minimum: 3
    validates_length_of :headline, maximum: 6
    validates_length_of :pin, is: 4
    validates_length_of :zone, in: 2..4
    validates_length_of :level_code, in: 2...5
  end
{% end %}

private HUGE = "x" * 1_048_576

# The type and count of every error a LengthLimitRecord with these values reports.
private def length_details(*, nickname : String? = nil, headline : String? = nil, pin : String? = nil,
                           zone : String? = nil, level_code : String? = nil) : Array(Tuple(Symbol?, Int32?))
  record = LengthLimitRecord.new(nickname: nickname, headline: headline, pin: pin, zone: zone, level_code: level_code)
  record.valid?
  record.errors.map { |error| {error.type, error.options[:count]?.as?(Int32)} }
end

# The rendered messages a LengthLimitRecord with these values reports.
private def length_messages(*, nickname : String? = nil, headline : String? = nil, pin : String? = nil,
                            zone : String? = nil, level_code : String? = nil) : Array(String)
  record = LengthLimitRecord.new(nickname: nickname, headline: headline, pin: pin, zone: zone, level_code: level_code)
  record.valid?
  record.errors.map(&.message.to_s)
end

# The error types a LengthStrictRecord reports when every field is nil.
private def strict_nil_errors : Hash(String, Array(Symbol?))
  record = LengthStrictRecord.new
  record.valid?.should be_false
  record.errors.group_by(&.field.to_s).transform_values(&.map(&.type))
end

describe "validates_length_of" do
  describe "minimum:" do
    it "accepts a typical six-character value" do
      length_details(nickname: "abcdef").should be_empty
    end

    context "at the boundary: 3 characters, and nil with allow_nil" do
      it "accepts the minimum, counting characters rather than bytes" do
        length_details(nickname: "abc").should be_empty
        length_details(nickname: "ééé").should be_empty
        length_details(nickname: nil).should be_empty
      end
    end

    context "no upper bound: any length from the minimum up" do
      it "accepts 1,048,576 characters" do
        length_details(nickname: HUGE).should be_empty
      end
    end

    context "just past the boundary: 2 characters, an empty value, and nil without allow_nil" do
      it "refuses each with :too_short, count 3, and its message" do
        {"ab", "éé", ""}.each do |nickname|
          length_details(nickname: nickname).should eq([{:too_short, 3}])
          length_messages(nickname: nickname).should eq(["is too short (minimum is 3 characters)"])
        end
        strict_nil_errors["nickname"].should eq([:too_short])
      end
    end
  end

  describe "maximum:" do
    it "accepts a typical three-character value" do
      length_details(headline: "abc").should be_empty
    end

    context "at the boundary: 0 and 6 characters, and nil" do
      it "accepts an empty value, the maximum, and nil with or without allow_nil" do
        length_details(headline: "").should be_empty
        length_details(headline: "abcdef").should be_empty
        length_details(headline: "éééééé").should be_empty
        length_details(headline: nil).should be_empty
        strict_nil_errors.has_key?("headline").should be_false
      end
    end

    context "just past the boundary: 7 characters and 1,048,576 characters" do
      it "refuses each with :too_long, count 6, and its message" do
        {"abcdefg", "ééééééé", HUGE}.each do |headline|
          length_details(headline: headline).should eq([{:too_long, 6}])
          length_messages(headline: headline).should eq(["is too long (maximum is 6 characters)"])
        end
      end
    end
  end

  describe "is:" do
    it "accepts a typical value of the length" do
      length_details(pin: "9876").should be_empty
    end

    context "at the boundary: exactly 4 characters, and nil with allow_nil" do
      it "accepts exactly the length" do
        length_details(pin: "1234").should be_empty
        length_details(pin: "éééé").should be_empty
        length_details(pin: nil).should be_empty
      end
    end

    context "just past the boundary: 3 and 5 characters, an empty value, 1,048,576 characters, and nil without allow_nil" do
      it "refuses each with :wrong_length, count 4, and its message" do
        {"123", "ééé", "12345", "ééééé", "", HUGE}.each do |pin|
          length_details(pin: pin).should eq([{:wrong_length, 4}])
          length_messages(pin: pin).should eq(["is the wrong length (should be 4 characters)"])
        end
        strict_nil_errors["pin"].should eq([:wrong_length])
      end
    end
  end

  describe "in: with an inclusive range" do
    it "accepts a typical value inside the range" do
      length_details(zone: "abc").should be_empty
    end

    context "at the boundary: 2 and 4 characters, and nil with allow_nil" do
      it "accepts both ends, counting characters" do
        {"ab", "éé", "abcd", "éééé"}.each { |zone| length_details(zone: zone).should be_empty }
        length_details(zone: nil).should be_empty
      end
    end

    context "just past the boundary: 1 and 5 characters, an empty value, 1,048,576 characters, and nil without allow_nil" do
      it "refuses one step below the start with :too_short, count 2" do
        {"a", "é", ""}.each do |zone|
          length_details(zone: zone).should eq([{:too_short, 2}])
          length_messages(zone: zone).should eq(["is too short (minimum is 2 characters)"])
        end
        strict_nil_errors["zone"].should eq([:too_short])
      end

      it "refuses one step past the end with :too_long, count 4" do
        {"abcde", "ééééé", HUGE}.each do |zone|
          length_details(zone: zone).should eq([{:too_long, 4}])
          length_messages(zone: zone).should eq(["is too long (maximum is 4 characters)"])
        end
      end
    end
  end

  describe "in: with an exclusive range" do
    it "accepts a typical value inside the range" do
      length_details(level_code: "abc").should be_empty
    end

    context "at the boundary: 2 characters and one below the excluded end, and nil with allow_nil" do
      it "accepts both, counting characters" do
        {"ab", "éé", "abcd", "éééé"}.each { |level_code| length_details(level_code: level_code).should be_empty }
        length_details(level_code: nil).should be_empty
      end
    end

    context "just past the boundary: 1 character, an empty value, the excluded end, 1,048,576 characters, and nil without allow_nil" do
      it "refuses one step below the start with :too_short, count 2" do
        {"a", "é", ""}.each do |level_code|
          length_details(level_code: level_code).should eq([{:too_short, 2}])
          length_messages(level_code: level_code).should eq(["is too short (minimum is 2 characters)"])
        end
        strict_nil_errors["level_code"].should eq([:too_short])
      end

      it "refuses the excluded end and beyond, reporting the largest allowed length" do
        {"abcde", "ééééé", HUGE}.each do |level_code|
          length_details(level_code: level_code).should eq([{:too_long, 4}])
          length_messages(level_code: level_code).should eq(["is too long (maximum is 4 characters)"])
        end
      end
    end
  end
end

# A LengthTest with a valid title and description, to change one field at a time.
private def valid_length_test : Validators::LengthTest
  record = Validators::LengthTest.new
  record.title = "a typical title"
  record.description = "short"
  record
end

describe "validate_min_length" do
  it "accepts a typical title" do
    valid_length_test.valid?.should be_true
  end

  context "at the boundary: a 5-character title" do
    it "accepts five characters, counting characters" do
      {"abcde", "ééééé"}.each do |title|
        record = valid_length_test
        record.title = title
        record.valid?.should be_true
      end
    end
  end

  context "no upper bound: any length from the minimum up" do
    it "accepts a title of 1,048,576 characters" do
      record = valid_length_test
      record.title = HUGE
      record.valid?.should be_true
    end
  end

  context "just past the boundary: 4 characters, an empty title, and nil" do
    it "refuses 4 characters and an empty title with its message" do
      {"abcd", "éééé", ""}.each do |title|
        record = valid_length_test
        record.title = title
        record.valid?.should be_false
        record.errors.map(&.message).should eq(["title is too short. It must be at least 5"])
      end
    end

    it "raises NilAssertionError for a nil title, as documented" do
      record = valid_length_test
      record.title = nil
      expect_raises(NilAssertionError, /\ANil assertion failed\z/) { record.valid? }
    end
  end
end

describe "validate_max_length" do
  it "accepts a typical description" do
    valid_length_test.valid?.should be_true
  end

  context "at the boundary: an empty description and 25 characters" do
    it "accepts both, counting characters" do
      {"", "a" * 25, "é" * 25}.each do |description|
        record = valid_length_test
        record.description = description
        record.valid?.should be_true
      end
    end
  end

  context "just past the boundary: 26 characters, 1,048,576 characters, and nil" do
    it "refuses 26 characters and 1,048,576 with its message" do
      {"a" * 26, "é" * 26, HUGE}.each do |description|
        record = valid_length_test
        record.description = description
        record.valid?.should be_false
        record.errors.map(&.message).should eq(["description is too long. It must be at most 25"])
      end
    end

    it "raises NilAssertionError for a nil description, as documented" do
      record = valid_length_test
      record.description = nil
      expect_raises(NilAssertionError, /\ANil assertion failed\z/) { record.valid? }
    end
  end
end
