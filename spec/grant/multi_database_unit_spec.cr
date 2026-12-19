require "../spec_helper"

# A connection spec for the SQLite file pool.db, with the given pool options.
private def pool_spec(url : String = "sqlite3:./pool.db", **options) : Grant::ConnectionRegistry::ConnectionSpec
  Grant::ConnectionRegistry::ConnectionSpec.new(
    **options, database: "test", adapter_class: Grant::Adapter::Sqlite, role: :primary, url: url)
end

# An in-memory SQLite adapter named *name*, for a replica entry.
private def replica_adapter(name : String) : Grant::Adapter::Sqlite
  Grant::Adapter::Sqlite.new(name: name, url: "sqlite3::memory:")
end

# Test models outside of describe blocks to avoid compilation errors
class TestMultiDbModel < Grant::Base
  connects_to database: "test"
  table test_records
  column id : Int64, primary: true
  column name : String
end

describe "Multi-Database Unit Tests" do
  describe "ConnectionSpec" do
    it "stores all configuration values" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test_db",
        adapter_class: Grant::Adapter::Sqlite,
        url: "sqlite3://test.db",
        role: :primary,
        shard: :us_east,
        pool_size: 30,
        initial_pool_size: 5,
        checkout_timeout: 10.seconds,
        retry_attempts: 5,
        retry_delay: 0.5.seconds,
        health_check_interval: 60.seconds,
        health_check_timeout: 10.seconds
      )

      spec.database.should eq("test_db")
      spec.role.should eq(:primary)
      spec.shard.should eq(:us_east)
      spec.pool_size.should eq(30)
      spec.initial_pool_size.should eq(5)
      spec.checkout_timeout.should eq(10.seconds)
      spec.retry_attempts.should eq(5)
      spec.retry_delay.should eq(0.5.seconds)
      spec.health_check_interval.should eq(60.seconds)
      spec.health_check_timeout.should eq(10.seconds)
    end

    it "generates correct connection key" do
      spec1 = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "mydb",
        adapter_class: Grant::Adapter::Sqlite,
        url: "sqlite3://test.db",
        role: :reading
      )
      spec1.connection_key.should eq("mydb:reading")

      spec2 = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "mydb",
        adapter_class: Grant::Adapter::Sqlite,
        url: "sqlite3://test.db",
        role: :writing,
        shard: :us_west
      )
      spec2.connection_key.should eq("mydb:writing:us_west")
    end

    it "builds pool URL with parameters" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test",
        adapter_class: Grant::Adapter::Sqlite,
        url: "sqlite3://test.db?foo=bar",
        role: :primary,
        pool_size: 15,
        checkout_timeout: 7.seconds
      )

      url = spec.build_pool_url
      url.should contain("foo=bar")
      url.should contain("max_pool_size=15")
      url.should contain("checkout_timeout=7")
    end
  end

  describe "pool settings in the connection URL" do
    it "keeps pool parameters the URL gives when establish_connection gives none" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test", adapter_class: Grant::Adapter::Sqlite, role: :primary,
        url: "sqlite3:./pool.db?max_pool_size=4&checkout_timeout=9.0&retry_attempts=3"
      )

      params = URI.parse(spec.build_pool_url).query_params
      params["max_pool_size"].should eq("4")
      params["initial_pool_size"].should eq("2")
      params["checkout_timeout"].should eq("9.0")
      params["retry_attempts"].should eq("3")
      params["retry_delay"].should eq("0.2")
    end

    it "lets a setting given to establish_connection replace the URL's" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test", adapter_class: Grant::Adapter::Sqlite, role: :primary,
        url: "sqlite3:./pool.db?max_pool_size=4&retry_attempts=3",
        pool_size: 6, retry_attempts: 5
      )

      params = URI.parse(spec.build_pool_url).query_params
      params["max_pool_size"].should eq("6")
      params["retry_attempts"].should eq("5")
    end

    it "uses Grant's defaults when neither the URL nor the caller gives a setting" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test", adapter_class: Grant::Adapter::Sqlite, role: :primary,
        url: "sqlite3:./pool.db"
      )

      params = URI.parse(spec.build_pool_url).query_params
      params["max_pool_size"].should eq("25")
      params["initial_pool_size"].should eq("2")
      spec.pool_size.should eq(25)
    end

    it "caps the initial pool at the URL's pool size" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test", adapter_class: Grant::Adapter::Sqlite, role: :primary,
        url: "sqlite3:./pool.db?max_pool_size=1"
      )

      URI.parse(spec.build_pool_url).query_params["initial_pool_size"].should eq("1")
    end

    it "treats a setting assigned after registration as given" do
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        database: "test", adapter_class: Grant::Adapter::Sqlite, role: :primary,
        url: "sqlite3:./pool.db?max_pool_size=4"
      )
      spec.pool_size = 9

      URI.parse(spec.build_pool_url).query_params["max_pool_size"].should eq("9")
    end

    it "keeps the URL's pool size for a connection registered with Grant::Connections <<" do
      Grant::Connections << Grant::Adapter::Sqlite.new(name: "url_pool_precedence", url: "sqlite3:./url_pool_precedence.db?max_pool_size=3")
      registered = Grant::ConnectionRegistry.connection_spec("url_pool_precedence", :primary)
      registered.should_not be_nil
      if registered
        URI.parse(registered.build_pool_url).query_params["max_pool_size"].should eq("3")
      end
    end
  end

  describe "ReplicaLagTracker" do
    it "tracks write operations" do
      tracker = Grant::ConnectionManagement::ReplicaLagTracker.new

      # Initially, enough time has passed to use replica
      tracker.can_use_replica?(1.second).should be_true

      # After a write, cannot use replica
      tracker.mark_write
      tracker.can_use_replica?(2.seconds).should be_false

      # Once the last write is older than the wait period, can use replica
      tracker.last_write_time = Time.instant - 3.seconds
      tracker.can_use_replica?(2.seconds).should be_true
    end

    it "implements sticky sessions" do
      tracker = Grant::ConnectionManagement::ReplicaLagTracker.new

      # Stick to primary for an hour
      tracker.stick_to_primary(1.hour)

      # Cannot use replica during sticky period, even with no recent writes
      tracker.can_use_replica?(0.seconds).should be_false

      # Once the window has ended, can use replica
      tracker.sticky_until = Time.instant - 1.second
      tracker.can_use_replica?(0.seconds).should be_true
    end
  end

  describe "Load Balancing Strategies" do
    it "round-robin cycles through indices" do
      strategy = Grant::RoundRobinStrategy.new

      # Should cycle 0, 1, 2, 0, 1, 2...
      strategy.next_index(3).should eq(0)
      strategy.next_index(3).should eq(1)
      strategy.next_index(3).should eq(2)
      strategy.next_index(3).should eq(0)
      strategy.next_index(3).should eq(1)
    end

    it "random strategy returns valid indices" do
      strategy = Grant::RandomStrategy.new

      100.times do
        index = strategy.next_index(5)
        index.should be >= 0
        index.should be < 5
      end
    end

    describe "replica weight" do
      it "keeps a typical weight of 3" do
        Grant::ReplicaEntry.new(replica_adapter("replica_weight_three"), weight: 3).weight.should eq(3)
      end

      context "at the boundary: 1 and Int32::MAX" do
        it "keeps both" do
          {1, Int32::MAX}.each do |given|
            Grant::ReplicaEntry.new(replica_adapter("replica_weight_edges"), weight: given).weight.should eq(given)
          end
        end
      end

      context "just past the boundary: 0, -5 and Int32::MIN, raised to 1" do
        it "raises each to 1" do
          {0, -5, Int32::MIN}.each do |given|
            entry = Grant::ReplicaEntry.new(replica_adapter("replica_weight_low"), weight: given)
            entry.weight.should_not eq(given)
            entry.weight.should eq(1)
          end
        end
      end
    end

    it "least connections strategy tracks connections" do
      strategy = Grant::LeastConnectionsStrategy.new

      # Initially all have 0 connections, should return first
      strategy.next_index(3).should eq(0)

      # Now index 0 has 1 connection, should return 1
      strategy.next_index(3).should eq(1)

      # Now 0 and 1 have 1 connection each, should return 2
      strategy.next_index(3).should eq(2)

      # Release connection from index 0
      strategy.release_connection(0)

      # Should return 0 again (now has 0 connections)
      strategy.next_index(3).should eq(0)
    end
  end

  describe "ConnectionRegistry with establish_connections" do
    after_each do
      Grant::ConnectionRegistry.clear_all
    end

    it "parses pool configuration from Hash" do
      config = {
        "test_db" => {
          adapter: Grant::Adapter::Sqlite,
          url:     "sqlite3://test.db",
          pool:    {
            max_pool_size:    15,
            checkout_timeout: 8.seconds,
          },
        },
      }

      Grant::ConnectionRegistry.establish_connections(config)

      # Verify connection was established
      Grant::ConnectionRegistry.connection_exists?("test_db", :primary).should be_true
    end

    it "establishes writer and reader connections" do
      config = {
        "multi_db" => {
          adapter: Grant::Adapter::Sqlite,
          writer:  "sqlite3://writer.db",
          reader:  "sqlite3://reader.db",
        },
      }

      Grant::ConnectionRegistry.establish_connections(config)

      Grant::ConnectionRegistry.connection_exists?("multi_db", :writing).should be_true
      Grant::ConnectionRegistry.connection_exists?("multi_db", :reading).should be_true
    end
  end

  describe "System Health" do
    after_each do
      Grant::ConnectionRegistry.clear_all
      Grant::HealthMonitorRegistry.clear
    end

    it "reports connection health status" do
      Grant::ConnectionRegistry.clear_all
      Grant::HealthMonitorRegistry.clear

      Grant::ConnectionRegistry.establish_connection(
        database: "health_test",
        adapter: Grant::Adapter::Sqlite,
        url: "sqlite3::memory:",
        role: :primary
      )

      status = Grant::ConnectionRegistry.health_status
      status.size.should eq(1)
      status[0][:database].should eq("health_test")
      status[0][:role].should eq(:primary)
      status[0][:healthy].should be_true
    end
  end
