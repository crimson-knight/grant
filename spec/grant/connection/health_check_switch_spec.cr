require "../../spec_helper"

class HealthSwitchProbeAdapter < Grant::Adapter::Sqlite
  @probes = Atomic(Int32).new(0)
  @sweeps = Atomic(Int32).new(0)

  def probes : Int32
    @probes.get
  end

  def sweeps : Int32
    @sweeps.get
  end

  def ping : Nil
    @probes.add(1)
  end

  def close_idle_connections(keep : Int32 = 0) : Int32
    @sweeps.add(1)
    super
  end
end

private def wait_until_switch(timeout : Time::Span, &) : Nil
  deadline = Time.instant + timeout
  until yield
    break if Time.instant > deadline
    sleep 10.milliseconds
  end
end

describe Grant::Settings do
  after_each do
    Grant::ConnectionRegistry.clear_all
    Grant::HealthMonitor.test_mode = true
    Grant.settings.health_checks_enabled = true
  end

  describe "#health_checks_enabled?" do
    it "defaults to true and disables background probes globally when set to false" do
      Grant.settings.health_checks_enabled?.should be_true
      Grant::HealthMonitor.test_mode = false
      Grant.settings.health_checks_enabled = false
      Grant.settings.health_checks_enabled?.should be_false

      Grant::ConnectionRegistry.establish_connection(
        database: "switch_global_off",
        adapter: HealthSwitchProbeAdapter,
        url: "sqlite3::memory:",
        role: :primary,
        health_check_interval: 10.milliseconds
      )
      adapter = Grant::ConnectionRegistry.get_adapter("switch_global_off", :primary).as(HealthSwitchProbeAdapter)
      monitor = Grant::HealthMonitorRegistry.get("switch_global_off:primary").should_not be_nil

      monitor.monitoring?.should be_false
      sleep 50.milliseconds
      adapter.probes.should eq 0

      # Explicit on-demand verification still runs when background probes are off.
      Grant::ConnectionRegistry.verify!("switch_global_off", :primary)
      adapter.probes.should eq 1
    end

    context "at the boundary" do
      it "keeps opt-in PoolReaper running when health_checks_enabled is false outside test_mode" do
        Grant::HealthMonitor.test_mode = false
        Grant.settings.health_checks_enabled = false

        Grant::ConnectionRegistry.establish_connection(
          database: "switch_reaper_on",
          adapter: HealthSwitchProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary,
          health_check_interval: 10.milliseconds,
          idle_timeout: 5.milliseconds,
          reaping_frequency: 10.milliseconds
        )
        adapter = Grant::ConnectionRegistry.get_adapter("switch_reaper_on", :primary).as(HealthSwitchProbeAdapter)
        monitor = Grant::HealthMonitorRegistry.get("switch_reaper_on:primary").should_not be_nil

        monitor.monitoring?.should be_false
        wait_until_switch(5.seconds) { adapter.sweeps >= 1 }
        adapter.sweeps.should be >= 1
        adapter.probes.should eq 0
      end
    end

    context "just past the boundary" do
      it "blocks background probes even when a connection explicitly passes health_check: true" do
        Grant::HealthMonitor.test_mode = false
        Grant.settings.health_checks_enabled = false

        Grant::ConnectionRegistry.establish_connection(
          database: "switch_global_beats_per_conn",
          adapter: HealthSwitchProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary,
          health_check: true,
          health_check_interval: 10.milliseconds
        )
        adapter = Grant::ConnectionRegistry.get_adapter("switch_global_beats_per_conn", :primary).as(HealthSwitchProbeAdapter)
        monitor = Grant::HealthMonitorRegistry.get("switch_global_beats_per_conn:primary").should_not be_nil

        monitor.monitoring?.should be_false
        sleep 40.milliseconds
        adapter.probes.should eq 0
      end
    end
  end

  describe "#health_checks_enabled=" do
    it "toggles global health check startup on and off cleanly" do
      (Grant.settings.health_checks_enabled = false).should be_false
      Grant.settings.health_checks_enabled?.should be_false
      (Grant.settings.health_checks_enabled = true).should be_true
      Grant.settings.health_checks_enabled?.should be_true
    end

    context "at the boundary" do
      it "resumes starting monitors for newly registered connections once re-enabled" do
        Grant::HealthMonitor.test_mode = false
        Grant.settings.health_checks_enabled = false
        Grant.settings.health_checks_enabled = true

        Grant::ConnectionRegistry.establish_connection(
          database: "switch_reenabled",
          adapter: HealthSwitchProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary,
          health_check_interval: 10.milliseconds
        )
        adapter = Grant::ConnectionRegistry.get_adapter("switch_reenabled", :primary).as(HealthSwitchProbeAdapter)
        monitor = Grant::HealthMonitorRegistry.get("switch_reenabled:primary").should_not be_nil

        monitor.monitoring?.should be_true
        wait_until_switch(5.seconds) { adapter.probes >= 1 }
        adapter.probes.should be >= 1
      end
    end

    context "just past the boundary" do
      it "stops subsequent HealthMonitor#start calls from spawning when set to false" do
        Grant::HealthMonitor.test_mode = false
        Grant.settings.health_checks_enabled = false

        adapter = HealthSwitchProbeAdapter.new(name: "switch_setter_blocks", url: "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          database: "switch_setter_blocks",
          adapter_class: HealthSwitchProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary,
          health_check_interval: 10.milliseconds,
          health_check: true
        )

        monitor = Grant::HealthMonitor.new(adapter, spec)
        monitor.start
        monitor.monitoring?.should be_false
        sleep 40.milliseconds
        adapter.probes.should eq 0
      end
    end
  end
