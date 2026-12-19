require "../../spec_helper"

class LinkedExcerpt < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table linked_excerpts
  column id : Int64, primary: true
  delegated_type :source, types: {Review, Student}, optional: true
end

private def build_excerpt(kind : String?) : LinkedExcerpt
  excerpt = LinkedExcerpt.new
  excerpt.source_type = kind
  excerpt
end

describe Grant::DelegatedType do
  describe "#source_class" do
    it "builds the declared type without a target id" do
      build_excerpt("Review").build_source(name: "text").should be_a(Review)
    end

    context "at the boundary: first and last listed types" do
      it "accepts both exact type names and an unset optional type" do
        build_excerpt("Review").source_class.should eq(Review)
        build_excerpt("Student").source_class.should eq(Student)
        build_excerpt("Student").source_name.should eq("student")
        build_excerpt(nil).source_class.should be_nil
        build_excerpt(nil).source_name.should be_nil
      end
    end

    context "just past the boundary: unknown, blank or missing type" do
      it "rejects even a registered model outside the declared list" do
        expect_raises(Grant::DelegatedType::UnknownTypeError, /\ABook is not a delegated type of source\z/) { build_excerpt("Book").source_class }
        expect_raises(Grant::DelegatedType::UnknownTypeError, /\A is not a delegated type of source\z/) { build_excerpt("").source_name }
        expect_raises(Grant::DelegatedType::TypeNotSetError, /\Asource_type is not set\z/) { build_excerpt(nil).build_source(name: "text") }
      end
    end
  end
end

describe Grant::Polymorphic do
  describe "#coerce_key" do
    it "retains string keys and stringifies integers for text columns" do
      Grant::Polymorphic.coerce_key("", String).should eq("")
      Grant::Polymorphic.coerce_key(7_i64, String).should eq("7")
    end

    context "at the boundary: signed keys retain all bits" do
      it "widens both Int32 endpoints and retains both Int64 endpoints" do
        Grant::Polymorphic.coerce_key(Int32::MIN, Int64).should eq(-2_147_483_648_i64)
        Grant::Polymorphic.coerce_key(Int32::MAX, Int64).should eq(2_147_483_647_i64)
        Grant::Polymorphic.coerce_key(Int64::MIN, Int64).should eq(Int64::MIN)
        Grant::Polymorphic.coerce_key(Int64::MAX, Int64).should eq(Int64::MAX)
      end
    end

    context "just past the boundary: text or nil in a required numeric column" do
      it "refuses a numeric-looking string and a missing key" do
        expect_raises(ArgumentError, /\APolymorphic associations require numeric primary keys for a Int64 foreign key column, got String; declare the column as a String or UUID with `foreign_key: name_id : String\?`\z/) { Grant::Polymorphic.coerce_key("1", Int64) }
        expect_raises(ArgumentError, /\APolymorphic associations require numeric primary keys for a Int64 foreign key column, got Nil; declare the column as a String or UUID with `foreign_key: name_id : String\?`\z/) { Grant::Polymorphic.coerce_key(nil, Int64) }
      end
    end
  end

  describe "#load!" do
    it "keeps an unset optional reader empty" do
      build_excerpt(nil).source_proxy.load.should be_nil
    end

    context "at the boundary: one registered type and one id" do
      it "loads a saved target through the proxy" do
        Review.migrator.drop_and_create
        review = Review.create!(name: "review")
        excerpt = build_excerpt("Review")
        excerpt.source_id = review.id!
        excerpt.source_proxy.load!.should eq(review)
      end
    end

    context "just past the boundary: missing half of the key or unknown type" do
      it "rejects either missing half and an unknown type" do
        excerpt = build_excerpt(nil)
        excerpt.source_id = 1_i64
        expect_raises(Grant::Querying::NotFound, /\APolymorphic association not set\z/) { excerpt.source_proxy.load! }
        expect_raises(Grant::Querying::NotFound, /\APolymorphic association not set\z/) { build_excerpt("Review").source_proxy.load! }
        expect_raises(Grant::Querying::NotFound, /\ANo Missing found with id 1\z/) { Grant::Polymorphic.load_polymorphic!("Missing", 1_i64) }
      end
    end
  end
end

describe Grant::Reflection do
  describe "#klass" do
    it "resolves a known owner and target" do
      reflection = Grant::AssociationRegistry.reflection("Student", "enrollments") || fail("missing reflection")
      reflection.active_record.should eq(Student)
      reflection.klass.should eq(Enrollment)
    end

    context "at the boundary: one known owner with a polymorphic target" do
      it "resolves the declaring class" do
        reflection = Grant::AssociationRegistry.reflection("LinkedExcerpt", "source") || fail("missing reflection")
        reflection.active_record.should eq(LinkedExcerpt)
      end
    end

    context "just past the boundary: no unique target or registered owner" do
      it "names the polymorphic association and the unknown owner" do
        reflection = Grant::AssociationRegistry.reflection("LinkedExcerpt", "source") || fail("missing reflection")
        expect_raises(ArgumentError, /\APolymorphic association LinkedExcerpt#source has no single target class\z/) { reflection.klass }
        unknown = Grant::Reflection.new("Missing", "reviews", :has_many, Review, "Review", "id", "id")
        expect_raises(ArgumentError, /\AUnknown model Missing\z/) { unknown.active_record }
      end
    end
  end
end
