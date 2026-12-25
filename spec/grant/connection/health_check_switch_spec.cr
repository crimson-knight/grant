require "../../spec_helper"

# Counts the background probes (`ping`) and the reaper's sweeps it receives, and
# can be told to fail its probes.
class HealthSwitchProbeAdapter < Grant::Adapter::Sqlite
  @probes = Atomic(UInt32).new(0_u32)
  @sweeps = Atomic(UInt32).new(0_u32)
  @failing = Atomic(Bool).new(false)

  def probes : UInt32
    @probes.get
  end

  def sweeps : UInt32
    @sweeps.get
  end

  def failing=(failing : Bool) : Bool
    @failing.set(failing)
    failing
  end

  def ping : Nil
    @probes.add(1_u32)
    raise IO::Error.new("connection refused") if @failing.get
  end

  def close_idle_connections(keep : Int32 = 0) : Int32
    @sweeps.add(1_u32)
    super
  end
end

# A monitor whose connection switch can be turned, so one monitor goes through
# off and on. In an app the switch is fixed when the connection is established.
class HealthSwitchMonitor < Grant::HealthMonitor
  def health_check=(enabled : Bool) : Bool
    @config.health_check = enabled
  end
end

class HealthSwitchRecord < Grant::Base
  connects_to database: "switch_model"
  table health_switch_records
  column id : Int64, primary: true
end

private MEMORY_URL = "sqlite3::memory:"

private def wait_until_switch(timeout : Time::Span = 5.seconds, &) : Nil
  deadline = Time.instant + timeout
  until yield
    break if Time.instant > deadline
    sleep 10.milliseconds
  end
end

private def switch_monitor(database : String, role : Symbol = :primary, replica_index : Int32 = 0) : Grant::HealthMonitor
  key = Grant::ConnectionRegistry.key_for(database, role, nil, replica_index)
  Grant::HealthMonitorRegistry.get(key) || fail("no health monitor is registered under #{key.inspect}")
end

private def switch_connection(database : String, role : Symbol = :primary) : Grant::ConnectionRegistry::ConnectionSpec
  Grant::ConnectionRegistry.connection_spec(database, role) ||
    fail("no connection is registered under \"#{database}:#{role}\"")
end

private def switch_adapter(database : String, role : Symbol = :primary) : HealthSwitchProbeAdapter
  adapter = Grant::ConnectionRegistry.get_adapter(database, role)
  adapter.as?(HealthSwitchProbeAdapter) ||
    fail("the adapter under \"#{database}:#{role}\" is a #{adapter.class}, not a HealthSwitchProbeAdapter")
end

private def switch_monitor_under_test(health_check : Bool, interval : Time::Span) : {HealthSwitchMonitor, HealthSwitchProbeAdapter}
  adapter = HealthSwitchProbeAdapter.new("switch_direct:primary", MEMORY_URL)
  spec = Grant::ConnectionRegistry::ConnectionSpec.new(
    "switch_direct", HealthSwitchProbeAdapter, MEMORY_URL, :primary,
    health_check_interval: interval, health_check: health_check)
  {HealthSwitchMonitor.new(adapter, spec), adapter}
end

private def establish_switch(database : String, **options) : Nil
  Grant::ConnectionRegistry.establish_connection(
    **options, database: database, adapter: HealthSwitchProbeAdapter, health_check_interval: 10.milliseconds)
end

# Registers *settings* next to a valid entry and then alone, and expects the
# error to name the field, with no entry and no monitor registered. Alone, the
# compiler knows only the wrong type of the value.
private def expect_refused(message : String, settings : NamedTuple) : Nil
  expect_raises(Grant::DatabaseConfigurationError, "Database \"switch_refused\": #{message}") do
    Grant::ConnectionRegistry.establish_connections({
      "switch_valid"   => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL},
      "switch_refused" => settings,
    })
  end
  expect_raises(Grant::DatabaseConfigurationError, "Database \"switch_refused\": #{message}") do
    Grant::ConnectionRegistry.establish_connections({"switch_refused" => settings})
  end
  Grant::ConnectionRegistry.databases.should be_empty
  Grant::HealthMonitorRegistry.status.should be_empty
end

private def expect_refused_check(message : String, health_check) : Nil
  expect_refused(message, {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: health_check})
end

private def expect_refused_pool(message : String, pool) : Nil
  expect_refused(message, {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, pool: pool})
end

private def restore_health_switches : Nil
  Grant::ConnectionRegistry.clear_all
  Grant::HealthMonitor.test_mode = true
  Grant.settings.health_checks_enabled = true
