require "../../spec_helper"
require "../../support/relation_sql_capture"
require "../../support/write_sql_capture"

class QuoteItem < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table quote_items
  column id : Int64, primary: true
  column price : Grant::Decimal128?, precision: 18, scale: 4
  column cash : Grant::Money?, precision: 18, scale: 2, currency: "USD"
  column fee : Grant::Money?, precision: 18, scale: 2
  column wide : Grant::Decimal128?, precision: 19, scale: 4
end

private alias Decimal = Grant::Decimal128

describe "structured decimal comparisons on #{CURRENT_ADAPTER}" do
  before_each do
    QuoteItem.migrator.drop_and_create
    {"0.0010", "0.0015", "9.50", "19.99", "100.50", "20"}.each_with_index do |text, index|
      cash = index < 2 ? (index == 0 ? "0.10" : "0.15") : text
      QuoteItem.create!(id: index.to_i64 + 1, price: Decimal.parse(text), cash: Grant::Money.new(cash, "USD"), wide: Decimal.parse(text))
    end
    QuoteItem.create!(id: 7_i64)
  end
  after_all { QuoteItem.migrator.drop }

  it "compares amounts on each side of the same price in every input form" do
    {Decimal.parse("19.99"), Grant::Money.new("19.99", "USD"), BigDecimal.new("19.99"), 19.99, 19.99_f32, "19.990"}.each do |amount|
      {:price, :cash}.each do |field|
        QuoteItem.where(field, :eq, amount).ids.should eq([4])
        QuoteItem.where(field, :neq, amount).order(:id).ids.should eq([1, 2, 3, 5, 6])
        QuoteItem.where(field, :lt, amount).order(:id).ids.should eq([1, 2, 3])
        QuoteItem.where(field, :lteq, amount).order(:id).ids.should eq([1, 2, 3, 4])
        QuoteItem.where(field, :gt, amount).order(:id).ids.should eq([5, 6])
        QuoteItem.where(field, :gteq, amount).order(:id).ids.should eq([4, 5, 6])
        QuoteItem.where.between(field, amount..amount).ids.should eq([4])
      end
      QuoteItem.where(price: amount).ids.should eq([4])
      QuoteItem.where(cash: amount).ids.should eq([4])
      QuoteItem.where(price: amount..amount).ids.should eq([4])
      QuoteItem.where.not(cash: amount).order(:id).ids.should eq([1, 2, 3, 5, 6])
      QuoteItem.where(id: 7_i64).or(:price, :eq, amount).order(:id).ids.should eq([4, 7])
    end
  end

  it "accepts every signed integer width in the bind contract" do
    {20_i8, 20_i16, 20_i32, 20_i64}.each do |amount|
      QuoteItem.where(price: amount).ids.should eq([6])
      QuoteItem.where(cash: amount).ids.should eq([6])
      QuoteItem.where(:price, :gteq, amount).order(:id).ids.should eq([5, 6])
      QuoteItem.where(cash: amount..amount).ids.should eq([6])
    end
  end

  it "keeps nil, empty, qualified and negated lists distinct" do
    {[Grant::Money.new("19.99", "USD")], [Decimal.parse("19.99")], [BigDecimal.new("19.99")], [19.99], [19.99_f32], ["19.99"]}.each do |list|
      QuoteItem.where(cash: list).ids.should eq([4])
      QuoteItem.where.not_in(:price, list).order(:id).ids.should eq([1, 2, 3, 5, 6])
    end
    {[20_i8], [20_i16], [20_i32], [20_i64]}.each do |list|
      QuoteItem.where(price: list).ids.should eq([6])
      QuoteItem.where.not_in(:cash, list).order(:id).ids.should eq([1, 2, 3, 4, 5])
    end
    QuoteItem.where(price: ["9.50", nil]).order(:id).ids.should eq([3, 7])
    QuoteItem.where("quote_items.price": [Decimal.parse("19.99")]).ids.should eq([4])
    QuoteItem.where(:cash, :in, [9.5, 19.99]).order(:id).ids.should eq([3, 4])
    QuoteItem.where(:price, :nin, ["9.50", "19.99"]).order(:id).ids.should eq([1, 2, 5, 6])
    QuoteItem.where(id: 6_i64).or_in(:cash, ["9.50", "19.99"]).order(:id).ids.should eq([3, 4, 6])
    QuoteItem.where(price: [] of String).count.should eq(0)
    QuoteItem.where.not_in(:cash, [] of String).count.should eq(7)
    QuoteItem.where(price: nil).ids.should eq([7])
  end

  it "binds each tuple component in its own units" do
    tuples = [{"19.99", 19.99}]
    QuoteItem.where_tuples([:price, :cash], tuples).ids.should eq([4])
    QuoteItem.where_tuples([:price, :cash], tuples, strategy: :or_expansion).ids.should eq([4])
    QuoteItem.where_tuples([:price], [{"19.99"}]).ids.should eq([4])
    expect_raises(ArgumentError, "Cannot build a key list from Mica::Decimal128 values") do
      QuoteItem.where_tuples([:price], [{Decimal.parse("19.99")}])
    end
  end

  it "finds existing amounts and resumes a qualified cursor at the next amount" do
    QuoteItem.find_by(price: "19.99").try(&.id).should eq(4)
    QuoteItem.exists?(cash: 19.99).should be_true
    QuoteItem.find_or_create_by(price: "19.99").id.should eq(4)
    QuoteItem.count.should eq(7)
    list_of_ids = [] of Int64
    QuoteItem.all.find_each(batch_size: 1, cursor: [:"quote_items.price"], start: "9.50", finish: "19.99") do |product|
      list_of_ids << product.id!
    end
    list_of_ids.should eq([3, 4])
  end

  it "applies a text update and a float delete to exactly the selected rows" do
    QuoteItem.where(cash: "9.50".."19.99").update_all(price: "12.34").should eq(2)
    QuoteItem.where(price: "12.34").order(:id).ids.should eq([3, 4])
    QuoteItem.where(:cash, :gteq, 9.5).where(:cash, :lteq, 19.99).delete_all.should eq(2)
    QuoteItem.order(:id).ids.should eq([1, 2, 5, 6, 7])
  end

  it "stores the amount once on insert, upsert, assignment and arithmetic" do
    QuoteItem.insert_all([{"id" => 8_i64, "price" => "10.00"}])
    row = QuoteItem.where(id: 8_i64)
    row.pluck_one(:price).should eq([Decimal.parse("10")])
    QuoteItem.upsert_all([{"id" => 8_i64, "price" => 20}])
    row.pluck_one(:price).should eq([Decimal.parse("20")])
    row.update_all(price: Decimal.parse("10.25")).should eq(1)
    row.pluck_one(:price).should eq([Decimal.parse("10.25")])
    QuoteItem.increment_counter(:price, 8_i64).should eq(1)
    row.pluck_one(:price).should eq([Decimal.parse("11.25")])
    QuoteItem.update_counters(8_i64, {:price => Decimal.parse("-0.25")}).should eq(1)
    row.pluck_one(:price).should eq([Decimal.parse("11.00")])
  end

  it "leaves wide values and explicit SQL binds in their existing units" do
    QuoteItem.where(wide: Decimal.parse("9.50")).ids.should eq([3])
    QuoteItem.where("price = ?", QuoteItem.coerce_exact_decimal_value("price", Decimal.parse("9.50"))).ids.should eq([3])
    if CURRENT_ADAPTER == "sqlite"
      QuoteItem.order(:wide).pluck_one(:id).should eq([7, 1, 2, 5, 4, 6, 3])
      QuoteItem.where("price = ?", 95000_i64).ids.should eq([3])
      # Wide nullable IN lists keep the original text spelling on SQLite.
      QuoteItem.where(wide: [Decimal.parse("9.50"), nil]).ids.should eq([7])
    end
  end

  it "refuses nonnumbers before SQL and keeps a failed span off a mutable query" do
    query = QuoteItem.where(id: 3_i64)
    query.ids.should eq([3])
    capture_sql do
      {"", "bad", "NaN", "Infinity", Float64::NAN, Float32::INFINITY, -Float64::INFINITY}.each do |invalid|
        expect_raises(Decimal::ParseError, "is not a decimal number") { QuoteItem.where(price: invalid).ids }
      end
      expect_raises(Decimal::ParseError, "is not a decimal number") { QuoteItem.where(cash: ["19.99", "bad"]).ids }
      expect_raises(Decimal::ParseError, "is not a decimal number") { query.where!(price: "20".."bad") }
    end.should be_empty
    query.ids.should eq([3])
    WriteSqlCapture.statements do
      expect_raises(Decimal::ParseError, "is not a decimal number") { query.update_all(price: "bad") }
    end.should be_empty
    query.pluck_one(:price).should eq([Decimal.parse("9.5")])
  end
  describe "#coerce_exact_decimal_value" do
    it "binds explicit amounts like a structured comparison" do
      bound = QuoteItem.coerce_exact_decimal_value("cash", "19.990")
      QuoteItem.where("cash = ?", bound).ids.should eq([4])
    end

    context "at the boundary of two places" do
      it "keeps the last cent and nil" do
        QuoteItem.coerce_exact_decimal_value("cash", 19.99_f32).should eq(CURRENT_ADAPTER == "sqlite" ? 1999_i64 : "19.99")
        QuoteItem.coerce_exact_decimal_value("cash", nil).should be_nil
      end
    end

    context "just past the boundary of valid text" do
      it "names the invalid number" do
        expect_raises(Decimal::ParseError, %("19.99x" is not a decimal number)) { QuoteItem.coerce_exact_decimal_value("cash", "19.99x") }
      end
    end
  end

  describe "#and_in!" do
    it "uses the scale of each list element" do
      QuoteItem.all.and_in!(:price, ["19.99"]).order(:id).ids.should eq([4])
    end

    context "at the boundary of one element" do
      it "keeps a zero-sized exclusion empty" do
        QuoteItem.all.and_in!(:cash, [] of String, negated: true).count.should eq(7)
      end
    end

    context "just past the boundary of a valid list" do
      it "leaves the relation unchanged on a bad final amount" do
        query = QuoteItem.all
        before = query.order(:id).ids
        expect_raises(Decimal::ParseError, "is not a decimal number") { query.and_in!(:price, ["19.99", "bad"]) }
        query.order(:id).ids.should eq(before)
      end
    end
  end

  describe "#or_in!" do
    it "uses the scale of each list element" do
      QuoteItem.where(id: 2_i64).or_in!(:price, ["19.99"]).order(:id).ids.should eq([2, 4])
    end

    context "at the boundary of one element" do
      it "keeps a zero-sized exclusion empty" do
        QuoteItem.where(id: 2_i64).or_in!(:cash, [] of String, negated: true).count.should eq(7)
      end
    end

    context "just past the boundary of a valid list" do
      it "leaves the relation unchanged on a bad final amount" do
        query = QuoteItem.where(id: 2_i64)
        before = query.order(:id).ids
        expect_raises(Decimal::ParseError, "is not a decimal number") { query.or_in!(:price, ["19.99", "bad"]) }
        query.order(:id).ids.should eq(before)
      end
    end
  end