end

describe Grant::ConnectionRegistry do
  after_each do
    Grant::ConnectionRegistry.clear_all
    Grant::HealthMonitor.test_mode = true
    Grant.settings.health_checks_enabled = true
  end

  describe ".establish_connection" do
    it "disables background probes for one connection with health_check: false while siblings keep probing" do
      Grant::HealthMonitor.test_mode = false

      Grant::ConnectionRegistry.establish_connection(
        database: "switch_local_sqlite",
        adapter: HealthSwitchProbeAdapter,
        url: "sqlite3::memory:",
        role: :primary,
        health_check: false,
        health_check_interval: 10.milliseconds
      )
      Grant::ConnectionRegistry.establish_connection(
        database: "switch_remote_db",
        adapter: HealthSwitchProbeAdapter,
        url: "sqlite3::memory:",
        role: :primary,
        health_check_interval: 10.milliseconds
      )

      local_adapter = Grant::ConnectionRegistry.get_adapter("switch_local_sqlite", :primary).as(HealthSwitchProbeAdapter)
      remote_adapter = Grant::ConnectionRegistry.get_adapter("switch_remote_db", :primary).as(HealthSwitchProbeAdapter)
      local_monitor = Grant::HealthMonitorRegistry.get("switch_local_sqlite:primary").should_not be_nil
      remote_monitor = Grant::HealthMonitorRegistry.get("switch_remote_db:primary").should_not be_nil

      local_monitor.monitoring?.should be_false
      remote_monitor.monitoring?.should be_true
      Grant::ConnectionRegistry.connection_spec("switch_local_sqlite", :primary).not_nil!.health_check?.should be_false
      Grant::ConnectionRegistry.connection_spec("switch_remote_db", :primary).not_nil!.health_check?.should be_true

      wait_until_switch(5.seconds) { remote_adapter.probes >= 2 }
      remote_adapter.probes.should be >= 2
      local_adapter.probes.should eq 0

      # On-demand check still works for the opted-out connection.
      Grant::ConnectionRegistry.verify!("switch_local_sqlite", :primary)
      local_adapter.probes.should eq 1
    end

    context "at the boundary" do
      it "keeps background probes off for lazy url_provider, URL-scheme overloads, and configure_database updates" do
        Grant::HealthMonitor.test_mode = false

        Grant::ConnectionRegistry.establish_connection(
          database: "switch_lazy_off",
          adapter: HealthSwitchProbeAdapter,
          url_provider: -> { "sqlite3::memory:" },
          role: :primary,
          health_check: false,
          health_check_interval: 10.milliseconds
        )
        lazy_adapter = Grant::ConnectionRegistry.get_adapter("switch_lazy_off", :primary).as(HealthSwitchProbeAdapter)
        Grant::HealthMonitorRegistry.get("switch_lazy_off:primary").not_nil!.monitoring?.should be_false

        Grant::ConnectionRegistry.establish_connection(
          database: "switch_url_scheme_off",
          url: "sqlite3::memory:",
          role: :primary,
          health_check: false,
          health_check_interval: 10.milliseconds
        )
        Grant::HealthMonitorRegistry.get("switch_url_scheme_off:primary").not_nil!.monitoring?.should be_false
        Grant::ConnectionRegistry.connection_spec("switch_url_scheme_off", :primary).not_nil!.health_check?.should be_false

        Grant::ConnectionRegistry.configure_database("switch_lazy_off", health_check_interval: 15.milliseconds)
        Grant::HealthMonitorRegistry.get("switch_lazy_off:primary").not_nil!.monitoring?.should be_false
        sleep 50.milliseconds
        lazy_adapter.probes.should eq 0
      end
    end

    context "just past the boundary" do
      it "raises UnknownAdapterError for an unsupported URL scheme even when health_check is false" do
        expect_raises(Grant::UnknownAdapterError) do
          Grant::ConnectionRegistry.establish_connection(
            database: "switch_bad_scheme",
            url: "nosuchdb://localhost/app",
            health_check: false
          )
        end
      end
    end
  end

  describe ".establish_connections" do
    it "accepts health_check: false and health_check: {enabled: false, ...} in config hashes" do
      Grant::HealthMonitor.test_mode = false

      Grant::ConnectionRegistry.establish_connections({
        "switch_hash_bool" => {
          adapter:      HealthSwitchProbeAdapter,
          url:          "sqlite3::memory:",
          health_check: false,
        },
        "switch_hash_tuple_off" => {
          adapter:      HealthSwitchProbeAdapter,
          url:          "sqlite3::memory:",
          health_check: {enabled: false, interval: 10.milliseconds, timeout: 2.seconds},
        },
        "switch_hash_tuple_on" => {
          adapter:      HealthSwitchProbeAdapter,
          url:          "sqlite3::memory:",
          health_check: {enabled: true, interval: 10.milliseconds},
        },
      })

      bool_adapter = Grant::ConnectionRegistry.get_adapter("switch_hash_bool", :primary).as(HealthSwitchProbeAdapter)
      tuple_off_adapter = Grant::ConnectionRegistry.get_adapter("switch_hash_tuple_off", :primary).as(HealthSwitchProbeAdapter)
      tuple_on_adapter = Grant::ConnectionRegistry.get_adapter("switch_hash_tuple_on", :primary).as(HealthSwitchProbeAdapter)

      Grant::HealthMonitorRegistry.get("switch_hash_bool:primary").not_nil!.monitoring?.should be_false
      Grant::HealthMonitorRegistry.get("switch_hash_tuple_off:primary").not_nil!.monitoring?.should be_false
      Grant::HealthMonitorRegistry.get("switch_hash_tuple_on:primary").not_nil!.monitoring?.should be_true

      tuple_off_spec = Grant::ConnectionRegistry.connection_spec("switch_hash_tuple_off", :primary).not_nil!
      tuple_off_spec.health_check?.should be_false
      tuple_off_spec.health_check_interval.should eq 10.milliseconds
      tuple_off_spec.health_check_timeout.should eq 2.seconds

      wait_until_switch(5.seconds) { tuple_on_adapter.probes >= 2 }
      tuple_on_adapter.probes.should be >= 2
      bool_adapter.probes.should eq 0
      tuple_off_adapter.probes.should eq 0
    end

    it "compiles and applies single-entry hashes with health_check: false or omitted health_check" do
      Grant::HealthMonitor.test_mode = false

      Grant::ConnectionRegistry.establish_connections({
        "switch_single_bool_off" => {
          adapter:      HealthSwitchProbeAdapter,
          url:          "sqlite3::memory:",
          health_check: false,
        },
      })
      Grant::ConnectionRegistry.establish_connections({
        "switch_single_omitted" => {
          adapter: HealthSwitchProbeAdapter,
          url:     "sqlite3::memory:",
        },
      })

      Grant::HealthMonitorRegistry.get("switch_single_bool_off:primary").not_nil!.monitoring?.should be_false
      Grant::ConnectionRegistry.connection_spec("switch_single_bool_off", :primary).not_nil!.health_check?.should be_false
      Grant::HealthMonitorRegistry.get("switch_single_omitted:primary").not_nil!.monitoring?.should be_true
      Grant::ConnectionRegistry.connection_spec("switch_single_omitted", :primary).not_nil!.health_check?.should be_true
    end

    context "at the boundary" do
      it "defaults health_check to true when a health_check tuple omits enabled" do
        Grant::HealthMonitor.test_mode = false

        Grant::ConnectionRegistry.establish_connections({
          "switch_hash_interval_only" => {
            adapter:      HealthSwitchProbeAdapter,
            url:          "sqlite3::memory:",
            health_check: {interval: 10.milliseconds},
          },
        })

        spec = Grant::ConnectionRegistry.connection_spec("switch_hash_interval_only", :primary).not_nil!
        spec.health_check?.should be_true
        spec.health_check_interval.should eq 10.milliseconds
        Grant::HealthMonitorRegistry.get("switch_hash_interval_only:primary").not_nil!.monitoring?.should be_true
      end
    end

    context "just past the boundary" do
      it "raises TypeCastError when an entry carries a nil adapter in a mixed config hash" do
        expect_raises(TypeCastError) do
          Grant::ConnectionRegistry.establish_connections({
            "switch_valid_entry" => {
              adapter:      HealthSwitchProbeAdapter,
              url:          "sqlite3::memory:",
              health_check: false,
            },
            "switch_invalid_adapter" => {
              adapter:      nil,
              url:          "sqlite3::memory:",
              health_check: false,
            },
          })
        end
      end
    end
  end
