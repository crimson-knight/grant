require "../../spec_helper"
require "../../support/relation_sql_capture"

private def seed_parents(names : Array(String)) : Array(Parent)
  Parent.clear
  names.map { |name| Parent.create(name: name) }
end

# Every name in RELATION_COMPONENTS, as a tuple so it can be splatted.
private ALL_RELATION_COMPONENTS = {:where, :order, :limit, :offset, :group, :having, :joins, :left_joins, :select, :distinct, :lock, :from, :with,
                                   :includes, :preload, :eager_load, :strict_loading, :readonly, :optimizer_hints, :annotate, :create_with, :reordering, :extending}

describe "Relation clause components" do
  describe "only and except" do
    it "except drops the named components and returns a copy" do
      base = Parent.where(name: "a").order(:name).limit(5).offset(2)

      trimmed = base.except(:order, :limit)

      trimmed.order_fields.should be_empty
      trimmed.limit.should be_nil
      trimmed.offset.should eq 2
      trimmed.where_fields.size.should eq 1
      base.order_fields.size.should eq 1
      base.limit.should eq 5
    end

    it "only keeps just the named components" do
      base = Parent.where(name: "a").order(:name).limit(5).offset(2).group_by(:name).distinct

      kept = base.only(:where, :order)

      kept.where_fields.size.should eq 1
      kept.order_fields.size.should eq 1
      kept.limit.should be_nil
      kept.offset.should be_nil
      kept.group_fields.should be_empty
      kept.distinct?.should be_false
      base.limit.should eq 5
      base.group_fields.size.should eq 1
    end

    it "only(:where) yields a pure filter" do
      only_where = Parent.where(name: "a").order(:name).limit(1).only(:where)

      only_where.to_sql.should contain("WHERE")
      only_where.to_sql.should_not contain("ORDER BY")
      only_where.to_sql.should_not contain("LIMIT")
    end

    context "component counts and names" do
      it "keeps where and order with only(:where, :order)" do
        Parent.where(name: "a").order(:name).limit(5).only(:where, :order).limit.should be_nil
      end

      context "at the boundary: one component, every component, and the two aliases" do
        # A call with no components does not compile (only and except take one or more).
        it "keeps one component with only and drops one with except" do
          base = Parent.where(name: "a").order(:name).limit(5)
          kept = base.only(:limit)
          kept.where_fields.should be_empty
          kept.order_fields.should be_empty
          kept.limit.should eq 5
          dropped = base.except(:limit)
          dropped.limit.should be_nil
          dropped.where_fields.size.should eq 1
        end

        it "accepts all 23 components on both, keeping everything with only and dropping everything with except" do
          ALL_RELATION_COMPONENTS.size.should eq(Grant::Query::Builder::RELATION_COMPONENTS.size)
          ALL_RELATION_COMPONENTS.to_a.should eq(Grant::Query::Builder::RELATION_COMPONENTS)
          base = Parent.where(name: "a").order(:name).limit(5).offset(2)
          base.only(*ALL_RELATION_COMPONENTS).to_sql.should eq(base.to_sql)
          emptied = base.except(*ALL_RELATION_COMPONENTS)
          emptied.where_fields.should be_empty
          emptied.order_fields.should be_empty
          emptied.limit.should be_nil
          emptied.offset.should be_nil
        end

        it "takes :group_by and :left_outer_joins as aliases on both" do
          grouped = Parent.where(name: "a").group_by(:name)
          grouped.only(:group_by).group_fields.size.should eq 1
          grouped.only(:group_by).where_fields.should be_empty
          grouped.except(:group_by).group_fields.should be_empty
          grouped.except(:left_outer_joins).group_fields.size.should eq 1
        end
      end

      context "just past the boundary: an unknown name, a wrong-case name, and an unknown name beside a known one" do
        it "refuses each with its message, leaving the relation it was called on unchanged" do
          base = Parent.where(name: "a").order(:name).limit(5)
          before = base.to_sql
          {:bogus, :WHERE, :ORDER}.each do |component|
            expect_raises(ArgumentError, /\Aonly: unknown component :#{component}\z/) { base.only(component) }
            expect_raises(ArgumentError, /\Aunscope: unknown component :#{component}\z/) { base.except(component) }
          end
          expect_raises(ArgumentError, /\Aonly: unknown component :bogus\z/) { base.only(:where, :bogus) }
          expect_raises(ArgumentError, /\Aunscope: unknown component :bogus\z/) { base.except(:order, :bogus) }
          base.to_sql.should eq(before)
          base.limit.should eq 5
        end
      end
    end

    it "runs the trimmed relation" do
      seed_parents(%w[a b c])

      Parent.where("name != ?", "a").order(:name).limit(1).except(:limit).to_a.compact_map(&.name).should eq ["b", "c"]
      Parent.where("name != ?", "a").order(name: :desc).only(:where).count.should eq 2
    end
  end

  describe "to_sql" do
    it "matches raw_sql" do
      relation = Parent.where(name: "a").order(:name).limit(3)

      relation.to_sql.should eq relation.raw_sql
      relation.to_sql.should contain("SELECT")
      relation.to_sql.should contain("LIMIT 3")
    end

    it "runs no query" do
      capture_sql { Parent.where(name: "a").to_sql }.should be_empty
    end
  end

  describe "cache_key" do
    it "is stable for the same query and differs between queries" do
      first = Parent.where(name: "a").cache_key
      first.should eq Parent.where(name: "a").cache_key
      first.should start_with("parents/query-")
      first.should_not eq Parent.where(name: "b").cache_key
      first.should_not eq Parent.where(name: "a").order(:name).cache_key
    end

    it "runs no query" do
      capture_sql { Parent.where(name: "a").cache_key }.should be_empty
    end
  end

  describe "cache_version" do
    it "combines the row count with the newest updated_at in one query" do
      seed_parents(%w[a b])
      relation = Parent.where("name != ?", "zzz")

      version = ""
      statements = capture_sql { version = relation.cache_version }

      statements.size.should eq 1
      statements.first.upcase.should contain("COUNT(*)")
      statements.first.upcase.should contain("MAX(")
      version.should match(/\A2-\d+\z/)

      capture_sql { relation.cache_version }.should be_empty
    end

    it "changes when rows change and is memoized until reset" do
      seed_parents(["a"])
      relation = Parent.where("name != ?", "zzz")

      first = relation.cache_version
      first.should start_with("1-")
      Parent.create(name: "b")
      relation.cache_version.should eq first
      relation.reset.cache_version.should start_with("2-")
      relation.cache_version.should_not eq first
    end

    it "is zero for an empty or none relation" do
      seed_parents(["a"])

      Parent.where(name: "nope").cache_version.should eq "0"
      Parent.where("name != ?", "zzz").none.cache_version.should eq "0"
    end

    it "does not mutate the relation" do
      seed_parents(["a"])
      relation = Parent.where("name != ?", "zzz")
      sql = relation.to_sql

      relation.cache_version

      relation.to_sql.should eq sql
      relation.order_fields.should be_empty
    end
  end
end
