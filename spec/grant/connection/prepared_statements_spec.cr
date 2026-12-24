require "./pool_spec_support"

# Runs *count* distinct statements and reports how many prepared statements
# the (single) pooled connection is caching afterwards.
private def cached_statements_after(adapter : Grant::Adapter::Base, count : Int32) : Int32
  count.times { |i| adapter.with_connection(&.scalar("SELECT #{i + 1}")) }
  adapter.with_connection(&.statement_cache_size)
end

describe "prepared statements" do
  after_each do
    Grant::ConnectionRegistry.remove_connection("c02_prepared", :writing)
  end

  after_all { C02Support.cleanup }

  it "prepares and caches statements by default" do
    adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1)

    adapter.database.prepared_statements?.should be_true
    adapter.database.prepared_statements_cache?.should be_true
    cached_statements_after(adapter, 5).should be >= 5
  end

  it "keeps statement_limit as the most statements cached per connection" do
    adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, statement_limit: 3)

    cached_statements_after(adapter, 12).should be <= 3

    # An evicted statement is simply prepared again.
    adapter.open(&.scalar("SELECT 1")).should eq 1
    adapter.with_connection(&.statement_cache_size).should be <= 3
  end

  it "evicts the least recently used statement, so one still in use stays cached" do
    cache = DB::StringKeyCache(String).new
    cache.limit = 3
    cache.fetch("a") { "A" }
    cache.fetch("b") { "B" }
    cache.fetch("c") { "C" }
    cache.fetch("a") { "rebuilt A" }.should eq "A"

    cache.fetch("d") { "D" }

    cache.size.should eq 3
    cache.fetch("a") { "rebuilt A" }.should eq "A"
    cache.fetch("b") { "rebuilt B" }.should eq "rebuilt B"
  end

  context "statement_limit" do
    context "at the boundary: 1 and Int32::MAX (an Int32, so no larger limit exists)" do
      it "keeps one statement cached at 1" do
        adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, statement_limit: 1)

        adapter.database.prepared_statements_cache?.should be_true
        cached_statements_after(adapter, 4).should eq 1
      end

      it "caches every statement at Int32::MAX without reserving room for them" do
        adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, statement_limit: Int32::MAX)

        adapter.database.prepared_statements_cache?.should be_true
        cached_statements_after(adapter, 5).should be >= 5
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses each when the connection is registered, and registers nothing" do
        {-1, Int32::MIN}.each do |limit|
          expect_raises(ArgumentError, /\Astatement_limit must not be negative \(got #{limit}\)\z/) do
            C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, statement_limit: limit)
          end
        end
        Grant::ConnectionRegistry.connection_exists?("c02_prepared", :writing).should be_false
      end
    end
  end

  describe Grant::Adapter::Base do
    describe "#statement_limit=" do
      it "takes a limit on an adapter built by hand" do
        adapter = Grant::Adapter::Sqlite.new(name: "c02_by_hand", url: "sqlite3::memory:")
        adapter.statement_limit = 7
        adapter.statement_limit.should eq 7
      end

      context "at the boundary: 0, 1 and Int32::MAX (an Int32, so no larger limit exists)" do
        it "takes each" do
          adapter = Grant::Adapter::Sqlite.new(name: "c02_by_hand", url: "sqlite3::memory:")
          {0, 1, Int32::MAX}.each do |limit|
            adapter.statement_limit = limit
            adapter.statement_limit.should eq limit
          end
        end
      end

      context "just past the boundary: -1 and Int32::MIN" do
        it "refuses each and keeps the limit set before" do
          adapter = Grant::Adapter::Sqlite.new(name: "c02_by_hand", url: "sqlite3::memory:")
          adapter.statement_limit = 7
          {-1, Int32::MIN}.each do |limit|
            expect_raises(ArgumentError, /\Astatement_limit must not be negative \(got #{limit}\)\z/) { adapter.statement_limit = limit }
          end
          adapter.statement_limit.should eq 7
        end
      end
    end
  end

  it "stops caching when statement_limit is 0" do
    adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, statement_limit: 0)

    adapter.database.prepared_statements_cache?.should be_false
    cached_statements_after(adapter, 5).should eq 0
    adapter.open(&.scalar("SELECT 41 + 1")).should eq 42
  end

  it "turns preparing off for PgBouncer-style pooling where the driver supports it" do
    adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, prepared_statements: false)

    if C02Support.adapter_class.supports_unprepared_statements?
      adapter.database.prepared_statements?.should be_false
      cached_statements_after(adapter, 5).should eq 0
    else
      # SQLite can only prepare, and crystal-mysql cannot bind values without
      # preparing, so the flag is ignored rather than breaking queries.
      adapter.database.prepared_statements?.should be_true
    end

    # MySQL casts to SIGNED (a BIGINT); it has no CAST(... AS BIGINT).
    sql = adapter.ensure_clause_template(CURRENT_ADAPTER == "mysql" ? "SELECT CAST(? AS SIGNED) + 1" : "SELECT CAST(? AS BIGINT) + 1")
    adapter.open(&.query_one(sql, 41, as: Int64)).should eq 42
  end

  {% if env("CURRENT_ADAPTER") == "pg" %}
    describe "the Postgres driver" do
      it "keeps one server-side statement per query by default" do
        adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1)
        lookup = "SELECT 201 + $1::int"

        20.times { adapter.open(&.query_one(lookup, 1, as: Int32)).should eq 202 }

        count = adapter.open(&.query_one("SELECT count(*) FROM pg_prepared_statements WHERE statement = $1", lookup, as: Int64))
        count.should eq 1
      end

      it "holds no server-side statements with prepared_statements: false" do
        adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, prepared_statements: false)
        lookup = "SELECT 301 + $1::int"

        20.times { adapter.open(&.query_one(lookup, 1, as: Int32)).should eq 302 }

        count = adapter.open(&.query_one("SELECT count(*) FROM pg_prepared_statements WHERE statement = $1", lookup, as: Int64))
        count.should eq 0
      end

      it "closes a statement evicted by statement_limit on the server" do
        adapter = C02Support.establish("c02_prepared", pool_size: 1, initial_pool_size: 1, statement_limit: 2)
        first_lookup = "SELECT 401 + $1::int"

        adapter.open(&.query_one(first_lookup, 1, as: Int32)).should eq 402
        adapter.open(&.query_one("SELECT 402 + $1::int", 1, as: Int32)).should eq 403
        adapter.open(&.query_one("SELECT 403 + $1::int", 1, as: Int32)).should eq 404
        adapter.open(&.scalar("SELECT 1"))

        count = adapter.open(&.query_one("SELECT count(*) FROM pg_prepared_statements WHERE statement = $1", first_lookup, as: Int64))
        count.should eq 0
      end
    end
  {% end %}

  it "forwards the options as URL parameters only when they differ from the defaults" do
    defaults = Grant::ConnectionRegistry::ConnectionSpec.new("u", Grant::Adapter::Pg, "postgres://localhost/app", :writing)
    URI.parse(defaults.build_pool_url).query_params.has_key?("prepared_statements").should be_false
    URI.parse(defaults.build_pool_url).query_params.has_key?("prepared_statements_cache").should be_false

    tuned = Grant::ConnectionRegistry::ConnectionSpec.new(
      "u", Grant::Adapter::Pg, "postgres://localhost/app", :writing, prepared_statements: false, statement_limit: 0)
    params = URI.parse(tuned.build_pool_url).query_params
    params["prepared_statements"].should eq "false"
    params["prepared_statements_cache"].should eq "false"

    sqlite = Grant::ConnectionRegistry::ConnectionSpec.new(
      "u", Grant::Adapter::Sqlite, "sqlite3:./app.db", :writing, prepared_statements: false)
    URI.parse(sqlite.build_pool_url).query_params.has_key?("prepared_statements").should be_false
  end
end
