require "db/version"
require "./pool_spec_support"
require "log/spec"

# A connection without a database behind it. It counts its closes, can run a
# step in the middle of one, and can fail one the way a driver does.
class PoolCloseConnection < DB::Connection
  getter close_count : UInt8 = 0_u8

  # How often the pool said that this connection went back into it.
  getter release_count : UInt8 = 0_u8

  # Runs while the connection closes, before the pool is told.
  property during_close : Proc(Nil)?

  # Raised by the close, which leaves the connection open.
  property refusal : Exception?

  # Raised by the close once the connection is closed, like the error of a
  # SQLite statement that failed while its connection closed.
  property late_error : Exception?

  def build_prepared_statement(query) : DB::Statement
    raise DB::Error.new("no database behind this connection")
  end

  def build_unprepared_statement(query) : DB::Statement
    raise DB::Error.new("no database behind this connection")
  end

  def driver_name : String
    "pool_close"
  end

  # Public, since the pool calls it.
  def after_release : Nil
    @release_count += 1
  end

  protected def do_close
    @close_count += 1
    @during_close.try(&.call)
    if refused = @refusal
      raise refused
    end
    super
    if failed = @late_error
      @closed = true
      raise failed
    end
  end
end

# Something a pool can hold that never tells the pool about its close, unlike a
# connection.
private class PoolCloseSilentResource
  getter? closed = false

  def close : Nil
    @closed = true
  end
end

# A pool, and every connection it has opened, in order.
private class PoolCloseFixture
  getter list_of_connections = [] of PoolCloseConnection
  getter database : DB::Database

  # Runs while a connection is being opened, before the pool has it.
  property during_open : Proc(Nil)?

  def initialize(open : Int32, max_open : Int32 = 0)
    options = DB::Connection::Options.new
    opened = @list_of_connections
    # Waiting checkouts open their connections in threads of their own.
    opening = Mutex.new
    @database = DB::Database.new(
      options, DB::Pool::Options.new(initial_pool_size: open, max_pool_size: max_open, max_idle_pool_size: 10)) do
      connection = PoolCloseConnection.new(options)
      opening.synchronize { opened << connection }
      @during_open.try(&.call)
      connection.as(DB::Connection)
    end
  end

  def pool : DB::Pool(DB::Connection)
    @database.pool
  end

  # Open and idle connections, as the pool counts them.
  def counts : Tuple(Int32, Int32)
    {pool.stats.open_connections, pool.stats.idle_connections}
  end

  def close_counts : Array(UInt8)
    @list_of_connections.map(&.close_count)
  end
end

private def pool_close_url(name : String, open : Int32) : String
  url = C02Support.url(name)
  separator = url.includes?('?') ? '&' : '?'
  "#{url}#{separator}initial_pool_size=#{open}&max_idle_pool_size=10"
end

private def idle_connections(adapter : Grant::Adapter::Base) : Array(DB::Connection)
  list_of_connections = [] of DB::Connection
  adapter.database.pool.each_resource { |connection| list_of_connections << connection }
  list_of_connections
end

private def establish_with_four(name : String, role : Symbol = :writing) : Tuple(Grant::Adapter::Base, Array(DB::Connection))
  adapter = C02Support.establish(name, role, pool_size: 5, initial_pool_size: 4, max_idle_pool_size: 5)
  list_of_connections = idle_connections(adapter)
  list_of_connections.size.should eq 4
  {adapter, list_of_connections}
end

# The server's own number for the session behind *connection*.
private def session_id(connection : DB::Connection) : Int64
  query = CURRENT_ADAPTER == "pg" ? "SELECT pg_backend_pid()::bigint" : "SELECT CAST(connection_id() AS SIGNED)"
  connection.query_one(query, as: Int64)
end

private def live_sessions(observer : Grant::Adapter::Base, session_ids : Array(Int64)) : Int64
  list = session_ids.join(", ")
  query = if CURRENT_ADAPTER == "pg"
            "SELECT count(*) FROM pg_stat_activity WHERE pid IN (#{list})"
          else
            "SELECT count(*) FROM information_schema.processlist WHERE id IN (#{list})"
          end
  observer.database.query_one(query, as: Int64)