end

describe "a record built from a condition on an amount" do
  before_each { QuoteItem.migrator.drop_and_create }
  after_all { QuoteItem.migrator.drop }

  it "takes the amount of the condition" do
    {Decimal.parse("19.99"), "19.99", 19.99, BigDecimal.new("19.99")}.each_with_index do |amount, index|
      items = QuoteItem.where(price: amount)
      items.scope_attributes["price"].to_s.to_f.should eq(19.99)
      first = index.to_i64 * 10 + 1
      items.create!(id: first).price.should eq(Decimal.parse("19.9900"))
      items.build(id: first + 1).price.should eq(Decimal.parse("19.9900"))
      items.find_or_create_by!(id: first + 2).price.should eq(Decimal.parse("19.9900"))
      items.find_or_create_by!(id: first + 2).id.should eq(first + 2)
      items.scoping { QuoteItem.new.price }.should eq(Decimal.parse("19.9900"))
    end
    QuoteItem.where(price: "19.99").count.should eq(8)
  end

  it "takes a whole amount, zero, a negative amount and a wide one" do
    {0_i64, 7_i64, -3_i64}.each { |amount| QuoteItem.where(price: amount).build(id: 99_i64).price.should eq(Decimal.new(amount.to_i128, 0).rescale(4)) }
    QuoteItem.where(wide: Decimal.parse("19.99")).build(id: 99_i64).wide.should eq(Decimal.parse("19.9900"))
    QuoteItem.where(price: 7_i64, id: 7_i64).build(price: 8_i64).id.should eq(7_i64)
  end

  it "takes the amount of a Money column in its fixed currency" do
    {Grant::Money.new("19.99", "USD"), "19.99", 19.99}.each do |amount|
      QuoteItem.where(cash: amount).build(id: 99_i64).cash.should eq(Grant::Money.new("19.99", "USD"))
    end
  end

  it "reports an amount without its currency on a Money column that holds any" do
    item = QuoteItem.where(fee: Grant::Money.new("19.99", "EUR")).build(id: 99_i64)
    item.fee.should be_nil
    item.errors.map(&.message.to_s).join.should contain("names no currency")
  end
