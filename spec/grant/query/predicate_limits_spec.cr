require "../../spec_helper"

private def matching_reviews(statement : String, values : Array(Int64)) : Int32
  Review.where(statement, values).select.size
end

describe Grant::Query::Assembler::PredicateRenderer do
  before_all { Review.migrator.drop_and_create }
  before_each do
    Review.clear
    Review.create!(upvotes: 7_i64)
    Review.create!(upvotes: nil)
  end

  describe "#bind_raw_statement" do
    it "ignores question marks inside quoted text and comments" do
      matching_reviews("upvotes = ? AND '?' = '?' /* ? */", [7_i64]).should eq(1_i64)
    end

    context "at the boundary: zero placeholders or one value for each slot" do
      it "accepts an empty list for a constant and fills both ends of a numbered range" do
        matching_reviews("1 = 1", [] of Int64).should eq(2_i64)
        matching_reviews("upvotes = $1", [7_i64]).should eq(1_i64)
        matching_reviews("upvotes BETWEEN $1 AND $2", [7_i64, 8_i64]).should eq(1_i64)
        matching_reviews("upvotes BETWEEN ? AND ?", [8_i64, 9_i64]).should eq(0_i64)
      end
    end

    context "just past the boundary: missing, surplus or mixed placeholders" do
      it "refuses one fewer and one extra bind including the empty list" do
        expect_raises(ArgumentError, /\ARaw query placeholder count does not match bind values\z/) { Review.where("upvotes = ?", [] of Int64).to_sql }
        expect_raises(ArgumentError, /\ARaw query placeholder count does not match bind values\z/) { Review.where("upvotes = ?", [7_i64, 8_i64]).to_sql }
      end

      it "refuses zero, a skipped slot and an index one beyond the list" do
        expect_raises(ArgumentError, /\ARaw query placeholder count does not match bind values\z/) { Review.where("upvotes = $0", 7_i64).to_sql }
        expect_raises(ArgumentError, /\ARaw query placeholder count does not match bind values\z/) { Review.where("upvotes = $2", [7_i64, 8_i64]).to_sql }
        expect_raises(ArgumentError, /\ARaw query placeholder count does not match bind values\z/) { Review.where("upvotes = $2", 7_i64).to_sql }
      end

      it "rejects indices too large to represent as Int32" do
        expect_raises(ArgumentError, /\AInvalid Int32: "2147483648"\z/) { Review.where("upvotes = $2147483648", 7_i64).to_sql }
      end

      it "refuses to switch placeholder styles in either direction" do
        expect_raises(ArgumentError, /\ADo not mix \? and numbered placeholders in one query clause\z/) { Review.where("upvotes BETWEEN $1 AND ?", [1_i64, 7_i64]).to_sql }
        expect_raises(ArgumentError, /\ADo not mix \? and numbered placeholders in one query clause\z/) { Review.where("upvotes BETWEEN ? AND $2", [1_i64, 7_i64]).to_sql }
      end
    end
  end

  describe "#render_where_fields" do
    it "binds a non-null comparison" do
      Review.where(:upvotes, :gt, 6_i64).count.should eq(1_i64)
    end

    context "at the boundary: nullable equality and an empty list" do
      it "distinguishes IS NULL from both spellings of IS NOT NULL" do
        Review.where(:upvotes, :eq, nil).first!.upvotes.should be_nil
        Review.where(:upvotes, :neq, nil).first!.upvotes.should eq(7_i64)
        Review.where(:upvotes, :ltgt, nil).first!.upvotes.should eq(7_i64)
      end

      it "makes empty IN false and empty NOT IN true" do
        Review.where(:upvotes, :in, [7_i64]).count.should eq(1_i64)
        Review.where(:upvotes, :in, [] of Int64).count.should eq(0_i64)
        Review.where(:upvotes, :nin, [] of Int64).count.should eq(2_i64)
      end
    end

    context "just past the boundary: a comparison needs a value" do
      it "names the unsupported null operator" do
        expect_raises(ArgumentError, /\AOperator :gt does not support nil values\z/) { Review.where(:upvotes, :gt, nil).to_sql }
        expect_raises(ArgumentError, /\AOperator :like does not support nil values\z/) { Review.where(:name, :like, nil).to_sql }
      end
    end
  end

  describe "#structured_field_sql" do
    it "accepts a declared column" do
      Review.where(:upvotes, :eq, 7_i64).count.should eq(1_i64)
    end

    context "at the boundary: one or two identifier components" do
      it "accepts a qualified column" do
        Review.where("reviews.upvotes", :eq, 7_i64).count.should eq(1_i64)
      end
    end

    context "just past the boundary: missing, invalid or unknown components" do
      it "refuses zero or three parts and a trailing separator" do
        expect_raises(ArgumentError, /\AInvalid query field ""\z/) { Review.where("", :eq, 1).to_sql }
        expect_raises(ArgumentError, /\AInvalid query field "a\.reviews\.id"\z/) { Review.where("a.reviews.id", :eq, 1).to_sql }
        expect_raises(ArgumentError, /\AInvalid query field "reviews\."\z/) { Review.where("reviews.", :eq, 1).to_sql }
      end

      it "refuses a missing column or unjoined table" do
        expect_raises(ArgumentError, /\AUnknown query field "missing" for Review\z/) { Review.where(:missing, :eq, 1).to_sql }
        expect_raises(ArgumentError, /\AUnknown query field "other\.id" for Review\z/) { Review.where("other.id", :eq, 1).to_sql }
      end
    end
  end
end
