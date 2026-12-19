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
      record = Validators::LessThanTest.new
      record.int_32_lt = 5
      record.float_32_lt = 10.0_f32
      record.int_32_lte = 40
      record.float_32_lte = 50.0_f32
      record.valid?.should be_true
    end

    context "at the boundary: one below 10 and 20.5, the bounds 50 and 100.25 with or_equal_to, and Int32::MIN" do
      it "accepts each" do
        record = Validators::LessThanTest.new
        record.int_32_lt = 9
        record.float_32_lt = 20.5_f32.prev_float
        record.int_32_lte = 50
        record.float_32_lte = 100.25_f32
        record.valid?.should be_true

        record.int_32_lt = Int32::MIN
        record.int_32_lte = Int32::MIN
        record.valid?.should be_true
      end
    end

    context "just past the boundary: the bounds 10 and 20.5, one above 50 and 100.25 with or_equal_to, and nil" do
      it "refuses each with its message" do
        record = Validators::LessThanTest.new
        record.int_32_lt = 10
        record.float_32_lt = 20.5_f32
        record.int_32_lte = 51
        record.float_32_lte = 100.25_f32.next_float
        record.valid?.should be_false
        record.errors.map(&.message).should eq([
          "int_32_lt must be less than 10",
          "float_32_lt must be less than 20.5",
          "int_32_lte must be less than or equal to 50",
          "float_32_lte must be less than or equal to 100.25",
        ])
      end

      it "raises NilAssertionError for a nil value, as documented" do
        expect_raises(NilAssertionError, /\ANil assertion failed\z/) { Validators::LessThanTest.new.valid? }
      end
    end
  end

  describe "validate_greater_than" do
    it "accepts values well above each bound" do
      record = Validators::GreaterThanTest.new
      record.int_32_lt = 50
      record.float_32_lt = 40.0_f32
      record.int_32_lte = 60
      record.float_32_lte = 200.0_f32
      record.valid?.should be_true
    end

    context "at the boundary: one above 10 and 20.5, the bounds 50 and 100.25 with or_equal_to, and Int32::MAX" do
      it "accepts each" do
        record = Validators::GreaterThanTest.new
        record.int_32_lt = 11
        record.float_32_lt = 20.5_f32.next_float
        record.int_32_lte = 50
        record.float_32_lte = 100.25_f32
        record.valid?.should be_true

        record.int_32_lt = Int32::MAX
        record.int_32_lte = Int32::MAX
        record.valid?.should be_true
      end
    end

    context "just past the boundary: the bounds 10 and 20.5, one below 50 and 100.25 with or_equal_to, and nil" do
      it "refuses each with its message" do
        record = Validators::GreaterThanTest.new
        record.int_32_lt = 10
        record.float_32_lt = 20.5_f32
        record.int_32_lte = 49
        record.float_32_lte = 100.25_f32.prev_float
        record.valid?.should be_false
        record.errors.map(&.message).should eq([
          "int_32_lt must be greater than 10",
          "float_32_lt must be greater than 20.5",
          "int_32_lte must be greater than or equal to 50",
          "float_32_lte must be greater than or equal to 100.25",
        ])
      end

      it "raises NilAssertionError for a nil value, as documented" do
        expect_raises(NilAssertionError, /\ANil assertion failed\z/) { Validators::GreaterThanTest.new.valid? }
      end
    end
  end
end