end

describe "#update_columns" do
  before_each do
    QuoteItem.migrator.drop_and_create
    QuoteItem.create!(id: 1_i64, price: Decimal.parse("1.25"), cash: Grant::Money.new("1.25", "USD"))
  end
  after_all { QuoteItem.migrator.drop }

  it "stores the typed amounts that remain in the record" do
    record = QuoteItem.find!(1_i64)
    record.update_columns(price: Decimal.parse("10"), cash: Grant::Money.new("19.99", "USD")).should be_true
    record.price.should eq(Decimal.parse("10.0000"))
    record.cash.should eq(Grant::Money.new("19.99", "USD"))
    saved = QuoteItem.find!(1_i64)
    saved.price.should eq(record.price)
    saved.cash.should eq(record.cash)
  end

  context "at the boundary of the smallest unit" do
    it "stores one unit, then clears it" do
      record = QuoteItem.find!(1_i64)
      record.update_column(:price, Decimal.parse("-0.0001")).should be_true
      QuoteItem.find!(1_i64).price.should eq(Decimal.parse("-0.0001"))
      record.update_column(:price, nil).should be_true
      record.price.should be_nil
      QuoteItem.find!(1_i64).price.should be_nil
    end
  end

  context "just past the boundary of the declared scale" do
    it "refuses the extra place before writing and keeps the previous price" do
      record = QuoteItem.find!(1_i64)
      expect_raises(Grant::DecimalColumnError, "QuoteItem#price has scale 4, and 0.00001 has more fractional digits") do
        record.update_columns(price: Decimal.parse("0.00001"))
      end
      record.price.should eq(Decimal.parse("1.25"))
      QuoteItem.find!(1_i64).price.should eq(record.price)
    end
  end
