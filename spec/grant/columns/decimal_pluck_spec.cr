require "../../spec_helper"

# Every place that reads a decimal column without its model, once on each
# database. What the value becomes is decided by one function, which
# spec/grant/query/decimal_reading_spec.cr walks in memory; these examples show
# that each place asks it, with the declaration of the right column.
{% begin %}
  {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class PluckedPrice < Grant::Base
    connection {{ adapter }}
    table plucked_prices

    has_many :plucked_notes

    column id : Int64, primary: true
    column label : String?
    column score : Int64?
    column small : Grant::Decimal128?, precision: 12, scale: 2
    column wide : Grant::Decimal128?, precision: 30, scale: 4
    column price : BigDecimal?, precision: 12, scale: 2
    column cash : Grant::Money?, precision: 12, scale: 2, currency: "USD"
  end

  class PluckedNote < Grant::Base
    connection {{ adapter }}
    table plucked_notes

    belongs_to :plucked_price

    column id : Int64, primary: true
  end

  # The same table, and no word about its decimals.
  class BarePluckedPrice < Grant::Base
    connection {{ adapter }}
    table plucked_prices

    column id : Int64, primary: true
    column label : String?
  end

  class PluckedPriceKey < Grant::Base
    connection {{ adapter }}
    table plucked_price_keys

    column code : Grant::Decimal128, primary: true, precision: 12, scale: 2, auto: false
    column label : String?
  end

  class WidePriceKey < Grant::Base
    connection {{ adapter }}
    table wide_price_keys

    column code : Grant::Decimal128, primary: true, precision: 30, scale: 4, auto: false
    column label : String?
  end

  class BigPriceKey < Grant::Base
    connection {{ adapter }}
    table big_price_keys

    column code : BigDecimal, primary: true, precision: 12, scale: 2, auto: false
    column label : String?
  end

  # A column that holds more than its declaration says.
  class PluckedLimit < Grant::Base
    connection {{ adapter }}
    table plucked_limits

    column id : Int64, primary: true
    column label : String?
    column amount : Grant::Decimal128?, precision: 38, scale: 2
    column small : Grant::Decimal128?, precision: 12, scale: 2
  end
{% end %}

private LIST_OF_COLUMNS = ["small", "wide", "price", "cash"]

# *text* in the type of *column*.
private def amount(column : String, text : String) : Grant::Columns::Type
  return BigDecimal.new(text) if column == "price"
  Grant::Decimal128.parse(text).rescale(column == "wide" ? 4 : 2)
end

# *text* as the database computes it where no column is declared: exact on a
# server, and on SQLite in the form that the column is stored in.
private def undeclared(column : String, text : String) : Grant::Columns::Type
  return BigDecimal.new(text) unless PluckedPrice.adapter.sqlite?
  case column
  when "price" then text.to_f64
  when "wide"  then Grant::Decimal128.parse(text).rescale(4).to_s
  else              text.delete('.').to_i64
  end
end

# Rows of one column, as `pluck` of a relation gives them.
private def as_rows(values : Array) : Array(Array(Grant::Columns::Type))
  values.map { |value| [value.as(Grant::Columns::Type)] }
end

# The class and the digits, so that 19.99 of another class is not the same.
private def shown(value) : String
  case value
  when Array, Tuple then "[#{value.map { |item| shown(item).as(String) }.join(", ")}]"
  when Hash         then "{#{value.map { |key, item| "#{shown(key)} => #{shown(item)}".as(String) }.join(", ")}}"
  when Nil          then "nil"
  else                   "#{value.class} #{value}"
  end
end

# A grouped result, its keys and values as `shown` gives them.
private def groups(result) : Hash(String, String)
  raise "expected one entry per group, got #{shown(result)}" unless result.is_a?(Hash)
  list = {} of String => String
  result.each { |key, value| list[shown(key)] = shown(value) }
  list
end

private def add_price(label : String, text : String?) : Nil
  row = PluckedPrice.new(label: label, score: 1_i64)
  if text
    row.small = Grant::Decimal128.parse(text)
    row.wide = Grant::Decimal128.parse(text)
    row.price = BigDecimal.new(text)
    row.cash = Grant::Money.new(text, "USD")
  end
  row.save!
end

# What the records hold in *column*, read through the model.
private def in_records(column : String, relation) : Array(Grant::Columns::Type)
  relation.select.map do |row|
    case column
    when "small" then row.small.as(Grant::Columns::Type)
    when "wide"  then row.wide.as(Grant::Columns::Type)
    when "price" then row.price.as(Grant::Columns::Type)
    else              row.cash.try(&.amount).as(Grant::Columns::Type)
    end
  end
end

describe "a decimal column read without its model on #{CURRENT_ADAPTER}" do
  before_each do
    PluckedPrice.migrator.drop_and_create
    PluckedNote.migrator.drop_and_create
    [{"a", "19.99"}, {"a", "19.99"}, {"b", "100.50"}, {"b", "9.50"}, {"b", nil}].each { |label, text| add_price(label, text) }
  end

  after_all do
    PluckedNote.migrator.drop
    PluckedPrice.migrator.drop
  end

  describe "pluck" do
    it "gives the values and the classes that the records have" do
      LIST_OF_COLUMNS.each do |column|
        rows = PluckedPrice.order(:id)
        expected = ["19.99", "19.99", "100.50", "9.50"].map { |text| amount(column, text) } + [nil]
        shown(in_records(column, rows)).should eq(shown(expected))
        shown(rows.pluck(column)).should eq(shown(as_rows(expected)))
        shown(rows.pluck("plucked_prices.#{column}")).should eq(shown(as_rows(expected)))
        shown(rows.where(label: "z").pluck(column)).should eq("[]")
        shown(PluckedPrice.where(label: "a").distinct.pluck(column)).should eq(shown(as_rows([amount(column, "19.99")])))
        # These two give one flat list.
        in_order = shown(expected.compact).lchop('[').rchop(']').split(", ").sort!
        [PluckedPrice.pluck(column), PluckedPrice.async_pluck(column).wait].each do |values|
          values.compact.map { |value| shown(value) }.sort!.should eq(in_order)
        end
      end
    end

    it "keeps the columns beside it, in their order" do
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.where(label: "b").order(:id).pluck(:id, column, :label)).should eq(
          shown([[3_i64, amount(column, "100.50"), "b"], [4_i64, amount(column, "9.50"), "b"], [5_i64, nil, "b"]]))
      end
      shown(PluckedPrice.order(:id).limit(1).pluck(:price, :small, :wide)).should eq(
        shown([[amount("price", "19.99"), amount("small", "19.99"), amount("wide", "19.99")]]))
    end

    it "reads chunk by chunk, with and without an order" do
      LIST_OF_COLUMNS.each do |column|
        chunks = PluckedPrice.where(id: [1_i64, 3_i64, 4_i64, 5_i64]).in_chunks(of: 1_u32)
        expected = [amount(column, "19.99"), amount(column, "100.50"), amount(column, "9.50"), nil]
        shown(chunks.pluck(column)).should eq(shown(as_rows(expected)))
        shown(chunks.order(:id).pluck(column)).should eq(shown(as_rows(expected)))
        shown(chunks.order(:id).pluck(:id, column)).should eq(shown([1_i64, 3_i64, 4_i64, 5_i64].zip(expected)))
      end
    end

    it "knows the column of a joined table" do
      PluckedNote.create!(plucked_price_id: 3_i64)
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedNote.joins(:plucked_price).pluck("plucked_prices.#{column}")).should eq(shown(as_rows([amount(column, "100.50")])))
      end
    end

    it "gives the exact number of an expression and of a column that no model declares" do
      LIST_OF_COLUMNS.each do |column|
        shown(BarePluckedPrice.where(id: 3_i64).pluck(column)).should eq(shown(as_rows([undeclared(column, "100.50")])))
        next if column == "wide" && PluckedPrice.adapter.sqlite? # text times two is a float there
        shown(PluckedPrice.where(id: 3_i64).pluck("#{column} * 2")).should eq(shown(as_rows([undeclared(column, "201.00")])))
      end
    end
  end

  describe "pick" do
    it "gives the first row, with nil for NULL, and nil for no row" do
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.where(id: 3_i64).pick(column)).should eq(shown([amount(column, "100.50")]))
        shown(PluckedPrice.where(id: 5_i64).pick(column)).should eq("[nil]")
        shown(PluckedPrice.where(label: "z").pick(column)).should eq("nil")
        shown(PluckedPrice.where(id: 3_i64).pick(:id, column)).should eq(shown([3_i64, amount(column, "100.50")]))
      end
      shown(PluckedPrice.pick(:small)).should eq(shown(amount("small", "19.99")))
    end
  end

  describe "the asynchronous calls" do
    it "give what the calls they are named after give" do
      LIST_OF_COLUMNS.each do |column|
        rows = PluckedPrice.where(label: "b").order(:id)
        shown(rows.async_pluck(column).wait).should eq(shown([amount(column, "100.50"), amount(column, "9.50"), nil]))
        shown(rows.async_pick(column).wait).should eq(shown(amount(column, "100.50")))
        shown(rows.async_min(column).wait).should eq(shown(amount(column, "9.50")))
        shown(rows.async_max(column).wait).should eq(shown(amount(column, "100.50")))
        shown(PluckedPrice.async_pick(column).wait).should eq(shown(amount(column, "19.99")))
        shown(PluckedPrice.async_min(column).wait).should eq(shown(amount(column, "9.50")))
        shown(PluckedPrice.async_max(column).wait).should eq(shown(amount(column, "100.50")))
      end
    end
  end

  describe "the assembler's own pluck and pick" do
    it "give the values of the column" do
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.where(label: "b").order(:id).assembler.pluck(column)).should eq(shown([amount(column, "100.50"), amount(column, "9.50")]))
        shown(PluckedPrice.where(id: 4_i64).assembler.pick(column)).should eq(shown(amount(column, "9.50")))
      end
    end
  end

  describe "the smallest and the largest amount" do
    it "come in the type of the column under every name" do
      LIST_OF_COLUMNS.each do |column|
        smallest = shown(amount(column, "9.50"))
        largest = shown(amount(column, "100.50"))
        rows = PluckedPrice.all
        [rows.min(column), rows.minimum(column), rows.calculate(:minimum, column), PluckedPrice.min(column),
         rows.min("plucked_prices.#{column}")].each { |value| shown(value).should eq(smallest) }
        [rows.max(column), rows.maximum(column), rows.calculate(:maximum, column), PluckedPrice.max(column),
         rows.max("plucked_prices.#{column}")].each { |value| shown(value).should eq(largest) }
      end
    end

    it "are nil when every value is NULL, and when no row is left" do
      LIST_OF_COLUMNS.each do |column|
        [PluckedPrice.where(id: 5_i64), PluckedPrice.where(label: "z")].each do |rows|
          shown(rows.min(column)).should eq("nil")
          shown(rows.max(column)).should eq("nil")
        end
      end
    end

    it "are taken over a limited page, and chunk by chunk" do
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.order(:id).limit(3).min(column)).should eq(shown(amount(column, "19.99")))
        shown(PluckedPrice.order(:id).offset(3).limit(2).max(column)).should eq(shown(amount(column, "9.50")))
        chunks = PluckedPrice.where(id: [1_i64, 3_i64, 4_i64, 5_i64]).in_chunks(of: 1_u32)
        shown(chunks.min(column)).should eq(shown(amount(column, "9.50")))
        shown(chunks.max(column)).should eq(shown(amount(column, "100.50")))
      end
    end

    it "are taken per group" do
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.group(:label).order(:label).min(column)).should eq(shown({"a" => amount(column, "19.99"), "b" => amount(column, "9.50")}))
        shown(PluckedPrice.group(:label).order(:label).max(column)).should eq(shown({"a" => amount(column, "19.99"), "b" => amount(column, "100.50")}))
      end
    end

    it "compare amounts of any length and sign, not their text" do
      ["-9.50", "-100.50", "-0.01", "0", "-9.51"].each { |text| add_price("c", text) }
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.min(column)).should eq(shown(amount(column, "-100.50")))
        shown(PluckedPrice.max(column)).should eq(shown(amount(column, "100.50")))
        shown(PluckedPrice.where(label: "c").max(column)).should eq(shown(in_records(column, PluckedPrice.where(small: Grant::Decimal128.parse("0.00"))).first))
        shown(PluckedPrice.where(id: [6_i64, 7_i64, 10_i64]).max(column)).should eq(shown(amount(column, "-9.50")))
        shown(PluckedPrice.where(id: [6_i64, 8_i64, 10_i64]).min(column)).should eq(shown(amount(column, "-9.51")))
      end
    end

    it "find their rows when they are bound again" do
      PluckedPrice.where(small: PluckedPrice.max(:small)).pluck(:id).should eq([[3_i64]])
      PluckedPrice.where(price: PluckedPrice.max(:price)).pluck(:id).should eq([[3_i64]])
      PluckedPrice.where(wide: PluckedPrice.min(:wide)).pluck(:id).should eq([[4_i64]])
      largest = PluckedPrice.coerce_exact_decimal_value("small", PluckedPrice.max(:small))
      PluckedPrice.where("small = ?", largest).pluck(:id).should eq([[3_i64]])
    end

    it "leave the classes of sum and average as they were" do
      shown(PluckedPrice.sum(:price)).should eq("BigDecimal 149.98")
      PluckedPrice.avg(:price).should be_a(Float64)
      shown(PluckedPrice.group(:label).order(:label).sum(:score)).should eq(shown({"a" => PluckedPrice.where(label: "a").sum(:score), "b" => PluckedPrice.where(label: "b").sum(:score)}))
    end
  end

  describe "the exact sum of a decimal column" do
    it "is one Decimal128 at the scale of the column, whole and chunk by chunk" do
      {"small" => "#{Grant::Decimal128} 149.98", "wide" => "#{Grant::Decimal128} 149.9800"}.each do |column, total|
        shown(PluckedPrice.sum(column)).should eq(total)
        shown(PluckedPrice.where(id: [1_i64, 2_i64, 3_i64, 4_i64, 5_i64]).in_chunks(of: 1_u32).sum(column)).should eq(total)
      end
    end

    it "stands beside the sum and the average of a whole number in chunks" do
      rows = PluckedPrice.where(id: [1_i64, 2_i64, 3_i64, 4_i64]).in_chunks(of: 1_u32)
      rows.sum(:score).should eq(4)
      rows.avg(:score).should eq(1.0)
    end
  end

  describe "a decimal column as the key of a group" do
    it "is one key per amount, in the type of the column" do
      LIST_OF_COLUMNS.each do |column|
        keys = [amount(column, "9.50"), amount(column, "19.99"), amount(column, "100.50")]
        rows = PluckedPrice.where(id: [1_i64, 2_i64, 3_i64, 4_i64]).group(column)
        names = keys.map { |key| shown(key) }
        counted = {names[0] => "Int64 1", names[1] => "Int64 2", names[2] => "Int64 1"}
        groups(rows.count).should eq(counted)
        groups(rows.count(:id)).should eq(counted)
        groups(rows.sum(:score)).keys.sort!.should eq(names.sort)
        groups(rows.sum(:small)).should eq({names[0] => "#{Grant::Decimal128} 9.50", names[1] => "#{Grant::Decimal128} 39.98", names[2] => "#{Grant::Decimal128} 100.50"})
        groups(rows.avg(:score)).keys.sort!.should eq(names.sort)
        groups(rows.max(:id)).should eq({names[0] => "Int64 4", names[1] => "Int64 2", names[2] => "Int64 3"})
        groups(rows.min(column)).each { |key, value| value.should eq(key) }
        groups(PluckedPrice.group(column).count)["nil"].should eq("Int64 1")
        groups(PluckedPrice.group(column).max(:id))["nil"].should eq("Int64 5")
      end
    end

    it "keeps its place among other keys" do
      LIST_OF_COLUMNS.each do |column|
        shown(PluckedPrice.where(label: "a").group("label", column).count).should eq(shown({["a", amount(column, "19.99")] => 2_i64}))
        shown(PluckedPrice.where(label: "a").group(column, "label").max(:id)).should eq(shown({[amount(column, "19.99"), "a"] => 2_i64}))
      end
    end
  end

  describe "batches in the order of decimal columns" do
    it "visits every row once, and ends" do
      [:small, :wide, :price, :cash].each do |column|
        seen = [] of Int64
        PluckedPrice.where(id: [1_i64, 2_i64, 3_i64, 4_i64]).in_batches(of: 1, cursor: [column, :id]) do |batch|
          batch.select.each { |row| seen << row.id! }
          raise "more batches than rows: #{column} #{seen}" if seen.size > 4
        end
        # SQLite orders the text of a wide column character by character.
        next if column == :wide && PluckedPrice.adapter.sqlite?
        seen.should eq([4_i64, 1_i64, 2_i64, 3_i64])
      end
    end
  end
