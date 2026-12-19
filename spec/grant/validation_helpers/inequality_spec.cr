require "../../spec_helper"

describe Grant::ValidationHelpers do
  context "Less Than" do
    it "should work for less_than" do
      less_than_test = Validators::LessThanTest.new

      less_than_test.int_32_lt = 10
      less_than_test.float_32_lt = 20.5.to_f32

      less_than_test.int_32_lte = 52
      less_than_test.float_32_lte = 155.55.to_f32

      less_than_test.save

      less_than_test.errors.size.should eq 4
      less_than_test.errors[0].message.should eq "int_32_lt must be less than 10"
      less_than_test.errors[1].message.should eq "float_32_lt must be less than 20.5"
      less_than_test.errors[2].message.should eq "int_32_lte must be less than or equal to 50"
      less_than_test.errors[3].message.should eq "float_32_lte must be less than or equal to 100.25"

      less_than_test_nil = Validators::LessThanTest.new

      expect_raises(Exception, "Nil assertion failed") do
        less_than_test_nil.save
      end
    end
  end

  context "Greater Than" do
    it "should work for greater_than" do
      greater_than_test = Validators::GreaterThanTest.new

      greater_than_test.int_32_lt = 10
      greater_than_test.float_32_lt = 20.5.to_f32

      greater_than_test.int_32_lte = 49
      greater_than_test.float_32_lte = 100.20.to_f32

      greater_than_test.save

      greater_than_test.errors.size.should eq 4
      greater_than_test.errors[0].message.should eq "int_32_lt must be greater than 10"
      greater_than_test.errors[1].message.should eq "float_32_lt must be greater than 20.5"
      greater_than_test.errors[2].message.should eq "int_32_lte must be greater than or equal to 50"
      greater_than_test.errors[3].message.should eq "float_32_lte must be greater than or equal to 100.25"

      greater_than_test = Validators::GreaterThanTest.new

      expect_raises(Exception, "Nil assertion failed") do
        greater_than_test.save
      end
    end
  end

  describe "validate_less_than" do
    it "accepts values well below each bound" do
      valid_less_than.valid?.should be_true
    end

    context "at the boundary: one below 10 and 20.5, the bounds 50 and 100.25 with or_equal_to, and each type's lowest value" do
      it "accepts one below each strict bound and each inclusive bound, one field at a time" do
        less_than_errors(int_32_lt: 9).should be_empty
        less_than_errors(float_32_lt: 20.5_f32.prev_float).should be_empty
        less_than_errors(int_32_lte: 50).should be_empty
        less_than_errors(float_32_lte: 100.25_f32).should be_empty
      end

      it "accepts Int32::MIN, -Float32::MAX and negative infinity" do
        less_than_errors(int_32_lt: Int32::MIN).should be_empty
        less_than_errors(int_32_lte: Int32::MIN).should be_empty
        {-Float32::MAX, -Float32::INFINITY}.each do |low|
          less_than_errors(float_32_lt: low).should be_empty
          less_than_errors(float_32_lte: low).should be_empty
        end
      end
    end

    context "just past the boundary: the bounds 10 and 20.5, one above 50 and 100.25, each type's highest value, NaN and nil" do
      it "refuses each strict bound and one above each inclusive bound with its message, one field at a time" do
        less_than_errors(int_32_lt: 10).should eq(["int_32_lt must be less than 10"])
        less_than_errors(float_32_lt: 20.5_f32).should eq(["float_32_lt must be less than 20.5"])
        less_than_errors(int_32_lte: 51).should eq(["int_32_lte must be less than or equal to 50"])
        less_than_errors(float_32_lte: 100.25_f32.next_float).should eq(["float_32_lte must be less than or equal to 100.25"])
      end

      it "refuses Int32::MAX, Float32::MAX, infinity and NaN with their messages" do
        less_than_errors(int_32_lt: Int32::MAX).should eq(["int_32_lt must be less than 10"])
        less_than_errors(int_32_lte: Int32::MAX).should eq(["int_32_lte must be less than or equal to 50"])
        {Float32::MAX, Float32::INFINITY, Float32::NAN}.each do |high|
          less_than_errors(float_32_lt: high).should eq(["float_32_lt must be less than 20.5"])
          less_than_errors(float_32_lte: high).should eq(["float_32_lte must be less than or equal to 100.25"])
        end
      end

      it "raises NilAssertionError for nil in any field, as documented" do
        {"int_32_lt", "float_32_lt", "int_32_lte", "float_32_lte"}.each do |field|
          record = valid_less_than
          case field
          when "int_32_lt"   then record.int_32_lt = nil
          when "float_32_lt" then record.float_32_lt = nil
          when "int_32_lte"  then record.int_32_lte = nil
          else                    record.float_32_lte = nil
          end
          expect_raises(NilAssertionError, /\ANil assertion failed\z/) { record.valid? }
        end
      end
    end
  end

  describe "validate_greater_than" do
    it "accepts values well above each bound" do
      valid_greater_than.valid?.should be_true
    end

    context "at the boundary: one above 10 and 20.5, the bounds 50 and 100.25 with or_equal_to, and each type's highest value" do
      it "accepts one above each strict bound and each inclusive bound, one field at a time" do
        greater_than_errors(int_32_lt: 11).should be_empty
        greater_than_errors(float_32_lt: 20.5_f32.next_float).should be_empty
        greater_than_errors(int_32_lte: 50).should be_empty
        greater_than_errors(float_32_lte: 100.25_f32).should be_empty
      end

      it "accepts Int32::MAX, Float32::MAX and infinity" do
        greater_than_errors(int_32_lt: Int32::MAX).should be_empty
        greater_than_errors(int_32_lte: Int32::MAX).should be_empty
        {Float32::MAX, Float32::INFINITY}.each do |high|
          greater_than_errors(float_32_lt: high).should be_empty
          greater_than_errors(float_32_lte: high).should be_empty
        end
      end
    end

    context "just past the boundary: the bounds 10 and 20.5, one below 50 and 100.25, each type's lowest value, NaN and nil" do
      it "refuses each strict bound and one below each inclusive bound with its message, one field at a time" do
        greater_than_errors(int_32_lt: 10).should eq(["int_32_lt must be greater than 10"])
        greater_than_errors(float_32_lt: 20.5_f32).should eq(["float_32_lt must be greater than 20.5"])
        greater_than_errors(int_32_lte: 49).should eq(["int_32_lte must be greater than or equal to 50"])
        greater_than_errors(float_32_lte: 100.25_f32.prev_float).should eq(["float_32_lte must be greater than or equal to 100.25"])
      end

      it "refuses Int32::MIN, -Float32::MAX, negative infinity and NaN with their messages" do
        greater_than_errors(int_32_lt: Int32::MIN).should eq(["int_32_lt must be greater than 10"])
        greater_than_errors(int_32_lte: Int32::MIN).should eq(["int_32_lte must be greater than or equal to 50"])
        {-Float32::MAX, -Float32::INFINITY, Float32::NAN}.each do |low|
          greater_than_errors(float_32_lt: low).should eq(["float_32_lt must be greater than 20.5"])
          greater_than_errors(float_32_lte: low).should eq(["float_32_lte must be greater than or equal to 100.25"])
        end
      end

      it "raises NilAssertionError for nil in any field, as documented" do
        {"int_32_lt", "float_32_lt", "int_32_lte", "float_32_lte"}.each do |field|
          record = valid_greater_than
          case field
          when "int_32_lt"   then record.int_32_lt = nil
          when "float_32_lt" then record.float_32_lt = nil
          when "int_32_lte"  then record.int_32_lte = nil
          else                    record.float_32_lte = nil
          end
          expect_raises(NilAssertionError, /\ANil assertion failed\z/) { record.valid? }
        end
      end
    end
  end
