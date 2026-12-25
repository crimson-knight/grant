require "../../spec_helper"
require "../../support/composite_sql_recorder"

class CkFindItem < Grant::Base
  include Grant::CompositePrimaryKey

  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table ck_find_items

  column shop_id : Int64, primary: true, auto: false
  column order_id : Int64, primary: true, auto: false
  column label : String?
  column note : String?
  composite_primary_key shop_id, order_id
end

class CkFindPlain < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table ck_find_plains

  column id : Int64, primary: true
  column name : String?
end

# Runs the block with `in_clause_limit` set to *limit*, then puts the previous
# value back.
private def with_in_clause_limit(limit : Int32, &) : Nil
  original = Grant.settings.in_clause_limit
  Grant.settings.in_clause_limit = limit
  begin
    yield
  ensure
    Grant.settings.in_clause_limit = original
  end
end

describe "composite key finders and tuple conditions" do
  before_all do
    CkFindItem.migrator.drop_and_create
    CkFindPlain.migrator.drop_and_create
  end

  before_each do
    CkFindItem.clear
    CkFindPlain.clear
    (1_i64..3_i64).each do |shop|
      (1_i64..3_i64).each do |order|
        CkFindItem.create!(shop_id: shop, order_id: order, label: "s#{shop}o#{order}")
      end
    end
  end

  describe "find" do
    it "finds one row by a key tuple" do
      CkFindItem.find({2_i64, 3_i64}).not_nil!.label.should eq "s2o3"
      CkFindItem.find({2_i64, 9_i64}).should be_nil
    end

    it "finds one row by a named tuple, in any order, and by keywords" do
      CkFindItem.find({order_id: 3_i64, shop_id: 2_i64}).not_nil!.label.should eq "s2o3"
      CkFindItem.find(shop_id: 1_i64, order_id: 1_i64).not_nil!.label.should eq "s1o1"
    end

    it "find! raises NotFound naming the key" do
      expect_raises(Grant::Querying::NotFound, /shop_id, order_id/) { CkFindItem.find!({9_i64, 9_i64}) }
      expect_raises(Grant::Querying::NotFound) { CkFindItem.find!(shop_id: 9_i64, order_id: 9_i64) }
      CkFindItem.find!({1_i64, 2_i64}).label.should eq "s1o2"
    end

    it "finds an array of tuples in the given order with one query, skipping missing keys" do
      keys = [{3_i64, 1_i64}, {1_i64, 1_i64}, {9_i64, 9_i64}, {2_i64, 2_i64}]
      found = [] of CkFindItem
      statements = capture_statements { found = CkFindItem.find(keys) }
      found.map(&.label).should eq ["s3o1", "s1o1", "s2o2"]
      statements.count(&.starts_with?("SELECT")).should eq 1
    end

    it "find! with an array raises naming every missing key" do
      expect_raises(Grant::Querying::NotFound, /9, 9/) do
        CkFindItem.find!([{1_i64, 1_i64}, {9_i64, 9_i64}])
      end
      CkFindItem.find!([{1_i64, 1_i64}, {2_i64, 2_i64}]).size.should eq 2
    end

    it "queries long key lists in chunks of in_clause_limit" do
      keys = (1_i64..3_i64).flat_map { |shop| (1_i64..3_i64).map { |order| {shop, order} } }
      original = Grant.settings.in_clause_limit
      begin
        Grant.settings.in_clause_limit = 4
        found = [] of CkFindItem
        statements = capture_statements { found = CkFindItem.find(keys) }
        found.size.should eq 9
        statements.count(&.starts_with?("SELECT")).should eq 3
      ensure
        Grant.settings.in_clause_limit = original
      end
    end

    it "exists? takes a tuple, a named tuple or keywords" do
      CkFindItem.exists?({1_i64, 1_i64}).should be_true
      CkFindItem.exists?({1_i64, 7_i64}).should be_false
      CkFindItem.exists?({shop_id: 2_i64, order_id: 2_i64}).should be_true
      CkFindItem.exists?(shop_id: 8_i64, order_id: 2_i64).should be_false
    end

    it "rejects a key of the wrong size or with a missing column" do
      expect_raises(ArgumentError, /keyed by/) { CkFindItem.find({1_i64}) }
      expect_raises(ArgumentError, /Missing key column|keyed by/) { CkFindItem.find({shop_id: 1_i64}) }
    end
  end

  describe "#find_keys" do
    it "returns the rows of the keys in the order of the keys, skipping a missing one" do
      CkFindItem.all.find_keys([{3_i64, 1_i64}, {9_i64, 9_i64}, {1_i64, 2_i64}]).map(&.label).should eq ["s3o1", "s1o2"]
    end

    context "at the boundary: no keys, and exactly in_clause_limit keys" do
      it "returns nothing for no keys and reads the others with one statement" do
        with_in_clause_limit(2) do
          CkFindItem.all.find_keys([] of Tuple(Int64, Int64)).should be_empty
          statements = capture_statements { CkFindItem.all.find_keys([{1_i64, 1_i64}, {1_i64, 2_i64}]).size.should eq 2 }
          statements.count(&.starts_with?("SELECT")).should eq 1
        end
      end
    end

    context "just past the boundary: one key more than in_clause_limit, and an in_clause_limit below 1" do
      it "reads one key more with a second statement, and refuses the limit (#332)" do
        with_in_clause_limit(2) do
          statements = capture_statements { CkFindItem.all.find_keys([{1_i64, 1_i64}, {1_i64, 2_i64}, {1_i64, 3_i64}]).size.should eq 3 }
          statements.count(&.starts_with?("SELECT")).should eq 2
        end
        {0, -1, Int32::MIN}.each do |limit|
          with_in_clause_limit(limit) do
            expect_raises(ArgumentError, /\Ain_clause_limit must be positive\z/) { CkFindItem.all.find_keys([{1_i64, 1_i64}]) }
          end
        end
      end
    end
  end

  describe "#find_keys!" do
    it "returns the rows of the keys in the order of the keys" do
      CkFindItem.all.find_keys!([{3_i64, 1_i64}, {1_i64, 2_i64}]).map(&.label).should eq ["s3o1", "s1o2"]
    end

    context "at the boundary: no keys, and exactly in_clause_limit keys" do
      it "returns nothing for no keys and every row of the others" do
        with_in_clause_limit(2) do
          CkFindItem.all.find_keys!([] of Tuple(Int64, Int64)).should be_empty
          CkFindItem.all.find_keys!([{1_i64, 1_i64}, {1_i64, 2_i64}]).size.should eq 2
        end
      end
    end

    context "just past the boundary: one missing key, and an in_clause_limit below 1" do
      it "names the missing key, and refuses the limit (#332)" do
        expect_raises(Grant::Querying::NotFound, /: \(9, 9\) \(found 1 results, but was looking for 2\)\z/) do
          CkFindItem.all.find_keys!([{1_i64, 1_i64}, {9_i64, 9_i64}])
        end
        {0, -1, Int32::MIN}.each do |limit|
          with_in_clause_limit(limit) do
            expect_raises(ArgumentError, /\Ain_clause_limit must be positive\z/) { CkFindItem.all.find_keys!([{1_i64, 1_i64}]) }
          end
        end
      end
    end
  end

  describe "row-value IN" do
    it "writes (a, b) IN (...) and returns the matching rows" do
      relation = CkFindItem.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {2_i64, 3_i64}])
      sql = ""
      rows = [] of CkFindItem
      statements = capture_statements { rows = relation.select }
      sql = statements.find!(&.starts_with?("SELECT"))
      rows.map(&.label.to_s).sort!.should eq ["s1o1", "s2o3"]

      predicate = where_part(sql)
      predicate.should contain("IN")
      predicate.should_not contain("OR")
      if CURRENT_ADAPTER == "sqlite"
        predicate.should contain("VALUES")
      else
        predicate.should_not contain("VALUES")
      end
    end

    it "keeps only rows outside the list with where_not_tuples" do
      rows = CkFindItem.where_not_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {2_i64, 3_i64}]).select
      rows.size.should eq 7
      rows.map(&.label).should_not contain("s1o1")
    end

    it "composes with other conditions and an empty list matches nothing" do
      CkFindItem.where(shop_id: 1_i64).where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {2_i64, 2_i64}]).select.map(&.label).should eq ["s1o1"]
      CkFindItem.where_tuples([:shop_id, :order_id], [] of Tuple(Int64, Int64)).select.should be_empty
    end

    it "takes where(id: [[a, b], ...]) and where(id: {a, b}) on a composite key model" do
      CkFindItem.where(id: [[1_i64, 2_i64], [3_i64, 3_i64]]).select.map(&.label.to_s).sort!.should eq ["s1o2", "s3o3"]
      CkFindItem.where(id: {2_i64, 1_i64}).select.map(&.label).should eq ["s2o1"]
    end

    it "degrades to a plain IN for one column" do
      CkFindItem.where_tuples([:shop_id], [{1_i64}, {2_i64}]).count.should eq 6
    end

    it "raises for an unknown column" do
      expect_raises(ArgumentError, /\AUnknown query field "nope" for CkFindItem\z/) do
        CkFindItem.where_tuples([:shop_id, :nope], [{1_i64, 2_i64}]).select
      end
    end

    context "tuple and column counts" do
      it "matches two tuples over two columns" do
        CkFindItem.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {2_i64, 3_i64}]).count.should eq 2
      end

      context "at the boundary: 0 and in_clause_limit tuples, one column" do
        it "matches nothing for no tuples, everything for no negated tuples, and every tuple at in_clause_limit" do
          with_in_clause_limit(2) do
            CkFindItem.where_tuples([:shop_id, :order_id], [] of Tuple(Int64, Int64)).count.should eq 0
            CkFindItem.where_not_tuples([:shop_id, :order_id], [] of Tuple(Int64, Int64)).count.should eq 9
            CkFindItem.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {1_i64, 2_i64}]).count.should eq 2
          end
        end

        it "accepts one column, with no tuples, and past in_clause_limit, where it reads as a chunked IN" do
          CkFindItem.where_tuples(["shop_id"], [[1_i64] of Grant::Columns::Type]).count.should eq 3
          CkFindItem.where_tuples(["shop_id"], [] of Array(Grant::Columns::Type)).count.should eq 0
          with_in_clause_limit(2) do
            CkFindItem.where_tuples([:shop_id], [{1_i64}, {2_i64}, {3_i64}]).count.should eq 9
          end
        end
      end

      context "just past the boundary: in_clause_limit + 1 tuples, a non-positive in_clause_limit, no columns" do
        it "refuses one tuple more than in_clause_limit with its message, leaving the relation it was called on usable" do
          with_in_clause_limit(2) do
            base = CkFindItem.where(shop_id: 1_i64)
            expect_raises(ArgumentError, /\A3 key tuples exceed in_clause_limit \(2\); query them in chunks\z/) do
              base.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {1_i64, 2_i64}, {1_i64, 3_i64}])
            end
            base.count.should eq 3
          end
        end

        it "refuses any tuple list while in_clause_limit is 0 or below (#332)" do
          {0, -1, Int32::MIN}.each do |limit|
            with_in_clause_limit(limit) do
              base = CkFindItem.where(shop_id: 1_i64)
              [[] of Tuple(Int64, Int64), [{1_i64, 1_i64}, {1_i64, 2_i64}]].each do |tuples|
                expect_raises(ArgumentError, /\Ain_clause_limit must be positive\z/) do
                  base.where_tuples([:shop_id, :order_id], tuples)
                end
              end
              base.count.should eq 3
            end
          end
        end

        it "refuses no columns, with or without tuples" do
          expect_raises(ArgumentError, /\Awhere_tuples needs at least one column\z/) do
            CkFindItem.where_tuples([] of String, [] of Array(Grant::Columns::Type))
          end
          expect_raises(ArgumentError, /\Awhere_tuples needs at least one column\z/) do
            CkFindItem.where_tuples([] of String, [[1_i64] of Grant::Columns::Type])
          end
        end
      end
    end

    context "values in each tuple" do
      context "at the boundary: one value per column" do
        it "matches a tuple of exactly two values over two columns" do
          CkFindItem.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}]).count.should eq 1
        end
      end

      context "just past the boundary: one value too few or too many, an empty tuple, and an unsupported value type" do
        it "refuses each with its message, leaving the relation it was called on usable" do
          base = CkFindItem.where(shop_id: 1_i64)
          {
            [1_i64] of Grant::Columns::Type               => /\AKey tuple \[1\] has 1 values for 2 columns \(shop_id, order_id\)\z/,
            [1_i64, 2_i64, 3_i64] of Grant::Columns::Type => /\AKey tuple \[1, 2, 3\] has 3 values for 2 columns \(shop_id, order_id\)\z/,
            [] of Grant::Columns::Type                    => /\AKey tuple \[\] has 0 values for 2 columns \(shop_id, order_id\)\z/,
          }.each do |tuple, message|
            expect_raises(ArgumentError, message) { base.where_tuples(["shop_id", "order_id"], [tuple]) }
          end
          expect_raises(ArgumentError, /\AKey tuple \[1, 2\] has 2 values for 1 columns \(shop_id\)\z/) do
            base.where_tuples(["shop_id"], [[1_i64, 2_i64] of Grant::Columns::Type])
          end
          expect_raises(ArgumentError, /\ACannot build a key list from Bool values\z/) do
            base.where_tuples(["shop_id"], [[true] of Grant::Columns::Type])
          end
          base.count.should eq 3
        end
      end
    end
  end

  describe "OR expansion" do
    it "is used on request and writes (a = ? AND b = ?) OR (...)" do
      relation = CkFindItem.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {2_i64, 3_i64}], :or_expansion)
      rows = [] of CkFindItem
      statements = capture_statements { rows = relation.select }
      rows.map(&.label.to_s).sort!.should eq ["s1o1", "s2o3"]
      predicate = where_part(statements.find!(&.starts_with?("SELECT")))
      predicate.should contain(" OR ")
      predicate.should_not contain("VALUES")
    end

    it "is chosen automatically when a tuple holds NULL, matching with IS NULL" do
      CkFindItem.where(shop_id: 1_i64, order_id: 1_i64).update_all(note: "x")
      relation = CkFindItem.where_tuples([:shop_id, :note], [{1_i64, "x"}, {2_i64, nil}])
      rows = [] of CkFindItem
      statements = capture_statements { rows = relation.select }
      predicate = where_part(statements.find!(&.starts_with?("SELECT")))
      predicate.should contain("IS NULL")
      rows.map(&.label.to_s).sort!.should eq ["s1o1", "s2o1", "s2o2", "s2o3"]
    end

    context "at the boundary: OR_EXPANSION_LIMIT (200) tuples" do
      it "accepts 200 tuples on request and when a tuple holds NULL" do
        limit = Grant::Query::TupleConditions::OR_EXPANSION_LIMIT
        limit.should eq 200
        with_in_clause_limit(10_000) do
          tuples = (1..limit).map { |index| {1_i64, index.to_i64} }
          CkFindItem.where_tuples([:shop_id, :order_id], tuples, :or_expansion).count.should eq 3
          with_null = (1...limit).map { |index| {1_i64, index.to_s.as(String?)} } + [{2_i64, nil.as(String?)}]
          CkFindItem.where_tuples([:shop_id, :note], with_null).count.should eq 3
        end
      end
    end

    context "just past the boundary: 201 tuples" do
      it "refuses 201 tuples on request and when a tuple holds NULL, leaving the relation usable; the row-value form has no such cap" do
        with_in_clause_limit(10_000) do
          base = CkFindItem.where(shop_id: 1_i64)
          message = /\A201 key tuples exceed the OR expansion limit \(200\); use the row-value strategy or chunk the list\z/
          tuples = (1..201).map { |index| {1_i64, index.to_i64} }
          expect_raises(ArgumentError, message) { base.where_tuples([:shop_id, :order_id], tuples, :or_expansion) }
          with_null = (1..200).map { |index| {1_i64, index.to_s.as(String?)} } + [{2_i64, nil.as(String?)}]
          expect_raises(ArgumentError, message) { base.where_tuples([:shop_id, :note], with_null) }
          base.count.should eq 3
          CkFindItem.where_tuples([:shop_id, :order_id], tuples, :row_value).select.size.should eq 3
        end
      end

      it "takes the smaller of in_clause_limit and OR_EXPANSION_LIMIT" do
        with_in_clause_limit(2) do
          expect_raises(ArgumentError, /\A3 key tuples exceed in_clause_limit \(2\); query them in chunks\z/) do
            CkFindItem.where_tuples([:shop_id, :order_id], [{1_i64, 1_i64}, {1_i64, 2_i64}, {1_i64, 3_i64}], :or_expansion)
          end
        end
      end
    end
  end

  describe "single-key models" do
    it "keep their behavior" do
      CkFindPlain.create!(id: 1_i64, name: "a")
      CkFindPlain.create!(id: 2_i64, name: "b")
      CkFindPlain.find(1_i64).not_nil!.name.should eq "a"
      CkFindPlain.where(id: [1_i64, 2_i64]).count.should eq 2
      CkFindPlain.where_tuples([:id], [{2_i64}]).select.map(&.name).should eq ["b"]
    end
  end

  describe "#where_tuples!" do
    it "adds the tuples to the relation itself and returns it" do
      relation = CkFindItem.all
      relation.where_tuples!(["shop_id", "order_id"], [[1_i64, 1_i64] of Grant::Columns::Type, [3_i64, 2_i64] of Grant::Columns::Type]).should be(relation)
      relation.order(shop_id: :asc).to_a.map(&.label).should eq(["s1o1", "s3o2"])
    end

    context "at the boundary: exactly in_clause_limit tuples, 1" do
      it "accepts one tuple" do
        with_in_clause_limit(1) do
          relation = CkFindItem.all.where_tuples!(["shop_id", "order_id"], [[2_i64, 3_i64] of Grant::Columns::Type])
          relation.to_a.map(&.label).should eq(["s2o3"])
        end
      end
    end

    context "just past the boundary: one tuple more than in_clause_limit, and an in_clause_limit of 0" do
      it "refuses both and adds nothing to the relation (#332)" do
        relation = CkFindItem.all
        tuples = [[1_i64, 1_i64] of Grant::Columns::Type, [3_i64, 2_i64] of Grant::Columns::Type]
        with_in_clause_limit(1) do
          expect_raises(ArgumentError, /\A2 key tuples exceed in_clause_limit \(1\); query them in chunks\z/) do
            relation.where_tuples!(["shop_id", "order_id"], tuples)
          end
        end
        with_in_clause_limit(0) do
          expect_raises(ArgumentError, /\Ain_clause_limit must be positive\z/) do
            relation.where_tuples!(["shop_id", "order_id"], tuples)
          end
        end
        relation.to_a.size.should eq(9)
      end
    end
  end
end