end

# The server notices a closed socket a moment later.
private def wait_for_live_sessions(observer : Grant::Adapter::Base, session_ids : Array(Int64), expected : UInt8) : Nil
  deadline = Time.instant + 5.seconds
  until (live = live_sessions(observer, session_ids)) == expected
    fail "#{live} sessions are open on the server, expected #{expected}" if Time.instant > deadline
    sleep 20.milliseconds
  end
end

# The next connection a waiting checkout got, or nil after a second. That is
# well before the pool's own checkout timeout of 5 seconds.
private def next_served(served : Channel(DB::Connection)) : DB::Connection?
  select
  when connection = served.receive
    connection
  when timeout(1.second)
    nil
  end
end

# Runs *block* on a connection of *adapter*, taken for a statement or for a
# transaction.
private def run_on_a_connection(adapter : Grant::Adapter::Base, in_a_transaction : Bool, &block : DB::Connection -> Nil) : Nil
  if in_a_transaction
    Grant::Transaction.run(adapter, Grant::Transaction::Options.new) { adapter.open { |connection| block.call(connection) if connection.is_a?(DB::Connection) } }
  else
    adapter.open { |connection| block.call(connection) if connection.is_a?(DB::Connection) }
  end
end

describe DB::Pool do
  # Grant replaces four methods of this version. After an upgrade, compare
  # `DB::Pool#close`, `#release`, `#delete` and `#build_resource` with
  # src/adapter/pool_support.cr.
  it "is the crystal-db version that Grant's own pool methods were written against" do
    DB::VERSION.should eq "0.15.0"
  end

  describe "#close" do
    {0, 1, 2, 4, 5}.each do |open|
      it "closes #{open} idle connections once each" do
        fixture = PoolCloseFixture.new(open)
        fixture.counts.should eq({open, open})
        seen_during_close = [] of Tuple(Int32, Int32)
        fixture.list_of_connections.each(&.during_close=(-> { seen_during_close << fixture.counts; nil }))

        fixture.pool.close

        seen_during_close.should eq(Array.new(open, {0, 0}))
        fixture.close_counts.should eq(Array.new(open, 1_u8))
        fixture.list_of_connections.all?(&.closed?).should be_true
        fixture.counts.should eq({0, 0})
      end
    end

    it "holds no lock while a connection closes" do
      fixture = PoolCloseFixture.new(2)
      locked = 0_u8
      # each_resource takes the pool's lock, which one fiber cannot take twice.
      fixture.list_of_connections.each(&.during_close=(-> { fixture.pool.each_resource { }; locked += 1; nil }))

      fixture.pool.close

      locked.should eq 2
      fixture.list_of_connections.all?(&.closed?).should be_true
    end

    it "gives a checkout during the close a new connection and keeps that one" do
      fixture = PoolCloseFixture.new(2)
      first, second = fixture.list_of_connections
      late = nil
      first.during_close = -> { late = fixture.pool.checkout; nil }

      fixture.pool.close

      fixture.list_of_connections.size.should eq 3
      late.should be(fixture.list_of_connections.last)
      {first.closed?, second.closed?}.should eq({true, true})
      fixture.list_of_connections.last.closed?.should be_false
      fixture.counts.should eq({1, 0})
      fixture.list_of_connections.last.release
      fixture.counts.should eq({1, 1})
    end

    it "opens a new connection after the close, and a second close closes that one" do
      fixture = PoolCloseFixture.new(4)
      fixture.pool.close
      fixture.pool.close
      fixture.close_counts.should eq(Array.new(4, 1_u8))

      fixture.pool.checkout.release
      fixture.counts.should eq({1, 1})

      fixture.pool.close
      fixture.close_counts.should eq(Array.new(5, 1_u8))
      fixture.counts.should eq({0, 0})
    end

    context "at the boundary: connections in use" do
      {0, 1, 2, 4, 5}.each do |open|
        it "leaves #{open} checked-out connections open until each is released" do
          fixture = PoolCloseFixture.new(open)
          list_of_checked_out = Array.new(open) { fixture.pool.checkout }
          fixture.counts.should eq({open, 0})

          fixture.pool.close

          list_of_checked_out.none?(&.closed?).should be_true
          fixture.counts.should eq({0, 0})

          list_of_checked_out.each_with_index(1) do |connection, released|
            connection.release
            list_of_checked_out.count(&.closed?).should eq released
            fixture.counts.should eq({0, 0})
          end
          fixture.close_counts.should eq(Array.new(open, 1_u8))
          fixture.counts.should eq({0, 0})
        end
      end

      it "closes 3 idle connections at once and 2 checked-out ones on release" do
        fixture = PoolCloseFixture.new(5)
        list_of_checked_out = Array.new(2) { fixture.pool.checkout }
        fixture.counts.should eq({5, 3})

        fixture.pool.close
        fixture.list_of_connections.reject(&.closed?).should eq(list_of_checked_out)
        list_of_checked_out.each(&.release)

        fixture.close_counts.should eq(Array.new(5, 1_u8))
        fixture.counts.should eq({0, 0})
      end
    end

    {1, 2}.each do |max_open|
      it "serves #{max_open} waiting checkouts of a pool limited to #{max_open} at once, and one more after a release" do
        fixture = PoolCloseFixture.new(max_open, max_open)
        list_of_checked_out = Array.new(max_open) { fixture.pool.checkout }
        served = Channel(DB::Connection).new(max_open + 1)
        (max_open + 1).times { spawn { served.send(fixture.pool.checkout) } }
        sleep 50.milliseconds
        fixture.list_of_connections.size.should eq max_open

        fixture.pool.close

        list_of_served = Array.new(max_open) { next_served(served) }.compact
        list_of_served.size.should eq max_open
        (list_of_served & list_of_checked_out).should be_empty
        fixture.counts.should eq({max_open, 0})
        list_of_checked_out.none?(&.closed?).should be_true

        list_of_served.first.release
        next_served(served).should be(list_of_served.first)
        fixture.counts.should eq({max_open, 0})
        list_of_checked_out.each(&.release)
        list_of_checked_out.all?(&.closed?).should be_true
        fixture.counts.should eq({max_open, 0})
      end
    end

    context "just past the boundary: a connection that refuses to close" do
      {0, 2, 4}.each do |position|
        it "closes the others and raises when connection #{position + 1} of 5 refuses to close" do
          fixture = PoolCloseFixture.new(5)
          refusing = fixture.list_of_connections[position]
          refusing.refusal = DB::Error.new("still busy")

          expect_raises(DB::Error, "still busy") { fixture.pool.close }

          fixture.close_counts.should eq(Array.new(5, 1_u8))
          fixture.list_of_connections.reject(&.closed?).should eq([refusing])
          fixture.counts.should eq({1, 1})

          refusing.refusal = nil
          fixture.pool.close
          refusing.closed?.should be_true
          fixture.counts.should eq({0, 0})
        end
      end

      it "forgets a connection that raises once it is closed" do
        fixture = PoolCloseFixture.new(3)
        fixture.list_of_connections[1].late_error = DB::Error.new("a statement failed")

        expect_raises(DB::Error, "a statement failed") { fixture.pool.close }

        fixture.close_counts.should eq(Array.new(3, 1_u8))
        fixture.list_of_connections.all?(&.closed?).should be_true
        fixture.counts.should eq({0, 0})
      end

      it "raises the first error and logs the second" do
        fixture = PoolCloseFixture.new(4)
        fixture.list_of_connections[1].refusal = DB::Error.new("first refusal")
        fixture.list_of_connections[2].refusal = DB::Error.new("second refusal")

        Log.capture("grant") do |logs|
          expect_raises(DB::Error, "first refusal") { fixture.pool.close }
          entry = logs.check(:warn, /another connection of the same pool/).entry
          entry.exception.try(&.message).should eq "second refusal"
          logs.empty
        end

        fixture.list_of_connections.map(&.closed?).should eq([true, false, false, true])
        fixture.counts.should eq({2, 2})
      end
    end
  end

  describe "#release" do
    it "puts a connection back into an open pool, and closes the one over the idle limit" do
      fixture = PoolCloseFixture.new(11)
      list_of_checked_out = Array.new(11) { fixture.pool.checkout }

      list_of_checked_out.first(10).each(&.release)
      fixture.counts.should eq({11, 10})
      fixture.list_of_connections.none?(&.closed?).should be_true
      fixture.list_of_connections.count { |connection| connection.release_count == 1 }.should eq 10

      list_of_checked_out.last.release
      fixture.counts.should eq({10, 10})
      fixture.list_of_connections.select(&.closed?).should eq([list_of_checked_out.last])
    end

    it "stops counting a closed resource that does not tell the pool about its close" do
      pool = DB::Pool.new(DB::Pool::Options.new(initial_pool_size: 3, max_idle_pool_size: 1)) { PoolCloseSilentResource.new }
      closed_by_its_user, kept, over_the_limit = Array.new(3) { pool.checkout }

      closed_by_its_user.close
      pool.release(closed_by_its_user)
      pool.stats.open_connections.should eq 2
      pool.release(kept)
      pool.stats.open_connections.should eq 2
      pool.release(over_the_limit)
      pool.stats.open_connections.should eq 1

      over_the_limit.closed?.should be_true
      kept.closed?.should be_false
    end

    it "holds no lock while a released connection closes" do
      fixture = PoolCloseFixture.new(1)
      checked_out = fixture.pool.checkout
      locked = false
      fixture.list_of_connections.first.during_close = -> { fixture.pool.each_resource { }; locked = true; nil }

      fixture.pool.close
      checked_out.release

      locked.should be_true
      checked_out.closed?.should be_true
    end

    context "at the boundary: a release during the close, or after its user closed the connection" do
      it "closes a connection released during the close" do
        fixture = PoolCloseFixture.new(3)
        checked_out = fixture.pool.checkout
        fixture.list_of_connections[1].during_close = -> { checked_out.release }

        fixture.pool.close

        fixture.close_counts.should eq(Array.new(3, 1_u8))
        fixture.counts.should eq({0, 0})
      end

      it "closes a checked-out connection once when its user closes it before the release" do
        fixture = PoolCloseFixture.new(1)
        checked_out = fixture.pool.checkout
        fixture.pool.close

        checked_out.close
        checked_out.release

        fixture.close_counts.should eq([1_u8])
        fixture.counts.should eq({0, 0})
      end

      it "lets a checkout wait on when a pool that stays in use closes an older connection" do
        fixture = PoolCloseFixture.new(1, 1)
        older = fixture.pool.checkout
        fixture.pool.close
        newer = fixture.pool.checkout
        served = Channel(DB::Connection).new(1)
        spawn { served.send(fixture.pool.checkout) }
        sleep 50.milliseconds

        older.release
        # A send finds the checkout only while it still waits.
        availability = fixture.pool.@availability_channel
        still_waiting = select
        when availability.send(nil)
          true
        else
          false
        end
        still_waiting.should be_true

        newer.release
        next_served(served).should be(newer)
      end
    end

    context "just past the boundary: a connection that refuses to close" do
      it "keeps a connection that refuses to close on release, and closes it next time" do
        fixture = PoolCloseFixture.new(2)
        checked_out = fixture.pool.checkout
        refusing = fixture.list_of_connections.first
        checked_out.should be(refusing)
        refusing.refusal = DB::Error.new("still busy")

        fixture.pool.close
        fixture.counts.should eq({0, 0})
        expect_raises(DB::Error, "still busy") { checked_out.release }
        fixture.counts.should eq({1, 1})

        refusing.refusal = nil
        fixture.pool.close
        fixture.close_counts.should eq([2_u8, 1_u8])
        fixture.list_of_connections.all?(&.closed?).should be_true
        fixture.counts.should eq({0, 0})
      end
    end
  end