end

# A LessThanTest whose four fields are inside their bounds.
private def valid_less_than : Validators::LessThanTest
  record = Validators::LessThanTest.new
  record.int_32_lt = 5
  record.float_32_lt = 10.0_f32
  record.int_32_lte = 40
  record.float_32_lte = 50.0_f32
  record
end

# A GreaterThanTest whose four fields are inside their bounds.
private def valid_greater_than : Validators::GreaterThanTest
  record = Validators::GreaterThanTest.new
  record.int_32_lt = 50
  record.float_32_lt = 40.0_f32
  record.int_32_lte = 60
  record.float_32_lte = 200.0_f32
  record
end

# The messages a valid LessThanTest reports after one field changes.
private def less_than_errors(*, int_32_lt : Int32? = nil, float_32_lt : Float32? = nil,
                             int_32_lte : Int32? = nil, float_32_lte : Float32? = nil) : Array(String)
  record = valid_less_than
  int_32_lt.try { |value| record.int_32_lt = value }
  float_32_lt.try { |value| record.float_32_lt = value }
  int_32_lte.try { |value| record.int_32_lte = value }
  float_32_lte.try { |value| record.float_32_lte = value }
  record.valid?
  record.errors.map(&.message.to_s)
end

# The messages a valid GreaterThanTest reports after one field changes.
private def greater_than_errors(*, int_32_lt : Int32? = nil, float_32_lt : Float32? = nil,
                                int_32_lte : Int32? = nil, float_32_lte : Float32? = nil) : Array(String)
  record = valid_greater_than
  int_32_lt.try { |value| record.int_32_lt = value }
  float_32_lt.try { |value| record.float_32_lt = value }
  int_32_lte.try { |value| record.int_32_lte = value }
  float_32_lte.try { |value| record.float_32_lte = value }
  record.valid?
  record.errors.map(&.message.to_s)
end
