require "../../spec_helper"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class W6NrOrder < Grant::Base
    connection {{ adapter_literal }}
    table w6_nr_orders

    column id : Int64, primary: true
    column quantity : Int32
    column price : Float64?
    column discount : Int32?
    column code : String?
    column plain : Int32?

    validates_numericality_of :quantity, greater_than: 0
    validates_numericality_of :price, greater_than: 0, allow_nil: true
    validates_numericality_of :discount, only_integer: true, allow_blank: true
    validates_numericality_of :code, only_numeric: true, allow_nil: true
  end

  class W6NrCustomer < Grant::Base
    connection {{ adapter_literal }}
    table w6_nr_customers

    column id : Int64, primary: true
    column name : String?
  end

  # An association object among the attributes sends them all through
  # Columns#set_attributes, which reads them from one Hash.
  class W6NrPurchase < Grant::Base
    connection {{ adapter_literal }}
    table w6_nr_purchases

    column id : Int64, primary: true
    column quantity : Int32
    column discount : Int32?

    belongs_to :customer, class_name: W6NrCustomer, foreign_key: customer_id : Int64?

    validates_numericality_of :discount, only_integer: true, allow_nil: true
  end
{% end %}

describe "validates_numericality_of with the raw value" do
  before_all do
    W6NrOrder.migrator.drop_and_create
    W6NrCustomer.migrator.drop_and_create
    W6NrPurchase.migrator.drop_and_create
  end

  it "adds :not_a_number instead of raising when text is assigned to an Int32 column" do
    order = W6NrOrder.new(quantity: "abc")
    order.valid?.should be_false
    order.errors.map(&.type).should eq([:not_a_number])
    order.errors[:quantity].should eq(["is not a number"])
    order.errors.details["quantity"].should eq([{:error => :not_a_number, :value => "abc"}])
    order.errors.any?(Grant::ConversionError).should be_false
  end

  it "judges the same input again on the next valid? call" do
    order = W6NrOrder.new(quantity: "abc")
    order.valid?.should be_false
    order.valid?.should be_false
    order.errors.size.should eq(1)
  end

  it "works through assign_attributes and update" do
    order = W6NrOrder.new(quantity: 3)
    order.assign_attributes(quantity: "twelve")
    order.valid?.should be_false
    order.errors[:quantity].should eq(["is not a number"])
  end

  it "forgets the raw input once a typed value is written" do
    order = W6NrOrder.new(quantity: "abc")
    order.valid?.should be_false
    order.quantity = 4
    order.valid?.should be_true
    order.errors.should be_empty
  end

  it "forgets the raw input once a valid value is mass-assigned" do
    order = W6NrOrder.new(quantity: "abc")
    order.valid?.should be_false
    order.assign_attributes(quantity: "7")
    order.valid?.should be_true
    order.quantity.should eq(7)
  end

  it "reports :not_an_integer for text with a fraction in an integer column" do
    order = W6NrOrder.new(quantity: "2.5")
    order.valid?.should be_false
    order.errors.map(&.type).should eq([:not_an_integer])
  end

  it "reports :out_of_range for a number that does not fit the column" do
    order = W6NrOrder.new(quantity: "99999999999")
    order.valid?.should be_false
    order.errors.map(&.type).should eq([:out_of_range])
    order.errors[:quantity].should eq(["is out of range"])
  end

  describe "an Int32 column given text" do
    it "stores a typical number given as text" do
      order = W6NrOrder.new(quantity: 1, discount: "15")
      order.valid?.should be_true
      order.discount.should eq(15)
    end

    context "at the boundary: Int32::MAX and Int32::MIN" do
      it "stores both" do
        {"2147483647" => Int32::MAX, "-2147483648" => Int32::MIN}.each do |text, stored|
          order = W6NrOrder.new(quantity: 1, discount: text)
          order.valid?.should be_true
          order.discount.should eq(stored)
        end
      end
    end

    context "just past the boundary: one step past either end" do
      it "reports :out_of_range and stores nothing" do
        {"2147483648", "-2147483649"}.each do |one_past|
          order = W6NrOrder.new(quantity: 1, discount: one_past)
          order.valid?.should be_false
          order.errors.map(&.type).should eq([:out_of_range])
          order.errors[:discount].should eq(["is out of range"])
          order.discount.should be_nil
        end
      end
    end
  end

  describe "an Int32 column given text it cannot hold" do
    context "integers past Int64 and past Float64 (#330)" do
      it "reports :out_of_range on the keyword path and stores nothing" do
        {"9223372036854775808", "-9223372036854775809", "1" + "0" * 400}.each do |text|
          order = W6NrOrder.new(quantity: 1, discount: text)
          order.valid?.should be_false
          order.errors.map(&.type).should eq([:out_of_range])
          order.errors[:discount].should eq(["is out of range"])
          order.discount.should be_nil
        end
      end

      it "reports :out_of_range on the Hash path and stores nothing" do
        {"9223372036854775808", "-9223372036854775809", "1" + "0" * 400}.each do |text|
          order = W6NrOrder.new
          order.set_attributes({"quantity" => "1", "discount" => text} of String | Symbol => String)
          order.discount.should be_nil
          order.valid?.should be_false
          order.errors.map(&.type).should eq([:out_of_range])
          order.errors[:discount].should eq(["is out of range"])
        end
      end
    end

    context "bytes that are not UTF-8, and digits that are not 0 to 9" do
      it "reports :not_a_number on both paths, without raising" do
        {"\xff", "12\xff", "\xff12", "\u0663", "12\u0663", "\uff13", "+", "-", "+-1", "1 2"}.each do |text|
          keyword = W6NrOrder.new(quantity: 1, discount: text)
          keyword.discount.should be_nil
          keyword.valid?.should be_false
          keyword.errors.map(&.type).should eq([:not_a_number])

          hash = W6NrOrder.new
          hash.set_attributes({"quantity" => "1", "discount" => text} of String | Symbol => String)
          hash.discount.should be_nil
          hash.valid?.should be_false
          hash.errors.map(&.type).should eq([:not_a_number])
        end
      end
    end

    context "a sign or surrounding whitespace around digits that do not fit" do
      it "reports :out_of_range" do
        {"+2147483648", " 2147483648", "2147483648\n"}.each do |text|
          order = W6NrOrder.new(quantity: 1, discount: text)
          order.valid?.should be_false
          order.errors.map(&.type).should eq([:out_of_range])
        end
      end
    end

    context "fractions, non-numeric text and special values after a column that converted" do
      it "reports a fraction as :not_an_integer and the rest as :not_a_number, storing nothing" do
        {"2.5" => :not_an_integer, "abc" => :not_a_number, "NaN" => :not_a_number,
         "Infinity" => :not_a_number, "-Infinity" => :not_a_number}.each do |text, type|
          order = W6NrOrder.new(quantity: 1, discount: text)
          order.quantity.should eq(1)
          order.discount.should be_nil
          order.valid?.should be_false
          order.errors.map(&.type).should eq([type])
        end
      end
    end

    context "empty and blank text on a column without allow_blank" do
      it "reports :not_a_number on both paths" do
        {"", "   "}.each do |text|
          keyword = W6NrOrder.new(quantity: text)
          keyword.valid?.should be_false
          keyword.errors[:quantity].should eq(["is not a number"])

          hash = W6NrOrder.new
          hash.set_attributes({"quantity" => text} of String | Symbol => String)
          hash.valid?.should be_false
          hash.errors[:quantity].should eq(["is not a number"])
        end
      end
    end

    context "a column without a numericality validator" do
      it "leaves it unassigned and keeps a ConversionError" do
        {"2147483648", "abc"}.each do |text|
          order = W6NrOrder.new(quantity: 1, plain: text)
          order.plain.should be_nil
          order.valid?.should be_false
          order.errors.any?(Grant::ConversionError).should be_true
        end
      end
    end

    context "existing values and the columns after a failing one" do
      it "keeps the value a column held when its new text does not fit, on assign_attributes and set_attributes" do
        order = W6NrOrder.new(quantity: 1, discount: 5)
        order.assign_attributes(quantity: 2, discount: "2147483648")
        order.quantity.should eq(2)
        order.discount.should eq(5)
        order.valid?.should be_false
        order.errors.map(&.type).should eq([:out_of_range])

        order = W6NrOrder.new(quantity: 1, discount: 5)
        order.set_attributes({"quantity" => "2", "discount" => "2147483648"} of String | Symbol => String)
        order.quantity.should eq(2)
        order.discount.should eq(5)
        order.valid?.should be_false
        order.errors.map(&.type).should eq([:out_of_range])
      end

      it "assigns a valid column that follows a failing one" do
        order = W6NrOrder.new(quantity: 1, discount: "2147483648", plain: "7")
        order.plain.should eq(7)
        order.discount.should be_nil

        order = W6NrOrder.new
        order.set_attributes({"quantity" => "1", "discount" => "2147483648", "plain" => "7"} of String | Symbol => String)
        order.plain.should eq(7)
        order.discount.should be_nil
      end
    end
  end

  describe "#set_attributes" do
    it "converts a typical Int32 given as text" do
      order = W6NrOrder.new
      order.set_attributes({"quantity" => "3", "discount" => "15"} of String | Symbol => String)
      order.quantity.should eq(3)
      order.discount.should eq(15)
    end

    context "at the boundary: Int32::MAX and Int32::MIN given as text" do
      it "stores both" do
        {"2147483647" => Int32::MAX, "-2147483648" => Int32::MIN}.each do |text, stored|
          order = W6NrOrder.new
          order.set_attributes({"quantity" => "1", "discount" => text} of String | Symbol => String)
          order.discount.should eq(stored)
          order.valid?.should be_true
        end
      end
    end

    context "just past the boundary: one step past either end, after a column that converted" do
      it "leaves the column unassigned and reports :out_of_range (#315)" do
        {"2147483648", "-2147483649"}.each do |one_past|
          order = W6NrOrder.new
          order.set_attributes({"quantity" => "1", "discount" => one_past} of String | Symbol => String)
          order.quantity.should eq(1)
          order.discount.should be_nil
          order.valid?.should be_false
          order.errors.map(&.type).should eq([:out_of_range])
          order.errors[:discount].should eq(["is out of range"])
        end
      end
    end
  end

  describe "attributes with an association object among them" do
    it "assigns text that converts, through every entry point" do
      customer = W6NrCustomer.create!(name: "Ada")
      built = W6NrPurchase.new(quantity: 1, discount: "15", customer: customer)
      {built.quantity, built.discount, built.customer_id}.should eq({1, 15, customer.id})
      created = W6NrPurchase.create(quantity: 1, discount: "15", customer: customer)
      created.persisted?.should be_true
      created.discount.should eq(15)
      created.update(quantity: 2, discount: "16", customer: customer).should be_true
      created.discount.should eq(16)
      created.assign_attributes(quantity: 3, discount: "17", customer: customer)
      created.discount.should eq(17)
    end

    it "leaves an empty column empty when its text does not convert, after a column that did (#315)" do
      customer = W6NrCustomer.create!(name: "Ada")
      {"abc" => :not_a_number, "2147483648" => :out_of_range}.each do |text, type|
        built = W6NrPurchase.new(quantity: 1, discount: text, customer: customer)
        created = W6NrPurchase.create(quantity: 1, discount: text, customer: customer)
        updated = W6NrPurchase.create!(quantity: 7, customer: customer)
        updated.update(quantity: 1, discount: text, customer: customer).should be_false
        assigned = W6NrPurchase.new
        assigned.assign_attributes(quantity: 1, discount: text, customer: customer)
        {built, created, updated, assigned}.each do |purchase|
          purchase.quantity.should eq(1)
          purchase.discount.should be_nil
          purchase.customer_id.should eq(customer.id)
          purchase.valid?.should be_false
          purchase.errors.map(&.type).should eq([type])
        end
      end
    end

    it "keeps the value a column held when its new text does not convert" do
      customer = W6NrCustomer.create!(name: "Ada")
      purchase = W6NrPurchase.create!(quantity: 7, discount: 5, customer: customer)
      purchase.update(quantity: 1, discount: "abc", customer: customer).should be_false
      purchase.discount.should eq(5)
      purchase.assign_attributes(quantity: 2, discount: "2147483648", customer: customer)
      purchase.discount.should eq(5)
      purchase.quantity.should eq(2)
      W6NrPurchase.find!(purchase.id!).discount.should eq(5)
    end
  end

  it "adds the error to a nilable column too, and save returns false without raising" do
    order = W6NrOrder.new(quantity: 1, price: "free")
    order.save.should be_false
    order.errors[:price].should eq(["is not a number"])
    W6NrOrder.count.should eq(0)
  end

  it "raises Grant::RecordInvalid from save! with the numericality message" do
    order = W6NrOrder.new(quantity: "abc")
    expect_raises(Grant::RecordInvalid, "Validation failed: Quantity is not a number") { order.save! }
  end

  it "keeps a ConversionError for an attribute without a numericality validator" do
    order = W6NrOrder.new(quantity: 1, plain: "abc")
    order.valid?.should be_false
    order.errors.any?(Grant::ConversionError).should be_true
  end

  it "keeps a ConversionError when one of several bad inputs is not claimed" do
    order = W6NrOrder.new(quantity: "abc", plain: "abc")
    order.valid?.should be_false
    order.errors.any?(Grant::ConversionError).should be_true
  end

  it "skips blank raw input with allow_blank: true" do
    order = W6NrOrder.new(quantity: 1, discount: "")
    order.valid?.should be_true
    W6NrOrder.new(quantity: 1, discount: "x").valid?.should be_false
  end

  it "rejects a Float with no fractional part under only_integer:" do
    W6NrOrder.new(quantity: 1, discount: 3).valid?.should be_true
    order = W6NrOrder.new(quantity: 1)
    order.valid?.should be_true
    Grant::Validators.integer_value?(8.0, 8.0).should be_false
    Grant::Validators.integer_value?(8, 8_i64).should be_true
    Grant::Validators.integer_value?("8", 8_i64).should be_true
  end

  it "takes a String as not numeric with only_numeric: true" do
    W6NrOrder.new(quantity: 1, code: "42").valid?.should be_false
    order = W6NrOrder.new(quantity: 1, code: "42")
    order.valid?
    order.errors.map(&.type).should eq([:not_a_number])
    W6NrOrder.new(quantity: 1).valid?.should be_true
  end

  it "does not change what a record with converted input stores" do
    order = W6NrOrder.create!(quantity: "5", price: "1.5")
    order.reload
    order.quantity.should eq(5)
    order.price.should eq(1.5)
    order.attribute_before_type_cast(:quantity).should eq(5)
  end
end
