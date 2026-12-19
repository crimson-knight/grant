require "../../spec_helper"

private def split_reviews(ids : Array(Int64)) : Grant::Query::Builder(Review)
  Review.where(id: ids).in_chunks(of: 1)
end

private def reviews_with_codes(count : Int32) : Grant::Query::Builder(Review)
  codes = Array.new(count) { |index| "code#{index}" }
  Review.where(name: codes).in_chunks(of: 500)
end

# Render only. The guard runs before a PostgreSQL write can reach an adapter.
private def array_relation : Grant::Query::Builder(Review)
  Grant::Query::Builder(Review).new(Grant::Query::Builder::DbType::Pg)
end

class RoutedLink < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table routed_links
  column id : Int64, primary: true
  column list_id : Int64?
  belongs_to :target, polymorphic: true, optional: true
end

class RoutedList < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table routed_lists
  column id : Int64, primary: true
  has_many :links, class_name: RoutedLink, foreign_key: :list_id
end

private def target_reflection(options : Hash(String, String)) : Grant::Reflection
  Grant::Reflection.new("RoutedList", "targets", :has_many, Review, "Review", "list_id", "id", through: "links", source: "target", options: options)
end

private def owner_collection(through : Symbol, source : String?) : Grant::AssociationCollection(Student, Klass)
  Grant::AssociationCollection(Student, Klass).new(Student.new, :student_id, through: through, through_source: source)
end

private def path_reflection(foreign : String, primary : String, scoped : Bool = false) : Grant::Reflection
  Grant::Reflection.new("Student", "links", :has_many, Enrollment, "Enrollment", foreign, primary, scoped: scoped)
end

private def join_condition(foreign : String, primary : String) : String
  hop = Grant::Query::AssociationHops::Hop.new(path_reflection(foreign, primary), Student, Enrollment)
  Grant::Query::AssociationHops.condition(hop, "s", "e", [] of Grant::Columns::Type, quoted: false)
end

