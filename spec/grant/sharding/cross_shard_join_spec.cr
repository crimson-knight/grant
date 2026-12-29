require "../../spec_helper"
require "../../support/real_sqlite_shards"

class S02JoinAuthor < Grant::Base
  connection "s02_joins"
  table s02_join_authors
  include Grant::Sharding::Model

  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil

  column id : Int64, primary: true
  column tenant_id : Int64
  column name : String
  has_many :posts, class_name: S02JoinPost, foreign_key: :author_id
  has_many :ratings, class_name: S02JoinRating, foreign_key: :author_id
  has_many :notes, class_name: S02JoinNote, foreign_key: :author_id
end

# Same shard key and the same placement as S02JoinAuthor: rows join in place.
class S02JoinPost < Grant::Base
  connection "s02_joins"
  table s02_join_posts
  include Grant::Sharding::Model

  shards_by :tenant_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil

  column id : Int64, primary: true
  column tenant_id : Int64
  column author_id : Int64
  column title : String
  belongs_to :author, class_name: S02JoinAuthor, foreign_key: :author_id, optional: true
end

# Sharded, but by another key: its rows are not where the author's are.
class S02JoinRating < Grant::Base
  connection "s02_joins"
  table s02_join_ratings
  include Grant::Sharding::Model

  shards_by :author_id, strategy: :lookup, lookup: {"1" => :one, "2" => :two}, default_shard: nil

  column id : Int64, primary: true
  column author_id : Int64
  column stars : Int64
end

# Not sharded at all.
class S02JoinNote < Grant::Base
  connection "s02_joins"
  table s02_join_notes
  column id : Int64, primary: true
  column author_id : Int64
  column body : String
end

S02_JOIN_FIXTURE = Grant::Testing::RealSqliteShards.new(
  "s02_joins", [:one, :two],
  [
    "CREATE TABLE s02_join_authors (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT NOT NULL)",
    "CREATE TABLE s02_join_posts (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, author_id INTEGER NOT NULL, title TEXT NOT NULL)",
    "CREATE TABLE s02_join_ratings (id INTEGER PRIMARY KEY, author_id INTEGER NOT NULL, stars INTEGER NOT NULL)",
    "CREATE TABLE s02_join_notes (id INTEGER PRIMARY KEY, author_id INTEGER NOT NULL, body TEXT NOT NULL)",
  ]
)

