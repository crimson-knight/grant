require "../../spec_helper"
require "../../support/statement_recorder"
require "../../../src/grant/middleware/query_cache"

class QueryCacheQ05Note < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table query_cache_q05_notes

  column id : Int64, primary: true
  column title : String?
  column rank : Int32?
end

private def selects_on_notes(&) : Int32
  statements = StatementRecorder.statements { yield }
  statements.count { |sql| sql.lstrip.upcase.starts_with?("SELECT") && sql.includes?("query_cache_q05_notes") }
end

# Statements the innermost `Grant.cache` block holds; 0 outside one.
private def cached_statement_count : Int32
  if state = Grant::QueryCache.current?
    state.size
  else
    0
  end
end

# Runs the block with `query_cache_max_entries` set to *size*, then puts the
# previous value back.
private def with_query_cache_size(size : Int32, &) : Nil
  previous = Grant.settings.query_cache_max_entries
  Grant.settings.query_cache_max_entries = size
  begin
    yield
  ensure
    Grant.settings.query_cache_max_entries = previous
  end
end

describe "query cache" do
  before_each do
    QueryCacheQ05Note.migrator.drop_and_create
    QueryCacheQ05Note.create(title: "one", rank: 1)
    QueryCacheQ05Note.create(title: "two", rank: 2)
  end

  it "answers a repeated read from the cache" do
    titles = [] of Array(String?)
    count = selects_on_notes do
      Grant.cache do
        2.times { titles << QueryCacheQ05Note.order(:rank).to_a.map(&.title) }
      end
    end
    count.should eq 1
    titles.first.should eq ["one", "two"]
    titles.last.should eq titles.first
  end

  it "does nothing outside a cache block" do
    selects_on_notes do
      2.times { QueryCacheQ05Note.count }
    end.should eq 2
    Grant::QueryCache.current?.should be_nil
  end

  it "caches counts, pluck and other scalar reads" do
    selects_on_notes do
      Grant.cache do
        2.times { QueryCacheQ05Note.count.should eq 2 }
        2.times { QueryCacheQ05Note.where(rank: 1).pluck(:title).should eq [["one"]] }
        2.times { QueryCacheQ05Note.exists?(QueryCacheQ05Note.first!.id).should be_true }
      end
    end.should eq 4
  end

  it "reports cache hits as cached SQL events" do
    events = [] of Bool
    subscription = Grant::Notifications.subscribe(Grant::Events::SQL) { |event| events << event.cached? if event.sql.includes?("query_cache_q05_notes"); nil }
    begin
      Grant.cache { 2.times { QueryCacheQ05Note.count } }
    ensure
      subscription.unsubscribe
    end
    events.should eq [false, true]
  end

  it "keys entries on the bind values" do
    selects_on_notes do
      Grant.cache do
        QueryCacheQ05Note.where(rank: 1).to_a.size.should eq 1
        QueryCacheQ05Note.where(rank: 2).to_a.size.should eq 1
        QueryCacheQ05Note.where(rank: 1).to_a.size.should eq 1
      end
    end.should eq 2
  end

  it "is cleared by a write in the same fiber" do
    Grant.cache do
      QueryCacheQ05Note.count.should eq 2
      QueryCacheQ05Note.create(title: "three", rank: 3)
      QueryCacheQ05Note.count.should eq 3
      QueryCacheQ05Note.first!.update(title: "renamed")
      QueryCacheQ05Note.order(:rank).first!.title.should eq "renamed"
      QueryCacheQ05Note.where(rank: 3).delete_all
      QueryCacheQ05Note.count.should eq 2
      # rank is a reserved word on MySQL, so the raw SQL quotes it.
      QueryCacheQ05Note.update_all("#{QueryCacheQ05Note.quote("rank")} = 9")
      QueryCacheQ05Note.where(rank: 9).count.should eq 2
    end
  end

  it "is cleared by a write from another fiber and connection" do
    Grant.cache do
      QueryCacheQ05Note.count.should eq 2
      done = Channel(Nil).new
      spawn do
        QueryCacheQ05Note.create(title: "elsewhere", rank: 7)
        done.send(nil)
      end
      done.receive
      QueryCacheQ05Note.count.should eq 3
    end
  end

  it "is cleared by DDL" do
    Grant.cache do
      QueryCacheQ05Note.count.should eq 2
      QueryCacheQ05Note.exec("CREATE TABLE IF NOT EXISTS query_cache_q05_ddl_probe (id INTEGER)")
      begin
        selects_on_notes { QueryCacheQ05Note.count }.should eq 1
      ensure
        QueryCacheQ05Note.exec("DROP TABLE IF EXISTS query_cache_q05_ddl_probe")
      end
    end
  end

  it "keeps a transaction's reads apart and drops them on rollback" do
    Grant.cache do
      QueryCacheQ05Note.count.should eq 2
      QueryCacheQ05Note.transaction do
        QueryCacheQ05Note.create(title: "pending", rank: 5)
        QueryCacheQ05Note.count.should eq 3
        raise Grant::Transaction::Rollback.new
      end
      QueryCacheQ05Note.count.should eq 2
    end
  end

  it "skips the cache inside uncached" do
    count = selects_on_notes do
      Grant.cache do
        QueryCacheQ05Note.count
        Grant.uncached do
          2.times { QueryCacheQ05Note.count }
        end
        QueryCacheQ05Note.count
      end
    end
    count.should eq 3
  end

  it "does not fill the cache inside uncached and re-enables afterwards" do
    Grant.cache do
      Grant.uncached { QueryCacheQ05Note.count }
      Grant::QueryCache.current?.not_nil!.size.should eq 0
      QueryCacheQ05Note.count
      Grant::QueryCache.current?.not_nil!.size.should eq 1
      Grant::QueryCache.enabled?.should be_true
    end
  end

  it "offers Model.cache and Model.uncached" do
    selects_on_notes do
      QueryCacheQ05Note.cache do
        QueryCacheQ05Note.query_cache_enabled?.should be_true
        2.times { QueryCacheQ05Note.count }
        QueryCacheQ05Note.uncached { QueryCacheQ05Note.query_cache_enabled?.should be_false }
      end
    end.should eq 1
  end

  describe "query_cache_max_entries" do
    it "keeps at most 3 statements" do
      with_query_cache_size(3) do
        Grant.cache do
          (1..6).each { |rank| QueryCacheQ05Note.where(rank: rank).to_a }
          cached_statement_count.should eq 3
          selects_on_notes { QueryCacheQ05Note.where(rank: 6).to_a }.should eq 0
          selects_on_notes { QueryCacheQ05Note.where(rank: 1).to_a }.should eq 1
          cached_statement_count.should eq 3
        end
      end
    end

    it "evicts the least recently used statement, not the oldest stored, at a size of 2" do
      with_query_cache_size(2) do
        Grant.cache do
          QueryCacheQ05Note.where(rank: 1).to_a
          QueryCacheQ05Note.where(rank: 2).to_a
          cached_statement_count.should eq 2
          # A hit on rank 1 makes rank 2 the least recently used.
          selects_on_notes { QueryCacheQ05Note.where(rank: 1).to_a }.should eq 0
          QueryCacheQ05Note.where(rank: 3).to_a
          cached_statement_count.should eq 2
          selects_on_notes { QueryCacheQ05Note.where(rank: 1).to_a }.should eq 0
          selects_on_notes { QueryCacheQ05Note.where(rank: 3).to_a }.should eq 0
          selects_on_notes { QueryCacheQ05Note.where(rank: 2).to_a }.should eq 1
        end
      end
    end

    context "at the boundary: 0 and 1" do
      it "stores nothing when the size is 0" do
        with_query_cache_size(0) do
          selects_on_notes do
            Grant.cache do
              2.times { QueryCacheQ05Note.count }
              cached_statement_count.should eq 0
            end
          end.should eq 2
        end
      end

      it "keeps exactly one statement when the size is 1" do
        with_query_cache_size(1) do
          Grant.cache do
            QueryCacheQ05Note.where(rank: 1).to_a
            selects_on_notes { QueryCacheQ05Note.where(rank: 1).to_a }.should eq 0
            cached_statement_count.should eq 1
          end
        end
      end
    end

    context "just past the boundary: one statement more than the size" do
      it "evicts the held statement when a second one arrives at a size of 1, keeping the newcomer" do
        with_query_cache_size(1) do
          Grant.cache do
            QueryCacheQ05Note.where(rank: 1).to_a
            cached_statement_count.should eq 1
            QueryCacheQ05Note.where(rank: 2).to_a
            cached_statement_count.should eq 1
            selects_on_notes { QueryCacheQ05Note.where(rank: 2).to_a }.should eq 0
            selects_on_notes { QueryCacheQ05Note.where(rank: 1).to_a }.should eq 1
          end
        end
      end
    end

    context "lowered inside a Grant.cache block" do
      it "keeps what it holds until the next store, which trims it to the new size" do
        with_query_cache_size(3) do
          Grant.cache do
            (1..3).each { |rank| QueryCacheQ05Note.where(rank: rank).to_a }
            cached_statement_count.should eq 3
            Grant.settings.query_cache_max_entries = 1
            cached_statement_count.should eq 3
            QueryCacheQ05Note.where(rank: 4).to_a
            cached_statement_count.should eq 1
            selects_on_notes { QueryCacheQ05Note.where(rank: 4).to_a }.should eq 0
            selects_on_notes { QueryCacheQ05Note.where(rank: 3).to_a }.should eq 1
          end
        end
      end
    end
  end

  it "returns copies so a caller cannot change what is cached" do
    Grant.cache do
      first = QueryCacheQ05Note.order(:rank).to_a
      first.first.title = "changed"
      first << first.first
      again = QueryCacheQ05Note.order(:rank).to_a
      again.size.should eq 2
      again.first.title.should eq "one"
      again.first.changed?.should be_false
      again.first.should_not be(first.first)

      values = QueryCacheQ05Note.pluck(:title)
      values << "extra"
      QueryCacheQ05Note.pluck(:title).should eq ["one", "two"]
    end
  end

  it "is local to the fiber that opened the block" do
    Grant.cache do
      QueryCacheQ05Note.count
      other = Channel(Int32).new
      spawn do
        other.send(selects_on_notes { 2.times { QueryCacheQ05Note.count } })
      end
      other.receive.should eq 2
      Grant::QueryCache.current?.not_nil!.size.should eq 1
    end
  end

  it "discards the cache when the block raises" do
    expect_raises(Exception, "boom") do
      Grant.cache do
        QueryCacheQ05Note.count
        raise "boom"
      end
    end
    Grant::QueryCache.current?.should be_nil
    Grant::QueryCache.enabled?.should be_false
  end

  it "shares one cache between nested blocks and drops it at the outermost end" do
    selects_on_notes do
      Grant.cache do
        QueryCacheQ05Note.count
        Grant.cache { QueryCacheQ05Note.count }
        Grant::QueryCache.current?.should_not be_nil
      end
    end.should eq 1
    Grant::QueryCache.current?.should be_nil
  end

  it "does not cache locking reads" do
    adapter = QueryCacheQ05Note.adapter
    runs = 0
    binds = [] of Grant::Columns::Type
    Grant.cache do
      2.times do
        Grant::QueryCache.fetch(adapter, "SELECT id FROM query_cache_q05_notes FOR UPDATE", binds, nil) { runs += 1 }
      end
      2.times do
        Grant::QueryCache.fetch(adapter, "SELECT id FROM query_cache_q05_notes", binds, nil) { runs += 1 }
      end
    end
    runs.should eq 3
  end

  describe Grant::Middleware::QueryCache do
    it "turns the cache on for the request and off afterwards" do
      seen = [] of Bool
      inner = ->(_context : HTTP::Server::Context) do
        seen << Grant::QueryCache.enabled?
        2.times { QueryCacheQ05Note.count }
        seen << (Grant::QueryCache.current?.not_nil!.size == 1)
        nil
      end
      handler = Grant::Middleware::QueryCache.new
      handler.next = ->(context : HTTP::Server::Context) { inner.call(context) }
      io = IO::Memory.new
      context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(io))
      handler.call(context)
      seen.should eq [true, true]
      Grant::QueryCache.current?.should be_nil
    end

    it "drops the cache when the request raises" do
      handler = Grant::Middleware::QueryCache.new
      handler.next = ->(_context : HTTP::Server::Context) { raise "request failed" }
      io = IO::Memory.new
      context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(io))
      expect_raises(Exception, "request failed") { handler.call(context) }
      Grant::QueryCache.current?.should be_nil
    end
  end
end