end

describe Grant::WeightedStrategy do
  describe "#pick" do
    it "sends two reads to a replica of weight 2 for each one to a replica of weight 1" do
      light = Grant::ReplicaEntry.new(replica_adapter("pick_light"), weight: 1)
      heavy = Grant::ReplicaEntry.new(replica_adapter("pick_heavy"), weight: 2)
      strategy = Grant::WeightedStrategy.new
      picks = Array.new(6) { strategy.pick([light, heavy]).try(&.key) }
      picks.count("pick_light").should eq(2)
      picks.count("pick_heavy").should eq(4)
    end

    context "at the boundary: one replica, and two replicas of weight Int32::MAX" do
      it "always picks the only replica" do
        only = Grant::ReplicaEntry.new(replica_adapter("pick_only"))
        strategy = Grant::WeightedStrategy.new
        Array.new(3) { strategy.pick([only]).try(&.key) }.should eq(["pick_only", "pick_only", "pick_only"])
      end

      it "chooses between two replicas of weight Int32::MAX without overflowing, at the slot where one ends" do
        first = Grant::ReplicaEntry.new(replica_adapter("pick_max_a"), weight: Int32::MAX)
        second = Grant::ReplicaEntry.new(replica_adapter("pick_max_b"), weight: Int32::MAX)
        strategy = Grant::WeightedStrategy.new

        strategy.pick([first, second]).try(&.key).should eq("pick_max_a")
        # Slot Int32::MAX - 1 is the first replica's last; slot Int32::MAX is the second's first.
        strategy.@cursor.set(Int32::MAX.to_i64 - 2)
        strategy.pick([first, second]).try(&.key).should eq("pick_max_a")
        strategy.pick([first, second]).try(&.key).should eq("pick_max_b")
      end
    end

    context "just past the boundary: no replicas, and a replica of weight 0" do
      it "picks nothing from an empty list" do
        Grant::WeightedStrategy.new.pick([] of Grant::ReplicaEntry).should be_nil
      end

      it "sends a replica of weight 0 the reads of weight 1" do
        light = Grant::ReplicaEntry.new(replica_adapter("pick_zero"), weight: 0)
        heavy = Grant::ReplicaEntry.new(replica_adapter("pick_two"), weight: 2)
        strategy = Grant::WeightedStrategy.new
        picks = Array.new(6) { strategy.pick([light, heavy]).try(&.key) }
        picks.count("pick_zero").should eq(2)
        picks.count("pick_two").should eq(4)
      end
    end
  end
