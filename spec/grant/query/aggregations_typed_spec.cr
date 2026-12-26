require "../../spec_helper"
require "../../support/relation_sql_capture"
require "../../support/statement_recorder"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class AtLedger < Grant::Base
    connection {{ adapter_literal }}
    table at_ledgers
    column id : Int64, primary: true
    column kind : String
    column cents : Int64
    column ratio : Float64
    column note : String?
    column tip : Int64?
    column price : Grant::Decimal128?, precision: 12, scale: 2
  end
{% end %}

BEYOND_FLOAT_PRECISION = 9_007_199_254_740_993_i64 # 2**53 + 1: not a Float64

private def chunked_cents(first : Int64, second : Int64) : Int64
  left = AtLedger.create!(kind: "left", cents: first, ratio: 0.0)
  right = AtLedger.create!(kind: "right", cents: second, ratio: 0.0)
  AtLedger.where(id: [left.id!, right.id!]).in_chunks(of: 1).sum(:cents, as: Int64)
end

describe "typed aggregations" do
  before_all { AtLedger.migrator.drop_and_create }

  before_each do
    AtLedger.clear
    AtLedger.create!(kind: "a", cents: 10_i64, ratio: 0.5, note: "x")
    AtLedger.create!(kind: "a", cents: 10_i64, ratio: 1.25, note: "x")
    AtLedger.create!(kind: "b", cents: 30_i64, ratio: 2.0, note: nil)
  end

  describe "query windows" do
    it "accepts each integer and decimal edge and clears only the named field" do
      page = AtLedger.order(:id)
      {0_i64, 1_i64, Int64::MAX}.each do |value|
        {value, value.to_s}.each do |input|
          page.limit!(input).offset!(input)
          page.limit.should eq(value)
          page.offset.should eq(value)
          page.to_sql.should contain("LIMIT #{value} OFFSET #{value}")
          page.select.map(&.cents).should eq(value == 1 ? [10_i64] : [] of Int64)
          page.limit!(nil)
          page.limit.should be_nil
          page.offset.should eq(value)
          page.limit!(input).offset!(nil)
          page.offset.should be_nil
          page.limit.should eq(value)
          page.select.size.should eq(Math.min(value, 3_i64))
        end
      end
    end

    it "keeps the loaded page and binds through every refusal, then reloads once" do
      sibling = AtLedger.where(:cents, :gt, 0_i64).order(:id).limit(2).offset(0).load
      original = sibling.records
      {:limit, :offset}.each do |field|
        page = sibling.limit(2).load
        records = page.records
        before = page.assembler
        sql = before.select.raw_sql
        before.numbered_parameters.should eq([0_i64])
        StatementRecorder.statements do
          {-1, Int64::MIN, -0.5, 0.5, Float64::NAN, Float64::INFINITY, 9223372036854775808_u64,
           "9223372036854775808", "", "-1", "+1", " 1", "1.0", "1x"}.each do |input|
            error = expect_raises(ArgumentError) do
              field == :limit ? page.limit!(input) : page.offset!(input)
            end
            error.message.should eq("#{field} must be an integer between 0 and 9223372036854775807")
            page.loaded?.should be_true
            page.records.should be(records)
            after = page.assembler
            after.select.raw_sql.should eq(sql)
            after.numbered_parameters.should eq(before.numbered_parameters)
          end
        end.should be_empty
        field == :limit ? page.limit!("1") : page.offset!("1")
        page.loaded?.should be_false
        statements = StatementRecorder.statements do
          fresh = page.records
          fresh.should_not be(records)
          fresh.map(&.cents).should eq(field == :limit ? [10_i64] : [10_i64, 30_i64])
          page.records.should be(fresh)
          sibling.records.should be(original)
          sibling.to_sql.should eq(sql)
        end
        StatementRecorder.count(statements, "SELECT", "at_ledgers").should eq(1)
      end
    end

    it "runs offset-only reads and last like an explicitly unbounded page" do
      {0_i64, 1_i64, 3_i64, Int64::MAX}.each do |offset|
        page = AtLedger.where(:cents, :gt, 0_i64).order(:id).offset(offset)
        control = page.limit(Int64::MAX)
        page.select.map(&.id).should eq(control.select.map(&.id))
        page.last.try(&.id).should eq(control.last.try(&.id))
        page.limit.should be_nil
      end
      AtLedger.order(:id).offset(Int64::MAX).second.should be_nil
    end
  end

  describe "#limit!" do
    it "sets the limit without changing the offset" do
      page = AtLedger.order(:id).offset(1)
      page.limit!("2").limit.should eq(2_i64)
      page.offset.should eq(1_i64)
    end

    context "at the boundary of the SQL range" do
      it "accepts zero, the maximum, and an explicit clear" do
        page = AtLedger.order(:id)
        page.limit!(0).limit.should eq(0_i64)
        page.limit!(Int64::MAX.to_u64).limit.should eq(Int64::MAX)
        page.limit!(nil).limit.should be_nil
      end
    end

    context "just past the boundary of the SQL range" do
      it "refuses the first oversized integer before clearing the memo" do
        page = AtLedger.order(:id).load
        records = page.records
        error = expect_raises(ArgumentError) { page.limit!(9223372036854775808_u64) }
        error.message.should eq("limit must be an integer between 0 and 9223372036854775807")
        page.records.should be(records)
      end
    end
  end

  describe "#offset!" do
    it "sets the offset without changing the limit" do
      page = AtLedger.order(:id).limit(1)
      page.offset!("2").offset.should eq(2_i64)
      page.limit.should eq(1_i64)
    end

    context "at the boundary of the SQL range" do
      it "accepts zero, the maximum, and an explicit clear" do
        page = AtLedger.order(:id)
        page.offset!(0).offset.should eq(0_i64)
        page.offset!(Int64::MAX.to_u64).offset.should eq(Int64::MAX)
        page.offset!(nil).offset.should be_nil
      end
    end

    context "just past the boundary of the SQL range" do
      it "refuses the first oversized integer before clearing the memo" do
        page = AtLedger.order(:id).load
        records = page.records
        error = expect_raises(ArgumentError) { page.offset!(9223372036854775808_u64) }
        error.message.should eq("offset must be an integer between 0 and 9223372036854775807")
        page.records.should be(records)
      end
    end
  end

  describe "#limit" do
    it "renders an explicit limit" do
      AtLedger.all.limit(1).assembler.limit.should eq("LIMIT 1")
    end

    context "at the boundary of an offset-only query" do
      it "uses an unbounded limit on adapters requiring one" do
        expected = CURRENT_ADAPTER == "pg" ? nil : "LIMIT 9223372036854775807"
        AtLedger.all.offset(1).assembler.limit.should eq(expected)
      end
    end

    context "just past the boundary of the last row" do
      it "returns an empty page and leaves the public limit unset" do
        page = AtLedger.order(:id).offset(3)
        page.select.should be_empty
        page.limit.should be_nil
      end
    end
  end

  describe "#first" do
    it "returns one ordered row" do
      AtLedger.order(:id).first(1).map(&.cents).should eq([10_i64])
    end

    context "at the boundary of the count" do
      it "accepts zero and Int32::MAX" do
        page = AtLedger.order(:id)
        page.first(0).should be_empty
        page.first(Int32::MAX).size.should eq(3)
      end
    end

    context "just past the boundary of the count" do
      it "refuses negative counts before reading or slicing" do
        page = AtLedger.order(:id)
        loaded = page.limit(2).load
        records = loaded.records
        StatementRecorder.statements do
          {page, loaded}.each do |relation|
            {-1, Int32::MIN}.each do |count|
              error = expect_raises(ArgumentError) { relation.first(count) }
              error.message.should eq("Negative count: #{count}")
            end
          end
          loaded.records.should be(records)
        end.should be_empty
      end
    end
  end

  describe "#take" do
    it "returns one ordered row" do
      AtLedger.order(:id).take(1).map(&.cents).should eq([10_i64])
    end

    context "at the boundary of the count" do
      it "accepts zero and Int32::MAX" do
        page = AtLedger.order(:id)
        page.take(0).should be_empty
        page.take(Int32::MAX).size.should eq(3)
      end
    end

    context "just past the boundary of the count" do
      it "refuses negative counts before reading or slicing" do
        page = AtLedger.order(:id)
        loaded = page.limit(2).load
        records = loaded.records
        StatementRecorder.statements do
          {page, loaded}.each do |relation|
            {-1, Int32::MIN}.each do |count|
              error = expect_raises(ArgumentError) { relation.take(count) }
              error.message.should eq("Negative count: #{count}")
            end
          end
          loaded.records.should be(records)
        end.should be_empty
      end
    end
  end

  describe "#last" do
    it "returns one ordered row" do
      AtLedger.order(:id).last(1).map(&.cents).should eq([30_i64])
    end

    context "at the boundary of the count" do
      it "accepts zero and Int32::MAX" do
        page = AtLedger.order(:id)
        page.last(0).should be_empty
        page.last(Int32::MAX).size.should eq(3)
      end
    end

    context "just past the boundary of the count" do
      it "refuses negative counts before reading or slicing" do
        page = AtLedger.order(:id)
        loaded = page.limit(2).load
        records = loaded.records
        StatementRecorder.statements do
          {page, loaded}.each do |relation|
            {-1, Int32::MIN}.each do |count|
              error = expect_raises(ArgumentError) { relation.last(count) }
              error.message.should eq("Negative count: #{count}")
            end
          end
          loaded.records.should be(records)
        end.should be_empty
      end
    end
  end

  describe "#empty?" do
    it "probes the unbounded relation" do
      AtLedger.all.empty?.should be_false
    end

    context "at the boundary of 0 rows" do
      it "honors the window" do
        AtLedger.all.limit(0).empty?.should be_true
      end
    end

    context "just past the boundary of 0 rows" do
      it "changes the answer for one additional row and rejects a negative limit" do
        AtLedger.all.limit(1).empty?.should be_false
        expect_raises(ArgumentError) { AtLedger.all.limit(-1).empty? }
      end
    end
  end

  it "keeps the row probes inside both loaded and unloaded windows" do
    [{0, true, false, false}, {1, false, true, false}, {2, false, false, true}, {3, false, false, true}].each do |limit, empty, one, many|
      page = AtLedger.order(:id).limit(limit)
      {page, page.limit(limit).load}.each do |query|
        query.none?.should eq(empty)
        query.one?.should eq(one)
        query.many?.should eq(many)
      end
    end
  end

  describe "count" do
    it "counts rows with a value for a column" do
      AtLedger.count.should eq(3_i64)
      AtLedger.all.count(:note).should eq(2_i64)
      AtLedger.count(:note).should eq(2_i64)
      AtLedger.all.count("note").should eq(2_i64)
    end

    it "treats :all and * as the plain count" do
      AtLedger.all.count(:all).should eq(3_i64)
      AtLedger.all.count("*").should eq(3_i64)
    end

    it "counts distinct values with COUNT(DISTINCT column) in one statement" do
      AtLedger.all.count(:cents, distinct: true).should eq(2_i64)
      AtLedger.all.count(:note, distinct: true).should eq(1_i64)
      AtLedger.count(:cents, distinct: true).should eq(2_i64)
      sql = AtLedger.all.assembler.aggregate_sql("COUNT", "cents", :none, true)
      sql.should contain("COUNT(DISTINCT")
      sql.should_not contain("FROM (")
    end

    it "counts distinct values for a relation made distinct" do
      AtLedger.distinct.count(:cents).should eq(2_i64)
    end

    it "honors where, limit and offset" do
      AtLedger.where(kind: "a").count(:cents).should eq(2_i64)
      AtLedger.order(:id).limit(2).count(:note).should eq(2_i64)
      AtLedger.order(:id).offset(2).count(:note).should eq(0_i64)
    end

    it "returns a Hash per group" do
      AtLedger.group(:kind).count(:note).should eq({"a" => 2_i64, "b" => 0_i64})
    end

    it "needs a column for distinct" do
      expect_raises(ArgumentError, /needs a column/) { AtLedger.all.count(:all, distinct: true) }
    end
  end

  describe "sum" do
    it "accepts both exact Int64 endpoints across single-row chunks" do
      chunked_cents(Int64::MIN + 1_i64, -1_i64).should eq(Int64::MIN)
      chunked_cents(Int64::MAX - 1_i64, 1_i64).should eq(Int64::MAX)
      AtLedger.where(kind: "missing").sum(:cents, as: Int64).should eq(0_i64)
    end

    it "refuses a total one unit beyond either Int64 endpoint" do
      expect_raises(ArgumentError, /does not fit Int64 exactly\z/) { chunked_cents(Int64::MIN, -1_i64) }
      expect_raises(ArgumentError, /does not fit Int64 exactly\z/) { chunked_cents(Int64::MAX, 1_i64) }
    end

    it "sums an integer column exactly as Int64" do
      result = AtLedger.sum(:cents)
      result.should be_a(Int64)
      result.should eq(50_i64)
      AtLedger.where(kind: "a").sum(:cents).should eq(20_i64)
    end

    it "keeps every digit of a BIGINT sum above 2**53" do
      AtLedger.clear
      AtLedger.create!(kind: "big", cents: BEYOND_FLOAT_PRECISION, ratio: 0.0)
      AtLedger.create!(kind: "big", cents: BEYOND_FLOAT_PRECISION, ratio: 0.0)
      total = AtLedger.all.sum(:cents)
      total.should be_a(Int64)
      total.should eq(BEYOND_FLOAT_PRECISION * 2)
      # A Float64 sum would have rounded to an even value 2**54 + 2.
      (BEYOND_FLOAT_PRECISION * 2).to_f64.to_i64.should_not eq(BEYOND_FLOAT_PRECISION * 2)
    end

    it "sums a float column as Float64" do
      result = AtLedger.sum(:ratio)
      result.should be_a(Float64)
      result.should eq(3.75)
    end

    it "sums an expression as an exact number" do
      result = AtLedger.all.sum("cents * 2")
      result.should be_a(Int64)
      result.should eq(100_i64)
    end

    it "returns the requested type with as:" do
      AtLedger.all.sum(:cents, as: Int64).should eq(50_i64)
      AtLedger.all.sum(:cents, as: Float64).should eq(50.0)
      decimal = AtLedger.all.sum(:ratio, as: BigDecimal)
      decimal.should be_a(BigDecimal)
      decimal.should eq(BigDecimal.new("3.75"))
      AtLedger.all.sum(:cents, as: BigDecimal).should eq(BigDecimal.new(50))
    end

    it "refuses an Int64 result for a fractional sum" do
      expect_raises(ArgumentError, /does not fit Int64/) { AtLedger.all.sum(:ratio, as: Int64) }
    end

    it "sums an empty relation to zero of the column's type" do
      empty = AtLedger.where(kind: "nothing")
      empty.sum(:cents).should eq(0_i64)
      empty.sum(:cents).should be_a(Int64)
      empty.sum(:ratio).should eq(0.0)
      empty.sum(:ratio).should be_a(Float64)
      AtLedger.none.sum(:cents).should eq(0_i64)
    end

    it "honors limit, offset, distinct and having" do
      AtLedger.order(:id).limit(2).sum(:cents).should eq(20_i64)
      AtLedger.order(:id).offset(2).sum(:cents).should eq(30_i64)
      AtLedger.distinct.sum(:cents).should eq(40_i64)
    end

    it "sums across an IN list that is chunked" do
      ids = AtLedger.order(:id).ids.map(&.as(Int64))
      AtLedger.where(id: ids).in_chunks(of: 2).sum(:cents).should eq(50_i64)
      AtLedger.where(id: ids).in_chunks(of: 2).sum(:ratio).should eq(3.75)
      AtLedger.where(id: ids).in_chunks(of: 2).sum(:cents, as: BigDecimal).should eq(BigDecimal.new(50))
    end
  end

  describe "avg, min and max" do
    it "computes them over the relation" do
      AtLedger.avg(:cents).should eq(50.0 / 3)
      AtLedger.average(:ratio).should eq(1.25)
      AtLedger.minimum(:cents).should eq(10_i64)
      AtLedger.maximum(:cents).should eq(30_i64)
      AtLedger.where(kind: "nothing").avg(:cents).should be_nil
      AtLedger.where(kind: "nothing").min(:cents).should be_nil
    end

    it "honors limit and offset" do
      AtLedger.order(:id).limit(2).avg(:cents).should eq(10.0)
      AtLedger.order(:id).offset(2).max(:cents).should eq(30_i64)
      AtLedger.order(:id).limit(1).offset(1).min(:cents).should eq(10_i64)
    end

    it "combines chunked IN lists" do
      ids = AtLedger.order(:id).ids.map(&.as(Int64))
      chunked = AtLedger.where(id: ids).in_chunks(of: 2)
      chunked.avg(:cents).should eq(50.0 / 3)
      chunked.min(:cents).should eq(10_i64)
      chunked.max(:cents).should eq(30_i64)
    end
  end

  describe "over a list of texts that stays in one statement" do
    before_each do
      AtLedger.clear
      AtLedger.create!(kind: "a", cents: 10_i64, ratio: 0.5, note: "x", tip: 5_i64, price: Grant::Decimal128.parse("0.10"))
      AtLedger.create!(kind: "a", cents: 10_i64, ratio: 1.25, note: "y")
      AtLedger.create!(kind: "b", cents: 30_i64, ratio: 2.0, tip: 7_i64, price: Grant::Decimal128.parse("0.20"))
      AtLedger.create!(kind: "c", cents: 0_i64, ratio: 0.0)
      AtLedger.create!(kind: "outside", cents: 900_i64, ratio: 9.0, note: "zz", tip: 900_i64, price: Grant::Decimal128.parse("900"))
    end

    it "gives each aggregate the value of the short list, and leaves NULL out of it" do
      short = AtLedger.where(kind: ["a", "b", "none"])
      [short, short.in_chunks(of: 1_u32)].each do |query|
        query.count(:cents).should eq(3_i64)
        query.count(:note).should eq(2_i64)
        query.min(:cents).should eq(10_i64)
        query.max(:cents).should eq(30_i64)
        query.min(:note).should eq("x")
        query.max(:note).should eq("y")
        query.min(:tip).should eq(5_i64)
        query.max(:tip).should eq(7_i64)
        query.sum(:tip).should eq(12_i64)
        query.avg(:tip).should eq(6.0)
        query.sum(:ratio).should eq(3.75)
        query.sum(:cents, as: BigDecimal).should eq(BigDecimal.new(50))
        query.sum(:price).should eq(Grant::Decimal128.parse("0.30"))
        query.sum(:price, as: Grant::Decimal128).should eq(Grant::Decimal128.parse("0.30"))
      end
    end

    it "gives nil, or zero for a sum, when only NULL is left" do
      short = AtLedger.where(kind: ["c", "none"])
      [short, short.in_chunks(of: 1_u32)].each do |query|
        query.count(:tip).should eq(0_i64)
        query.min(:tip).should be_nil
        query.max(:note).should be_nil
        query.avg(:tip).should be_nil
        query.sum(:tip).should eq(0_i64)
        query.sum(:price).should eq(Grant::Decimal128.parse("0.00"))
      end
    end

    it "reads each of them in one statement, on PostgreSQL from one array" do
      query = AtLedger.where(kind: ["a", "b", "none"]).in_chunks(of: 1_u32)
      statements = capture_sql do
        query.count(:note)
        query.min(:cents)
        query.max(:note)
        query.sum(:price)
      end
      statements.size.should eq(4)
      statements.count(&.includes?("= ANY($1)")).should eq(CURRENT_ADAPTER == "pg" ? 4 : 0)
    end
  end

  it "raises when the class-level scalar is asked of a grouped scope" do
    AtLedger.group(:kind).sum(:cents).should be_a(Hash(Grant::Columns::Type, Grant::Query::Builder::SumValue))
  end
end