end

private def stored_fee : Array({String?, String?})
  cast = CURRENT_ADAPTER == "mysql" ? "CHAR" : "TEXT"
  QuoteItem.adapter.open(&.query_all("SELECT CAST(fee AS #{cast}), fee_currency FROM quote_items ORDER BY id", as: {String?, String?}))
end

describe "#read_attribute" do
  before_each { QuoteItem.migrator.drop_and_create }
  after_all { QuoteItem.migrator.drop }

  it "preserves the typed value on the record and converts only the imported row" do
    item = QuoteItem.new(id: 1_i64, fee: Grant::Money.new("10", "EUR"))
    QuoteItem.import([item])
    item.read_attribute("fee").should eq(Grant::Money.new("10", "EUR"))
    stored_fee.should eq([{CURRENT_ADAPTER == "sqlite" ? "1000" : "10.00", "EUR"}])
  end

  context "at the boundary of a missing amount" do
    it "imports two NULLs" do
      QuoteItem.import([QuoteItem.new(id: 1_i64, fee: nil)])
      stored_fee.should eq([{nil, nil}])
    end
  end

  context "just past the boundary of a declared attribute" do
    it "rejects the unknown field and leaves storage unchanged" do
      item = QuoteItem.create!(id: 1_i64)
      before = stored_fee
      expect_raises(Exception, "Unknown attribute: absent") { item.read_attribute("absent") }
      stored_fee.should eq(before)
    end
  end
end

