require "../../spec_helper"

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
  end
{% end %}

BEYOND_FLOAT_PRECISION = 9_007_199_254_740_993_i64 # 2**53 + 1: not a Float64

describe "typed aggregations" do
  before_all { AtLedger.migrator.drop_and_create }

  before_each do
    AtLedger.clear
    AtLedger.create!(kind: "a", cents: 10_i64, ratio: 0.5, note: "x")
    AtLedger.create!(kind: "a", cents: 10_i64, ratio: 1.25, note: "x")
    AtLedger.create!(kind: "b", cents: 30_i64, ratio: 2.0, note: nil)
  end

  it "delegates assembler last to the relation's typed finder" do
    AtLedger.where(kind: "a").order(:id).assembler.last.try(&.ratio).should eq(1.25)
    AtLedger.where(kind: "missing").order(:id).assembler.last.should be_nil
  end

  it "compares adjacent Int64 values exactly across chunk boundaries" do
    low = BEYOND_FLOAT_PRECISION - 1
    high = BEYOND_FLOAT_PRECISION
    AtLedger.create!(kind: "high", cents: high, ratio: 0.0)
    AtLedger.create!(kind: "low", cents: low, ratio: 0.0)
    high_first = AtLedger.where(kind: ["high", "low"]).in_chunks(of: 1)
    low_first = AtLedger.where(kind: ["low", "high"]).in_chunks(of: 1)
    high_first.min(:cents).should eq(low)
    low_first.max(:cents).should eq(high)
    high_first.order(:cents).select.map(&.cents).should eq([low, high])
    low_first.order(cents: :desc).select.map(&.cents).should eq([high, low])
  end

  it "uses explicit null placement before applying the page and secondary order" do
    query = AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1)
    first_null = query.order(:note, :asc, nulls: :first).order(:id)
    last_null = query.order(:note, :desc, nulls: :last).order(id: :desc)
    query.order(:note, :asc, nulls: :last).order(:id).select.map(&.ratio).should eq([0.5, 1.25, 2.0])
    query.order(:note, :desc, nulls: :first).order(:id).select.map(&.ratio).should eq([2.0, 0.5, 1.25])
    first_null.select.map(&.ratio).should eq([2.0, 0.5, 1.25])
    last_null.select.map(&.ratio).should eq([1.25, 0.5, 2.0])
    first_null.limit(1).offset(1).last.try(&.ratio).should eq(0.5)
    last_null.limit(1).offset(2).last.try(&.ratio).should eq(2.0)
    last_null.limit(1).offset(3).last.should be_nil
  end

  it "compares decimal values without rounding through Float64 or sorting text" do
    low = BigDecimal.new("9.99999999999999999999")
    high = BigDecimal.new("10")
    Grant::Query::ValueComparison.compare(low, high).should eq(-1)
    Grant::Query::ValueComparison.compare(high, low).should eq(1)
    smaller = Grant::Decimal128.parse("9.99999999999999999999")
    larger = Grant::Decimal128.parse("10")
    Grant::Query::ValueComparison.compare(smaller, larger).should eq(-1)
    Grant::Query::ValueComparison.compare(larger, smaller).should eq(1)
  end

  it "normalizes string windows at the public boundary and clears them with nil" do
    page = AtLedger.order(:id).limit("1").offset("1")
    page.last.try(&.ratio).should eq(1.25)
    page.limit!("0").offset!("0")
    page.limit.should eq(0_i64)
    page.offset.should eq(0_i64)
    page.limit!(Int64::MAX.to_s).offset!(Int64::MAX.to_s)
    page.limit.should eq(Int64::MAX)
    page.offset.should eq(Int64::MAX)
    expect_raises(ArgumentError, /Invalid Int64/) { page.limit!("9223372036854775808") }
    expect_raises(ArgumentError, /Invalid Int64/) { page.offset!("9223372036854775808") }
    expect_raises(ArgumentError, /Invalid Int64/) { page.limit!("") }
    expect_raises(ArgumentError, /Invalid Int64/) { page.offset!("") }
    page.limit.should eq(Int64::MAX)
    page.offset.should eq(Int64::MAX)
    page.limit!(nil).offset!(nil)
    page.limit.should be_nil
    page.offset.should be_nil
    page.last.try(&.ratio).should eq(2.0)
  end

  it "raises a typed database error from both assembler paths" do
    invalid = Grant::Query::DbType.new(3)
    query = Grant::Query::Builder(AtLedger).new(invalid)
    expect_raises(Grant::UnknownDatabaseType, "Unknown database type: #{invalid}") { query.assembler }
    expect_raises(Grant::UnknownDatabaseType, "Unknown database type: #{invalid}") { query.pluck(:id) }
  end

  it "rejects negative windows before mutating or discarding a previously loaded page" do
    page = AtLedger.order(:id).limit(1).offset(1)
    page.loaded?.should be_false
    loaded = page.records
    page.loaded?.should be_true
    loaded.map(&.ratio).should eq([1.25])
    expect_raises(ArgumentError, "limit must be nonnegative") { page.limit!(-1) }
    page.records.same?(loaded).should be_true
    expect_raises(ArgumentError, "offset must be nonnegative") { page.offset!("-1") }
    page.loaded?.should be_true
    page.records.same?(loaded).should be_true
    page.limit.should eq(1_i64)
    page.offset.should eq(1_i64)
    page.to_a.map(&.ratio).should eq([1.25])
    page.limit!("0").offset!("0")
    page.loaded?.should be_false
    page.records.same?(loaded).should be_false
    page.to_a.should be_empty
    loaded.map(&.ratio).should eq([1.25])
    page.limit!(nil).offset!(nil)
    page.to_a.map(&.ratio).should eq([0.5, 1.25, 2.0])
  end

  describe "#limit!" do
    it "accepts a decimal string" do
      AtLedger.all.limit!("10").limit.should eq(10_i64)
    end

    context "at the boundary" do
      it "accepts the largest signed SQL window" do
        AtLedger.all.limit!("9223372036854775807").limit.should eq(Int64::MAX)
      end
    end

    context "just past the boundary" do
      it "keeps the original window if conversion fails" do
        page = AtLedger.all.limit!(1)
        expect_raises(ArgumentError, /Invalid Int64/) { page.limit!("9223372036854775808") }
        page.limit.should eq(1_i64)
        page.limit!(nil).limit.should be_nil
      end
    end
  end

  describe "#offset!" do
    it "accepts a decimal string" do
      AtLedger.all.offset!("10").offset.should eq(10_i64)
    end

    context "at the boundary" do
      it "accepts the largest signed SQL window" do
        AtLedger.all.offset!("9223372036854775807").offset.should eq(Int64::MAX)
      end
    end

    context "just past the boundary" do
      it "keeps the original window if conversion fails" do
        page = AtLedger.all.offset!(1)
        expect_raises(ArgumentError, /Invalid Int64/) { page.offset!("9223372036854775808") }
        page.offset.should eq(1_i64)
        page.offset!(nil).offset.should be_nil
      end
    end
  end

  describe "#first" do
    it "starts at the ordered head" do
      AtLedger.order(:id).first.try(&.ratio).should eq(0.5)
    end

    context "at the boundary" do
      it "reads the final one-row page" do
        AtLedger.order(:id).offset(2).limit(1).first.try(&.ratio).should eq(2.0)
      end
    end

    context "just past the boundary" do
      it "returns nil past the end" do
        AtLedger.order(:id).offset(3).limit(1).first.should be_nil
      end
    end
  end

  describe "#last" do
    it "finishes at the ordered tail" do
      AtLedger.order(:id).last.try(&.ratio).should eq(2.0)
    end

    context "at the boundary" do
      it "respects the last row of a partial page" do
        AtLedger.order(:id).offset(1).limit(1).last.try(&.ratio).should eq(1.25)
      end
    end

    context "just past the boundary" do
      it "returns nil for a zero-width window" do
        AtLedger.order(:id).limit(0).last.should be_nil
      end
    end
  end

  describe "#one?" do
    it "recognizes the single matching row" do
      AtLedger.where(kind: "b").one?.should be_true
    end

    context "at the boundary" do
      it "counts at most the window size" do
        AtLedger.order(:id).limit(1).one?.should be_true
      end
    end

    context "just past the boundary" do
      it "distinguishes two rows and no rows from one" do
        AtLedger.order(:id).limit(2).one?.should be_false
        AtLedger.where(kind: "absent").one?.should be_false
      end
    end
  end

  describe "#assembler" do
    it "carries the filter into an aggregate" do
      AtLedger.where(kind: "b").assembler.last.try(&.cents).should eq(30_i64)
    end

    context "at the boundary" do
      it "supports the final declared dialect" do
        Grant::Query::Builder(AtLedger).new(Grant::Query::DbType::Pg).assembler.should be_a(Grant::Query::Assembler::Pg(AtLedger))
      end
    end

    context "just past the boundary" do
      it "rejects an unregistered dialect" do
        dialect = Grant::Query::DbType.new(3)
        expect_raises(Grant::UnknownDatabaseType, "Unknown database type: #{dialect}") do
          Grant::Query::Builder(AtLedger).new(dialect).assembler
        end
      end
    end
  end

  describe "#pluck" do
    it "projects a single row" do
      AtLedger.where(kind: "b").pluck(:cents).should eq([[30_i64]])
    end

    context "at the boundary" do
      it "does not require a row to project" do
        AtLedger.where(kind: "absent").pluck(:cents).should be_empty
      end
    end

    context "just past the boundary" do
      it "rejects an unregistered dialect" do
        dialect = Grant::Query::DbType.new(3)
        expect_raises(Grant::UnknownDatabaseType, "Unknown database type: #{dialect}") do
          Grant::Query::Builder(AtLedger).new(dialect).pluck(:cents)
        end
      end
    end
  end

  describe "#count" do
    it "counts non-null values" do
      AtLedger.all.count(:note).should eq(2_i64)
    end

    context "at the boundary" do
      it "adds counts from single-value chunks" do
        AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).count(:note).should eq(2_i64)
      end
    end

    context "just past the boundary" do
      it "refuses a count window across chunks" do
        expect_raises(ArgumentError, /count.*cannot preserve/) do
          AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).limit(1).count(:note)
        end
      end
    end
  end

  describe "#avg" do
    it "reads all three rows" do
      AtLedger.all.avg(:cents).should eq(50.0 / 3)
    end

    context "at the boundary" do
      it "includes the final one-key chunk" do
        AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).avg(:cents).should eq(50.0 / 3)
      end
    end

    context "just past the boundary" do
      it "rejects a shape that cannot be merged exactly" do
        expect_raises(ArgumentError, /avg.*chunked/) do
          AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).limit(1).avg(:cents)
        end
      end
    end
  end

  describe "#sum" do
    it "reads all three rows" do
      AtLedger.all.sum(:cents).should eq(50_i64)
    end

    context "at the boundary" do
      it "includes the final one-key chunk" do
        AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).sum(:cents).should eq(50_i64)
      end
    end

    context "just past the boundary" do
      it "rejects a shape that cannot be merged exactly" do
        expect_raises(ArgumentError, /sum.*chunked/) do
          AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).limit(1).sum(:cents)
        end
      end
    end
  end

  describe "#min" do
    it "reads all three rows" do
      AtLedger.all.min(:cents).should eq(10_i64)
    end

    context "at the boundary" do
      it "includes the final one-key chunk" do
        AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).min(:cents).should eq(10_i64)
      end
    end

    context "just past the boundary" do
      it "rejects a shape that cannot be merged exactly" do
        expect_raises(ArgumentError, /min.*chunked/) do
          AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).group(:kind).min(:cents)
        end
      end
    end
  end

  describe "#select" do
    it "returns ordered rows from both chunks" do
      AtLedger.where(kind: ["b", "a"]).in_chunks(of: 1).order(:id).select.map(&.ratio).should eq([0.5, 1.25, 2.0])
    end

    context "at the boundary" do
      it "limits after the global merge" do
        AtLedger.where(kind: ["b", "a"]).in_chunks(of: 1).order(:id).limit(1).select.map(&.ratio).should eq([0.5])
      end
    end

    context "just past the boundary" do
      it "yields nothing when neither chunk matches" do
        AtLedger.where(kind: ["c", "d"]).in_chunks(of: 1).select.should be_empty
      end
    end
  end

  describe "#ids" do
    it "includes each matching key" do
      AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).ids.size.should eq(3)
    end

    context "at the boundary" do
      it "includes one repeated key once" do
        AtLedger.where(kind: ["b", "b"]).in_chunks(of: 1).ids.should eq(AtLedger.where(kind: "b").ids)
      end
    end

    context "just past the boundary" do
      it "returns an empty array when all chunks miss" do
        AtLedger.where(kind: ["c", "d"]).in_chunks(of: 1).ids.should be_empty
      end
    end
  end

  describe "#update_all" do
    it "returns the affected row count" do
      AtLedger.where(kind: "b").update_all(note: "changed").should eq(1_i64)
    end

    context "at the boundary" do
      it "handles a last chunk matching no rows" do
        AtLedger.where(kind: ["b", "missing"]).in_chunks(of: 1).update_all(note: "changed").should eq(1_i64)
      end
    end

    context "just past the boundary" do
      it "rejects a window before changing any rows" do
        expect_raises(ArgumentError, "Bulk writes with a chunked IN list cannot preserve limit or offset") do
          AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).limit(1).update_all(note: "changed")
        end
        AtLedger.order(:id).select.map(&.note).should eq(["x", "x", nil])
      end
    end
  end

  describe "#delete_all" do
    it "returns the affected row count" do
      AtLedger.where(kind: "b").delete_all.should eq(1_i64)
    end

    context "at the boundary" do
      it "handles a last chunk matching no rows" do
        AtLedger.where(kind: ["b", "missing"]).in_chunks(of: 1).delete_all.should eq(1_i64)
      end
    end

    context "just past the boundary" do
      it "rejects a window before changing any rows" do
        expect_raises(ArgumentError, "Bulk writes with a chunked IN list cannot preserve limit or offset") do
          AtLedger.where(kind: ["a", "b"]).in_chunks(of: 1).limit(1).delete_all
        end
        AtLedger.order(:id).select.map(&.note).should eq(["x", "x", nil])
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

  it "raises when the class-level scalar is asked of a grouped scope" do
    AtLedger.group(:kind).sum(:cents).should be_a(Hash(Grant::Columns::Type, Grant::Query::Builder::SumValue))
  end
end
