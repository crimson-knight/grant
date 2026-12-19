require "../../spec_helper"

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

private def seed_limit_offset_items : Nil
  LimitOffsetItem.migrator.drop_and_create
  (1..ITEM_COUNT).each { |position| LimitOffsetItem.create!(position: position.to_i64) }
end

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

    context "just past the boundary: -1 (#238)" do
      pending "refuses limit(-1) before running a statement (#238)" do
        expect_raises(ArgumentError) { ordered_items.limit(-1).select }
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
    end

    # SQLite and MySQL reject OFFSET without LIMIT. Today the SELECT raises
    # Grant::StatementInvalid (near "OFFSET": syntax error) on SQLite.
    context "just past the boundary: -1, and an offset without a limit (#238)" do
      pending "refuses offset(-1) before running a statement (#238)" do
        expect_raises(ArgumentError) { ordered_items.offset(-1).limit(2).select }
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

    context "at the boundary: 0, the row count and Int32::MAX" do
      it "returns no rows for 0 and every row for the row count or Int32::MAX" do
        ordered_items.first(0).should be_empty
        positions(ordered_items.first(ITEM_COUNT)).should eq(ALL_POSITIONS)
        positions(ordered_items.first(Int32::MAX)).should eq(ALL_POSITIONS)
      end

      it "reads the same edges from a loaded relation" do
        loaded_items.first(0).should be_empty
        positions(loaded_items.first(Int32::MAX)).should eq(ALL_POSITIONS)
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

      pending "refuses first(-1) on a relation that is not loaded (#238)" do
        expect_raises(ArgumentError) { ordered_items.first(-1) }
      end
    end
  end

  describe "#take(n)" do
    it "returns two rows for 2" do
      ordered_items.take(2).size.should eq(2)
    end

    context "at the boundary: 0 and Int32::MAX" do
      it "returns no rows for 0 and every row for Int32::MAX" do
        ordered_items.take(0).should be_empty
        ordered_items.take(Int32::MAX).size.should eq(ITEM_COUNT)
        loaded_items.take(0).should be_empty
        loaded_items.take(Int32::MAX).size.should eq(ITEM_COUNT)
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

      pending "refuses take(-1) on a relation that is not loaded (#238)" do
        expect_raises(ArgumentError) { ordered_items.take(-1) }
      end
    end
  end

  describe "#last(n)" do
    it "returns the last two rows in order for 2" do
      positions(ordered_items.last(2)).should eq([4_i64, 5_i64])
    end

    context "at the boundary: 0 and Int32::MAX" do
      it "returns no rows for 0 and every row, in order, for Int32::MAX" do
        ordered_items.last(0).should be_empty
        positions(ordered_items.last(Int32::MAX)).should eq(ALL_POSITIONS)
        loaded_items.last(0).should be_empty
        positions(loaded_items.last(Int32::MAX)).should eq(ALL_POSITIONS)
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses -1 on a loaded relation and keeps its rows loaded" do
        relation = loaded_items
        expect_raises(ArgumentError, /\ANegative count: -1\z/) { relation.last(-1) }
        relation.loaded?.should be_true
        positions(relation.last(ITEM_COUNT)).should eq(ALL_POSITIONS)
      end

      pending "refuses last(-1) on a relation that is not loaded (#238)" do
        expect_raises(ArgumentError) { ordered_items.last(-1) }
      end

      # Array#last(Int32::MIN) raises OverflowError ("Arithmetic overflow")
      # before it checks the sign, and a loaded relation passes the count
      # straight to it. Tracked in crimson-knight/grant#238.
      pending "refuses last(Int32::MIN) on a loaded relation with ArgumentError (#238)" do
        expect_raises(ArgumentError) { loaded_items.last(Int32::MIN) }
      end
    end
  end
end