describe "#import" do
  before_each { QuoteItem.migrator.drop_and_create }
  after_all { QuoteItem.migrator.drop }

  it "updates a selected amount with its currency, keeping the caller's list" do
    QuoteItem.create!(id: 1_i64, fee: Grant::Money.new("5.00", "USD"))
    selected = ["fee"]
    QuoteItem.import([QuoteItem.new(id: 1_i64, fee: Grant::Money.new("10.00", "EUR"))], update_on_duplicate: true, columns: selected)
    selected.should eq(["fee"])
    stored_fee.should eq([{CURRENT_ADAPTER == "sqlite" ? "1000" : "10.00", "EUR"}])
  end

  context "at the boundary of a one-row batch" do
    it "keeps both amounts and codes through the next batch" do
      records = [QuoteItem.new(id: 1_i64, fee: Grant::Money.new("-0.01", "USD")), QuoteItem.new(id: 2_i64, fee: Grant::Money.new("0.01", "EUR"))]
      QuoteItem.import(records, batch_size: 1)
      stored_fee.should eq([{"-1", "USD"}, {"1", "EUR"}]) if CURRENT_ADAPTER == "sqlite"
      QuoteItem.find!(1_i64).fee.should eq(records.first.fee)
      QuoteItem.find!(2_i64).fee.should eq(records.last.fee)
    end
  end

  context "just past the boundary of a unique id" do
    it "leaves the earlier pair when the second row is refused" do
      QuoteItem.create!(id: 1_i64, fee: Grant::Money.new("5.00", "USD"))
      before = stored_fee
      expect_raises(Grant::RecordNotUnique, /UNIQUE constraint failed|duplicate key|Duplicate entry/) do
        QuoteItem.import([QuoteItem.new(id: 1_i64, fee: Grant::Money.new("10", "EUR"))])
      end
      stored_fee.should eq(before)
    end
  end
end

describe "Money assignments" do
  before_each do
    QuoteItem.migrator.drop_and_create
    QuoteItem.create!(id: 1_i64, fee: Grant::Money.new("5.00", "USD"))
  end
  after_all { QuoteItem.migrator.drop }

  it "refuses a conflicting companion and a wrong fixed currency before the write" do
    before = stored_fee
    WriteSqlCapture.statements do
      expect_raises(ArgumentError, "fee_currency must match the Grant::Money for fee") do
        QuoteItem.where(id: 1_i64).update_all(fee: Grant::Money.new("2", "EUR"), fee_currency: "USD")
      end
      expect_raises(ArgumentError, "cash requires Grant::Money in USD") do
        QuoteItem.where(id: 1_i64).update_all(cash: Grant::Money.new("2", "EUR"))
      end
    end.should be_empty
    stored_fee.should eq(before)
    QuoteItem.find!(1_i64).cash.should be_nil
  end

  it "checks the currency of the full target set before adding a delta" do
    QuoteItem.create!(id: 2_i64, fee: Grant::Money.new("3.00", "EUR"))
    before = stored_fee
    delta = {:fee => Grant::Money.new("1.50", "USD")}
    expect_raises(ArgumentError, "cannot add USD to fee in EUR") do
      QuoteItem.update_counters([1_i64, 2_i64], delta)
    end
    stored_fee.should eq(before)
    QuoteItem.update_counters(1_i64, delta).should eq(1)
    QuoteItem.find!(1_i64).fee.should eq(Grant::Money.new("6.50", "USD"))
    QuoteItem.find!(2_i64).fee.should eq(Grant::Money.new("3.00", "EUR"))
  end

  it "checks fixed currencies before binding an amount" do
    record = QuoteItem.find!(1_i64)
    expect_raises(ArgumentError, "cash requires Grant::Money in USD") do
      QuoteItem.update_counters(record.id!, {:cash => Grant::Money.new("1.00", "EUR")})
    end
    QuoteItem.adapter.open(&.scalar("SELECT cash FROM quote_items WHERE id = 1")).should be_nil
  end

  it "refuses the final input before inserting the first row" do
    before = stored_fee
    first = {"id" => 2_i64, "fee" => Grant::Money.new("10", "EUR")} of String => Grant::Columns::Type
    last = {"id" => 3_i64, "fee" => "10"} of String => Grant::Columns::Type
    expect_raises(ArgumentError, "give Grant::Money for fee") { QuoteItem.insert_all([first, last]) }
    stored_fee.should eq(before)
  end
end