end

describe DB::Pool do
  describe "#build_resource" do
    it "lists a connection that no checkout asked for as idle, like those of a new pool" do
      fixture = PoolCloseFixture.new(2)
      fixture.counts.should eq({2, 2})

      fixture.pool.build_resource.should be(fixture.list_of_connections.last)
      fixture.counts.should eq({3, 3})
    end

    context "at the boundary: a checkout that opens the last connection the pool may have" do
      it "counts that connection as in use, and as idle after its release" do
        fixture = PoolCloseFixture.new(0, 1)

        checked_out = fixture.pool.checkout
        fixture.counts.should eq({1, 0})

        checked_out.release
        fixture.counts.should eq({1, 1})
      end

      it "counts a connection opened while a checkout is opening one as in use, not idle" do
        fixture = PoolCloseFixture.new(0)
        nested = false
        fixture.during_open = -> do
          unless nested
            nested = true
            fixture.pool.build_resource
          end
          nil
        end

        fixture.pool.checkout

        fixture.counts.should eq({2, 0})
      end
    end

    context "just past the boundary: a checkout that finds the pool full" do
      it "opens no connection and raises after the checkout timeout" do
        options = DB::Connection::Options.new
        opened = 0_u8
        pool = DB::Pool(DB::Connection).new(DB::Pool::Options.new(initial_pool_size: 1, max_pool_size: 1, checkout_timeout: 0.05)) do
          opened += 1
          PoolCloseConnection.new(options).as(DB::Connection)
        end
        pool.checkout

        expect_raises(DB::PoolTimeout) { pool.checkout }

        opened.should eq 1
      end
    end
  end

  describe "#delete" do
    it "forgets an idle connection that its user closes" do
      fixture = PoolCloseFixture.new(2)

      fixture.list_of_connections.first.close

      fixture.counts.should eq({1, 1})
    end

    context "at the boundary: a connection that went back into the pool" do
      it "forgets a connection that refused to close once its user closes it" do
        fixture = PoolCloseFixture.new(1)
        checked_out = fixture.pool.checkout
        refusing = fixture.list_of_connections.first
        refusing.refusal = DB::Error.new("still busy")
        fixture.pool.close
        expect_raises(DB::Error, "still busy") { checked_out.release }
        fixture.counts.should eq({1, 1})

        refusing.refusal = nil
        refusing.close

        fixture.counts.should eq({0, 0})
      end
    end

    context "just past the boundary: a connection that left the pool" do
      it "keeps the pool's new connection when one from before the close is closed by its user" do
        fixture = PoolCloseFixture.new(1)
        before_the_close = fixture.pool.checkout
        fixture.pool.close
        after_the_close = fixture.pool.checkout

        before_the_close.close

        fixture.counts.should eq({1, 0})
        after_the_close.release
        before_the_close.release
        fixture.counts.should eq({1, 1})
        after_the_close.closed?.should be_false
      end

      it "leaves the lists alone for a connection that Grant took off them" do
        fixture = PoolCloseFixture.new(1)
        connection = fixture.list_of_connections.first
        connection.grant_out_of_pool = true

        fixture.pool.delete(connection)

        fixture.counts.should eq({1, 1})
      end
    end
  end

  describe "#retire" do
    it "keeps idle connections until the close, and closes one released before it" do
      fixture = PoolCloseFixture.new(2)
      checked_out = fixture.pool.checkout

      fixture.pool.retire
      fixture.close_counts.should eq([0_u8, 0_u8])
      checked_out.release
      fixture.close_counts.should eq([1_u8, 0_u8])
      fixture.counts.should eq({1, 1})
      fixture.list_of_connections.map(&.grant_out_of_pool?).should eq([true, false])

      fixture.pool.close
      fixture.close_counts.should eq([1_u8, 1_u8])
      fixture.counts.should eq({0, 0})
      fixture.list_of_connections.map(&.grant_out_of_pool?).should eq([true, true])
    end

    it "closes a connection opened after the close when it is released" do
      fixture = PoolCloseFixture.new(1)
      fixture.pool.retire
      fixture.pool.close

      late = fixture.pool.checkout
      late.closed?.should be_false
      fixture.counts.should eq({1, 0})
      late.release

      fixture.close_counts.should eq([1_u8, 1_u8])
      fixture.counts.should eq({0, 0})
    end

    context "at the boundary: a connection being opened, or checkouts waiting, during the close" do
      it "closes a connection that was being opened during the close when it is released" do
        fixture = PoolCloseFixture.new(0)
        fixture.during_open = -> { fixture.pool.retire; fixture.pool.close; nil }

        late = fixture.pool.checkout
        late.closed?.should be_false
        late.release

        fixture.close_counts.should eq([1_u8])
        fixture.counts.should eq({0, 0})
      end

      {1, 2}.each do |max_open|
        it "serves 5 checkouts that wait for a pool limited to #{max_open}, and closes each connection on release" do
          fixture = PoolCloseFixture.new(max_open, max_open)
          list_of_checked_out = Array.new(max_open) { fixture.pool.checkout }
          served = Channel(DB::Connection).new(5)
          5.times { spawn { served.send(fixture.pool.checkout) } }
          sleep 50.milliseconds

          fixture.pool.retire
          fixture.pool.close

          list_of_served = [] of DB::Connection
          5.times do
            connection = next_served(served)
            fail "a waiting checkout got no connection" unless connection
            connection.closed?.should be_false
            fixture.pool.stats.open_connections.should be <= max_open
            list_of_served << connection
            connection.release
            connection.closed?.should be_true
          end

          list_of_served.uniq.size.should eq 5
          (list_of_served & list_of_checked_out).should be_empty
          fixture.counts.should eq({0, 0})
          list_of_checked_out.each(&.release)
          fixture.close_counts.should eq(Array.new(5 + max_open, 1_u8))
          fixture.counts.should eq({0, 0})
        end
      end
    end

    context "just past the boundary: a connection that refuses to close" do
      it "serves the next waiting checkout also when closing a released connection raises" do
        fixture = PoolCloseFixture.new(1, 1)
        checked_out = fixture.pool.checkout
        served = Channel(DB::Connection).new(2)
        2.times { spawn { served.send(fixture.pool.checkout) } }
        sleep 50.milliseconds
        fixture.pool.retire
        fixture.pool.close
        next_served(served).should be(fixture.list_of_connections[1])
        refusing = fixture.list_of_connections[1]
        refusing.refusal = DB::Error.new("still busy")

        expect_raises(DB::Error, "still busy") { refusing.release }

        next_served(served).should be(refusing)
        refusing.refusal = nil
        refusing.release
        checked_out.release
        fixture.list_of_connections.all?(&.closed?).should be_true
        fixture.counts.should eq({0, 0})
      end
    end
  end
