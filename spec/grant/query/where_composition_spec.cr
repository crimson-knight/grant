require "../../spec_helper"
require "../../support/where_family_models"

# What stands behind the name in front of a joined column, as in
# `where(author: {name: "ann"})` or `where("wf_authors.name": "ann")`.
describe Grant::Query::JoinedColumns do
  describe ".model_for" do
    it "finds the model by the association's name and by its table" do
      Grant::Query::JoinedColumns.model_for("WfPost", "author").should eq(WfAuthor)
      Grant::Query::JoinedColumns.model_for("WfPost", "wf_authors").should eq(WfAuthor)
    end

    context "at the boundary: an association through another one" do
      it "finds the model at its end" do
        Grant::Query::JoinedColumns.model_for("WfPost", "tags").should eq(WfTag)
      end
    end

    context "just past the boundary: a polymorphic association, and names that no association has" do
      it "finds no model" do
        Grant::Query::JoinedColumns.model_for("WfComment", "commentable").should be_nil
        Grant::Query::JoinedColumns.model_for("WfPost", "wf_videos").should be_nil
        Grant::Query::JoinedColumns.model_for("WfPost", "").should be_nil
        Grant::Query::JoinedColumns.model_for("NoModel", "author").should be_nil
      end
    end
  end

  describe ".known_column?" do
    it "tells a joined model's columns from other names" do
      Grant::Query::JoinedColumns.known_column?("WfPost", "wf_authors", "name").should be_true
      Grant::Query::JoinedColumns.known_column?("WfPost", "wf_authors", "nonsense").should be_false
    end

    context "at the boundary: the joined model's primary key" do
      it "knows it" do
        Grant::Query::JoinedColumns.known_column?("WfPost", "author", "id").should be_true
      end
    end

    context "just past the boundary: a table without a model" do
      it "does not know" do
        Grant::Query::JoinedColumns.known_column?("WfPost", "wf_videos", "title").should be_nil
      end
    end
  end

  describe ".table_for" do
    it "gives the table behind an association's name" do
      Grant::Query::JoinedColumns.table_for("WfPost", "author").should eq("wf_authors")
    end

    context "at the boundary: the table's own name" do
      it "gives it back" do
        Grant::Query::JoinedColumns.table_for("WfPost", "wf_authors").should eq("wf_authors")
      end
    end

    context "just past the boundary: a table without a model" do
      it "gives nil" do
        Grant::Query::JoinedColumns.table_for("WfPost", "wf_videos").should be_nil
      end
    end
  end
end
