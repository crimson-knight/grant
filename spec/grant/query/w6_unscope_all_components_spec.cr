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

  describe "#joins!" do
    it "keeps the correct rows for a missing author" do
      W6usNote.all.joins!(:author).select.size.should eq(2)
    end

    context "at the boundary" do
      it "reuses the same join on a second request" do
        relation = W6usNote.all.joins!(:author)
        relation.joins!(:author)
        relation.join_clauses.map(&.[:table]).should eq(["w6us_authors"])
      end
    end

    context "just past the boundary" do
      it "rejects an undeclared association" do
        expect_raises(ArgumentError, /Unknown association/) { W6usNote.all.joins!(:missing) }
      end
    end
  end

  describe "#left_joins!" do
    it "keeps the correct rows for a missing author" do
      W6usNote.all.left_joins!(:author).select.size.should eq(3)
    end

    context "at the boundary" do
      it "reuses the same join on a second request" do
        relation = W6usNote.all.left_joins!(:author)
        relation.left_joins!(:author)
        relation.join_clauses.map(&.[:table]).should eq(["w6us_authors"])
      end
    end

    context "just past the boundary" do
      it "rejects an undeclared association" do
        expect_raises(ArgumentError, /Unknown association/) { W6usNote.all.left_joins!(:missing) }
      end
    end
  end

  describe "#eager_load!" do
    it "adds a join and distinct" do
      query = W6usNote.all.eager_load!(:author)
      query.join_clauses.map(&.[:table]).should eq(["w6us_authors"])
      query.distinct?.should be_true
    end

    context "at the boundary" do
      it "keeps the original join after two requests" do
        relation = W6usNote.all.eager_load!(:author)
        relation.eager_load!(:author)
        relation.join_clauses.size.should eq(1)
        relation.unscope(:eager_load).join_clauses.should be_empty
      end
    end

    context "just past the boundary" do
      it "rejects an unknown association" do
        expect_raises(Grant::AssociationNotFoundError, /missing/) { W6usNote.all.eager_load!(:missing) }
      end
    end
  end

  describe "#unscope!" do
    it "drops the requested component only" do
      query = W6usNote.order(:id).limit(1).unscope!(:limit)
      query.limit.should be_nil
      query.order_fields.map(&.[:field]).should eq(["id"])
    end

    context "at the boundary" do
      it "leaves an already cleared component empty" do
        W6usNote.all.unscope!(:order).unscope!(:order).order_fields.should be_empty
      end
    end

    context "just past the boundary" do
      it "refuses an unknown component" do
        expect_raises(ArgumentError, /unknown component/) { W6usNote.all.unscope!(:missing) }
      end
    end
  end

  it "transfers only eager-owned joins and DISTINCT across both merge directions" do
    base = W6usNote.where(kind: "x")
    eager = W6usNote.eager_load(:author)
    held = eager.join_clauses
    held.map(&.[:table]).should eq(["w6us_authors"])
    base.join_clauses.should be_empty
    base.distinct?.should be_false
    [base.merge(eager), eager.merge(base)].each do |combined|
      combined.join_clauses.should eq(held)
      combined.distinct?.should be_true
      sibling = combined.dup
      combined.unscope!(:eager_load)
      combined.join_clauses.should be_empty
      combined.distinct?.should be_false
      sibling.join_clauses.should eq(held)
      sibling.distinct?.should be_true
    end
    explicit = W6usNote.left_joins(:author).distinct
    [explicit.merge(eager), eager.merge(explicit)].each do |combined|
      combined.join_clauses.should eq(held)
      cleared = combined.unscope(:eager_load)
      cleared.join_clauses.should eq(held)
      cleared.distinct?.should be_true
    end
    eager.join_clauses.same?(held).should be_true
    eager.unscope(:eager_load).join_clauses.should be_empty
    base.join_clauses.should be_empty
  end

  describe "#distinct!" do
    it "keeps an explicit distinct after removing a merged eager association" do
      eager = W6usNote.eager_load(:author)
      merged = W6usNote.all.merge(eager)
      held = merged.join_clauses
      merged.distinct?.should be_true
      held.map(&.[:table]).should eq(["w6us_authors"])
      sibling = merged.dup
      merged.distinct!
      merged.distinct?.should be_true
      merged.join_clauses.same?(held).should be_true
      merged.unscope!(:eager_load)
      merged.join_clauses.should be_empty
      merged.distinct?.should be_true
      sibling.join_clauses.same?(held).should be_true
      sibling.unscope(:eager_load).distinct?.should be_false
      eager.unscope(:eager_load).distinct?.should be_false
    end

    context "at the boundary" do
      it "keeps an explicit request made after direct eager loading" do
        W6usNote.eager_load(:author).distinct.unscope(:eager_load).distinct?.should be_true
      end
    end

    context "just past the boundary" do
      it "clears only the eager-owned distinct on repeated eager loading" do
        query = W6usNote.eager_load(:author).eager_load(:author)
        query.unscope(:eager_load).distinct?.should be_false
      end
    end
  end

  describe "#merge!" do
    it "combines disjoint filters" do
      relation = W6usNote.where(kind: "x").merge!(W6usNote.where(rank: 1))
      titles(relation).should eq(["c"])
    end

    context "at the boundary" do
      it "deduplicates a term shared by both order lists" do
        relation = W6usNote.order(:kind).merge!(W6usNote.order(:kind).order(:rank))
        relation.order_fields.map(&.[:field]).should eq(["kind", "rank"])
      end
    end

    context "just past the boundary" do
      it "removes the replaced equality and leaves the source intact" do
        original = W6usNote.where(kind: "x")
        replacement = original.dup.merge!(W6usNote.where(kind: "y"))
        titles(replacement).should_not contain("a")
        titles(replacement).should eq(["b"])
        titles(original).sort.should eq(["a", "c"])
      end
    end
  end

  describe "#reverse_order!" do
    it "reverses explicit order" do
      titles(W6usNote.order(:rank).reverse_order!).should eq(["a", "b", "c"])
    end

    context "at the boundary" do
      it "uses the implicit primary key for an unordered relation" do
        titles(W6usNote.all.reverse_order!).should eq(["c", "b", "a"])
      end
    end

    context "just past the boundary" do
      it "leaves the sibling order intact" do
        sibling = W6usNote.order(:rank)
        reversed = sibling.dup.reverse_order!
        sibling.order_fields.should_not eq(reversed.order_fields)
        reversed.reverse_order!.order_fields.should eq(sibling.order_fields)
      end
    end
  end

  describe "#select_columns=" do
    it "assigns a projection" do
      query = W6usNote.all
      query.select_columns = ["title"]
      query.select_columns.should eq(["title"])
    end

    context "at the boundary" do
      it "clears the projection with nil" do
        query = W6usNote.select(:title)
        query.select_columns = nil
        query.select_columns.should be_nil
      end
    end

    context "just past the boundary" do
      it "does not overwrite the projection on another relation" do
        source = W6usNote.all.select(:title)
        copy = source.dup
        copy.select_columns = ["kind"]
        source.select_columns.should_not eq(copy.select_columns)
      end
    end
  end

  describe "#select!" do
    it "replaces the previous projection" do
      W6usNote.all.select(:kind).select!(:title).select_columns.should eq(["title"])
    end

    context "at the boundary" do
      it "allows one validated expression" do
        W6usNote.all.select!("rank").select_columns.should eq(["rank"])
      end
    end

    context "just past the boundary" do
      it "rejects a statement separator" do
        expect_raises(ArgumentError, /statement separator/) { W6usNote.all.select!("rank;") }
      end
    end
  end

  describe "#reselect!" do
    it "replaces the previous projection" do
      W6usNote.all.select(:kind).reselect!([:title]).select_columns.should eq(["title"])
    end

    context "at the boundary" do
      it "allows one validated expression" do
        W6usNote.all.reselect!(["rank"]).select_columns.should eq(["rank"])
      end
    end

    context "just past the boundary" do
      it "rejects a statement separator" do
        expect_raises(ArgumentError, /statement separator/) { W6usNote.all.reselect!(["rank;"]) }
      end
    end
  end

  describe "#locked?" do
    it "reports a selected mode" do
      W6usNote.all.lock!(true).locked?.should be_true
    end

    context "at the boundary" do
      it "keeps the lock on a copied query" do
        W6usNote.all.lock!(true).dup.locked?.should be_true
      end
    end

    context "just past the boundary" do
      it "reports false after unlock" do
        W6usNote.all.lock!(true).unlock!.locked?.should be_false
      end
    end
  end

  describe "#lock_sql" do
    it "renders a lock only on supporting adapters" do
      sql = W6usNote.all.lock!(true).lock_sql(W6usNote.adapter)
      sql.should eq(CURRENT_ADAPTER == "sqlite" ? "" : "FOR UPDATE")
    end

    context "at the boundary" do
      it "keeps the selected mode when copied" do
        query = W6usNote.all.lock!(true)
        query.dup.lock_sql(W6usNote.adapter).should eq(query.lock_sql(W6usNote.adapter))
      end
    end

    context "just past the boundary" do
      it "returns nil without a lock" do
        W6usNote.all.lock_sql(W6usNote.adapter).should be_nil
      end
    end
  end

  describe "#or!" do
    it "quotes reserved column names inside a block and preserves the preceding bind" do
      relation = W6usNote.where(title: "c").or! { |query| query.where(:rank, :gt, 2) }
      titles(relation).sort!.should eq(["a", "c"])
    end

    it "uses the assembled bind list for a grouped IN predicate" do
      relation = W6usNote.where(title: "absent").or! { |query| query.where(rank: [1, 2]) }
      titles(relation).sort!.should eq(["b", "c"])
    end

    it "combines two compatible relations" do
      combined = W6usNote.where(kind: "x").or!(W6usNote.where(kind: "y"))
      titles(combined).sort.should eq(["a", "b", "c"])
    end

    context "at the boundary" do
      it "accepts identical window sizes" do
        combined = W6usNote.where(kind: "x").limit(1).or!(W6usNote.where(kind: "y").limit(1))
        combined.limit.should eq(1_i64)
      end
    end

    context "just past the boundary" do
      it "rejects unequal windows" do
        expect_raises(ArgumentError, /structurally compatible/) do
          W6usNote.where(kind: "x").limit(1).or!(W6usNote.where(kind: "y").limit(2))
        end
      end
    end
  end

  describe "#and!" do
    it "combines two compatible relations" do
      combined = W6usNote.where(kind: "x").and!(W6usNote.where(rank: 1))
      titles(combined).sort.should eq(["c"])
    end

    context "at the boundary" do
      it "accepts identical window sizes" do
        combined = W6usNote.where(kind: "x").limit(1).and!(W6usNote.where(rank: 1).limit(1))
        combined.limit.should eq(1_i64)
      end
    end

    context "just past the boundary" do
      it "rejects unequal windows" do
        expect_raises(ArgumentError, /structurally compatible/) do
          W6usNote.where(kind: "x").limit(1).and!(W6usNote.where(rank: 1).limit(2))
        end
      end
    end
  end

  describe "#not!" do
    it "renders a grouped null check without an extra bind" do
      relation = W6usNote.all.not! { |query| query.where(author_id: nil) }
      titles(relation).sort!.should eq(["a", "b"])
    end

    it "excludes matching rows" do
      titles(W6usNote.all.not! { |query| query.where(kind: "x") }).should eq(["b"])
    end

    context "at the boundary" do
      it "negates a single matching row" do
        titles(W6usNote.all.not! { |query| query.where(kind: "y") }).sort.should eq(["a", "c"])
      end
    end

    context "just past the boundary" do
      it "returns no rows when the negated predicate matches everything" do
        W6usNote.all.not! { |query| query.where(:rank, :gt, 0) }.select.should be_empty
      end
    end
  end

  describe "#invert_where!" do
    it "inverts one equality" do
      titles(W6usNote.where(kind: "x").invert_where!).should eq(["b"])
    end

    context "at the boundary" do
      it "leaves a query with no filters alone" do
        W6usNote.all.invert_where!.where_fields.should be_empty
      end
    end

    context "just past the boundary" do
      it "returns no rows for an inverted universal predicate" do
        W6usNote.where(:rank, :gt, 0).invert_where!.select.should be_empty
      end
    end
  end

  describe "#json_path!" do
    it "appends one predicate" do
      W6usNote.all.json_path!(:kind, "key", "value").where_fields.size.should eq(1)
    end

    context "at the boundary" do
      it "retains the preceding filter" do
        W6usNote.where(rank: 1).json_path!(:kind, "key", "value").where_fields.size.should eq(2)
      end
    end

    context "just past the boundary" do
      it "refuses a missing query component" do
        expect_raises(ArgumentError, /at least one path segment/) { W6usNote.all.json_path!(:kind, "", "value") }
      end
    end
  end

  describe "#json_has_key!" do
    it "appends one predicate" do
      W6usNote.all.json_has_key!(:kind, "key").where_fields.size.should eq(1)
    end

    context "at the boundary" do
      it "retains the preceding filter" do
        W6usNote.where(rank: 1).json_has_key!(:kind, "key").where_fields.size.should eq(2)
      end
    end

    context "just past the boundary" do
      it "refuses a missing query component" do
        expect_raises(ArgumentError, /Unknown query field/) { W6usNote.all.json_has_key!(:missing, "key") }
      end
    end
  end

  describe "#where_tuples!" do
    it "matches a complete composite key" do
      keys = [["x", 3] of Grant::Columns::Type]
      titles(W6usNote.all.where_tuples!(["kind", "rank"], keys)).should eq(["a"])
    end

    context "at the boundary" do
      it "accepts one column with one key" do
        keys = [["y"] of Grant::Columns::Type]
        titles(W6usNote.all.where_tuples!(["kind"], keys)).should eq(["b"])
      end
    end

    context "just past the boundary" do
      it "refuses a tuple missing its last element" do
        keys = [["x"] of Grant::Columns::Type]
        expect_raises(ArgumentError, /has 1 values for 2 columns/) do
          W6usNote.all.where_tuples!(["kind", "rank"], keys)
        end
      end
    end
  end

  describe "#json_contains!" do
    it "retains the preceding condition" do
      W6usNote.where(rank: 3).json_contains!(:kind, {key: "x"}).where_fields.size.should eq(2)
    end

    context "at the boundary" do
      it "records a single predicate" do
        W6usNote.all.json_contains!(:kind, {key: "x"}).where_fields.size.should eq(1)
      end
    end

    context "just past the boundary" do
      it "rejects a missing column" do
        expect_raises(ArgumentError, /Unknown query field/) { W6usNote.all.json_contains!(:absent, {key: "x"}) }
      end
    end
  end

  describe "#array_any!" do
    it "builds an array predicate for PostgreSQL" do
      query = Grant::Query::Builder(W6usNote).new(Grant::Query::DbType::Pg)
      query.array_any!(:kind, "x").where_fields.size.should eq(1)
    end

    context "at the boundary" do
      it "accepts a single column comparison with a nil bind" do
        query = Grant::Query::Builder(W6usNote).new(Grant::Query::DbType::Pg)
        query.array_any!(:kind, nil).where_fields.size.should eq(1)
      end
    end

    context "just past the boundary" do
      it "rejects the predicate on SQLite before appending a condition" do
        query = Grant::Query::Builder(W6usNote).new(Grant::Query::DbType::Sqlite)
        expect_raises(Grant::Schema::UnsupportedOperation, /array_any need PostgreSQL/) do
          query.array_any!(:kind, "x")
        end
        query.where_fields.should be_empty
      end
    end
  end

  describe "#optimizer_hints!" do
    it "preserves insertion order" do
      W6usNote.all.optimizer_hints!("A", "B").optimizer_hint_list.should eq(["A", "B"])
    end

    context "at the boundary" do
      it "keeps only one copy of a repeated hint" do
        W6usNote.all.optimizer_hints!("A", "A").optimizer_hint_list.should eq(["A"])
      end
    end

    context "just past the boundary" do
      it "discards an empty hint after sanitizing comment delimiters" do
        W6usNote.all.optimizer_hints!(" /* */ ").optimizer_hint_list.should be_empty
      end
    end
  end

  describe ".untouched?" do
    it "starts with empty shared defaults" do
      Grant::Query::EmptyClauses.untouched?.should be_true
    end

    context "at the boundary" do
      it "detaches the first order term" do
        original = W6usNote.all
        shared = original.order_fields
        original.order!(:rank)
        shared.should be_empty
        original.order_fields.map(&.[:field]).should eq(["rank"])
        Grant::Query::EmptyClauses.untouched?.should be_true
      end
    end

    context "just past the boundary" do
      it "keeps a retained sibling isolated on a second append" do
        original = W6usNote.order(:rank)
        sibling = original.dup
        held = original.order_fields
        sibling.order!(:kind)
        sibling.order_fields.same?(held).should be_false
        held.map(&.[:field]).should eq(["rank"])
        sibling.order_fields.map(&.[:field]).should eq(["rank", "kind"])
        Grant::Query::EmptyClauses.untouched?.should be_true
      end
    end
  end

  describe "#drop_eager_load_joins_from" do
    it "preserves the exact eager join in the removal plan" do
      joins = W6usNote.left_joins(:author).join_clauses
      notes = Grant::Query::RelationNotes.new(eager_load_joins: joins, eager_load_distinct: true)
      plan = notes.drop_eager_load_joins_from || fail("expected an eager join")
      plan[:join_clauses].should eq(joins)
      plan[:distinct].should be_true
      plan[:notes].drop_eager_load_joins_from.should be_nil
      notes.eager_load_joins.should eq(joins)
    end

    context "at the boundary" do
      it "clears distinct when the eager join was already present" do
        notes = Grant::Query::RelationNotes.new(eager_load_distinct: true)
        plan = notes.drop_eager_load_joins_from || fail("expected a distinct change")
        plan[:join_clauses].should be_empty
        plan[:distinct].should be_true
      end
    end

    context "just past the boundary" do
      it "returns nil if neither joins nor distinct changed" do
        Grant::Query::RelationNotes.new.drop_eager_load_joins_from.should be_nil
      end
    end
  end

  describe "#scope_attributes" do
    it "copies literal equality values into a new record" do
      query = W6usNote.where(kind: "x", rank: 2)
      query.scope_attributes.should eq({"kind" => "x", "rank" => 2})
      record = query.build(title: "draft")
      record.title.should eq("draft")
      record.kind.should eq("x")
    end

    context "at the boundary" do
      it "accepts the final declared column by its qualified name" do
        query = W6usNote.where("w6us_notes.author_id": 7_i64)
        query.scope_attributes.should eq({"author_id" => 7_i64})
      end
    end

    context "just past the boundary" do
      it "leaves ranges, nulls and fields from a joined table out of defaults" do
        relation = W6usNote.joins(:author).where("w6us_authors.name": "ann").where(rank: 1..2).where(title: nil)
        relation.scope_attributes.should be_empty
      end
    end
  end

  describe "#where!" do
    it "uses the primary key of a matching association" do
      author = W6usAuthor.where(name: "ann").first!
      query = W6usNote.all.where!(author: author)
      titles(query).sort.should eq(["a", "b"])
    end

    context "at the boundary" do
      it "matches a one-element array without changing a sibling" do
        author = W6usAuthor.where(name: "ann").first!
        query = W6usNote.all
        sibling = query.dup
        query.where!(author: [author])
        titles(query).sort.should eq(["a", "b"])
        sibling.where_fields.should be_empty
      end
    end

    context "just past the boundary" do
      it "returns no records for a missing key list" do
        W6usNote.all.where!(author: [] of W6usAuthor).select.should be_empty
      end
    end
  end

  describe "#merge" do
    it "retains the ordered union of joins, groups and projections" do
      left = W6usNote.joins(:author).group(:kind).select(:kind)
      right = W6usNote.joins(:author).group(:kind).group(:rank).select(:rank)
      combined = left.merge(right)
      combined.join_clauses.size.should eq(1)
      combined.group_fields.map(&.[:field]).should eq(["kind", "rank"])
      combined.select_columns.should eq(["kind", "rank"])
      left.group_fields.map(&.[:field]).should eq(["kind"])
      left.select_columns.should eq(["kind"])
    end

    context "at the boundary" do
      it "keeps a zero offset, lock and distinct from the incoming copy" do
        original = W6usNote.order(:rank).limit(3).offset(1)
        incoming = W6usNote.all.lock(true).distinct.limit(1).offset(0)
        combined = original.merge(incoming)
        combined.limit.should eq(1_i64)
        combined.offset.should eq(0_i64)
        combined.locked?.should be_true
        combined.distinct?.should be_true
        original.locked?.should be_false
        original.offset.should eq(1_i64)
      end
    end

    context "just past the boundary" do
      it "drops a removed join without discarding the other kind" do
        original = W6usNote.all.joins!("prior_notes", on: "prior_notes.id = w6us_notes.id").left_joins(:author)
        cleared = original.unscope(:left_joins)
        cleared.join_clauses.map(&.[:table]).should eq(["prior_notes"])
        cleared.unscope(:joins).join_clauses.should be_empty
        original.join_clauses.size.should eq(2)
      end
    end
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
    it "removes only the eager join appended to an owned list" do
      original = W6usNote.where(kind: "x")
      relation = original.dup
      relation.joins!("prior_notes", on: "prior_notes.id = w6us_notes.id")
      held = relation.join_clauses
      prior = held.dup
      prior.map(&.[:table]).should eq(["prior_notes"])
      relation.distinct?.should be_false
      relation.eager_load!(:author)
      held.same?(relation.join_clauses).should be_true
      held.map(&.[:table]).should eq(["prior_notes", "w6us_authors"])
      relation.distinct?.should be_true
      sibling = relation.dup
      cleared = relation.unscope(:eager_load)
      cleared.join_clauses.should eq(prior)
      cleared.distinct?.should be_false
      sibling.join_clauses.map(&.[:table]).should eq(["prior_notes", "w6us_authors"])
      sibling.distinct?.should be_true
      held.should eq(sibling.join_clauses)
      original.join_clauses.should be_empty
      original.distinct?.should be_false
    end

    it "preserves a preexisting distinct and an already joined association" do
      prior = W6usNote.distinct.left_joins(:author)
      joins = prior.join_clauses.dup
      joins.map(&.[:table]).should eq(["w6us_authors"])
      with_author = prior.eager_load(:author)
      with_author.join_clauses.should eq(joins)
      with_author.distinct?.should be_true
      cleared = with_author.unscope(:eager_load)
      cleared.join_clauses.should eq(joins)
      cleared.distinct?.should be_true
    end

    it "drops each eager-loading list" do
      W6usNote.includes(:author).unscope(:includes).includes_associations.should be_empty
      W6usNote.preload(:author).unscope(:preload).preload_associations.should be_empty
      W6usNote.eager_load(:author).unscope(:eager_load).eager_load_associations.should be_empty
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