end

describe "a decimal primary key on #{CURRENT_ADAPTER}" do
  before_each do
    PluckedPriceKey.adapter.open do |db|
      db.exec("DROP TABLE IF EXISTS plucked_price_keys")
      db.exec("CREATE TABLE plucked_price_keys (code #{PluckedPriceKey.adapter.sqlite? ? "INTEGER" : "DECIMAL(12, 2)"} PRIMARY KEY, label VARCHAR(20))")
      ["1.50", "10.00", "2.25"].each do |text|
        db.exec("INSERT INTO plucked_price_keys VALUES (#{PluckedPriceKey.adapter.sqlite? ? text.delete('.') : text}, '#{text}')")
      end
    end
  end

  after_all { PluckedPriceKey.adapter.open(&.exec("DROP TABLE IF EXISTS plucked_price_keys")) }

  it "is read by ids, whole and chunk by chunk" do
    keys = ["1.50", "2.25", "10.00"].map { |text| amount("small", text) }
    shown(PluckedPriceKey.order(:code).ids).should eq(shown(keys))
    chunks = PluckedPriceKey.where(label: ["1.50", "2.25", "10.00"]).order(:code).in_chunks(of: 1_u32)
    shown(chunks.ids).should eq(shown(keys))
    shown(PluckedPriceKey.order(:code).async_ids.wait).should eq(shown(keys))
  end

  it "takes find_each and in_batches over every row once" do
    seen = [] of String?
    PluckedPriceKey.find_each(batch_size: 1) do |row|
      seen << row.label
      raise "more rows than the table has: #{seen}" if seen.size > 3
    end
    seen.should eq(["1.50", "2.25", "10.00"])

    {false, true}.each do |load|
      seen.clear
      PluckedPriceKey.all.in_batches(of: 2, load: load) do |batch|
        batch.select.each { |row| seen << row.label }
        raise "more rows than the table has: #{seen}" if seen.size > 3
      end
      seen.should eq(["1.50", "2.25", "10.00"])
    end
  end
