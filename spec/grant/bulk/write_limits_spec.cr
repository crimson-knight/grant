require "../../spec_helper"

private def vote_rows : Array(Hash(Symbol, Int64))
  [{:id => 1_i64, :upvotes => 2_i64}, {:upvotes => 3_i64, :id => 2_i64}]
end

private def chunked_updates : Grant::Query::Builder(Review)
  Review.where(id: [1_i64, 2_i64]).in_chunks(of: 1)
end

describe Grant::BulkOperations do
  before_all { Review.migrator.drop_and_create }
  before_each { Review.clear }

  describe "#insert_all" do
    it "matches keys by name independent of insertion order" do
      Review.insert_all(vote_rows)
      Review.order(:id).select.map(&.upvotes).should eq([2_i64, 3_i64])
    end

    context "at the boundary: no rows, one column and one conflict policy" do
      it "does nothing for empty input and inserts a single supplied field" do
        Review.insert_all([] of Hash(Symbol, Int64)).should be_empty
        Review.count.should eq(0_i64)
        Review.insert_all([{:upvotes => 1_i64}], returning: [] of Symbol).should be_empty
        Review.all.first!.upvotes.should eq(1_i64)
      end

      it "accepts an inserted update column and a declared conflict key" do
        Review.insert_all(vote_rows)
        Review.upsert_all([{:id => 1_i64, :upvotes => 5_i64}], unique_by: [:id], update_only: [:upvotes])
        Review.find!(1_i64).upvotes.should eq(5_i64)
        Review.upsert_all(vote_rows, unique_by: [:id], on_duplicate: Grant::Sql.fragment("upvotes = 7"))
        Review.find!(1_i64).upvotes.should eq(7_i64)
      end
    end

    context "just past the boundary: one excess or missing field and conflicting options" do
      it "refuses either direction of a key mismatch before inserting" do
        expect_raises(ArgumentError, /\AAll objects being inserted must have the same keys\z/) { Review.insert_all([vote_rows.first, {:id => 2_i64}]) }
        expect_raises(ArgumentError, /\AAll objects being inserted must have the same keys\z/) { Review.insert_all([{:id => 1_i64}, vote_rows.last]) }
        Review.count.should eq(0_i64)
      end

      it "refuses unknown input columns and values outside the column union" do
        expect_raises(ArgumentError, /\AUnknown column "missing" for Review\z/) { Review.insert_all([{:missing => 1_i64}]) }
        expect_raises(ArgumentError, /\ACannot store Char in Review\.name; declare a converter for the column\z/) { Review.insert_all([{:name => 'x'}]) }
      end

      it "requires a known index or conflict column and an inserted update column" do
        expect_raises(ArgumentError, /\ANo unique index named "missing" on reviews\z/) { Review.upsert_all(vote_rows, unique_by: "missing") }
        expect_raises(ArgumentError, /\AUnknown unique_by column "missing" for Review\z/) { Review.upsert_all(vote_rows, unique_by: [:missing]) }
        expect_raises(ArgumentError, /\Aupdate_only column "downvotes" is not part of the inserted rows\z/) { Review.upsert_all(vote_rows, update_only: [:downvotes]) }
        expect_raises(ArgumentError, /\APass either update_only or on_duplicate, not both\z/) { Review.upsert_all(vote_rows, update_only: [:upvotes], on_duplicate: Grant::Sql.fragment("upvotes = 7")) }
        Review.count.should eq(0_i64)
      end

      it "limits returning to declared columns on adapters that support it" do
        if Review.adapter.supports_insert_returning?
          expect_raises(ArgumentError, /\AUnknown returning column "missing" for Review\z/) { Review.insert_all(vote_rows, returning: [:id, :missing]) }
          Review.insert_all(vote_rows, returning: [:id]).map(&.id!).should eq([1_i64, 2_i64])
        else
          expect_raises(ArgumentError, /\AGrant::Adapter::\w+ does not support RETURNING on INSERT; omit returning:\z/) { Review.insert_all(vote_rows, returning: [:id]) }
        end
      end
    end
  end

  describe "#update" do
    before_each { Review.insert_all(vote_rows) }

    it "updates one row with one attribute set" do
      Review.all.update([1_i64], [{upvotes: 4_i64}]).size.should eq(1)
      Review.find!(1_i64).upvotes.should eq(4_i64)
    end

    context "at the boundary: zero pairs, all rows and two separate write slices" do
      it "accepts equal empty lists and the explicit all scope" do
        Review.all.update!([] of Int64, [] of NamedTuple(upvotes: Int64)).should be_empty
        Review.all.update(:all, upvotes: 5_i64).size.should eq(2)
        Review.all.update!(:all, upvotes: 6_i64).size.should eq(2)
      end

      it "updates each matching row once without a window" do
        chunked_updates.update_all(upvotes: 7_i64).should eq(2_i64)
        Review.where(upvotes: 7_i64).count.should eq(2_i64)
        chunked_updates.delete_all.should eq(2_i64)
        Review.count.should eq(0_i64)
      end
    end

    context "just past the boundary: one missing or surplus attribute set, scope or window" do
      it "refuses a missing set and a surplus set before updating" do
        expect_raises(ArgumentError, /\Aupdate: 1 ids but 0 attribute sets\z/) { Review.all.update([1_i64], [] of NamedTuple(upvotes: Int64)) }
        expect_raises(ArgumentError, /\Aupdate: 1 ids but 2 attribute sets\z/) { Review.all.update!([1_i64], [{upvotes: 8_i64}, {upvotes: 9_i64}]) }
        Review.find!(1_i64).upvotes.should eq(2_i64)
      end

      it "refuses other symbols and zero columns" do
        expect_raises(ArgumentError, /\Aupdate takes :all or a primary key, not :some\z/) { Review.all.update(:some, upvotes: 9_i64) }
        expect_raises(ArgumentError, /\Aupdate! takes :all or a primary key, not :some\z/) { Review.all.update!(:some, upvotes: 9_i64) }
        record = Review.find!(1_i64)
        expect_raises(ArgumentError, /\ANo columns given to update_columns\z/) { record.update_columns(Grant::ModelArgs.new) }
        record.update_columns(upvotes: 8_i64).should be_true
      end

      it "rejects a window on a chunked raw, bound or delete operation" do
        [chunked_updates.limit(1), chunked_updates.offset(1)].each do |query|
          expect_raises(ArgumentError, /\ABulk writes with a chunked IN list cannot preserve limit or offset\z/) { query.update_all("upvotes = 8") }
          expect_raises(ArgumentError, /\ABulk writes with a chunked IN list cannot preserve limit or offset\z/) { query.update_all(upvotes: 8_i64) }
          expect_raises(ArgumentError, /\ABulk writes with a chunked IN list cannot preserve limit or offset\z/) { query.delete_all }
        end
        Review.order(:id).select.map(&.upvotes).should eq([2_i64, 3_i64])
      end
    end
  end
end
