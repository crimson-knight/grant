require "../../spec_helper"
require "../../support/write_sql_capture"

class CountedShelf < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table counted_shelves
  column id : Int64, primary: true
  column volume_count : Int64?
  column checked_at : Time?
  has_many :volumes, class_name: CountedVolume, foreign_key: :shelf_id
end

class CountedVolume < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table counted_volumes
  column id : Int64, primary: true
  belongs_to :shelf, class_name: CountedShelf, foreign_key: shelf_id : Int64?, counter_cache: :volume_count, optional: true
end

private def build_shelf : CountedShelf
  CountedShelf.create!(volume_count: nil)
end

private def update_shelves(ids : Array(Int64)) : Int32
  WriteSqlCapture.statements do
    CountedShelf.update_counters(ids, {:volume_count => 1})
  end.size
end

describe Grant::Counters::ClassMethods do
  before_all do
    CountedShelf.migrator.drop_and_create
    CountedVolume.migrator.drop_and_create
  end

  before_each do
    CountedVolume.clear
    CountedShelf.clear
  end

  describe "#update_counters" do
    it "applies a negative delta to NULL and touches a named timestamp" do
      shelf = build_shelf
      CountedShelf.update_counters(shelf.id!, {:volume_count => -2}, touch: :checked_at).should eq(1_i64)
      shelf.reload
      shelf.volume_count.should eq(-2_i64)
      shelf.checked_at.should_not be_nil
    end

    context "at the boundary: one through 10,000 ids per statement" do
      it "issues one update at each end of the slice" do
        shelf = build_shelf
        update_shelves([shelf.id!]).should eq(1)
        ids = Array.new(10_000) { |index| shelf.id! + index }
        update_shelves(ids).should eq(1)
        CountedShelf.find!(shelf.id!).volume_count.should eq(2_i64)
      end

      it "binds both signed Int64 endpoints without taking their absolute values" do
        shelf = build_shelf
        CountedShelf.update_counters(shelf.id!, {:volume_count => Int64::MIN}).should eq(1_i64)
        CountedShelf.find!(shelf.id!).volume_count.should eq(Int64::MIN)
        CountedShelf.update_counters(shelf.id!, {:volume_count => Int64::MAX}).should eq(1_i64)
        CountedShelf.find!(shelf.id!).volume_count.should eq(-1_i64)
      end
    end

    context "just past the boundary: another slice, missing inputs and unknown timestamps" do
      it "updates the last id in a second statement at 10,001" do
        first = build_shelf
        last = build_shelf
        ids = Array.new(10_000) { |index| first.id! - index }
        ids << last.id!
        update_shelves(ids).should eq(2)
        CountedShelf.find!(first.id!).volume_count.should eq(1_i64)
        CountedShelf.find!(last.id!).volume_count.should eq(1_i64)
      end

      it "writes nothing with no ids, no deltas or no matching rows" do
        shelf = build_shelf
        update_shelves([] of Int64).should eq(0)
        CountedShelf.update_counters(shelf.id!, {} of Symbol => Int64).should eq(0_i64)
        CountedShelf.update_counters(shelf.id! + 1, {:volume_count => 1}).should eq(0_i64)
        CountedShelf.find!(shelf.id!).volume_count.should be_nil
      end

      it "rejects one unknown timestamp before writing the counter" do
        shelf = build_shelf
        expect_raises(ArgumentError, /\ACountedShelf has no column named missing\z/) do
          CountedShelf.update_counters(shelf.id!, {:volume_count => 1}, touch: [:checked_at, :missing])
        end
        CountedShelf.find!(shelf.id!).volume_count.should be_nil
      end
    end
  end

  describe "#increment_counter" do
    it "uses a step of one when by is omitted" do
      shelf = build_shelf
      CountedShelf.increment_counter(:volume_count, shelf.id!)
      CountedShelf.find!(shelf.id!).volume_count.should eq(1_i64)
    end

    context "at the boundary: signed Int32 steps on an Int64 column" do
      it "adds the most negative and most positive steps" do
        shelf = build_shelf
        CountedShelf.increment_counter(:volume_count, shelf.id!, by: Int32::MIN)
        CountedShelf.find!(shelf.id!).volume_count.should eq(-2_147_483_648_i64)
        CountedShelf.increment_counter(:volume_count, shelf.id!, by: Int32::MAX)
        CountedShelf.find!(shelf.id!).volume_count.should eq(-1_i64)
      end

      it "subtracts both endpoints including the negation that needs 33 bits" do
        shelf = build_shelf
        CountedShelf.decrement_counter(:volume_count, shelf.id!, by: Int32::MIN)
        CountedShelf.find!(shelf.id!).volume_count.should eq(2_147_483_648_i64)
        CountedShelf.decrement_counter(:volume_count, shelf.id!, by: Int32::MAX)
        CountedShelf.find!(shelf.id!).volume_count.should eq(1_i64)
      end
    end

    context "just past the boundary: the id is absent" do
      it "does not create a counter row" do
        CountedShelf.increment_counter(:volume_count, 0_i64).should eq(0_i64)
        CountedShelf.decrement_counter(:volume_count, 0_i64).should eq(0_i64)
        CountedShelf.all.first?.should be_nil
      end
    end
  end

  describe "#reset_counters" do
    it "recounts a direct collection" do
      shelf = build_shelf
      CountedVolume.create!(shelf_id: shelf.id!)
      CountedShelf.increment_counter(:volume_count, shelf.id!)
      CountedShelf.reset_counters(shelf.id!, :volumes).should eq(1_i64)
      CountedShelf.find!(shelf.id!).volume_count.should eq(1_i64)
    end

    context "at the boundary: zero children" do
      it "sets a stale counter to zero" do
        shelf = build_shelf
        CountedShelf.reset_counters(shelf.id!, :volumes).should eq(1_i64)
        CountedShelf.find!(shelf.id!).volume_count.should eq(0_i64)
      end
    end

    context "just past the boundary: missing or ineligible reflections" do
      it "rejects an unknown name and a belongs_to" do
        expect_raises(Grant::AssociationNotFoundError, /\AAssociation named 'missing' was not found on CountedShelf; perhaps you misspelled it\?\z/) { CountedShelf.reset_counters(1_i64, :missing) }
        expect_raises(ArgumentError, /\ACountedVolume#shelf is not a has_many association\z/) { CountedVolume.reset_counters(1_i64, :shelf) }
      end

      it "distinguishes a through collection from a direct one without a cache" do
        expect_raises(ArgumentError, /\Areset_counters does not support the :through association Student#klasses\z/) { Student.reset_counters(1_i64, :klasses) }
        expect_raises(ArgumentError, /\AStudent#enrollments has no counter cache; declare `counter_cache:` on the child's belongs_to\z/) { Student.reset_counters(1_i64, :enrollments) }
      end
    end
  end
end