end

describe Grant::HealthMonitor do
  after_each do
    Grant::ConnectionRegistry.clear_all
    Grant::HealthMonitor.test_mode = true
    Grant.settings.health_checks_enabled = true
  end

  describe "#start" do
    it "starts only when test_mode is false, health_checks_enabled is true, and spec.health_check is true" do
      Grant::HealthMonitor.test_mode = false
      Grant.settings.health_checks_enabled = true
      adapter = HealthSwitchProbeAdapter.new("switch_direct_on:primary", "sqlite3::memory:")
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        "switch_direct_on", HealthSwitchProbeAdapter, "sqlite3::memory:", :primary,
        health_check_interval: 10.milliseconds, health_check: true)
      monitor = Grant::HealthMonitor.new(adapter, spec)

      begin
        monitor.start
        monitor.monitoring?.should be_true
      ensure
        monitor.stop
        wait_until_switch(5.seconds) { !monitor.monitoring? }
      end
      monitor.monitoring?.should be_false
    end

    context "at the boundary" do
      it "does not start when spec.health_check? is false even when Grant.settings.health_checks_enabled is true" do
        Grant::HealthMonitor.test_mode = false
        Grant.settings.health_checks_enabled = true
        adapter = HealthSwitchProbeAdapter.new("switch_direct_spec:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "switch_direct_spec", HealthSwitchProbeAdapter, "sqlite3::memory:", :primary,
          health_check_interval: 10.milliseconds, health_check: false)
        monitor = Grant::HealthMonitor.new(adapter, spec)

        begin
          monitor.start
          monitor.monitoring?.should be_false
          sleep 40.milliseconds
          adapter.probes.should eq 0
        ensure
          monitor.stop
        end
      end
    end

    context "just past the boundary" do
      it "does not start when Grant.settings.health_checks_enabled is false even with health_check: true" do
        Grant::HealthMonitor.test_mode = false
        Grant.settings.health_checks_enabled = false
        adapter = HealthSwitchProbeAdapter.new("switch_direct_off:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "switch_direct_off", HealthSwitchProbeAdapter, "sqlite3::memory:", :primary,
          health_check_interval: 10.milliseconds, health_check: true)
        monitor = Grant::HealthMonitor.new(adapter, spec)

        begin
          monitor.start
          monitor.monitoring?.should be_false
          sleep 40.milliseconds
          adapter.probes.should eq 0
        ensure
          monitor.stop
        end
      end
    end
  end
end
