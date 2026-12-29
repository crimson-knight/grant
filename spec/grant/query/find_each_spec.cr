require "../../spec_helper"
require "../../support/relation_sql_capture"

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class FindEachItem < Grant::Base
    connection {{ adapter_literal }}
    table find_each_items

    column id : Int64, primary: true
    column label : String
    column bucket : Int64
  end

  class FindEachNullableItem < Grant::Base
    connection {{ adapter_literal }}
    table find_each_nullable_items

    column id : Int64, primary: true
    column rank : Int64?
  end

  class FindEachTag < Grant::Base
    connection {{ adapter_literal }}
    table find_each_tags

    column id : Int64, primary: true
    column name : String

    belongs_to :item, class_name: FindEachItem, foreign_key: item_id : Int64?
  end
{% end %}

private def seed_items(count : Int32 = 10) : Array(FindEachItem)
  FindEachItem.migrator.drop_and_create
  (1..count).map { |index| FindEachItem.create!(label: "item#{index}", bucket: (index % 3).to_i64) }
end

describe "find_each and find_in_batches" do
  it "yields every record once through the relation form" do
    items = seed_items
    seen = [] of Int64
    FindEachItem.where(:bucket, :gteq, 0_i64).find_each(batch_size: 3) { |item| seen << item.id! }
    seen.should eq(items.map(&.id!))
  end

  it "batches by a composite cursor that is not the primary key" do
    items = seed_items
    batches = [] of Array(Int64)
    FindEachItem.all.find_in_batches(batch_size: 4, cursor: [:bucket, :id]) do |batch|
      batches << batch.map(&.id!)
    end

    expected = items.sort_by { |item| {item.bucket, item.id!} }.map(&.id!)
    batches.flatten.should eq(expected)
    batches.map(&.size).should eq([4, 4, 2])
  end

  it "keeps the direction of an order that carries a NULL placement" do
    items = seed_items(5)
    seen = [] of Int64
    FindEachItem.order(:id, :asc, nulls: :first).find_each(batch_size: 2) { |item| seen << item.id! }
    seen.should eq(items.map(&.id!))
  end

  it "refuses to batch by a raw ORDER BY expression" do
    seed_items(3)
    expect_raises(ArgumentError, /raw ORDER BY/) do
      FindEachItem.order("lower(label)").find_each(batch_size: 2) { }
    end
  end

  it "honors start, finish and descending order on the primary key" do
    items = seed_items
    ids = items.map(&.id!)

    seen = [] of Int64
    FindEachItem.all.find_each(batch_size: 2, start: ids[2], finish: ids[6]) { |item| seen << item.id! }
    seen.should eq(ids[2..6])

    descending = [] of Int64
    FindEachItem.all.find_each(batch_size: 3, order: :desc, start: ids[7], finish: ids[3]) { |item| descending << item.id! }
    descending.should eq(ids[3..7].reverse)
  end

  it "keeps the relation's order and limit, and applies its offset to the first batch only" do
    items = seed_items
    ids = items.map(&.id!)

    seen = [] of Int64
    FindEachItem.order(id: :desc).limit(5).find_each(batch_size: 2) { |item| seen << item.id! }
    seen.should eq(ids.reverse.first(5))

    skipped = [] of Int64
    FindEachItem.order(id: :asc).offset(3).find_each(batch_size: 2) { |item| skipped << item.id! }
    skipped.should eq(ids.skip(3))
  end

  it "ignores the relation order under an explicit cursor, or raises with error_on_ignore" do
    items = seed_items
    ids = items.map(&.id!)

    seen = [] of Int64
    FindEachItem.order(id: :desc).find_each(batch_size: 4, cursor: [:id]) { |item| seen << item.id! }
    seen.should eq(ids)

    expect_raises(Grant::BatchOptionIgnoredError, /cursor/) do
      FindEachItem.order(id: :desc).find_each(cursor: [:id], error_on_ignore: true) { |_item| }
    end

    FindEachItem.all.find_each(cursor: [:id], error_on_ignore: true) { |_item| }
  end

  it "rejects a batch size below one and an unknown order" do
    seed_items(1)
    expect_raises(ArgumentError) { FindEachItem.all.find_each(batch_size: 0) { |_item| } }
    expect_raises(ArgumentError) { FindEachItem.all.find_in_batches(order: :sideways) { |_batch| } }
  end

  it "returns lazy iterators that run one query per batch" do
    items = seed_items
    iterator = FindEachItem.all.find_in_batches(batch_size: 3)

    statements = capture_sql do
      first = iterator.next
      first.should be_a(Array(FindEachItem))
      first.as(Array(FindEachItem)).map(&.id!).should eq(items.first(3).map(&.id!))
    end
    statements.size.should eq(1)

    each_iterator = FindEachItem.all.find_each(batch_size: 4)
    each_iterator.first(5).map(&.id!).to_a.should eq(items.first(5).map(&.id!))
    FindEachItem.all.find_each(batch_size: 4).to_a.size.should eq(10)

    FindEachItem.all.find_in_batches(batch_size: 4).map(&.size).to_a.should eq([4, 4, 2])
  end

  it "pages with a keyset predicate and never OFFSET" do
    seed_items
    statements = capture_sql { FindEachItem.all.find_each(batch_size: 3) { |_item| } }

    statements.size.should eq(4)
    statements.each(&.should_not(contain("OFFSET")))
    statements[1..].each(&.should(contain(">")))
  end

  it "delegates Model.find_each and Model.find_in_batches to the keyset builder" do
    items = seed_items
    ids = items.map(&.id!)

    statements = capture_sql do
      seen = [] of Int64
      FindEachItem.find_each(batch_size: 4) { |item| seen << item.id! }
      seen.should eq(ids)
    end
    statements.each(&.should_not(contain("OFFSET")))

    batch_sizes = [] of Int32
    FindEachItem.find_in_batches(batch_size: 4, start: ids[1], cursor: [:id]) { |batch| batch_sizes << batch.size }
    batch_sizes.should eq([4, 4, 1])

    FindEachItem.find_each(batch_size: 4, finish: ids[4]).map(&.id!).to_a.should eq(ids.first(5))
    FindEachItem.find_each("WHERE bucket = ?", [1_i64] of Grant::Columns::Type, batch_size: 2).map(&.id!).to_a.should eq(items.select { |item| item.bucket == 1 }.map(&.id!))
    FindEachItem.find_each(batch_size: 3, offset: 4).map(&.id!).to_a.should eq(ids.skip(4))

    expect_raises(ArgumentError, /WHERE clause/) do
      FindEachItem.find_each("WHERE bucket = 1 ORDER BY id DESC") { |_item| }
    end
  end

  it "returns empty iterators for a none relation" do
    seed_items(3)
    statements = capture_sql do
      FindEachItem.none.find_each.to_a.should be_empty
      FindEachItem.none.find_in_batches.to_a.should be_empty
    end
    statements.should be_empty
  end

  it "does not mutate the source relation" do
    seed_items
    relation = FindEachItem.where(:bucket, :gteq, 0_i64)
    conditions = relation.where_fields.size
    relation.find_each(batch_size: 2) { |_item| }
    relation.where_fields.size.should eq(conditions)
    relation.order_fields.should be_empty
  end

  describe "batch_size" do
    it "reads seven records in batches of 3, 3 and 1" do
      seed_items(7)
      FindEachItem.all.find_in_batches(batch_size: 3).map(&.size).to_a.should eq([3, 3, 1])
    end

    context "at the boundary: 1 and Int32::MAX (batch_size is an Int32, so no larger size exists)" do
      it "yields one record per batch for 1, in every relation and model form, block and iterator" do
        items = seed_items(3)
        ids = items.map(&.id!)
        FindEachItem.all.find_in_batches(batch_size: 1).map(&.size).to_a.should eq([1, 1, 1])
        FindEachItem.all.in_batches(of: 1).to_a.size.should eq(3)
        FindEachItem.all.find_each(batch_size: 1).map(&.id!).to_a.should eq(ids)
        FindEachItem.find_each(batch_size: 1).map(&.id!).to_a.should eq(ids)
        FindEachItem.find_in_batches(batch_size: 1).map(&.size).to_a.should eq([1, 1, 1])
        seen = [] of Int64
        FindEachItem.all.find_each(batch_size: 1) { |item| seen << item.id! }
        FindEachItem.find_each(batch_size: 1) { |item| seen << item.id! }
        seen.should eq(ids + ids)
      end

      it "reads every record in one batch for Int32::MAX, in every relation and model form" do
        items = seed_items(4)
        ids = items.map(&.id!)
        FindEachItem.all.find_in_batches(batch_size: Int32::MAX).map(&.size).to_a.should eq([4])
        FindEachItem.all.in_batches(of: Int32::MAX).to_a.size.should eq(1)
        FindEachItem.all.find_each(batch_size: Int32::MAX).map(&.id!).to_a.should eq(ids)
        FindEachItem.find_each(batch_size: Int32::MAX).map(&.id!).to_a.should eq(ids)
        FindEachItem.find_in_batches(batch_size: Int32::MAX).map(&.size).to_a.should eq([4])
      end

      it "yields nothing from an empty table for 1 and Int32::MAX" do
        seed_items(0)
        {1, Int32::MAX}.each do |size|
          FindEachItem.all.find_in_batches(batch_size: size).to_a.should be_empty
          FindEachItem.all.in_batches(of: size).to_a.should be_empty
          FindEachItem.find_each(batch_size: size).to_a.should be_empty
        end
      end
    end

    context "just past the boundary: 0, -1 and Int32::MIN" do
      it "refuses each in every block form with its message, before any statement runs" do
        seed_items(3)
        capture_sql do
          {0, -1, Int32::MIN}.each do |size|
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.all.find_in_batches(batch_size: size) { |_batch| } }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.all.find_each(batch_size: size) { |_item| } }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.all.in_batches(of: size) { |_relation| } }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.find_each(batch_size: size) { |_item| } }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.find_in_batches(batch_size: size) { |_batch| } }
          end
        end.should be_empty
        FindEachItem.count.should eq(3)
      end

      it "refuses each in every iterator form, before any statement runs" do
        seed_items(3)
        capture_sql do
          {0, -1, Int32::MIN}.each do |size|
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.all.find_in_batches(batch_size: size) }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.all.find_each(batch_size: size) }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.all.in_batches(of: size) }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.find_each(batch_size: size) }
            expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.find_in_batches(batch_size: size) }
          end
        end.should be_empty
      end

      it "refuses 0 on a none relation too, block or iterator (#326)" do
        expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.none.find_each(batch_size: 0) { |_item| } }
        expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.none.find_in_batches(batch_size: 0) { |_batch| } }
        expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.none.in_batches(of: 0) { |_relation| } }
        expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.none.find_each(batch_size: 0) }
      end
    end
  end

  describe "order" do
    it "reads in descending order for :desc" do
      items = seed_items(3)
      FindEachItem.all.find_each(order: :desc).map(&.id!).to_a.should eq(items.map(&.id!).reverse)
    end

    context "at the boundary: :asc and :desc, the only two values" do
      it "accepts both" do
        items = seed_items(3)
        FindEachItem.all.find_each(order: :asc).map(&.id!).to_a.should eq(items.map(&.id!))
        FindEachItem.all.find_each(order: :desc).map(&.id!).to_a.should eq(items.map(&.id!).reverse)
      end
    end

    context "just past the boundary: any other symbol" do
      it "refuses :sideways and :ASC with their names in the message" do
        seed_items(1)
        {:sideways, :ASC}.each do |order|
          expect_raises(ArgumentError, /\Aorder must be :asc or :desc, got #{Regex.escape(order.inspect)}\z/) do
            FindEachItem.all.find_each(order: order) { |_item| }
          end
        end
      end
    end
  end

  describe "cursor" do
    it "batches by two columns" do
      seed_items(4)
      FindEachItem.all.find_each(cursor: [:bucket, :id]).to_a.size.should eq(4)
    end

    context "at the boundary: one column, and no cursor (nil, the primary key)" do
      it "accepts one column" do
        items = seed_items(2)
        FindEachItem.all.find_each(cursor: [:id]).map(&.id!).to_a.should eq(items.map(&.id!))
      end

      it "batches by the primary key when cursor is nil" do
        items = seed_items(3)
        FindEachItem.all.find_each(batch_size: 2, cursor: nil).map(&.id!).to_a.should eq(items.map(&.id!))
      end
    end

    context "no upper bound: any number of columns" do
      it "accepts every column of the table" do
        items = seed_items(5)
        FindEachItem.all.find_each(batch_size: 2, cursor: [:bucket, :label, :id]).map(&.id!).to_a.sort.should eq(items.map(&.id!))
      end
    end

    context "a name with the model's own table" do
      it "batches by it, alone and on a joined relation, on every batch method (#331)" do
        items = seed_items(3)
        cursor = [:"find_each_items.id"]
        ids = items.map(&.id!)
        FindEachItem.all.find_each(batch_size: 2, cursor: cursor).map(&.id!).to_a.should eq(ids)
        batches = [] of Array(Int64)
        FindEachItem.all.find_in_batches(batch_size: 2, cursor: cursor) { |batch| batches << batch.map(&.id!) }
        batches.should eq([ids[0..1], ids[2..]])
        FindEachItem.all.in_batches(of: 2, cursor: cursor).map(&.count).to_a.should eq([2, 1])

        FindEachTag.migrator.drop_and_create
        tags = items.map { |item| FindEachTag.create!(name: "tag", item: item) }
        FindEachTag.joins(:item).find_each(batch_size: 2, cursor: [:"find_each_tags.id"]).map(&.id!).to_a.should eq(tags.map(&.id!))
      end

      it "refuses an unknown column of it, another table, and a joined table's column, before any SQL runs" do
        seed_items(1)
        {
          [:"find_each_items.nope"]  => /\AUnknown query field "nope" for FindEachItem\z/,
          [:"other_table.id"]        => /\AUnknown query table "other_table" for FindEachItem\z/,
          [:"find_each_items.id.id"] => /\AInvalid query field "find_each_items\.id\.id"\z/,
        }.each do |cursor, message|
          capture_sql do
            expect_raises(ArgumentError, message) { FindEachItem.all.find_each(cursor: cursor) { |_item| } }
          end.should be_empty
        end
        expect_raises(ArgumentError, /\Acursor must name columns of FindEachTag, got "find_each_items\.label"\z/) do
          FindEachTag.joins(:item).find_each(cursor: [:"find_each_items.label"]) { |_tag| }
        end
      end
    end

    context "just past the boundary: an empty list, a NULL in a cursor column, and names that are not columns" do
      it "refuses an empty list" do
        seed_items(1)
        expect_raises(ArgumentError, /\Acursor must name at least one column\z/) do
          FindEachItem.all.find_each(cursor: [] of Symbol) { |_item| }
        end
      end

      it "refuses a row whose cursor column is NULL, naming the column" do
        FindEachNullableItem.migrator.drop_and_create
        FindEachNullableItem.create!(rank: nil)
        expect_raises(ArgumentError, /\ACannot batch FindEachNullableItem by rank: a row has NULL there\z/) do
          FindEachNullableItem.all.find_each(cursor: [:rank]) { |_item| }
        end
      end

      it "refuses an unknown column and a name that is not an identifier before any SQL runs, on every batch method (#331)" do
        seed_items(1)
        {
          [:no_such_column]                   => /\AUnknown query field "no_such_column" for FindEachItem\z/,
          [:"id; DROP TABLE find_each_items"] => /\AInvalid query field "id; DROP TABLE find_each_items"\z/,
        }.each do |cursor, message|
          expect_raises(ArgumentError, message) { FindEachItem.all.find_each(cursor: cursor) { |_item| } }
          expect_raises(ArgumentError, message) { FindEachItem.all.find_in_batches(cursor: cursor) { |_batch| } }
          expect_raises(ArgumentError, message) { FindEachItem.all.in_batches(cursor: cursor) { |_relation| } }
          expect_raises(ArgumentError, message) { FindEachItem.all.find_each(cursor: cursor) }
        end
        FindEachItem.count.should eq(1)
      end
    end
  end

  describe "Model.find_each and Model.find_in_batches offset" do
    it "skips the first two rows for 2" do
      items = seed_items(4)
      FindEachItem.find_each(offset: 2).map(&.id!).to_a.should eq(items[2..].map(&.id!))
      FindEachItem.find_in_batches(offset: 2).to_a.flatten.map(&.id!).should eq(items[2..].map(&.id!))
    end

    context "at the boundary: 0, 1, the row count minus one, the row count and Int64::MAX" do
      it "skips nothing for 0, one row for 1, all but the last row for 2 and every row for the row count" do
        items = seed_items(3)
        ids = items.map(&.id!)
        {0 => ids, 1 => ids[1..], 2 => ids[2..], 3 => [] of Int64}.each do |offset, expected|
          FindEachItem.find_each(offset: offset).map(&.id!).to_a.should eq(expected)
          FindEachItem.find_in_batches(offset: offset).to_a.flatten.map(&.id!).should eq(expected)
        end
      end

      it "returns no rows for Int64::MAX" do
        seed_items(3)
        FindEachItem.find_each(offset: Int64::MAX).to_a.should be_empty
        FindEachItem.find_in_batches(offset: Int64::MAX).to_a.should be_empty
      end

      it "returns no rows from an empty table for 0 and 1" do
        seed_items(0)
        {0, 1}.each do |offset|
          FindEachItem.find_each(offset: offset).to_a.should be_empty
          FindEachItem.find_in_batches(offset: offset).to_a.should be_empty
        end
      end
    end

    context "just past the boundary: one past the row count, Int32::MAX, one past Int64::MAX; -1, Int32::MIN and Int64::MIN, ignored as documented" do
      it "returns no rows one past the row count and at Int32::MAX" do
        seed_items(3)
        {4, Int32::MAX}.each do |offset|
          FindEachItem.find_each(offset: offset).to_a.should be_empty
          FindEachItem.find_in_batches(offset: offset).to_a.should be_empty
        end
      end

      it "refuses one past Int64::MAX, as offset does" do
        seed_items(1)
        one_past = Int64::MAX.to_u64 + 1_u64
        expect_raises(ArgumentError, /\Aoffset must be an integer between 0 and 9223372036854775807\z/) { FindEachItem.find_each(offset: one_past) }
        expect_raises(ArgumentError, /\Aoffset must be an integer between 0 and 9223372036854775807\z/) { FindEachItem.find_in_batches(offset: one_past) }
      end

      it "reads every row, as for 0" do
        items = seed_items(3)
        ids = items.map(&.id!)
        {-1_i64, Int32::MIN.to_i64, Int64::MIN}.each do |offset|
          FindEachItem.find_each(offset: offset).map(&.id!).to_a.should eq(ids)
          FindEachItem.find_in_batches(offset: offset).to_a.flatten.map(&.id!).should eq(ids)
        end
      end
    end
  end

  describe "a none relation with a raw ORDER BY" do
    it "refuses it in every method that loads batches, as a relation with rows does (#326)" do
      seed_items(2)
      message = /\ACannot batch FindEachItem by the raw ORDER BY term "lower\(label\)"; pass cursor: with column names\z/
      {FindEachItem.none, FindEachItem.all}.each do |base|
        relation = base.order("lower(label)")
        capture_sql do
          expect_raises(ArgumentError, message) { relation.find_each { |_item| } }
          expect_raises(ArgumentError, message) { relation.find_in_batches { |_batch| } }
          expect_raises(ArgumentError, message) { relation.in_batches { |_batch| } }
          expect_raises(ArgumentError, message) { relation.destroy_all }
        end.should be_empty
      end
      FindEachItem.count.should eq(2)
    end

    it "destroys nothing without one" do
      seed_items(2)
      FindEachItem.none.order(id: :desc).destroy_all.should eq(0)
      FindEachItem.count.should eq(2)
    end
  end

  describe "#find_in_batches" do
    it "yields three records as batches of 2 and 1" do
      items = seed_items(3)
      batches = [] of Array(Int64)
      FindEachItem.all.find_in_batches(batch_size: 2) { |batch| batches << batch.map(&.id!) }
      batches.should eq([items[0..1].map(&.id!), [items[2].id!]])
    end

    context "at the boundary: a none relation given a size of 1" do
      it "yields nothing and runs no statement" do
        seed_items(2)
        capture_sql do
          FindEachItem.none.find_in_batches(batch_size: 1) { |_batch| fail "a none relation yielded a batch" }
        end.should be_empty
      end
    end

    context "just past the boundary: a none relation given a size of 0 or an unknown cursor column" do
      it "refuses both before any statement runs, as on a relation with rows (#326, #331)" do
        seed_items(2)
        capture_sql do
          expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.none.find_in_batches(batch_size: 0) { |_batch| } }
          expect_raises(ArgumentError, /\AUnknown query field "no_such_column" for FindEachItem\z/) do
            FindEachItem.none.find_in_batches(cursor: [:no_such_column]) { |_batch| }
          end
        end.should be_empty
      end
    end
  end

  describe "#in_batches" do
    it "yields three records as relations of 2 and 1" do
      items = seed_items(3)
      batches = [] of Array(Int64)
      FindEachItem.all.in_batches(of: 2) { |relation| batches << relation.order(id: :asc).to_a.map(&.id!) }
      batches.should eq([items[0..1].map(&.id!), [items[2].id!]])
    end

    context "at the boundary: a none relation given a size of 1" do
      it "yields nothing and runs no statement" do
        seed_items(2)
        capture_sql do
          FindEachItem.none.in_batches(of: 1) { |_batch| fail "a none relation yielded a batch" }
        end.should be_empty
      end
    end

    context "just past the boundary: a none relation given a size of 0 or an unknown cursor column" do
      it "refuses both before any statement runs, as on a relation with rows (#326, #331)" do
        seed_items(2)
        capture_sql do
          expect_raises(ArgumentError, /\Abatch_size must be >= 1\z/) { FindEachItem.none.in_batches(of: 0) { |_batch| } }
          expect_raises(ArgumentError, /\AUnknown query field "no_such_column" for FindEachItem\z/) do
            FindEachItem.none.in_batches(cursor: [:no_such_column]) { |_batch| }
          end
        end.should be_empty
      end
    end
  end
end