describe Grant::Query::Builder do
  describe "#select" do
    before_all { Review.migrator.drop_and_create }

    before_each do
      Review.clear
      Review.insert_all([{:id => 1_i64, :name => "code0"} of Symbol => Grant::Columns::Type])
    end

    it "merges numeric ordering across two slices" do
      split_reviews([1_i64, 2_i64]).order(:id).select.map(&.id!).should eq([1_i64])
    end

    context "at the boundary: one unsplit raw order or the final text bind" do
      it "allows a raw order when a single statement suffices" do
        split_reviews([1_i64]).order("lower(name)").first!.id.should eq(1_i64)
      end

      it "uses the full bind allowance for a database-merged predicate" do
        reviews_with_codes(0).select.should be_empty
        reviews_with_codes(1).select.size.should eq(1)
        reviews_with_codes(Review.adapter.bulk_bind_limit).select.size.should eq(1)
      end
    end

    context "just past the boundary: a second ordered partition or one surplus bind" do
      it "refuses to merge raw expressions" do
        expect_raises(ArgumentError, /\ARaw ORDER BY expressions cannot be merged across chunked IN queries\z/) do
          split_reviews([1_i64, 2_i64]).order("lower(name)").select
        end
      end

      it "counts the bind reserved by an additional predicate" do
        limit = Review.adapter.bulk_bind_limit
        expect_raises(ArgumentError, /\AThis chunked IN statement needs one database statement and exceeds the adapter limit of #{limit} binds\z/) { reviews_with_codes(limit + 1).select }
        expect_raises(ArgumentError, /\AThis chunked IN statement needs one database statement and exceeds the adapter limit of #{limit} binds\z/) { reviews_with_codes(limit).where(id: 1_i64).select }
      end
    end
  end

  describe "#or" do
    it "renders a grouped equality" do
      Review.all.or(&.where(:id, :eq, 1)).to_sql.should contain("id = ")
    end

    context "at the boundary: first and last grouped operators" do
      it "accepts equality and negative pattern matching" do
        Review.all.not(&.where(:name, :nlike, "a")).to_sql.should contain("NOT LIKE")
        Review.all.or(&.where(:id, :eq, 1)).to_sql.should contain("id = ")
      end
    end

    context "just past the boundary: an unknown grouped operator" do
      it "names the connector on both paths" do
        expect_raises(ArgumentError, /\AUnsupported operator in OR clause: missing\z/) { Review.all.or(&.where(:name, :missing, "a")) }
        expect_raises(ArgumentError, /\AUnsupported operator in NOT clause: missing\z/) { Review.all.not(&.where(:name, :missing, "a")) }
      end
    end
  end

  describe "#array_length" do
    it "renders a cardinality comparison without executing PostgreSQL" do
      array_relation.array_length(:name, 1).to_sql.should contain("cardinality")
    end

    context "at the boundary: all six comparisons and empty updates" do
      it "renders each supported comparison on a zero length" do
        {:eq => "=", :ne => "<>", :lt => "<", :lte => "<=", :gt => ">", :gte => ">="}.each do |operator, token|
          array_relation.array_length(:name, 0, operator).to_sql.should contain(") #{token} ")
        end
      end

      it "skips an array rewrite when the relation is empty" do
        array_relation.none!.array_append_all(:name, "x").should eq(0_i64)
        array_relation.none!.array_remove_all(:name, "x").should eq(0_i64)
      end
    end

    context "just past the boundary: unlisted operator or partitioned update" do
      it "rejects the seventh operator before SQL execution" do
        expect_raises(ArgumentError, /\AUnknown array_length operator :like; use eq, ne, lt, lte, gt, gte\z/) { array_relation.array_length(:name, 1, :like) }
      end

      it "rejects both writes at the first oversized list" do
        query = array_relation.where(id: [1_i64, 2_i64]).in_chunks(of: 1)
        expect_raises(ArgumentError, /\Aarray_append cannot chunk an IN list\z/) { query.array_append_all(:name, "x") }
        expect_raises(ArgumentError, /\Aarray_remove cannot chunk an IN list\z/) { query.array_remove_all(:name, "x") }
      end
    end
  end
end

describe Grant::Query::AssociationHops do
  describe "#condition" do
    it "pairs one foreign column with its referenced key" do
      join_condition("student_id", "id").should eq("e.student_id = s.id")
    end

    context "at the boundary: exact counts, registered path and absent scope" do
      it "joins two columns positionally" do
        join_condition("a,b", "c,d").should eq("e.a = s.c AND e.b = s.d")
        Grant::Query::AssociationHops.scope_condition(path_reflection("a", "c"), "s", [] of Grant::Columns::Type).should eq("")
      end

      it "resolves a complete through path" do
        typed = target_reflection({"source_type" => "Review"})
        Grant::Query::AssociationHops.resolve(RoutedList, typed, "RoutedList#targets").size.should eq(2)
        reflection = Grant::AssociationRegistry.reflection("Student", "klasses") || fail("missing reflection")
        Grant::Query::AssociationHops.resolve(Student, reflection, "Student#klasses").size.should eq(2)
      end
    end

    context "just past the boundary: unequal widths or incomplete path metadata" do
      it "rejects each width mismatch before building a partial condition" do
        expect_raises(ArgumentError, /\AStudent#links: the foreign key and primary key have different column counts\z/) { join_condition("a", "c,d") }
        expect_raises(ArgumentError, /\AStudent#links: the foreign key and primary key have different column counts\z/) { join_condition("a,b", "c") }
      end

      it "refuses a marked scope without a renderer and a missing source" do
        expect_raises(ArgumentError, /\ACannot apply the scope of Student#links in a query: it is not registered\z/) { Grant::Query::AssociationHops.scope_condition(path_reflection("a", "c", true), "s", [] of Grant::Columns::Type) }
        reflection = Grant::Reflection.new("Student", "links", :has_many, Klass, "Klass", "student_id", "id", through: "enrollments", source: "other")
        expect_raises(ArgumentError, /\ACannot resolve source "other" for Student#links\z/) { Grant::Query::AssociationHops.resolve(Student, reflection, "Student#links") }
      end

      it "requires a fixed intermediate table and a declared polymorphic source type" do
        through = Grant::Reflection.new("RoutedLink", "others", :has_many, Review, "Review", "id", "id", through: "target")
        expect_raises(ArgumentError, /\ACannot use RoutedLink#others through the polymorphic association "target"\z/) { Grant::Query::AssociationHops.resolve(RoutedLink, through, "RoutedLink#others") }
        missing = target_reflection({} of String => String)
        expect_raises(ArgumentError, /\ACannot use RoutedList#targets: its source "target" is polymorphic, so the association needs source_type:\z/) { Grant::Query::AssociationHops.resolve(RoutedList, missing, "RoutedList#targets") }
      end

      it "distinguishes absent metadata from unknown intermediate and source names" do
        expect_raises(ArgumentError, /\AMissing source association metadata\z/) { owner_collection(:enrollments, nil).count }
        expect_raises(ArgumentError, /\ACannot resolve through association Student#missing\z/) { owner_collection(:missing, "klass").count }
        expect_raises(ArgumentError, /\ACannot resolve source association Enrollment#other\z/) { owner_collection(:enrollments, "other").count }
      end
    end
  end
end

describe Grant::Query::Builder do
  describe "#find_each" do
    before_all { Review.migrator.drop_and_create }
    before_each do
      Review.clear
      Review.create!(name: "first")
    end

    it "accepts ascending and descending batch order" do
      Review.all.find_each(order: :asc).to_a.size.should eq(1)
      Review.all.find_each(order: :desc).to_a.size.should eq(1)
    end

    context "at the boundary: one explicit cursor overrides a raw sort" do
      it "uses a declared column" do
        Review.order("lower(name)").find_each(cursor: [:id]).to_a.size.should eq(1)
      end
    end

    context "just past the boundary: no usable cursor" do
      it "requires an explicit cursor for a raw sort" do
        expect_raises(ArgumentError, /\ACannot batch Review by the raw ORDER BY term "lower\(name\)"; pass cursor: with column names\z/) { Review.order("lower(name)").find_each.to_a }
      end
    end
  end
end