end

describe "a primary key of the other decimal types on #{CURRENT_ADAPTER}" do
  before_each do
    # SQLite keeps the wide one as text, and a BigDecimal as a number.
    {WidePriceKey => {"TEXT", "DECIMAL(30, 4)"}, BigPriceKey => {"REAL", "DECIMAL(12, 2)"}}.each do |model, types|
      model.adapter.open do |db|
        db.exec("DROP TABLE IF EXISTS #{model.table_name}")
        db.exec("CREATE TABLE #{model.table_name} (code #{model.adapter.sqlite? ? types[0] : types[1]} PRIMARY KEY, label VARCHAR(20))")
      end
    end
    ["1.50", "2.25", "3.10"].each do |text|
      WidePriceKey.create!(code: Grant::Decimal128.parse(text).rescale(4), label: text)
      BigPriceKey.create!(code: BigDecimal.new(text), label: text)
    end
  end

  after_all do
    [WidePriceKey, BigPriceKey].each { |model| model.adapter.open(&.exec("DROP TABLE IF EXISTS #{model.table_name}")) }
  end

  it "is read by ids, whole and chunk by chunk" do
    labels = ["1.50", "2.25", "3.10"]
    wide = shown(labels.map { |text| amount("wide", text) })
    shown(WidePriceKey.order(:code).ids).should eq(wide)
    shown(WidePriceKey.where(label: labels).order(:code).in_chunks(of: 1_u32).ids).should eq(wide)
    big = shown(labels.map { |text| amount("price", text) })
    shown(BigPriceKey.order(:code).ids).should eq(big)
    shown(BigPriceKey.where(label: labels).order(:code).in_chunks(of: 1_u32).ids).should eq(big)
  end
