require "../../spec_helper"

# The two kinds of model whose rows are written through a key tuple.
class TupleFeeLine < Grant::Base
  include Grant::CompositePrimaryKey

  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table tuple_fee_lines

  column shop_id : Int64, primary: true, auto: false
  column code : String, primary: true, auto: false
  column fee : Grant::Money?, precision: 12, scale: 2
  column deposit : Grant::Money?, precision: 12, scale: 2
  column note : String?
  composite_primary_key shop_id, code
  attr_readonly :deposit_currency
end

class ConstrainedFeeLine < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table constrained_fee_lines

  column id : Int64, primary: true, auto: false
  column shop_id : Int64
  column fee : Grant::Money?, precision: 12, scale: 2
  column deposit : Grant::Money?, precision: 12, scale: 2
  column note : String?
  query_constraints :shop_id, :id
  attr_readonly :deposit_currency
end

private def usd(text : String) : Grant::Money
  Grant::Money.new(text, "USD")
end

private def eur(text : String) : Grant::Money
  Grant::Money.new(text, "EUR")
end

# Checks one model. *find* reads the changed row and *neighbor* the other one.
private macro checks_direct_money_writes(model, first_key, second_key, find, neighbor)
  describe "#update_columns with Money on {{ model }}" do
    before_each do
      {{ model }}.migrator.drop_and_create
      {{ model }}.create!({{ first_key.double_splat }}, fee: usd("5.00"), deposit: usd("1.00"))
      {{ model }}.create!({{ second_key.double_splat }}, fee: usd("5.00"), deposit: usd("1.00"))
    end

    after_all { {{ model }}.migrator.drop }

    it "stores a new amount and currency and leaves nothing pending" do
      record = {{ find }}
      record.update_columns(fee: eur("10.00"), note: "moved").should be_true
      record.changed?.should be_false
      record.fee.should eq(eur("10.00"))
      record.fee_currency.should eq("EUR")
      {{ find }}.fee.should eq(eur("10.00"))
      {{ find }}.note.should eq("moved")
      {{ neighbor }}.fee.should eq(usd("5.00"))
    end

    it "does the same for one column, and for a clear" do
      record = {{ find }}
      record.update_column(:fee, eur("0.01")).should be_true
      record.changed?.should be_false
      {{ find }}.fee.should eq(eur("0.01"))
      record.update_column(:fee, nil).should be_true
      record.changed?.should be_false
      {{ find }}.fee.should be_nil
      {{ find }}.fee_currency.should be_nil
      {{ neighbor }}.fee.should eq(usd("5.00"))
    end

    it "refuses another currency beside the amount and keeps the record" do
      record = {{ find }}
      expect_raises(ArgumentError, "fee_currency must match the Grant::Money for fee") do
        record.update_columns(note: "moved", fee: eur("10.00"), fee_currency: "USD")
      end
      record.changed?.should be_false
      record.fee.should eq(usd("5.00"))
      record.note.should be_nil
      {{ find }}.fee.should eq(usd("5.00"))
    end

    it "refuses an amount without its currency and keeps the record" do
      record = {{ find }}
      expect_raises(ArgumentError, "give Grant::Money for fee") do
        record.update_columns(note: "moved", fee: "10.00")
      end
      record.changed?.should be_false
      record.note.should be_nil
      {{ find }}.fee.should eq(usd("5.00"))
    end

    it "refuses an amount whose currency column is read only" do
      record = {{ find }}
      expect_raises(Grant::ReadOnlyRecordError, "{{ model }}#deposit_currency is read only") do
        record.update_columns(deposit: eur("10.00"))
      end
      record.changed?.should be_false
      {{ find }}.deposit.should eq(usd("1.00"))
    end
  end
end

checks_direct_money_writes TupleFeeLine,
  {shop_id: 1_i64, code: "a"}, {shop_id: 1_i64, code: "b"},
  TupleFeeLine.find!({1_i64, "a"}), TupleFeeLine.find!({1_i64, "b"})

checks_direct_money_writes ConstrainedFeeLine,
  {id: 1_i64, shop_id: 7_i64}, {id: 2_i64, shop_id: 7_i64},
  ConstrainedFeeLine.find!(1_i64), ConstrainedFeeLine.find!(2_i64)
