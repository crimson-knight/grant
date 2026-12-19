require "../../spec_helper"
require "../../support/relation_sql_capture"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class LimitOffsetItem < Grant::Base
    connection {{ adapter_literal }}
    table limit_offset_items

    column id : Int64, primary: true
    column position : Int64
  end
{% end %}

private ITEM_COUNT = 5

private def seed_limit_offset_items(count : UInt8 = ITEM_COUNT.to_u8) : Nil
  LimitOffsetItem.migrator.drop_and_create
  (1..count).each { |position| LimitOffsetItem.create!(position: position.to_i64) }
end

# One past Int64::MAX. limit and offset take any value with to_i64, so it
# reaches the conversion and overflows there.
private ONE_PAST_INT64_MAX = Int64::MAX.to_u64 + 1_u64

private def positions(records : Array(LimitOffsetItem)) : Array(Int64)
  records.map(&.position)
end

private def ordered_items : Grant::Query::Builder(LimitOffsetItem)
  LimitOffsetItem.order(position: :asc)
end

# A relation whose rows are already loaded, so the count methods read the
# loaded array instead of running a statement.
private def loaded_items : Grant::Query::Builder(LimitOffsetItem)
  ordered_items.load
end

private ALL_POSITIONS = [1_i64, 2_i64, 3_i64, 4_i64, 5_i64]

