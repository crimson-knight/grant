require "../../spec_helper"

class W6usAuthor < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table w6us_authors

  column id : Int64, primary: true
  column name : String?

  has_many :notes, class_name: W6usNote, foreign_key: author_id
end

class W6usNote < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table w6us_notes

  column id : Int64, primary: true
  column title : String?
  column kind : String?
  column rank : Int32 = 0
  column author_id : Int64?

  belongs_to :author, class_name: W6usAuthor, foreign_key: author_id, optional: true
end

private def titles(relation : Grant::Query::Builder(W6usNote)) : Array(String)
  relation.select.map(&.title.to_s)
end

private def check_explicit_authors(relation : Grant::Query::Builder(W6usAuthor), control : Grant::Query::Builder(W6usAuthor), list_of_names : Array(String)) : Nil
  original = relation.to_sql
  relation.join_clauses.size.should eq(1)
  relation.distinct?.should be_true
  relation.select.map(&.name).should eq(["ann"])
  restored = relation.unscope(:eager_load)
  restored.eager_load_associations.should be_empty
  restored.to_sql.should eq(control.to_sql)
  restored.select.map(&.name).should eq(list_of_names)
  control.select.map(&.name).should eq(list_of_names)
  restored.unscope(:eager_load).to_sql.should eq(control.to_sql)
  relation.to_sql.should eq(original)
end