end

private def turn_test_mode_off : Nil
  Grant::ConnectionRegistry.clear_all
  Grant::HealthMonitor.test_mode = false
end

describe Grant::Settings do
  before_each { turn_test_mode_off }
  after_each { restore_health_switches }

  describe "#health_checks_enabled?" do
    it "is true on fresh settings" do
      Grant::Settings.new.health_checks_enabled?.should be_true
    end

    context "at the boundary" do
      it "false turns off background probes and keeps verify! working" do
        Grant.settings.health_checks_enabled = false
        establish_switch("switch_global_off", url: MEMORY_URL)
        adapter = switch_adapter("switch_global_off")

        switch_monitor("switch_global_off").monitoring?.should be_false
        sleep 50.milliseconds
        adapter.probes.should eq 0_u32

        Grant::ConnectionRegistry.verify!("switch_global_off", :primary)
        adapter.probes.should eq 1_u32
      end

      it "false keeps the pool reaper running" do
        Grant.settings.health_checks_enabled = false
        establish_switch("switch_reaper", url: MEMORY_URL, idle_timeout: 5.milliseconds, reaping_frequency: 10.milliseconds)
        adapter = switch_adapter("switch_reaper")

        switch_monitor("switch_reaper").monitoring?.should be_false
        wait_until_switch { adapter.sweeps >= 1 }
        adapter.sweeps.should be >= 1_u32
        adapter.probes.should eq 0_u32
      end

      it "false reaches database.yml connections and Grant::Connections" do
        Grant.settings.health_checks_enabled = false
        yaml = "test:\n  switch_yaml:\n    url: \"#{MEMORY_URL}\"\n"
        Grant::DatabaseConfigurations.parse(yaml, "test", ->(_key : String) { nil.as(String?) }).establish_connections
        Grant::Connections << HealthSwitchProbeAdapter.new("switch_legacy", MEMORY_URL)
        Grant::Connections << {name: "switch_legacy_pair", reader: "sqlite3::memory:?reader=1", writer: MEMORY_URL,
                               adapter_type: HealthSwitchProbeAdapter.as(Grant::Adapter::Base.class)}

        switch_monitor("switch_yaml", :writing).monitoring?.should be_false
        switch_monitor("switch_legacy").monitoring?.should be_false
        switch_monitor("switch_legacy_pair", :writing).monitoring?.should be_false
        switch_monitor("switch_legacy_pair", :reading).monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "false wins over health_check: true" do
        Grant.settings.health_checks_enabled = false
        establish_switch("switch_global_wins", url: MEMORY_URL, health_check: true)

        switch_connection("switch_global_wins").health_check?.should be_true
        switch_monitor("switch_global_wins").monitoring?.should be_false
      end
    end
  end

  describe "#health_checks_enabled=" do
    it "returns and stores the given value" do
      (Grant.settings.health_checks_enabled = false).should be_false
      Grant.settings.health_checks_enabled?.should be_false
      (Grant.settings.health_checks_enabled = true).should be_true
      Grant.settings.health_checks_enabled?.should be_true
    end

    context "at the boundary" do
      it "true again starts monitors of connections established after it" do
        Grant.settings.health_checks_enabled = false
        establish_switch("switch_before", url: MEMORY_URL)
        Grant.settings.health_checks_enabled = true
        establish_switch("switch_after", url: MEMORY_URL)
        adapter = switch_adapter("switch_after")

        switch_monitor("switch_before").monitoring?.should be_false
        switch_monitor("switch_after").monitoring?.should be_true
        wait_until_switch { adapter.probes >= 1 }
        adapter.probes.should be >= 1_u32
      end

      it "a url_provider connection reads the setting when it is first used" do
        Grant.settings.health_checks_enabled = false
        establish_switch("switch_used_while_on", url_provider: -> { MEMORY_URL })
        Grant.settings.health_checks_enabled = true
        establish_switch("switch_used_while_off", url_provider: -> { MEMORY_URL })
        switch_adapter("switch_used_while_on")
        Grant.settings.health_checks_enabled = false
        switch_adapter("switch_used_while_off")

        switch_monitor("switch_used_while_on").monitoring?.should be_true
        switch_monitor("switch_used_while_off").monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "false leaves a running monitor alone until its interval changes" do
        establish_switch("switch_running", url: MEMORY_URL)
        running = switch_monitor("switch_running")
        Grant.settings.health_checks_enabled = false
        running.monitoring?.should be_true

        Grant::ConnectionRegistry.configure_database("switch_running", health_check_interval: 15.milliseconds)
        wait_until_switch { !running.monitoring? }
        running.monitoring?.should be_false
        switch_monitor("switch_running").monitoring?.should be_false
      end
    end
  end