end

describe "a decimal that its column cannot hold on #{CURRENT_ADAPTER}" do
  before_each do
    PluckedLimit.adapter.open do |db|
      db.exec("DROP TABLE IF EXISTS plucked_limits")
      types = case CURRENT_ADAPTER
              when "sqlite" then {"TEXT", "INTEGER"}
              when "pg"     then {"NUMERIC", "NUMERIC"}
              else               {"DECIMAL(65, 3)", "DECIMAL(12, 3)"}
              end
      db.exec("CREATE TABLE plucked_limits (id BIGINT PRIMARY KEY, label VARCHAR(20), amount #{types[0]}, small #{types[1]})")
    end
  end

  after_all { PluckedLimit.adapter.open(&.exec("DROP TABLE IF EXISTS plucked_limits")) }

  # Stores *text* as the database would take it from another program.
  add = ->(column : String, text : String) do
    PluckedLimit.adapter.open(&.exec("INSERT INTO plucked_limits (id, label, #{column}) VALUES (1, 'row', #{text})"))
    nil
  end

  # Every place refuses the value with *reason* and the way to read it, and the
  # same connection then answers the next statement. Gives the number of places.
  refuses = ->(column : String, reason : String) do
    message = "#{reason}. To get it as text, cast it: pluck(\"CAST(price AS TEXT)\"), on MySQL CHAR instead of TEXT"
    [
      -> { PluckedLimit.all.pluck(column); nil },
      -> { PluckedLimit.where(id: 1_i64).pick(column); nil },
      -> { PluckedLimit.all.max(column); nil },
      -> { PluckedLimit.group(:label).min(column); nil },
      -> { PluckedLimit.group(column).count; nil },
      -> { PluckedLimit.group(column).sum(:id); nil },
      -> { PluckedLimit.all.assembler.pluck(column); nil },
      -> { PluckedLimit.all.assembler.pick(column); nil },
      -> { PluckedLimit.async_pluck(column).wait; nil },
    ].count do |read|
      PluckedLimit.transaction do
        error = expect_raises(Grant::DecimalReadError, message) { read.call }
        error.message.should eq(message)
        PluckedLimit.all.pluck(:label).should eq([["row"]])
      end
      true
    end
  end

  context "at the boundary: 38 digits" do
    it "reads every digit" do
      add.call("amount", "'#{"9" * 36}.99'")
      expected = shown(Grant::Decimal128.parse("#{"9" * 36}.99"))
      shown(PluckedLimit.all.pluck(:amount).first.first).should eq(expected)
      shown(PluckedLimit.all.max(:amount)).should eq(expected)
      groups(PluckedLimit.group(:amount).count).keys.should eq([expected])
    end
  end

  context "just past the boundary: 39 digits" do
    it "names the limit, and gives the text of a cast" do
      add.call("amount", "'#{"9" * 39}'")
      refuses.call("amount", "Cannot read the decimal #{"9" * 39}#{".000" if CURRENT_ADAPTER == "mysql"}: a Grant::Decimal128 holds up to 38 digits").should eq(9)
      text = PluckedLimit.all.pluck("CAST(amount AS #{CURRENT_ADAPTER == "mysql" ? "CHAR" : "TEXT"})").first.first
      text.should eq("#{"9" * 39}#{".000" if CURRENT_ADAPTER == "mysql"}")
    end

    it "refuses a digit past the scale of the column" do
      add.call("amount", "'0.001'")
      refuses.call("amount", "Cannot read the decimal 0.001: the column declares scale 2, and the number has more digits after the point").should eq(9)
    end
  end

  if CURRENT_ADAPTER == "sqlite"
    it "refuses a floating-point number in a Decimal128 column" do
      add.call("small", "19.99")
      refuses.call("small", "Cannot read the decimal 19.99: a Grant::Decimal128 column holds a floating-point number, and its exact digits are lost").should eq(9)
    end

    it "refuses a text that is no number" do
      add.call("amount", "'seven'")
      refuses.call("amount", "Cannot read the decimal seven: it is not a number").should eq(9)
    end

    it "refuses a text that is no number in the sum of a wide column" do
      add.call("amount", "'seven'")
      message = "Cannot read the decimal seven: it is not a number. To get it as text, cast it: pluck(\"CAST(price AS TEXT)\"), on MySQL CHAR instead of TEXT"
      error = expect_raises(Grant::DecimalReadError, message) { PluckedLimit.sum(:amount) }
      error.message.should eq(message)
      PluckedLimit.all.pluck(:label).should eq([["row"]])
    end
  end

  if CURRENT_ADAPTER == "pg"
    it "refuses NaN" do
      add.call("amount", "'NaN'")
      refuses.call("amount", "Cannot read the decimal NaN: it is not a number").should eq(9)
    end
  end
end