end

describe "closing the pool of a database connection" do
  after_each { Grant::ConnectionRegistry.clear_all }
  after_all { C02Support.cleanup }

  describe "#disconnect!" do
    it "disconnect! leaves the adapter ready: the next call opens a new pool, which keeps its connection" do
      adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", 1))
      retired = adapter.database.pool
      adapter.disconnect!

      adapter.open(&.scalar("SELECT 1")).should eq 1

      adapter.database.pool.should_not be(retired)
      stats = adapter.database.pool.stats
      {stats.open_connections, stats.idle_connections}.should eq({1, 1})
    ensure
      adapter.try(&.disconnect!)
    end

    {0, 1, 2, 4, 5}.each do |open|
      it "disconnect! closes #{open} idle database connections" do
        adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", open))
        list_of_connections = idle_connections(adapter)
        list_of_connections.size.should eq open

        adapter.disconnect!

        list_of_connections.count(&.closed?).should eq open
        adapter.connected?.should be_false
      end
    end

    context "at the boundary: every connection in use" do
      it "disconnect! lets statements on 2 connections in use finish, then closes both" do
        adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", 2))
        retired = adapter.database.pool
        list_of_connections = idle_connections(adapter)

        adapter.open do |outer|
          adapter.open do |inner|
            {retired.stats.open_connections, retired.stats.idle_connections}.should eq({2, 0})
            adapter.disconnect!
            list_of_connections.map(&.closed?).should eq([false, false])
            {outer.scalar("SELECT 1"), inner.scalar("SELECT 2")}.should eq({1, 2})
          end
        end

        list_of_connections.map(&.closed?).should eq([true, true])
        {retired.stats.open_connections, retired.stats.idle_connections}.should eq({0, 0})
        adapter.open(&.scalar("SELECT 1")).should eq 1
      ensure
        adapter.try(&.disconnect!)
      end

      it "disconnect! lets a result that is being read finish" do
        adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", 1))
        reading = idle_connections(adapter).first

        adapter.open do |_|
          adapter.pool_stat.busy.should eq 1
          result = reading.query("SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3")
          result.move_next.should be_true
          adapter.disconnect!
          reading.closed?.should be_false
          rows_after_the_close = 0_u8
          while result.move_next
            rows_after_the_close += 1
          end
          rows_after_the_close.should eq 2
          result.close
        end

        reading.closed?.should be_true
      ensure
        adapter.try(&.disconnect!)
      end

      it "disconnect! lets an open transaction commit" do
        adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", 1))
        adapter.open(&.exec("DROP TABLE IF EXISTS pool_close_rows"))
        adapter.open(&.exec("CREATE TABLE pool_close_rows (id INTEGER)"))
        writing = idle_connections(adapter).first

        adapter.open do |_|
          adapter.pool_stat.busy.should eq 1
          writing.transaction do
            writing.exec("INSERT INTO pool_close_rows (id) VALUES (1)")
            adapter.disconnect!
            writing.exec("INSERT INTO pool_close_rows (id) VALUES (2)")
          end
        end

        adapter.open(&.scalar("SELECT COUNT(*) FROM pool_close_rows")).should eq 2
      ensure
        adapter.try(&.open(&.exec("DROP TABLE IF EXISTS pool_close_rows")))
        adapter.try(&.disconnect!)
      end
    end

    context "just past the boundary: more calls than connections" do
      {false, true}.each do |in_a_transaction|
        it "disconnect! serves 2 #{in_a_transaction ? "transactions" : "statements"} that wait for a pool of 1, and closes their connections" do
          adapter = C02Support.adapter_class.new("pool_close:primary", "#{pool_close_url("pool_close", 1)}&max_pool_size=1")
          retired = adapter.database.pool
          served = Channel(DB::Connection).new(2)
          go_on = Channel(Nil).new(2)
          finished = Channel(Nil).new(2)

          adapter.open do |_|
            2.times do
              spawn do
                run_on_a_connection(adapter, in_a_transaction) do |connection|
                  connection.scalar("SELECT 1")
                  served.send(connection)
                  go_on.receive
                end
                finished.send(nil)
              end
            end
            sleep 50.milliseconds
            adapter.disconnect!

            list_of_served = [] of DB::Connection
            2.times do
              connection = next_served(served)
              fail "a waiting call got no connection" unless connection
              connection.closed?.should be_false
              {retired.stats.open_connections, retired.stats.idle_connections}.should eq({1, 0})
              list_of_served << connection
              go_on.send(nil)
              finished.receive
              connection.closed?.should be_true
            end
            list_of_served.uniq.size.should eq 2
          end

          {retired.stats.open_connections, retired.stats.idle_connections}.should eq({0, 0})
          adapter.connected?.should be_false
        ensure
          adapter.try(&.disconnect!)
        end
      end
    end
  end

  describe "with the database under test" do
    it "reconnect! closes every connection of the old pool" do
      adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", 4))
      list_of_connections = idle_connections(adapter)

      adapter.reconnect!

      list_of_connections.count(&.closed?).should eq 4
      adapter.connected?.should be_true
    ensure
      adapter.try(&.disconnect!)
    end

    it "replacing a registered connection closes every connection of the old one" do
      _, list_of_connections = establish_with_four("pool_close")
      establish_with_four("pool_close")
      list_of_connections.count(&.closed?).should eq 4
    end

    it "remove_connection closes every connection" do
      _, list_of_connections = establish_with_four("pool_close")
      Grant::ConnectionRegistry.remove_connection("pool_close", :writing).should be_true
      list_of_connections.count(&.closed?).should eq 4
    end

    it "disconnect_all! closes every connection of every pool" do
      _, list_of_writer_connections = establish_with_four("pool_close")
      _, list_of_reader_connections = establish_with_four("pool_close", :reading)
      Grant::ConnectionRegistry.disconnect_all!
      list_of_writer_connections.count(&.closed?).should eq 4
      list_of_reader_connections.count(&.closed?).should eq 4
    end

    it "clear_all closes every connection of every pool" do
      _, list_of_writer_connections = establish_with_four("pool_close")
      _, list_of_reader_connections = establish_with_four("pool_close", :reading)
      Grant::ConnectionRegistry.clear_all
      list_of_writer_connections.count(&.closed?).should eq 4
      list_of_reader_connections.count(&.closed?).should eq 4
    end

    it "closing a DB::Database the app opened itself closes every connection" do
      database = DB.open(pool_close_url("pool_close", 4))
      list_of_connections = [] of DB::Connection
      database.pool.each_resource { |connection| list_of_connections << connection }
      list_of_connections.size.should eq 4

      database.close

      list_of_connections.count(&.closed?).should eq 4
    end

    {% if %w[pg mysql].includes?(env("CURRENT_ADAPTER") || "sqlite") %}
      it "the server ends the sessions of idle connections, and the others after their release" do
        adapter = C02Support.adapter_class.new("pool_close:primary", pool_close_url("pool_close", 4))
        observer = C02Support.adapter_class.new("pool_close_observer:primary", pool_close_url("pool_close", 1))
        # Database#checkout, because one taken from the pool itself goes back
        # after its first query.
        database = adapter.database
        list_of_connections = Array.new(4) { database.checkout }
        session_ids = list_of_connections.map { |connection| session_id(connection) }
        list_of_connections.pop(2).each(&.release)
        live_sessions(observer, session_ids).should eq 4

        adapter.disconnect!
        wait_for_live_sessions(observer, session_ids, 2_u8)

        list_of_connections.each(&.scalar("SELECT 1").should(eq(1)))
        list_of_connections.each(&.release)
        wait_for_live_sessions(observer, session_ids, 0_u8)
      ensure
        adapter.try(&.disconnect!)
        observer.try(&.disconnect!)
      end

      it "the server ends the session of a call that waited for the closed pool" do
        adapter = C02Support.adapter_class.new("pool_close:primary", "#{pool_close_url("pool_close", 1)}&max_pool_size=1")
        observer = C02Support.adapter_class.new("pool_close_observer:primary", pool_close_url("pool_close", 1))
        waited = Channel(Int64).new(1)

        adapter.open do |_|
          spawn { adapter.open { |connection| waited.send(session_id(connection)) if connection.is_a?(DB::Connection) } }
          sleep 50.milliseconds
          adapter.disconnect!
          select
          when session = waited.receive
            wait_for_live_sessions(observer, [session], 0_u8)
          when timeout(1.second)
            fail "the waiting call got no connection"
          end
        end
      ensure
        adapter.try(&.disconnect!)
        observer.try(&.disconnect!)
      end
    {% else %}
      it "keeps a SQLite connection with an open statement in the pool, and closes the other three" do
        database = DB.open(pool_close_url("pool_close", 4))
        list_of_connections = [] of DB::Connection
        database.pool.each_resource { |connection| list_of_connections << connection }
        busy = list_of_connections[1]
        statement = busy.build_prepared_statement("SELECT 1")

        expect_raises(Exception) { database.close }
        list_of_connections.reject(&.closed?).should eq([busy])
        database.pool.stats.open_connections.should eq 1

        statement.close
        database.close
        busy.closed?.should be_true
        database.pool.stats.open_connections.should eq 0
      end
    {% end %}
  end
end