end

describe Grant::ConnectionRegistry do
  before_each { turn_test_mode_off }
  after_each { restore_health_switches }

  describe "ConnectionSpec.new" do
    it "has health_check on by default, for a URL and for a url_provider" do
      Grant::ConnectionRegistry::ConnectionSpec.new(
        "switch_spec", HealthSwitchProbeAdapter, MEMORY_URL, :primary).health_check?.should be_true
      Grant::ConnectionRegistry::ConnectionSpec.new(
        "switch_spec", HealthSwitchProbeAdapter, :primary, url_provider: -> { MEMORY_URL }).health_check?.should be_true
    end
  end

  describe ".establish_connection" do
    it "health_check: false turns off one connection and keeps its verify! working" do
      establish_switch("switch_local", url: MEMORY_URL, health_check: false)
      establish_switch("switch_remote", url: MEMORY_URL)
      local = switch_adapter("switch_local")
      remote = switch_adapter("switch_remote")

      switch_connection("switch_local").health_check?.should be_false
      switch_connection("switch_remote").health_check?.should be_true
      switch_monitor("switch_local").monitoring?.should be_false
      switch_monitor("switch_remote").monitoring?.should be_true
      wait_until_switch { remote.probes >= 2 }
      remote.probes.should be >= 2_u32
      local.probes.should eq 0_u32

      Grant::ConnectionRegistry.verify!("switch_local", :primary)
      local.probes.should eq 1_u32
    end

    it "checks a url_provider connection in the background when health_check is left out" do
      establish_switch("switch_lazy_default", url_provider: -> { MEMORY_URL })
      switch_connection("switch_lazy_default").health_check?.should be_true
      adapter = switch_adapter("switch_lazy_default")

      switch_monitor("switch_lazy_default").monitoring?.should be_true
      wait_until_switch { adapter.probes >= 1 }
      adapter.probes.should be >= 1_u32
    end

    it "without background probes a failed verify! marks the connection until a later one succeeds" do
      establish_switch("switch_marked", url: MEMORY_URL, health_check: false)
      adapter = switch_adapter("switch_marked")

      adapter.failing = true
      expect_raises(Grant::ConnectionFailed) { Grant::ConnectionRegistry.verify!("switch_marked", :primary) }
      adapter.failing = false
      sleep 50.milliseconds
      switch_monitor("switch_marked").healthy?.should be_false
      adapter.probes.should eq 1_u32

      Grant::ConnectionRegistry.verify!("switch_marked", :primary)
      switch_monitor("switch_marked").healthy?.should be_true
    end

    context "at the boundary" do
      it "health_check: false holds for a url_provider, a URL scheme, replicas and a model's own connection" do
        establish_switch("switch_lazy", url_provider: -> { MEMORY_URL }, health_check: false)
        switch_adapter("switch_lazy")
        Grant::ConnectionRegistry.establish_connection(database: "switch_scheme", url: MEMORY_URL, health_check: false)
        Grant::ConnectionRegistry.establish_replicas(
          database: "switch_replicas", adapter: HealthSwitchProbeAdapter, urls: [MEMORY_URL, MEMORY_URL], health_check: false)
        HealthSwitchRecord.establish_connection(url: MEMORY_URL, adapter: HealthSwitchProbeAdapter, health_check: false)

        switch_monitor("switch_lazy").monitoring?.should be_false
        switch_monitor("switch_scheme").monitoring?.should be_false
        switch_monitor("switch_replicas", :reading).monitoring?.should be_false
        switch_monitor("switch_replicas", :reading, 1).monitoring?.should be_false
        switch_monitor("switch_model", :writing).monitoring?.should be_false
      end

      it "health_check: false survives a new interval from configure_database and from a model" do
        HealthSwitchRecord.establish_connection(url: MEMORY_URL, adapter: HealthSwitchProbeAdapter, health_check: false)
        adapter = switch_adapter("switch_model", :writing)

        Grant::ConnectionRegistry.configure_database("switch_model", health_check_interval: 15.milliseconds)
        switch_monitor("switch_model", :writing).monitoring?.should be_false
        HealthSwitchRecord.health_check_interval = 10.milliseconds
        switch_monitor("switch_model", :writing).monitoring?.should be_false
        switch_connection("switch_model", :writing).health_check_interval.should eq 10.milliseconds
        sleep 50.milliseconds
        adapter.probes.should eq 0_u32
      end

      it "establishing the connection again takes the new switch, on and off" do
        establish_switch("switch_again", url: MEMORY_URL, health_check: false)
        switch_monitor("switch_again").monitoring?.should be_false

        establish_switch("switch_again", url: MEMORY_URL)
        running = switch_monitor("switch_again")
        running.monitoring?.should be_true

        establish_switch("switch_again", url: MEMORY_URL, health_check: false)
        switch_monitor("switch_again").monitoring?.should be_false
        wait_until_switch { !running.monitoring? }
        running.monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "an unsupported URL scheme still raises with health_check: false" do
        expect_raises(Grant::UnknownAdapterError) do
          Grant::ConnectionRegistry.establish_connection(
            database: "switch_bad_scheme", url: "nosuchdb://localhost/app", health_check: false)
        end
      end
    end
  end

  describe ".establish_connections" do
    it "takes false, true and a NamedTuple with enabled" do
      Grant::ConnectionRegistry.establish_connections({
        "switch_hash_off"       => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: false},
        "switch_hash_on"        => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: true},
        "switch_hash_tuple_off" => {
          adapter: HealthSwitchProbeAdapter, url: MEMORY_URL,
          health_check: {enabled: false, interval: 10.milliseconds, timeout: 2.seconds},
        },
        "switch_hash_tuple_on" => {
          adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: {enabled: true, interval: 10.milliseconds},
        },
      })
      probed = switch_adapter("switch_hash_tuple_on")

      switch_monitor("switch_hash_off").monitoring?.should be_false
      switch_monitor("switch_hash_on").monitoring?.should be_true
      switch_monitor("switch_hash_tuple_off").monitoring?.should be_false
      switch_monitor("switch_hash_tuple_on").monitoring?.should be_true
      switch_connection("switch_hash_tuple_off").health_check_interval.should eq 10.milliseconds
      switch_connection("switch_hash_tuple_off").health_check_timeout.should eq 2.seconds
      wait_until_switch { probed.probes >= 1 }
      probed.probes.should be >= 1_u32
      switch_adapter("switch_hash_off").probes.should eq 0_u32
      switch_adapter("switch_hash_tuple_off").probes.should eq 0_u32
    end

    it "applies every key to every role, with URLs and with providers" do
      pool = {max_pool_size: 9, initial_pool_size: 1, max_idle_pool_size: 3,
              checkout_timeout: 2.seconds, retry_attempts: 4, retry_delay: 0.5.seconds}
      health_check = {enabled: false, interval: 20.seconds, timeout: 3.seconds}
      Grant::ConnectionRegistry.establish_connections({
        "switch_full_urls" => {
          adapter: HealthSwitchProbeAdapter, writer: "#{MEMORY_URL}?role=writing",
          reader: "#{MEMORY_URL}?role=reading", url: "#{MEMORY_URL}?role=primary", pool: pool, health_check: health_check,
        },
        "switch_full_providers" => {
          adapter: HealthSwitchProbeAdapter, writer_provider: -> { "#{MEMORY_URL}?role=writing" },
          reader_provider: -> { "#{MEMORY_URL}?role=reading" }, url_provider: -> { "#{MEMORY_URL}?role=primary" }, pool: pool, health_check: health_check,
        },
      })

      {"switch_full_urls", "switch_full_providers"}.each do |database|
        {:writing, :reading, :primary}.each do |role|
          connection = switch_connection(database, role)
          connection.lazy?.should eq(database == "switch_full_providers")
          connection.resolved_url.should eq "#{MEMORY_URL}?role=#{role}"
          connection.pool_size.should eq 9
          connection.initial_pool_size.should eq 1
          connection.max_idle_pool_size.should eq 3
          connection.checkout_timeout.should eq 2.seconds
          connection.retry_attempts.should eq 4
          connection.retry_delay.should eq 0.5.seconds
          connection.health_check?.should be_false
          connection.health_check_interval.should eq 20.seconds
          connection.health_check_timeout.should eq 3.seconds
          switch_adapter(database, role)
          switch_monitor(database, role).monitoring?.should be_false
        end
      end
    end

    context "at the boundary" do
      it "takes health_check: false and a pool as the only entry of the hash" do
        Grant::ConnectionRegistry.establish_connections({
          "switch_only" => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, pool: {max_pool_size: 9}, health_check: false},
        })

        switch_connection("switch_only").pool_size.should eq 9
        switch_connection("switch_only").health_check?.should be_false
        switch_monitor("switch_only").monitoring?.should be_false
      end

      it "keeps the default for a key that is left out" do
        Grant::ConnectionRegistry.establish_connections({
          "switch_bare" => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL},
        })
        Grant::ConnectionRegistry.establish_connections({
          "switch_interval_only" => {
            adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: {interval: 10.milliseconds},
          },
        })

        switch_connection("switch_bare").health_check?.should be_true
        switch_connection("switch_bare").health_check_interval.should eq 30.seconds
        switch_monitor("switch_bare").monitoring?.should be_true
        switch_connection("switch_interval_only").health_check?.should be_true
        switch_connection("switch_interval_only").health_check_interval.should eq 10.milliseconds
        switch_connection("switch_interval_only").health_check_timeout.should eq 5.seconds
        switch_monitor("switch_interval_only").monitoring?.should be_true
      end

      it "treats an explicit nil as left out, for every key but adapter" do
        Grant::ConnectionRegistry.establish_connections({
          "switch_nil" => {
            adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, writer: nil, reader: nil, writer_provider: nil,
            reader_provider: nil, url_provider: nil, pool: nil, health_check: nil,
          },
          "switch_nil_nested" => {
            adapter: HealthSwitchProbeAdapter, url: nil, url_provider: -> { MEMORY_URL },
            pool: {max_pool_size: nil, initial_pool_size: nil, max_idle_pool_size: nil,
                   checkout_timeout: nil, retry_attempts: nil, retry_delay: nil},
            health_check: {enabled: nil, interval: nil, timeout: nil},
          },
        })
        switch_adapter("switch_nil_nested")

        Grant::HealthMonitorRegistry.status.map(&.[:key]).sort!.should eq ["switch_nil:primary", "switch_nil_nested:primary"]
        {"switch_nil", "switch_nil_nested"}.each do |database|
          connection = switch_connection(database)
          connection.pool_size.should eq 25
          connection.initial_pool_size.should eq 2
          connection.max_idle_pool_size.should be_nil
          connection.checkout_timeout.should eq 5.seconds
          connection.retry_attempts.should eq 1
          connection.retry_delay.should eq 0.2.seconds
          connection.health_check?.should be_true
          connection.health_check_interval.should eq 30.seconds
          connection.health_check_timeout.should eq 5.seconds
          switch_monitor(database).monitoring?.should be_true
        end
      end
    end

    context "just past the boundary" do
      it "establishes none of the connections when a later entry is refused" do
        expect_raises(Grant::DatabaseConfigurationError, "Database \"switch_second\": health_check must be") do
          Grant::ConnectionRegistry.establish_connections({
            "switch_first"  => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: true},
            "switch_second" => {adapter: HealthSwitchProbeAdapter, url: MEMORY_URL, health_check: "false"},
          })
        end
        Grant::ConnectionRegistry.connection_exists?("switch_first").should be_false
        Grant::HealthMonitorRegistry.get("switch_first:primary").should be_nil
        Grant::HealthMonitorRegistry.get("switch_second:primary").should be_nil
      end

      it "refuses a health_check that is a string or a number and registers nothing" do
        expect_refused_check("health_check must be a Bool or a NamedTuple (got String)", "false")
        expect_refused_check("health_check must be a Bool or a NamedTuple (got Int32)", 0)
      end

      it "refuses a health_check.enabled that is a string or a number and registers nothing" do
        expect_refused_check("health_check.enabled must be of type Bool (got String)", {enabled: "false"})
        expect_refused_check("health_check.enabled must be of type Bool (got Int32)", {enabled: 0, interval: 1.second})
      end

      it "refuses a health_check interval or timeout that is no Time::Span" do
        expect_refused_check("health_check.interval must be of type Time::Span (got Int32)", {interval: 30})
        expect_refused_check("health_check.timeout must be of type Time::Span (got String)", {enabled: false, timeout: "5"})
      end

      it "refuses a pool value of the wrong type" do
        expect_refused_pool("pool must be a NamedTuple (got Int32)", 25)
        expect_refused_pool("pool must be a NamedTuple (got Hash(String, Int32))", {"max_pool_size" => 9})
        expect_refused_pool("pool.max_pool_size must be of type Int32 (got String)", {max_pool_size: "25"})
        expect_refused_pool("pool.initial_pool_size must be of type Int32 (got Int64)", {initial_pool_size: 2_i64})
        expect_refused_pool("pool.max_idle_pool_size must be of type Int32 (got Bool)", {max_idle_pool_size: true})
        expect_refused_pool("pool.checkout_timeout must be of type Time::Span (got Int32)", {checkout_timeout: 5})
        expect_refused_pool("pool.retry_attempts must be of type Int32 (got String)", {retry_attempts: "1"})
        expect_refused_pool("pool.retry_delay must be of type Time::Span (got Float64)", {retry_delay: 0.2})
      end

      it "refuses an adapter, URL or provider of the wrong type and keeps the value out of the message" do
        expect_refused("adapter must be an adapter class (got Nil)", {adapter: nil, url: MEMORY_URL})
        expect_refused("adapter must be an adapter class (got String)", {adapter: "sqlite", url: MEMORY_URL})
        address = URI.parse("postgres://app:secret@localhost/app")
        expect_refused("url must be of type String (got URI)", {adapter: HealthSwitchProbeAdapter, url: address})
        expect_refused("writer must be of type String (got URI)", {adapter: HealthSwitchProbeAdapter, writer: address})
        expect_refused("reader must be of type String (got URI)", {adapter: HealthSwitchProbeAdapter, reader: address})
        expect_refused("url_provider must be of type Proc(String) (got String)", {adapter: HealthSwitchProbeAdapter, url_provider: MEMORY_URL})
        expect_refused("writer_provider must be of type Proc(String) (got String)", {adapter: HealthSwitchProbeAdapter, writer_provider: MEMORY_URL})
        expect_refused("reader_provider must be of type Proc(String) (got String)", {adapter: HealthSwitchProbeAdapter, reader_provider: MEMORY_URL})
      end
    end
  end