describe "#update_counters" do
  before_each do
    QuoteItem.migrator.drop_and_create
    QuoteItem.create!(id: 1_i64, fee: Grant::Money.new("5", "USD"))
    QuoteItem.create!(id: 2_i64, fee: Grant::Money.new("10", "EUR"))
  end
  after_all { QuoteItem.migrator.drop }

  it "clears the amount and code together" do
    QuoteItem.update_counters(1_i64, {:fee => nil}).should eq(1)
    stored_fee.first.should eq({nil, nil})
  end

  it "gives an empty balance its first currency inside a scope with OR" do
    QuoteItem.create!(id: 3_i64)
    either = QuoteItem.where(id: 3_i64).or(id: 99_i64)
    either.scoping do
      QuoteItem.update_counters(3_i64, {:fee => Grant::Money.new("1", "EUR")}).should eq(1)
      expect_raises(ArgumentError, "cannot add USD to fee in EUR") do
        QuoteItem.update_counters(3_i64, {:fee => Grant::Money.new("1", "USD")})
      end
    end
    QuoteItem.find!(3_i64).fee.should eq(Grant::Money.new("1", "EUR"))
    QuoteItem.find!(1_i64).fee.should eq(Grant::Money.new("5", "USD"))
  end

  context "at the boundary of one id slice" do
    it "applies the delta once when exactly one row matches the first 10000 ids" do
      ids = Array(Int64).new(10_000_u16, 1_i64)
      QuoteItem.update_counters(ids, {:fee => Grant::Money.new("1", "USD")}).should eq(1)
      QuoteItem.find!(1_i64).fee.should eq(Grant::Money.new("6", "USD"))
    end
  end

  context "just past the boundary of one id slice" do
    it "rolls back the first slice when id 10001 has a different currency" do
      ids = Array(Int64).new(10_000_u16, 1_i64)
      ids << 2_i64
      before = stored_fee
      expect_raises(ArgumentError, "cannot add USD to fee in EUR") do
        QuoteItem.update_counters(ids, {:fee => Grant::Money.new("1", "USD")})
      end
      stored_fee.should eq(before)
      QuoteItem.find!(1_i64).fee.should eq(Grant::Money.new("5", "USD"))
    end
  end
end

class FixedDefaultPrice < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table fixed_default_prices
  column id : Int64, primary: true
  column price : Grant::Money? = Grant::Money.new("5.00", "EUR"), precision: 24, scale: 2, currency: "USD"
end

private def stored_default_prices : Array(String?)
  cast = CURRENT_ADAPTER == "mysql" ? "CHAR" : "TEXT"
  FixedDefaultPrice.adapter.open(&.query_all("SELECT CAST(price AS #{cast}) FROM fixed_default_prices ORDER BY id", as: String?))
end

describe "a fixed currency also constrains a Money default" do
  before_all { FixedDefaultPrice.migrator.drop_and_create }
  before_each { FixedDefaultPrice.clear }
  after_all { FixedDefaultPrice.migrator.drop }

  it "checks the actual value on save, allowing a compatible override or nil" do
    stored_default_prices.should be_empty
    expect_raises(ArgumentError, "price requires Grant::Money in USD") { FixedDefaultPrice.new(id: 1_i64).save! }
    stored_default_prices.should be_empty
    FixedDefaultPrice.new(id: 1_i64, price: Grant::Money.new("5.00", "USD")).save!
    FixedDefaultPrice.new(id: 2_i64, price: nil).save!
    stored_default_prices.should eq(["5.00", nil])
    FixedDefaultPrice.find!(1_i64).price.should eq(Grant::Money.new("5.00", "USD"))
    FixedDefaultPrice.find!(2_i64).price.should be_nil
  end

  {:import, :import_ignore, :import_update}.each do |road|
    it "checks a later default before the first batch of #{road}" do
      good = FixedDefaultPrice.new(id: 1_i64, price: Grant::Money.new("5.00", "USD"))
      bad = FixedDefaultPrice.new(id: 2_i64)
      stored_default_prices.should be_empty
      expect_raises(DB::Error, "price requires Grant::Money in USD") do
        case road
        when :import_ignore then FixedDefaultPrice.import([good, bad], ignore_on_duplicate: true, batch_size: 1)
        when :import_update then FixedDefaultPrice.import([good, bad], update_on_duplicate: true, columns: ["price"], batch_size: 1)
        else                     FixedDefaultPrice.import([good, bad], batch_size: 1)
        end
      end
      stored_default_prices.should be_empty
      bad.price = nil
      FixedDefaultPrice.import([good, bad], batch_size: 1)
      stored_default_prices.should eq(["5.00", nil])
    end
  end
end