describe "Cross-shard join detection" do
  before_all do
    S02_JOIN_FIXTURE.set_up
    S02_JOIN_FIXTURE.exec(:one, "INSERT INTO s02_join_authors (id, tenant_id, name) VALUES (1, 1, 'Ada')")
    S02_JOIN_FIXTURE.exec(:one, "INSERT INTO s02_join_posts (id, tenant_id, author_id, title) VALUES (10, 1, 1, 'Ada post')")
    S02_JOIN_FIXTURE.exec(:two, "INSERT INTO s02_join_authors (id, tenant_id, name) VALUES (2, 2, 'Bo')")
    S02_JOIN_FIXTURE.exec(:two, "INSERT INTO s02_join_posts (id, tenant_id, author_id, title) VALUES (20, 2, 2, 'Bo post')")
  end

  after_all do
    S02_JOIN_FIXTURE.tear_down
  end

  it "joins a model that shares the shard key and resolver" do
    titles = S02JoinAuthor.joins(:posts).where("s02_join_posts.title LIKE ?", "%post").order(id: :asc).select.map(&.name)
    titles.should eq ["Ada", "Bo"]
  end

  it "left-joins a colocated model" do
    S02JoinAuthor.left_joins(:posts).order(id: :asc).select.map(&.name).should eq ["Ada", "Bo"]
  end

  it "joins in the other direction" do
    S02JoinPost.joins(:author).order(id: :asc).select.map(&.title).should eq ["Ada post", "Bo post"]
  end

  it "refuses a join to a model sharded by another key" do
    expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinRating.*does not share the shard key/) do
      S02JoinAuthor.joins(:ratings)
    end
  end

  it "refuses a join to a model that is not sharded" do
    expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinNote is not sharded/) do
      S02JoinAuthor.joins(:notes)
    end
    expect_raises(Grant::Sharding::CrossShardJoinError) { S02JoinAuthor.left_joins(:notes) }
  end

  it "refuses an eager_load that would join across shards" do
    expect_raises(Grant::Sharding::CrossShardJoinError) { S02JoinAuthor.eager_load(:notes) }
  end

  it "checks placement before recording another eager join on a merged relation" do
    eager = S02JoinAuthor.eager_load(:posts)
    merged = S02JoinAuthor.all.merge(eager)
    merged.join_clauses.size.should eq(1)
    before = merged.to_sql
    expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinRating does not share the shard key/) do
      merged.eager_load!(:ratings)
    end
    merged.to_sql.should eq(before)
    merged.eager_load_associations.should eq(eager.eager_load_associations)
    merged.unscope(:eager_load).join_clauses.should be_empty
    eager.join_clauses.size.should eq(1)
  end

  it "preserves prior eager ownership after a late nested placement refusal" do
    eager = S02JoinAuthor.eager_load(:posts)
    merged = S02JoinAuthor.all.merge(eager)
    before = merged.to_sql
    expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinRating does not share the shard key/) do
      merged.left_joins!(:posts, posts: {author: :ratings})
    end
    merged.to_sql.should eq(before)
    merged.eager_load_associations.should eq([:posts])
    merged.unscope(:eager_load).to_sql.should eq(S02JoinAuthor.all.to_sql)
    eager.to_sql.should eq(before)
    merged.left_joins!(:posts, posts: :author)
    merged.unscope(:eager_load).join_clauses.size.should eq(2)
  end

  it "publishes an eager batch only after every shard placement is accepted" do
    relation = S02JoinAuthor.all
    before = relation.to_sql
    expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinRating does not share the shard key/) do
      relation.eager_load!(:posts, :ratings)
    end
    relation.to_sql.should eq(before)
    relation.eager_load_associations.should be_empty
    relation.distinct?.should be_false
    relation.unscope(:eager_load).join_clauses.should be_empty
    relation.eager_load!(:posts)
    relation.eager_load_associations.should eq([:posts])
    relation.join_clauses.size.should eq(1)
    relation.unscope(:eager_load).to_sql.should eq(before)
  end

  describe "#merge_builder" do
    it "imports a colocated posts join" do
      relation = S02JoinAuthor.all
      source = Grant::Query::Builder(S02JoinAuthor).new(relation.db_type)
      relation.merge_builder(source.left_joins!(:posts)).to_sql.should eq(S02JoinAuthor.left_joins(:posts).to_sql)
    end

    context "at the boundary of shared join ownership" do
      it "keeps an explicit request for the same eager join" do
        relation = S02JoinAuthor.eager_load(:posts)
        source = Grant::Query::Builder(S02JoinAuthor).new(relation.db_type)
        relation.merge_builder(source.left_joins!(:posts))
        relation.unscope(:eager_load).to_sql.should eq(S02JoinAuthor.left_joins(:posts).to_sql)
      end
    end

    context "just past the boundary of colocated joins" do
      it "keeps eager ownership through a refused merge_builder and accepts a colocated retry" do
        relation = S02JoinAuthor.eager_load(:posts)
        before = relation.to_sql
        source = Grant::Query::Builder(S02JoinAuthor).new(relation.db_type)
        source.left_joins!(:posts, :ratings)
        expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinRating does not share the shard key/) do
          relation.merge_builder(source)
        end
        relation.to_sql.should eq(before)
        relation.distinct?.should be_true
        relation.eager_load_associations.should eq([:posts])
        relation.includes_associations.should be_empty
        relation.unscope(:eager_load).to_sql.should eq(S02JoinAuthor.all.to_sql)

        valid = Grant::Query::Builder(S02JoinAuthor).new(relation.db_type)
        valid.left_joins!(:posts)
        relation.merge_builder(valid)
        relation.unscope(:eager_load).to_sql.should eq(S02JoinAuthor.left_joins(:posts).to_sql)
      end

      it "keeps filters and association lists intact on refusal" do
        relation = S02JoinAuthor.all
        before = relation.to_sql
        source = Grant::Query::Builder(S02JoinAuthor).new(relation.db_type)
        source.where!(id: 1_i64).includes!(:posts).preload!(:posts).eager_load!(:ratings)
        expect_raises(Grant::Sharding::CrossShardJoinError, /S02JoinRating does not share the shard key/) do
          relation.merge_builder(source)
        end
        relation.to_sql.should eq(before)
        relation.distinct?.should be_false
        relation.eager_load_associations.should be_empty
        relation.includes_associations.should be_empty
        relation.preload_associations.should be_empty
      end
    end
  end

  it "refuses a join to a table it cannot place" do
    expect_raises(Grant::Sharding::CrossShardJoinError, /placement is unknown/) do
      S02JoinAuthor.joins("s02_join_elsewhere", on: "s02_join_elsewhere.author_id = s02_join_authors.id")
    end
  end

  it "trusts a raw join fragment" do
    relation = S02JoinAuthor.joins("INNER JOIN s02_join_posts ON s02_join_posts.author_id = s02_join_authors.id")
    relation.should be_a(Grant::Sharding::ShardedQueryBuilder(S02JoinAuthor))
  end
end