# Today a negative count reaches the SQL: on SQLite limit(-1), take(-1) and
# last(-1) return every row and offset(-1) skips nothing, and an unloaded
# first(-1) returns []. The refusal and its message are decided in
# crimson-knight/grant#238, so the pending specs below assert the class only.
describe Grant::Query::Builder do
  before_each { seed_limit_offset_items }

  describe "#limit" do
    it "returns the first two rows for 2" do
      positions(ordered_items.limit(2).select).should eq([1_i64, 2_i64])
    end

    context "at the boundary: 0, 1, Int64::MAX and nil" do
      it "returns no rows for 0 and one row for 1" do
        positions(ordered_items.limit(0).select).should be_empty
        positions(ordered_items.limit(1).select).should eq([1_i64])
      end

      it "returns every row for Int64::MAX" do
        positions(ordered_items.limit(Int64::MAX).select).should eq(ALL_POSITIONS)
      end

      it "returns every row once nil clears a limit" do
        positions(ordered_items.limit(2).limit(nil).select).should eq(ALL_POSITIONS)
      end
    end

    context "just past the boundary: one past Int64::MAX, text and floats that do not convert" do
      it "raises OverflowError for one past Int64::MAX, NaN and infinity" do
        {ONE_PAST_INT64_MAX, Float64::NAN, Float64::INFINITY}.each do |count|
          expect_raises(OverflowError, /\AArithmetic overflow\z/) { ordered_items.limit(count) }
        end
      end

      it "raises ArgumentError for empty, malformed and out-of-range text, naming it" do
        {"", "abc", "9223372036854775808"}.each do |count|
          expect_raises(ArgumentError, /\AInvalid Int64: #{Regex.escape(count.inspect)}\z/) { ordered_items.limit(count) }
        end
      end
    end

    context "just past the boundary: -1 and Int64::MIN (#238)" do
      pending "refuses limit(-1) and limit(Int64::MIN) before running a statement (#238)" do
        expect_raises(ArgumentError) { ordered_items.limit(-1).select }
        expect_raises(ArgumentError) { ordered_items.limit(Int64::MIN).select }
      end
    end
  end

  describe "#offset" do
    it "skips the first two rows for 2" do
      positions(ordered_items.offset(2).limit(ITEM_COUNT).select).should eq([3_i64, 4_i64, 5_i64])
    end

    context "at the boundary: 0, the row count and Int64::MAX" do
      it "skips nothing for 0" do
        positions(ordered_items.offset(0).limit(ITEM_COUNT).select).should eq(ALL_POSITIONS)
      end

      it "returns the last row at an offset one below the row count and none at the row count" do
        positions(ordered_items.offset(ITEM_COUNT - 1).limit(ITEM_COUNT).select).should eq([5_i64])
        positions(ordered_items.offset(ITEM_COUNT).limit(ITEM_COUNT).select).should be_empty
      end

      it "returns no rows at an offset of Int64::MAX" do
        positions(ordered_items.offset(Int64::MAX).limit(ITEM_COUNT).select).should be_empty
      end

      it "skips nothing once nil clears an offset" do
        positions(ordered_items.offset(2).offset(nil).limit(ITEM_COUNT).select).should eq(ALL_POSITIONS)
      end
    end

    context "just past the boundary: one past Int64::MAX, text and floats that do not convert" do
      it "raises OverflowError for one past Int64::MAX, NaN and infinity" do
        {ONE_PAST_INT64_MAX, Float64::NAN, Float64::INFINITY}.each do |count|
          expect_raises(OverflowError, /\AArithmetic overflow\z/) { ordered_items.offset(count) }
        end
      end

      it "raises ArgumentError for empty, malformed and out-of-range text, naming it" do
        {"", "abc", "9223372036854775808"}.each do |count|
          expect_raises(ArgumentError, /\AInvalid Int64: #{Regex.escape(count.inspect)}\z/) { ordered_items.offset(count) }
        end
      end
    end

    # SQLite and MySQL reject OFFSET without LIMIT. Today the SELECT raises
    # Grant::StatementInvalid (near "OFFSET": syntax error) on SQLite.
    context "just past the boundary: -1, and an offset without a limit (#238)" do
      pending "refuses offset(-1) and offset(Int64::MIN) before running a statement (#238)" do
        expect_raises(ArgumentError) { ordered_items.offset(-1).limit(2).select }
        expect_raises(ArgumentError) { ordered_items.offset(Int64::MIN).limit(2).select }
      end

      pending "reads an offset without a limit (#238)" do
        positions(ordered_items.offset(3).select).should eq([4_i64, 5_i64])
      end
    end
  end

  describe "#first(n)" do
    it "returns the first two rows in order for 2" do
      positions(ordered_items.first(2)).should eq([1_i64, 2_i64])
    end

    context "at the boundary: 0, the row count and Int32::MAX (n is an Int32, so no larger count exists)" do
      it "returns no rows for 0 and every row for the row count or Int32::MAX" do
        ordered_items.first(0).should be_empty
        positions(ordered_items.first(ITEM_COUNT)).should eq(ALL_POSITIONS)
        positions(ordered_items.first(Int32::MAX)).should eq(ALL_POSITIONS)
      end

      it "reads the same edges from a loaded relation" do
        loaded_items.first(0).should be_empty
        positions(loaded_items.first(Int32::MAX)).should eq(ALL_POSITIONS)
      end

      it "returns no rows from an empty table for 0, 1 and Int32::MAX" do
        LimitOffsetItem.clear
        {0, 1, Int32::MAX}.each { |count| ordered_items.first(count).should be_empty }
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses them on a loaded relation and keeps its rows loaded" do
        relation = loaded_items
        {-1, Int32::MIN}.each do |count|
          expect_raises(ArgumentError, /\ANegative count: #{count}\z/) { relation.first(count) }
        end
        relation.loaded?.should be_true
        positions(relation.first(ITEM_COUNT)).should eq(ALL_POSITIONS)
      end

      pending "refuses first(-1) and first(Int32::MIN) on a relation that is not loaded (#238)" do
        expect_raises(ArgumentError) { ordered_items.first(-1) }
        expect_raises(ArgumentError) { ordered_items.first(Int32::MIN) }
      end
    end
  end

  describe "#take(n)" do
    it "returns two rows for 2" do
      ordered_items.take(2).size.should eq(2)
    end

    context "at the boundary: 0 and Int32::MAX (n is an Int32, so no larger count exists)" do
      it "returns no rows for 0 and every row for Int32::MAX" do
        ordered_items.take(0).should be_empty
        ordered_items.take(Int32::MAX).size.should eq(ITEM_COUNT)
        loaded_items.take(0).should be_empty
        loaded_items.take(Int32::MAX).size.should eq(ITEM_COUNT)
      end

      it "returns no rows from an empty table for 0, 1 and Int32::MAX" do
        LimitOffsetItem.clear
        {0, 1, Int32::MAX}.each { |count| ordered_items.take(count).should be_empty }
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses them on a loaded relation and keeps its rows loaded" do
        relation = loaded_items
        {-1, Int32::MIN}.each do |count|
          expect_raises(ArgumentError, /\ANegative count: #{count}\z/) { relation.take(count) }
        end
        relation.loaded?.should be_true
        relation.take(ITEM_COUNT).size.should eq(ITEM_COUNT)
      end

      pending "refuses take(-1) and take(Int32::MIN) on a relation that is not loaded (#238)" do
        expect_raises(ArgumentError) { ordered_items.take(-1) }
        expect_raises(ArgumentError) { ordered_items.take(Int32::MIN) }
      end
    end
  end

  describe "#last(n)" do
    it "returns the last two rows in order for 2" do
      positions(ordered_items.last(2)).should eq([4_i64, 5_i64])
    end

    context "at the boundary: 0 and Int32::MAX (n is an Int32, so no larger count exists)" do
      it "returns no rows for 0 and every row, in order, for Int32::MAX" do
        ordered_items.last(0).should be_empty
        positions(ordered_items.last(Int32::MAX)).should eq(ALL_POSITIONS)
        loaded_items.last(0).should be_empty
        positions(loaded_items.last(Int32::MAX)).should eq(ALL_POSITIONS)
      end

      it "reads 0 and Int32::MAX from the window of a relation with a limit or an offset" do
        ordered_items.limit(3).last(0).should be_empty
        positions(ordered_items.limit(3).last(Int32::MAX)).should eq([1_i64, 2_i64, 3_i64])
        positions(ordered_items.offset(1).limit(3).last(Int32::MAX)).should eq([2_i64, 3_i64, 4_i64])
      end

      it "returns no rows from an empty table for 0, 1 and Int32::MAX" do
        LimitOffsetItem.clear
        {0, 1, Int32::MAX}.each { |count| ordered_items.last(count).should be_empty }
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses -1 on a loaded relation and keeps its rows loaded" do
        relation = loaded_items
        expect_raises(ArgumentError, /\ANegative count: -1\z/) { relation.last(-1) }
        relation.loaded?.should be_true
        positions(relation.last(ITEM_COUNT)).should eq(ALL_POSITIONS)
      end

      it "refuses -1 on a relation with a limit, whose window it loads first" do
        expect_raises(ArgumentError, /\ANegative count: -1\z/) { ordered_items.limit(3).last(-1) }
      end

      pending "refuses last(-1) and last(Int32::MIN) on a relation that is not loaded (#238)" do
        expect_raises(ArgumentError) { ordered_items.last(-1) }
        expect_raises(ArgumentError) { ordered_items.last(Int32::MIN) }
      end

      # Array#last(Int32::MIN) raises OverflowError ("Arithmetic overflow")
      # before it checks the sign, and a loaded relation passes the count
      # straight to it. Tracked in crimson-knight/grant#238.
      pending "refuses last(Int32::MIN) on a loaded or windowed relation with ArgumentError (#238)" do
        expect_raises(ArgumentError) { loaded_items.last(Int32::MIN) }
        expect_raises(ArgumentError) { ordered_items.limit(3).last(Int32::MIN) }
      end
    end
  end

  describe "ordinal finders (second to forty_two, second_to_last, third_to_last)" do
    it "returns the second record of five" do
      ordered_items.second.try(&.position).should eq(2_i64)
    end

    context "at the boundary: exactly as many rows as the position needs" do
      it "finds second, third, fourth and fifth in tables of 2, 3, 4 and 5 rows" do
        seed_limit_offset_items(2_u8)
        ordered_items.second.try(&.position).should eq(2_i64)
        ordered_items.second!.position.should eq(2_i64)
        seed_limit_offset_items(3_u8)
        ordered_items.third.try(&.position).should eq(3_i64)
        ordered_items.third!.position.should eq(3_i64)
        seed_limit_offset_items(4_u8)
        ordered_items.fourth.try(&.position).should eq(4_i64)
        ordered_items.fourth!.position.should eq(4_i64)
        seed_limit_offset_items(5_u8)
        ordered_items.fifth.try(&.position).should eq(5_i64)
        ordered_items.fifth!.position.should eq(5_i64)
      end

      it "finds the forty-second record in a table of 42 rows" do
        seed_limit_offset_items(42_u8)
        ordered_items.forty_two.try(&.position).should eq(42_i64)
        ordered_items.forty_two!.position.should eq(42_i64)
      end

      it "counts back to the first row with second_to_last on 2 rows and third_to_last on 3" do
        seed_limit_offset_items(2_u8)
        ordered_items.second_to_last.try(&.position).should eq(1_i64)
        ordered_items.second_to_last!.position.should eq(1_i64)
        seed_limit_offset_items(3_u8)
        ordered_items.third_to_last.try(&.position).should eq(1_i64)
        ordered_items.third_to_last!.position.should eq(1_i64)
      end

      it "finds the second row at an offset of Int64::MAX - 1 as nil, since no row is there" do
        ordered_items.offset(Int64::MAX - 1).second.should be_nil
      end
    end

    context "just past the boundary: one row too few, an empty table, and an offset at Int64::MAX" do
      it "returns nil one row short of each position, and the bang form raises NotFound" do
        seed_limit_offset_items(1_u8)
        ordered_items.second.should be_nil
        ordered_items.second_to_last.should be_nil
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.second! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.second_to_last! }
        seed_limit_offset_items(2_u8)
        ordered_items.third.should be_nil
        ordered_items.third_to_last.should be_nil
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.third! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.third_to_last! }
        seed_limit_offset_items(3_u8)
        ordered_items.fourth.should be_nil
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.fourth! }
        seed_limit_offset_items(4_u8)
        ordered_items.fifth.should be_nil
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.fifth! }
      end

      it "returns nil for forty_two in a table of 41 rows, and forty_two! raises NotFound" do
        seed_limit_offset_items(41_u8)
        ordered_items.forty_two.should be_nil
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { ordered_items.forty_two! }
      end

      it "returns nil from an empty table for every ordinal, and every bang form raises NotFound" do
        LimitOffsetItem.clear
        relation = ordered_items
        [relation.second, relation.third, relation.fourth, relation.fifth, relation.forty_two,
         relation.second_to_last, relation.third_to_last].each(&.should(be_nil))
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.second! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.third! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.fourth! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.fifth! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.forty_two! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.second_to_last! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.third_to_last! }
      end

      it "returns nil at an offset of Int64::MAX without running a statement, and the bang forms raise NotFound (#325)" do
        relation = ordered_items.offset(Int64::MAX)
        capture_sql do
          [relation.second, relation.third, relation.fourth, relation.fifth, relation.forty_two].each(&.should(be_nil))
          relation.offset(Int64::MAX - 40).forty_two.should be_nil
        end.should be_empty
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.second! }
        expect_raises(Grant::Querying::NotFound, /\ANo record found\z/) { relation.forty_two! }
      end
    end
  end
end
