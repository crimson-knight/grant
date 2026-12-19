require "../../spec_helper"

class LimitedNotebook < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table limited_notebooks
  column id : Int64, primary: true
  column label : String?
  column code : String?

  normalizes :label, with: ->(value : String) { value.strip.downcase }
  normalizes :code, apply_to_nil: true do |value|
    value.nil? ? "unset" : value.strip
  end

  enum Stage
    Draft
    Filed
  end

  enum_attribute stage : LimitedNotebook::Stage = :draft
  enum_attribute review_stage : LimitedNotebook::Stage?, prefix: true, validate: {allow_nil: true}

  has_many :sheets, class_name: LimitedSheet, foreign_key: :notebook_id
  accepts_nested_attributes_for sheets : LimitedSheet, limit: 2, allow_destroy: true, reject_if: :all_blank
  enable_nested_saves
end

class LimitedSheet < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table limited_sheets
  column id : Int64, primary: true
  column title : String?
  belongs_to notebook : LimitedNotebook, foreign_key: notebook_id : Int64?, optional: true
end

private def build_notebook : LimitedNotebook
  LimitedNotebook.create!(label: "One")
end

describe LimitedNotebook do
  before_all do
    LimitedNotebook.migrator.drop_and_create
    LimitedSheet.migrator.drop_and_create
  end

  before_each do
    LimitedSheet.clear
    LimitedNotebook.clear
  end

  describe "#sheets_attributes=" do
    it "accepts a single hash and a named tuple" do
      notebook = build_notebook
      notebook.sheets_attributes = {"title" => "first"}
      notebook.save!
      notebook.sheets_attributes = {title: "second"}
      notebook.save!
      LimitedSheet.order(:id).select.map(&.title).should eq(["first", "second"])
    end

    context "at the boundary: zero to two supplied rows" do
      it "saves no children for an empty array and both children at the limit" do
        notebook = build_notebook
        notebook.sheets_attributes = [] of NamedTuple(title: String)
        notebook.save!
        LimitedSheet.count.should eq(0_i64)
        notebook.sheets_attributes = [{title: "a"}, {title: "b"}]
        notebook.save!
        LimitedSheet.where(notebook_id: notebook.id!).count.should eq(2_i64)
      end

      it "rejects an all-blank row while keeping a single character" do
        notebook = build_notebook
        notebook.sheets_attributes = [{title: ""}, {title: "a"}]
        notebook.save!
        LimitedSheet.all.select.map(&.title).should eq(["a"])
      end

      it "destroys only for the exact enabled marker" do
        notebook = build_notebook
        child = LimitedSheet.create!(notebook_id: notebook.id!, title: "one")
        [0, 2].each do |marker|
          notebook.sheets_attributes = [{id: child.id!, _destroy: marker}]
          notebook.save!
          LimitedSheet.count.should eq(1_i64)
        end
        notebook.sheets_attributes = [{id: child.id!, _destroy: 1}]
        notebook.save!
        LimitedSheet.count.should eq(0_i64)
      end
    end

    context "just past the boundary: a third row, a scalar or an unrelated id" do
      it "checks length before blank rejection and retains the prior accepted list" do
        notebook = build_notebook
        notebook.sheets_attributes = [{title: "kept"}]
        expect_raises(ArgumentError, /\AMaximum 2 records are allowed\. Got 3 records instead\.\z/) do
          notebook.sheets_attributes = [{title: "a"}, {title: "b"}, {title: ""}]
        end
        expect_raises(ArgumentError, /\AMaximum 2 records are allowed\. Got 10000 records instead\.\z/) do
          notebook.sheets_attributes = Array.new(10_000, {title: ""})
        end
        notebook.save!
        LimitedSheet.all.select.map(&.title).should eq(["kept"])
      end

      it "refuses nil and scalar input and skips scalars within a list" do
        notebook = build_notebook
        expect_raises(ArgumentError, /\ANested attributes must be an Array, Hash, or NamedTuple\z/) { notebook.sheets_attributes = nil }
        expect_raises(ArgumentError, /\ANested attributes must be an Array, Hash, or NamedTuple\z/) { notebook.sheets_attributes = "" }
        notebook.sheets_attributes = [{title: "a"}, 1]
        notebook.save!
        LimitedSheet.count.should eq(1_i64)
      end

      it "leaves a different owner's child intact" do
        owner = build_notebook
        other = build_notebook
        child = LimitedSheet.create!(notebook_id: owner.id!, title: "private")
        expect_raises(Grant::RecordNotFound, /\ACouldn't find LimitedSheet with id=#{child.id!} for LimitedNotebook with id=#{other.id!}\z/) do
          other.sheets_attributes = [{id: child.id!, title: "other"}]
          other.save!
        end
        LimitedSheet.find!(child.id!).title.should eq("private")
      end
    end
  end

  describe "#normalize_value_for" do
    it "uses the same normalization on assignment and equality predicates" do
      notebook = build_notebook
      LimitedNotebook.where(label: " ONE ").first!.id.should eq(notebook.id)
      LimitedNotebook.where(label: [" ONE ", " TWO "]).count.should eq(1_i64)
    end

    context "at the boundary: empty string and one character" do
      it "normalizes matching strings and applies the declared nil policy on assignment" do
        LimitedNotebook.normalize_value_for(:label, " ").should eq("")
        LimitedNotebook.normalize_value_for("label", " A ").should eq("a")
        notebook = build_notebook
        notebook.label = nil
        notebook.code = nil
        notebook.label.should be_nil
        notebook.code.should eq("unset")
      end
    end

    context "just past the boundary: unknown field or wrong type" do
      it "passes through values outside the declared normalizer" do
        LimitedNotebook.normalize_value_for("", " A ").should eq(" A ")
        LimitedNotebook.normalize_value_for(:label, Int64::MAX).should eq(Int64::MAX)
        LimitedNotebook.normalize_value_for(:label, nil).should be_nil
      end
    end
  end

  describe "#saved_change_to_attribute?" do
    it "distinguishes an explicit nil from an omitted filter" do
      notebook = build_notebook
      notebook.label = nil
      notebook.save!
      notebook.saved_change_to_attribute?(:label, from: "one", to: nil).should be_true
      notebook.saved_change_to_attribute?(:label, from: nil).should be_false
      notebook.saved_change_to_attribute?(:label).should be_true
    end

    context "at the boundary: empty, selected and omitted change lists" do
      it "clears exactly the requested changes and treats nil as all" do
        notebook = build_notebook
        notebook.label = "two"
        notebook.code = "new"
        notebook.clear_attribute_changes([] of String)
        notebook.attribute_change_to_be_saved(:label).should eq({"one", "two"})
        notebook.clear_attribute_changes(["code"])
        notebook.attribute_change_to_be_saved(:code).should be_nil
        notebook.has_changes_to_save?.should be_true
        notebook.clear_attribute_changes
        notebook.has_changes_to_save?.should be_false
        notebook.label.should eq("two")
      end
    end

    context "just past the boundary: reverted changes and unknown names" do
      it "drops the pending pair at the original value" do
        notebook = build_notebook
        notebook.label = "two"
        notebook.label = " ONE "
        notebook.attribute_change_to_be_saved(:label).should be_nil
        notebook.attribute_change_to_be_saved("").should be_nil
        notebook.saved_change_to_attribute?(:missing).should be_false
      end
    end
  end

  describe "#stage=" do
    it "accepts a symbol or the corresponding member name" do
      notebook = build_notebook
      notebook.stage = :filed
      notebook.stage.should eq(LimitedNotebook::Stage::Filed)
      notebook.stage = "draft"
      notebook.stage.should eq(LimitedNotebook::Stage::Draft)
    end

    context "at the boundary: first and last declared members" do
      it "maps both symbols for required and optional types" do
        Grant::Type.convert_type(:draft, LimitedNotebook::Stage).should eq(LimitedNotebook::Stage::Draft)
        Grant::Type.convert_type(:filed, LimitedNotebook::Stage?).should eq(LimitedNotebook::Stage::Filed)
        notebook = build_notebook
        notebook.review_stage = nil
        notebook.valid?.should be_true
      end
    end

    context "just past the boundary: unknown, empty or non-enum symbols" do
      it "raises on assignment or reports an invalid member until reassignment" do
        notebook = build_notebook
        expect_raises(Grant::UnknownEnumValueError, /\A'' is not a valid stage\z/) { notebook.stage = "" }
        expect_raises(Grant::UnknownEnumValueError, /\A'filedx' is not a valid stage\z/) { notebook.stage = :filedx }
        notebook.review_stage = :filedx
        notebook.valid?.should be_false
        notebook.review_stage = :filed
        notebook.valid?.should be_true
      end

      it "preserves target nullability in symbol conversion errors (#339)" do
        expect_raises(ArgumentError, /\AUnknown LimitedNotebook::Stage value :filedx\z/) { Grant::Type.convert_type(:filedx, LimitedNotebook::Stage) }
        expect_raises(ArgumentError, /\AUnknown LimitedNotebook::Stage value :filedx\z/) { Grant::Type.convert_type(:filedx, LimitedNotebook::Stage?) }
        expect_raises(ArgumentError, /\ACannot convert :draft to Int32\z/) { Grant::Type.convert_type(:draft, Int32) }
        expect_raises(ArgumentError, /\ACannot convert :draft to Int32\?\z/) { Grant::Type.convert_type(:draft, Int32?) }
      end
    end
  end
end