end

describe Grant::HealthMonitor do
  before_each { turn_test_mode_off }
  after_each { restore_health_switches }

  describe "#start" do
    it "one monitor: off by the setting, then on, probed, started twice and stopped" do
      monitor, adapter = switch_monitor_under_test(health_check: true, interval: 10.milliseconds)
      Grant.settings.health_checks_enabled = false
      monitor.start
      monitor.monitoring?.should be_false

      Grant.settings.health_checks_enabled = true
      monitor.start
      monitor.monitoring?.should be_true
      wait_until_switch { adapter.probes >= 1 }
      adapter.probes.should be >= 1_u32
      monitor.healthy?.should be_true

      monitor.start
      monitor.stop
      wait_until_switch { !monitor.monitoring? }
      monitor.monitoring?.should be_false
      probes_at_stop = adapter.probes
      sleep 50.milliseconds
      adapter.probes.should eq probes_at_stop
    end

    it "one monitor: off by its connection, then on, probed, started twice and stopped" do
      monitor, adapter = switch_monitor_under_test(health_check: false, interval: 10.milliseconds)
      monitor.start
      monitor.monitoring?.should be_false

      monitor.health_check = true
      monitor.start
      monitor.monitoring?.should be_true
      wait_until_switch { adapter.probes >= 1 }
      adapter.probes.should be >= 1_u32
      monitor.healthy?.should be_true

      monitor.start
      monitor.stop
      wait_until_switch { !monitor.monitoring? }
      monitor.monitoring?.should be_false
      probes_at_stop = adapter.probes
      sleep 50.milliseconds
      adapter.probes.should eq probes_at_stop
    end

    context "at the boundary" do
      # With an hour between probes only the stop signal ends a timer fiber, and
      # one signal ends one fiber: a second fiber would keep `monitoring?` true.
      it "a second start after a disabled one adds no second timer" do
        monitor, _ = switch_monitor_under_test(health_check: false, interval: 1.hour)
        monitor.start
        monitor.health_check = true
        monitor.start
        monitor.start
        monitor.monitoring?.should be_true

        monitor.stop
        wait_until_switch { !monitor.monitoring? }
        monitor.monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "stays off when either switch is off" do
        by_connection, connection_adapter = switch_monitor_under_test(health_check: false, interval: 10.milliseconds)
        by_connection.start
        by_connection.monitoring?.should be_false

        Grant.settings.health_checks_enabled = false
        by_setting, setting_adapter = switch_monitor_under_test(health_check: true, interval: 10.milliseconds)
        by_setting.start
        by_setting.monitoring?.should be_false

        sleep 50.milliseconds
        connection_adapter.probes.should eq 0_u32
        setting_adapter.probes.should eq 0_u32
      end
    end
  end
end