describe "unscope for every relation component" do
  before_all do
    W6usAuthor.migrator.drop_and_create
    W6usNote.migrator.drop_and_create
  end

  before_each do
    W6usNote.clear
    W6usAuthor.clear
    ann = W6usAuthor.create!(name: "ann")
    W6usNote.create!(title: "a", kind: "x", rank: 3, author_id: ann.id)
    W6usNote.create!(title: "b", kind: "y", rank: 2, author_id: ann.id)
    W6usNote.create!(title: "c", kind: "x", rank: 1)
  end

  describe "components that already worked" do
    it "unscopes where, order, limit, offset, group, having, joins, select and distinct" do
      base = W6usNote.where(kind: "x").order(:title).limit(1).offset(1).group_by(:kind).having("COUNT(*) > ?", 1).joins(:author).select(:title).distinct
      sql = base.unscope(:where, :order, :limit, :offset, :group, :having, :joins, :select, :distinct).to_sql
      sql.should_not contain("WHERE")
      sql.should_not contain("ORDER BY")
      sql.should_not contain("LIMIT")
      sql.should_not contain("OFFSET")
      sql.should_not contain("GROUP BY")
      sql.should_not contain("HAVING")
      sql.should_not contain("JOIN")
      sql.should_not contain("DISTINCT")
    end

    it "unscopes lock" do
      W6usNote.lock.unscope(:lock).to_sql.should_not contain("FOR UPDATE")
    end
  end

  describe ":readonly" do
    it "clears the read-only flag" do
      W6usNote.readonly.unscope(:readonly).readonly?.should be_false
      W6usNote.readonly.readonly?.should be_true
    end
  end

  describe ":annotate" do
    it "drops the SQL comment" do
      annotated = W6usNote.where(kind: "x").annotate("from tests")
      annotated.to_sql.should contain("from tests")
      annotated.unscope(:annotate).to_sql.should_not contain("from tests")
      annotated.to_sql.should contain("from tests")
    end
  end

  describe ":optimizer_hints" do
    it "drops the hint comment" do
      hinted = W6usNote.optimizer_hints("MAX_EXECUTION_TIME(10)")
      hinted.to_sql.should contain("MAX_EXECUTION_TIME(10)")
      hinted.unscope(:optimizer_hints).to_sql.should_not contain("MAX_EXECUTION_TIME")
    end
  end

  describe ":from and :with" do
    it "drops a from override" do
      sourced = W6usNote.from(W6usNote.where(kind: "x"), as: "sub")
      sourced.to_sql.should contain("sub")
      sourced.unscope(:from).to_sql.should_not contain("sub")
      titles(sourced.unscope(:from)).sort!.should eq(["a", "b", "c"])
    end

    it "drops common table expressions" do
      withed = W6usNote.with(:picked, W6usNote.where(kind: "x"))
      withed.to_sql.should contain("WITH")
      withed.unscope(:with).to_sql.should_not contain("WITH")
    end
  end

  describe ":includes, :preload and :eager_load" do
    it "drops each eager-loading list" do
      W6usNote.includes(:author).unscope(:includes).includes_associations.should be_empty
      W6usNote.preload(:author).unscope(:preload).preload_associations.should be_empty
      W6usNote.eager_load(:author).unscope(:eager_load).eager_load_associations.should be_empty
    end
  end

  describe "eager join ownership" do
    it "removes only the imported eager clauses and retains both source relations" do
      plain = W6usAuthor.all
      eager = W6usAuthor.eager_load(:notes)
      merged = plain.merge(eager)
      merged.to_sql.should eq(eager.to_sql)
      merged.join_clauses.size.should eq(1)
      merged.distinct?.should be_true
      check_explicit_authors(merged, plain, ["ann"])
      check_explicit_authors(eager.merge(eager), plain, ["ann"])
      eager.join_clauses.size.should eq(1)
      eager.distinct?.should be_true
      plain.join_clauses.should be_empty
      plain.distinct?.should be_false

      notes = W6usNote.all.merge(W6usNote.eager_load(:author))
      notes.unscope(:eager_load).to_sql.should eq(W6usNote.all.to_sql)
      titles(notes.unscope(:eager_load).order(:title)).should eq(["a", "b", "c"])
    end

    it "keeps one explicit join in both orders of reuse and merge" do
      eager = W6usAuthor.eager_load(:notes)
      joined = W6usAuthor.left_joins(:notes)
      merged = W6usAuthor.all.merge(eager)
      list_of_relations = [eager.left_joins(:notes), joined.eager_load(:notes),
                           eager.merge(joined), joined.merge(eager), merged.left_joins(:notes)]
      list_of_relations.each do |relation|
        check_explicit_authors(relation, joined, ["ann", "ann"])
      end
      check_explicit_authors(eager, W6usAuthor.all, ["ann"])
    end

    it "keeps explicit DISTINCT independently of the join in either order" do
      eager = W6usAuthor.eager_load(:notes)
      unique = W6usAuthor.all.distinct
      list_of_relations = [eager.distinct, unique.eager_load(:notes), eager.merge(unique), unique.merge(eager)]
      list_of_relations.each do |relation|
        check_explicit_authors(relation, unique, ["ann"])
      end
      both = W6usAuthor.all.merge(eager).left_joins(:notes).distinct
      check_explicit_authors(both, W6usAuthor.left_joins(:notes).distinct, ["ann"])
    end

    it "forgets removed ownership before the same explicit clause returns" do
      eager = W6usAuthor.eager_load(:notes)
      without_join = eager.unscope(:left_joins)
      without_join.join_clauses.should be_empty
      (without_join.@notes || Grant::Query::RelationNotes::EMPTY).eager_load_joins.should be_empty
      check_explicit_authors(without_join.left_joins(:notes), W6usAuthor.left_joins(:notes), ["ann", "ann"])

      without_distinct = eager.unscope(:distinct)
      without_distinct.distinct?.should be_false
      (without_distinct.@notes || Grant::Query::RelationNotes::EMPTY).eager_load_distinct?.should be_false
      check_explicit_authors(without_distinct.distinct, W6usAuthor.all.distinct, ["ann"])
    end

    it "keeps an unrelated alias when a writable join array gains an eager join" do
      explicit = W6usAuthor.all.left_joins(:notes, as: "other_notes")
      relation = W6usAuthor.all
      relation.left_joins!(:notes, as: "other_notes")
      relation.join_clauses.size.should eq(1)
      relation.eager_load!(:notes)
      relation.join_clauses.size.should eq(2)
      restored = relation.unscope(:eager_load)
      restored.to_sql.should eq(explicit.to_sql)
      restored.select.map(&.name).should eq(["ann", "ann"])
      relation.join_clauses.size.should eq(2)
    end

    it "keeps ownership bounded by live clauses across repeated eager merges" do
      eager = W6usAuthor.eager_load(:notes)
      relation = eager.merge(eager)
      before = GC.stats.total_bytes
      16_u8.times { relation.merge!(eager) }
      (GC.stats.total_bytes - before).should be < 65_536_u64
      (relation.@notes || Grant::Query::RelationNotes::EMPTY).eager_load_joins.size.should eq(1)
      check_explicit_authors(relation, W6usAuthor.all, ["ann"])
      check_explicit_authors(eager.eager_load(:notes), W6usAuthor.all, ["ann"])
    end

    it "preserves ownership through named scope copies and merges" do
      eager = W6usAuthor.eager_load(:notes)
      target = W6usAuthor.all
      eager.copy_state_to(target)
      check_explicit_authors(target, W6usAuthor.all, ["ann"])
      check_explicit_authors(W6usAuthor.all.merge_builder(eager), W6usAuthor.all, ["ann"])
    end
  end

  describe ":reordering" do
    it "clears the reorder marker, so a merge appends again" do
      reordered = W6usNote.order(:title).reorder(:rank)
      reordered.reordering?.should be_true
      reordered.unscope(:reordering).reordering?.should be_false
      appended = W6usNote.order(:kind).merge(reordered.unscope(:reordering))
      appended.order_fields.map { |term| term[:field] }.should eq(["kind", "rank"])
    end

    it "does not remove the order terms themselves" do
      W6usNote.order(:rank).reorder(:title).unscope(:reordering).order_fields.map { |term| term[:field] }.should eq(["title"])
    end
  end

  describe ":create_with" do
    it "drops the defaults of create_with" do
      scoped = W6usNote.create_with(kind: "z")
      scoped.build(title: "t").kind.should eq("z")
      scoped.unscope(:create_with).build(title: "t").kind.should be_nil
      scoped.create_with_attributes.should eq({"kind" => "z"})
    end

    it "keeps equality predicates, which still seed new records" do
      W6usNote.where(kind: "x").create_with(title: "t").unscope(:create_with).build(title: "t").kind.should eq("x")
    end
  end

  describe ":extending" do
    it "is accepted and changes nothing, because a relation holds no extension modules" do
      relation = W6usNote.where(kind: "x")
      relation.unscope(:extending).to_sql.should eq(relation.to_sql)
    end
  end

  describe "errors" do
    it "still rejects an unknown component" do
      expect_raises(ArgumentError, /unknown component/) { W6usNote.unscope(:bogus) }
    end
  end

  describe "bang and merge forms" do
    it "unscope! changes the receiver" do
      relation = W6usNote.order(:title).annotate("x")
      relation.unscope!(:order, :annotate)
      relation.order_fields.should be_empty
      relation.to_sql.should_not contain("/*")
    end

    it "an unscoped relation passed to merge applies its unscoping to the receiver" do
      merged = W6usNote.where(kind: "x").annotate("zzmark").merge(W6usNote.unscope(:annotate, :where))
      merged.to_sql.should_not contain("zzmark")
      titles(merged).sort!.should eq(["a", "b", "c"])
    end
  end
end