end

describe Grant::ConnectionRegistry::ConnectionSpec do
  describe "#pool_size=" do
    it "writes a typical pool of 10 into the URL" do
      URI.parse(pool_spec(pool_size: 10).build_pool_url).query_params["max_pool_size"].should eq("10")
    end

    context "at the boundary: 1 and Int32::MAX" do
      it "writes both as given, from the constructor and from the setter" do
        {1, Int32::MAX}.each do |size|
          URI.parse(pool_spec(pool_size: size).build_pool_url).query_params["max_pool_size"].should eq(size.to_s)
          spec = pool_spec
          spec.pool_size = size
          spec.pool_size.should eq(size)
        end
      end
    end

    context "just past the boundary: 0, -1 and Int32::MIN" do
      it "refuses each with its value in the message" do
        {0, -1, Int32::MIN}.each do |size|
          expect_raises(ArgumentError, /\Apool_size must be at least 1 \(got #{size}\)\z/) { pool_spec(pool_size: size) }
        end
      end

      it "keeps the pool size set before when an assignment is refused" do
        spec = pool_spec(pool_size: 4)
        expect_raises(ArgumentError, /\Apool_size must be at least 1 \(got 0\)\z/) { spec.pool_size = 0 }
        spec.pool_size.should eq(4)
        URI.parse(spec.build_pool_url).query_params["max_pool_size"].should eq("4")
      end
    end
  end

  describe "#initial_pool_size=" do
    it "writes a typical 2 connections opened up front into the URL" do
      URI.parse(pool_spec(pool_size: 10, initial_pool_size: 2).build_pool_url).query_params["initial_pool_size"].should eq("2")
    end

    context "at the boundary: 0 and the pool size" do
      it "writes an initial pool of 0 and one equal to the pool size as given" do
        URI.parse(pool_spec(pool_size: 3, initial_pool_size: 0).build_pool_url).query_params["initial_pool_size"].should eq("0")
        URI.parse(pool_spec(pool_size: 3, initial_pool_size: 3).build_pool_url).query_params["initial_pool_size"].should eq("3")
      end
    end

    context "just past the boundary: -1, Int32::MIN, and one above the pool size" do
      it "refuses a negative initial pool with its value in the message, keeping the count set before" do
        {-1, Int32::MIN}.each do |size|
          expect_raises(ArgumentError, /\Ainitial_pool_size must not be negative \(got #{size}\)\z/) { pool_spec(initial_pool_size: size) }
        end
        spec = pool_spec(initial_pool_size: 2)
        expect_raises(ArgumentError, /\Ainitial_pool_size must not be negative \(got -1\)\z/) { spec.initial_pool_size = -1 }
        spec.initial_pool_size.should eq(2)
      end

      it "cuts an initial pool one above the pool size down to it in the URL, keeping the setting as given" do
        one_past = pool_spec(pool_size: 3, initial_pool_size: 4)
        written = URI.parse(one_past.build_pool_url).query_params["initial_pool_size"]
        written.should_not eq("4")
        written.should eq("3")
        one_past.initial_pool_size.should eq(4)
      end
    end
  end

  describe "#statement_limit=" do
    it "leaves the statement cache on for the default limit of 1000" do
      pool_spec.statement_limit.should eq(1000)
      URI.parse(pool_spec.build_pool_url).query_params["prepared_statements_cache"]?.should be_nil
    end

    context "at the boundary: 0, 1 and Int32::MAX" do
      it "turns the statement cache off at 0 and leaves it on from 1" do
        {0 => "false", 1 => nil, Int32::MAX => nil}.each do |limit, cache|
          URI.parse(pool_spec(statement_limit: limit).build_pool_url).query_params["prepared_statements_cache"]?.should eq(cache)
        end
      end
    end

    context "just past the boundary: -1 and Int32::MIN" do
      it "refuses each with its value in the message" do
        {-1, Int32::MIN}.each do |limit|
          expect_raises(ArgumentError, /\Astatement_limit must not be negative \(got #{limit}\)\z/) { pool_spec(statement_limit: limit) }
        end
      end

      it "keeps the limit set before when an assignment is refused" do
        spec = pool_spec(statement_limit: 0)
        expect_raises(ArgumentError, /\Astatement_limit must not be negative \(got -1\)\z/) { spec.statement_limit = -1 }
        spec.statement_limit.should eq(0)
        URI.parse(spec.build_pool_url).query_params["prepared_statements_cache"]?.should eq("false")
      end
    end
  end

  describe "#build_pool_url" do
    it "writes Grant's default pool of 25 when neither the caller nor the URL gives one" do
      URI.parse(pool_spec.build_pool_url).query_params["max_pool_size"].should eq("25")
    end

    context "at the boundary: a URL size of 0 or 1, and an in-memory SQLite database" do
      it "keeps a whole number the URL writes, 0 included, since the URL is crystal-db's own" do
        {"0", "1"}.each do |written|
          URI.parse(pool_spec(url: "sqlite3:./pool.db?max_pool_size=#{written}").build_pool_url).query_params["max_pool_size"].should eq(written)
        end
      end

      it "gives an in-memory SQLite database a pool of exactly one connection" do
        params = URI.parse(pool_spec(url: "sqlite3::memory:", pool_size: 10, initial_pool_size: 5, max_idle_pool_size: 5).build_pool_url).query_params
        params["max_pool_size"].should eq("1")
        params["initial_pool_size"].should eq("1")
        params["max_idle_pool_size"].should eq("1")
      end
    end

    context "just past the boundary: a URL size that is not a whole number" do
      it "falls back to the default of 25 for abc, 2.5 and empty text" do
        {"abc", "2.5", ""}.each do |written|
          chosen = URI.parse(pool_spec(url: "sqlite3:./pool.db?max_pool_size=#{written}").build_pool_url).query_params["max_pool_size"]
          chosen.should_not eq(written)
          chosen.should eq("25")
        end
      end
    end
  end
end
