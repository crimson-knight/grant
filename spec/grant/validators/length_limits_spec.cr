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
{% end %}

private def length_error_types(**attributes) : Array(Symbol?)
  record = LengthLimitRecord.new(**attributes)
  record.valid?
  record.errors.map(&.type)
end

describe "validates_length_of" do
  describe "minimum:" do
    it "accepts a typical six-character value" do
      length_error_types(nickname: "abcdef").should be_empty
    end

    context "at the boundary: 3 characters" do
      it "accepts the minimum, counting characters rather than bytes" do
        length_error_types(nickname: "abc").should be_empty
        length_error_types(nickname: "ééé").should be_empty
      end
    end

    context "just past the boundary: 2 characters and an empty value" do
      it "refuses each with :too_short" do
        {"ab", "éé", ""}.each do |nickname|
          length_error_types(nickname: nickname).should eq([:too_short])
        end
      end
    end
  end

  describe "maximum:" do
    it "accepts a typical three-character value" do
      length_error_types(headline: "abc").should be_empty
    end

    context "at the boundary: 0 and 6 characters" do
      it "accepts an empty value and the maximum" do
        length_error_types(headline: "").should be_empty
        length_error_types(headline: "abcdef").should be_empty
        length_error_types(headline: "éééééé").should be_empty
      end
    end

    context "just past the boundary: 7 characters and 1,048,576 characters" do
      it "refuses each with :too_long" do
        {"abcdefg", "ééééééé", "x" * 1_048_576}.each do |headline|
          length_error_types(headline: headline).should eq([:too_long])
        end
      end
    end
  end

  describe "is:" do
    it "accepts a typical value of the length" do
      length_error_types(pin: "9876").should be_empty
    end

    context "at the boundary: exactly 4 characters" do
      it "accepts exactly the length" do
        length_error_types(pin: "1234").should be_empty
        length_error_types(pin: "éééé").should be_empty
      end
    end

    context "just past the boundary: 3 and 5 characters, and an empty value" do
      it "refuses each with :wrong_length" do
        {"123", "12345", ""}.each do |pin|
          length_error_types(pin: pin).should eq([:wrong_length])
        end
      end
    end
  end

  describe "in: with an inclusive range" do
    it "accepts a typical value inside the range" do
      length_error_types(zone: "abc").should be_empty
    end

    context "at the boundary: 2 and 4 characters" do
      it "accepts both ends" do
        length_error_types(zone: "ab").should be_empty
        length_error_types(zone: "abcd").should be_empty
      end
    end

    context "just past the boundary: 1 and 5 characters, and an empty value" do
      it "refuses one step outside each end" do
        length_error_types(zone: "a").should eq([:too_short])
        length_error_types(zone: "").should eq([:too_short])
        length_error_types(zone: "abcde").should eq([:too_long])
      end
    end
  end

  describe "in: with an exclusive range" do
    it "accepts a typical value inside the range" do
      length_error_types(level_code: "abc").should be_empty
    end

    context "at the boundary: 2 characters and one below the excluded end" do
      it "accepts both" do
        length_error_types(level_code: "ab").should be_empty
        length_error_types(level_code: "abcd").should be_empty
      end
    end

    context "just past the boundary: 1 character and the excluded end itself" do
      it "refuses the excluded end, reporting the largest allowed length, and one below the start" do
        record = LengthLimitRecord.new(level_code: "abcde")
        record.valid?.should be_false
        record.errors.details["level_code"].should eq([{:error => :too_long, :count => 4}])
        length_error_types(level_code: "a").should eq([:too_short])
      end
    end
  end
end

describe "validate_min_length and validate_max_length" do
  it "accept a typical title and description" do
    record = Validators::LengthTest.new
    record.title = "a typical title"
    record.description = "short"
    record.valid?.should be_true
  end

  context "at the boundary: a 5-character title and a 25-character description" do
    it "accept the limit itself" do
      record = Validators::LengthTest.new
      record.title = "abcde"
      record.description = "a" * 25
      record.valid?.should be_true
    end
  end

  context "just past the boundary: one character past each limit, and a nil value" do
    it "refuse one character past each limit with its message" do
      record = Validators::LengthTest.new
      record.title = "abcd"
      record.description = "a" * 26
      record.valid?.should be_false
      record.errors.map(&.message).should eq([
        "title is too short. It must be at least 5",
        "description is too long. It must be at most 25",
      ])
    end

    it "raise NilAssertionError for a nil value, as documented" do
      record = Validators::LengthTest.new
      record.description = "short"
      expect_raises(NilAssertionError, /\ANil assertion failed\z/) { record.valid? }
    end
  end
end
