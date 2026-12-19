require "../../spec_helper"

private def seed_aggregate_reviews : Nil
  Review.clear
  Review.create!(upvotes: 2_i64, interest: 0.5)
  Review.create!(upvotes: 4_i64, interest: 1.0)
end

private def chunked_votes : Grant::Query::Builder(Review)
  Review.where(upvotes: [2_i64, 4_i64]).in_chunks(of: 1)
end

private def split_total(first : Int64, last : Int64) : Int64
  Review.clear
  Review.create!(upvotes: first, downvotes: 1)
  Review.create!(upvotes: last, downvotes: 2)
  Review.where(downvotes: [1, 2]).in_chunks(of: 1).sum(:upvotes, as: Int64)
end

describe Grant::Aggregations do
  before_all { Review.migrator.drop_and_create }
  before_each { seed_aggregate_reviews }

  describe "#calculate" do
    it "accepts long and short names for the same operation" do
      Review.calculate(:sum, :upvotes).should eq(6_i64)
      Review.calculate(:average, :upvotes).should eq(3.0)
      Review.calculate(:avg, :upvotes).should eq(3.0)
      Review.calculate(:minimum, :upvotes).should eq(2_i64)
      Review.calculate(:min, :upvotes).should eq(2_i64)
      Review.calculate(:maximum, :upvotes).should eq(4_i64)
    end

    context "at the boundary: count needs no column and maximum needs one" do
      it "counts rows and resolves a qualified column" do
        Review.calculate(:count).should eq(2_i64)
        Review.calculate(:max, "reviews.upvotes").should eq(4_i64)
        Review.all.count(:upvotes, distinct: true).should eq(2_i64)
      end

      it "returns zero for empty sums and counts and nil for empty extrema and averages" do
        empty = Review.where(upvotes: 3_i64)
        empty.count(:upvotes).should eq(0_i64)
        empty.sum(:upvotes).should eq(0_i64)
        empty.avg(:upvotes).should be_nil
        empty.min(:upvotes).should be_nil
        empty.max(:upvotes).should be_nil
      end
    end

    context "just past the boundary: unknown operation, missing column or unrelated table" do
      it "refuses an unlisted operation" do
        expect_raises(ArgumentError, /\AUnknown calculation :median; use :count, :sum, :average, :minimum or :maximum\z/) { Review.calculate(:median, :upvotes) }
      end

      it "requires a target for each non-count operation" do
        expect_raises(ArgumentError, /\Acalculate\(sum\) needs a column\z/) { Review.calculate(:sum) }
        expect_raises(ArgumentError, /\Acalculate\(average\) needs a column\z/) { Review.calculate(:avg) }
        expect_raises(ArgumentError, /\Acalculate\(minimum\) needs a column\z/) { Review.calculate(:min) }
        expect_raises(ArgumentError, /\Acalculate\(maximum\) needs a column\z/) { Review.calculate(:max) }
        expect_raises(ArgumentError, /\Aaggregate expression cannot be blank\z/) { Review.sum("") }
      end

      it "rejects wildcard distinct counts and a table absent from the query" do
        expect_raises(ArgumentError, /\Acount\(distinct: true\) needs a column\z/) { Review.all.count(:all, distinct: true) }
        expect_raises(ArgumentError, /\Acount\(distinct: true\) needs a column\z/) { Review.all.count("*", distinct: true) }
        expect_raises(ArgumentError, /\AUnknown query table "other" for Review\z/) { Review.sum("other.upvotes") }
      end
    end
  end

  describe "#sum" do
    it "returns a scalar for an ungrouped model scope" do
      Review.sum(:upvotes).should eq(6_i64)
      Review.avg(:upvotes).should eq(3.0)
      Review.min(:upvotes).should eq(2_i64)
      Review.max(:upvotes).should eq(4_i64)
      Review.async_sum(:upvotes).wait.should eq(6_i64)
      Review.async_avg(:upvotes).wait.should eq(3.0)
      Review.async_min(:upvotes).wait.should eq(2_i64)
      Review.async_max(:upvotes).wait.should eq(4_i64)
    end

    context "at the boundary: whole totals and one group key" do
      it "retains both Int64 endpoints across separately summed chunks" do
        split_total(Int64::MIN + 1, -1_i64).should eq(Int64::MIN)
        split_total(Int64::MAX - 1, 1_i64).should eq(Int64::MAX)
        Review.none.sum(:upvotes, as: Int64).should eq(0_i64)
      end

      it "keeps per-group results on the relation" do
        grouped = Review.group(:upvotes)
        grouped.sum(:upvotes).should eq({2_i64 => 2_i64, 4_i64 => 4_i64})
        grouped.avg(:upvotes).should eq({2_i64 => 2.0, 4_i64 => 4.0})
        grouped.min(:upvotes).should eq({2_i64 => 2_i64, 4_i64 => 4_i64})
        grouped.max(:upvotes).should eq({2_i64 => 2_i64, 4_i64 => 4_i64})
      end
    end

    context "just past the boundary: fractional totals, overflow and grouped scalar calls" do
      it "refuses a fraction and each adjacent integer outside Int64" do
        expect_raises(ArgumentError, /\A1\.5 does not fit Int64 exactly\z/) { Review.all.sum(:interest, as: Int64) }
        expect_raises(ArgumentError, /\A-9\.223372036854775809e\+18 does not fit Int64 exactly\z/) { split_total(Int64::MIN, -1_i64) }
        expect_raises(ArgumentError, /\A9\.223372036854775808e\+18 does not fit Int64 exactly\z/) { split_total(Int64::MAX, 1_i64) }
      end

      it "directs each scalar caller to the grouped relation" do
        relation = Review.group(:upvotes)
        expect_raises(ArgumentError, /\Asum\(as:\) returns one value; use sum\(column\) on a grouped relation\z/) { relation.sum(:upvotes, as: Int64) }
        relation.scoping do
          expect_raises(ArgumentError, /\Asum on a grouped scope returns a Hash per group; call it on the relation\z/) { Review.sum(:upvotes) }
          expect_raises(ArgumentError, /\Aavg on a grouped scope returns a Hash per group; call it on the relation\z/) { Review.avg(:upvotes) }
          expect_raises(ArgumentError, /\Amin on a grouped scope returns a Hash per group; call it on the relation\z/) { Review.min(:upvotes) }
          expect_raises(ArgumentError, /\Amax on a grouped scope returns a Hash per group; call it on the relation\z/) { Review.max(:upvotes) }
        end
      end

      it "propagates grouped scope and relation errors through the async result" do
        relation = Review.group(:upvotes)
        relation.scoping do
          expect_raises(ArgumentError, /\Aasync_sum on a grouped scope returns a Hash per group\z/) { Review.async_sum(:upvotes).wait }
          expect_raises(ArgumentError, /\Aasync_avg on a grouped scope returns a Hash per group\z/) { Review.async_avg(:upvotes).wait }
          expect_raises(ArgumentError, /\Aasync_min on a grouped scope returns a Hash per group\z/) { Review.async_min(:upvotes).wait }
          expect_raises(ArgumentError, /\Aasync_max on a grouped scope returns a Hash per group\z/) { Review.async_max(:upvotes).wait }
        end
        expect_raises(ArgumentError, /\Aasync_sum on a grouped relation returns a Hash per group\z/) { relation.async_sum(:upvotes).wait }
        expect_raises(ArgumentError, /\Aasync_avg on a grouped relation returns a Hash per group\z/) { relation.async_avg(:upvotes).wait }
        expect_raises(ArgumentError, /\Aasync_min on a grouped relation returns a Hash per group\z/) { relation.async_min(:upvotes).wait }
        expect_raises(ArgumentError, /\Aasync_max on a grouped relation returns a Hash per group\z/) { relation.async_max(:upvotes).wait }
      end
    end
  end

  describe "#in_chunks" do
    it "combines scalar results over two slices" do
      chunked_votes.count(:upvotes).should eq(2_i64)
      chunked_votes.sum(:upvotes).should eq(6_i64)
      chunked_votes.avg(:upvotes).should eq(3.0)
      chunked_votes.min(:upvotes).should eq(2_i64)
      chunked_votes.max(:upvotes).should eq(4_i64)
    end

    context "at the boundary: the list exactly fits one slice" do
      it "allows distinct, grouped and windowed aggregates" do
        relation = chunked_votes.in_chunks(of: 2)
        relation.distinct.count(:upvotes).should eq(2_i64)
        relation.order(:upvotes).limit(1).sum(:upvotes).should eq(2_i64)
        relation.group(:upvotes).avg(:upvotes).should eq({2_i64 => 2.0, 4_i64 => 4.0})
      end
    end

    context "just past the boundary: one extra key needs a second statement" do
      it "rejects every incompatible count, sum and average option" do
        [chunked_votes.distinct, chunked_votes.group(:upvotes), chunked_votes.limit(1), chunked_votes.offset(1)].each do |query|
          expect_raises(ArgumentError, /\Acount\(column\) with a chunked IN list cannot preserve distinct, group, limit or offset\z/) { query.count(:upvotes) }
          expect_raises(ArgumentError, /\Asum with a chunked IN list cannot preserve group, limit, offset or distinct\z/) { query.sum(:upvotes) }
          expect_raises(ArgumentError, /\Aavg with a chunked IN list cannot preserve group, limit, offset or distinct\z/) { query.avg(:upvotes) }
        end
      end

      it "refuses grouped extrema on separate slices" do
        grouped = chunked_votes.group(:upvotes)
        expect_raises(ArgumentError, /\Amin with grouped chunked IN lists is not supported\z/) { grouped.min(:upvotes) }
        expect_raises(ArgumentError, /\Amax with grouped chunked IN lists is not supported\z/) { grouped.max(:upvotes) }
      end
    end
  end
end
