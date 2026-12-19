require "../spec_helper"
require "file_utils"

# An adapter that counts `PoolReaper` sweeps (`close_idle_connections` calls).
class ReregisterReaperProbeAdapter < Grant::Adapter::Sqlite
  @reaper_sweeps = Atomic(Int32).new(0)

  def reaper_sweeps : Int32
    @reaper_sweeps.get
  end

  def reset_reaper_sweeps : Nil
    @reaper_sweeps.set(0)
  end

  def close_idle_connections(keep : Int32 = 0) : Int32
    @reaper_sweeps.add(1)
    super
  end
end

# An adapter whose `verify!` pauses mid-flight so a spec can run connection
# teardown (`remove_connection`, `clear_all`, or connection replacement) while
# a background health probe is already in progress.
class InFlightProbeAdapter < Grant::Adapter::Sqlite
  @probe_entered : Channel(Nil)? = nil
  @probe_release : Channel(Nil)? = nil
  @probe_finished : Channel(Nil)? = nil
  @gate_mutex = Mutex.new
  @reopened_during_probe = Atomic(Bool).new(false)
  @disconnect_calls = Atomic(Int32).new(0)

  def reopened_during_probe? : Bool
    @reopened_during_probe.get
  end

  def disconnect_calls : Int32
    @disconnect_calls.get
  end

  def arm_in_flight_gate(entered : Channel(Nil), release : Channel(Nil), finished : Channel(Nil)) : Nil
    @reopened_during_probe.set(false)
    @gate_mutex.synchronize do
      @probe_entered = entered
      @probe_release = release
      @probe_finished = finished
    end
  end

  def disconnect! : Nil
    @disconnect_calls.add(1)
    super
  end

  def verify! : Nil
    entered, release, finished = @gate_mutex.synchronize do
      gate = {@probe_entered, @probe_release, @probe_finished}
      @probe_entered = nil
      @probe_release = nil
      @probe_finished = nil
      gate
    end

    if entered
      entered.send(nil)
      release.try(&.receive?)
    end

    begin
      super
      @reopened_during_probe.set(connected?) if entered
    ensure
      finished.try(&.send(nil))
    end
  end
end

private def wait_for_condition(timeout : Time::Span, &) : Bool
  deadline = Time.instant + timeout
  until yield
    return false if Time.instant > deadline
    sleep 10.milliseconds
  end
  true
end

private def receive_within(channel : Channel(Nil), timeout : Time::Span) : Bool
  select
  when channel.receive?
    true
  when timeout(timeout)
    false
  end
end

# Registering over a connection closes the adapter it replaces. When the new
# registration is lazy (`url_provider:`), the old adapter's health monitor and
# pool reaper must stop as well: a monitor left running probes the closed
# adapter on its next tick, which reopens its pool, and nothing references that
# adapter any more, so not even `clear_all` closes it again.
describe Grant::ConnectionRegistry do
  describe ".establish_connection" do
    it "leaves the replaced adapter closed while health monitoring runs after lazy re-registration" do
      directory = File.tempname("grant-reregister")
      Dir.mkdir_p(directory)
      first_path = File.join(directory, "first.sqlite3")
      second_path = File.join(directory, "second.sqlite3")
      Grant::ConnectionRegistry.clear_all
      Grant::HealthMonitor.test_mode = false

      Grant::ConnectionRegistry.establish_connection(
        database: "reregister",
        adapter: Grant::Adapter::Sqlite,
        url: "sqlite3:#{first_path}",
        role: :primary,
        health_check_interval: 50.milliseconds
      )
      replaced = Grant::ConnectionRegistry.get_adapter("reregister", :primary)
      replaced.database.scalar("SELECT 1")

      Grant::ConnectionRegistry.establish_connection(
        database: "reregister",
        adapter: Grant::Adapter::Sqlite,
        url_provider: -> { "sqlite3:#{second_path}" },
        role: :primary,
        health_check_interval: 50.milliseconds
      )

      # A monitor still attached to the old adapter reopens its pool on its
      # next probe (every 50 ms here). Watch for a full second, so a slow runner
      # cannot let a regression through.
      reopened = false
      20.times do
        sleep 50.milliseconds
        reopened ||= replaced.connected?
      end

      reopened.should be_false
    ensure
      Grant::HealthMonitor.test_mode = true
      Grant::ConnectionRegistry.clear_all
      FileUtils.rm_rf(directory) if directory
    end

    it "stops the replaced adapter's PoolReaper so no further idle sweeps run" do
      directory = File.tempname("grant-reregister-reaper")
      Dir.mkdir_p(directory)
      first_path = File.join(directory, "first.sqlite3")
      second_path = File.join(directory, "second.sqlite3")
      Grant::ConnectionRegistry.clear_all
      Grant::HealthMonitor.test_mode = false

      Grant::ConnectionRegistry.establish_connection(
        database: "reregister_reaper",
        adapter: ReregisterReaperProbeAdapter,
        url: "sqlite3:#{first_path}",
        role: :primary,
        idle_timeout: 20.milliseconds,
        reaping_frequency: 20.milliseconds
      )
      replaced = Grant::ConnectionRegistry.get_adapter("reregister_reaper", :primary).as(ReregisterReaperProbeAdapter)
      replaced.database.scalar("SELECT 1")

      # Confirm the reaper is actively sweeping before re-registration.
      wait_for_condition(5.seconds) { replaced.reaper_sweeps >= 1 }.should be_true

      Grant::ConnectionRegistry.establish_connection(
        database: "reregister_reaper",
        adapter: ReregisterReaperProbeAdapter,
        url_provider: -> { "sqlite3:#{second_path}" },
        role: :primary,
        idle_timeout: 20.milliseconds,
        reaping_frequency: 20.milliseconds
      )

      # Let any sweep that was already executing finish before zeroing.
      sleep 150.milliseconds
      replaced.reset_reaper_sweeps

      sleep 300.milliseconds
      replaced.reaper_sweeps.should eq 0
    ensure
      Grant::HealthMonitor.test_mode = true
      Grant::ConnectionRegistry.clear_all
      FileUtils.rm_rf(directory) if directory
    end

    it "does not leave the replaced adapter reopened when a health probe was in flight during teardown" do
      directory = File.tempname("grant-reregister-inflight")
      Dir.mkdir_p(directory)
      first_path = File.join(directory, "first.sqlite3")
      second_path = File.join(directory, "second.sqlite3")

      {:lazy_reregister, :eager_reregister, :remove, :clear_all, :reconfig_then_remove}.each do |teardown_mode|
        release = Channel(Nil).new(1)
        begin
          Grant::ConnectionRegistry.clear_all
          Grant::HealthMonitor.test_mode = false

          Grant::ConnectionRegistry.establish_connection(
            database: "inflight_#{teardown_mode}",
            adapter: InFlightProbeAdapter,
            url: "sqlite3:#{first_path}",
            role: :primary,
            health_check_interval: 10.milliseconds
          )
          replaced = Grant::ConnectionRegistry.get_adapter("inflight_#{teardown_mode}", :primary).as(InFlightProbeAdapter)
          replaced.database.scalar("SELECT 1")
          replaced.connected?.should be_true

          entered = Channel(Nil).new(1)
          finished = Channel(Nil).new(1)
          replaced.arm_in_flight_gate(entered, release, finished)

          # Wait until a background probe fiber is paused inside verify! before
          # it touches the pool.
          receive_within(entered, 5.seconds).should be_true

          case teardown_mode
          when :lazy_reregister
            Grant::ConnectionRegistry.establish_connection(
              database: "inflight_#{teardown_mode}",
              adapter: InFlightProbeAdapter,
              url_provider: -> { "sqlite3:#{second_path}" },
              role: :primary,
              health_check_interval: 1.hour
            )
          when :eager_reregister
            Grant::ConnectionRegistry.establish_connection(
              database: "inflight_#{teardown_mode}",
              adapter: InFlightProbeAdapter,
              url: "sqlite3:#{second_path}",
              role: :primary,
              health_check_interval: 1.hour
            )
          when :remove
            Grant::ConnectionRegistry.remove_connection("inflight_#{teardown_mode}", :primary).should be_true
          when :clear_all
            Grant::ConnectionRegistry.clear_all
          when :reconfig_then_remove
            # Replacing the monitor for the same live adapter leaves the first
            # monitor outside HealthMonitorRegistry; subsequent teardown must
            # still retire the adapter so the first monitor's in-flight probe
            # closes any pool it reopened.
            Grant::ConnectionRegistry.configure_database("inflight_#{teardown_mode}", health_check_interval: 1.hour)
            Grant::ConnectionRegistry.remove_connection("inflight_#{teardown_mode}", :primary).should be_true
          end

          replaced.retired?.should be_true
          replaced.connected?.should be_false

          # Let the in-flight probe proceed after disconnect! has already returned.
          release.send(nil)
          receive_within(finished, 5.seconds).should be_true

          # Confirm the probe actually reopened the pool during `super`, proving
          # cleanup closed it rather than passing vacuously.
          replaced.reopened_during_probe?.should be_true

          wait_for_condition(5.seconds) { !replaced.connected? }.should be_true
          replaced.connected?.should be_false
        ensure
          release.close
        end
      end
    ensure
      Grant::HealthMonitor.test_mode = true
      Grant::ConnectionRegistry.clear_all
      FileUtils.rm_rf(directory) if directory
    end

    context "at the boundary" do
      it "keeps a live adapter connected when configure_database replaces its monitor mid-probe" do
        release = Channel(Nil).new(1)
        Grant::ConnectionRegistry.clear_all
        Grant::HealthMonitor.test_mode = false

        Grant::ConnectionRegistry.establish_connection(
          database: "inflight_live_reconfig",
          adapter: InFlightProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary,
          health_check_interval: 10.milliseconds
        )
        live = Grant::ConnectionRegistry.get_adapter("inflight_live_reconfig", :primary).as(InFlightProbeAdapter)
        live.database.exec("CREATE TABLE live_probe_marker (id INTEGER)")
        live.database.exec("INSERT INTO live_probe_marker (id) VALUES (42)")

        entered = Channel(Nil).new(1)
        finished = Channel(Nil).new(1)
        live.arm_in_flight_gate(entered, release, finished)

        receive_within(entered, 5.seconds).should be_true
        Grant::ConnectionRegistry.configure_database("inflight_live_reconfig", health_check_interval: 1.hour)

        release.send(nil)
        receive_within(finished, 5.seconds).should be_true
        sleep 30.milliseconds

        live.retired?.should be_false
        live.disconnect_calls.should eq 0
        live.connected?.should be_true
        live.database.scalar("SELECT id FROM live_probe_marker").should eq 42
      ensure
        release.try(&.close)
        Grant::HealthMonitor.test_mode = true
        Grant::ConnectionRegistry.clear_all
      end
    end

    context "just past the boundary" do
      it "raises UnknownAdapterError when replacing a connection with an unknown URL scheme" do
        expect_raises(Grant::UnknownAdapterError) do
          Grant::ConnectionRegistry.establish_connection(
            database: "reregister_bad_scheme",
            url: "nosuchdb://localhost/app"
          )
        end
      end
    end
  end

  describe ".remove_connection" do
    it "marks the removed adapter retired, unregisters its monitor, and closes its pool" do
      Grant::ConnectionRegistry.clear_all
      Grant::ConnectionRegistry.establish_connection(
        database: "remove_retire_spec",
        adapter: InFlightProbeAdapter,
        url: "sqlite3::memory:",
        role: :primary
      )
      adapter = Grant::ConnectionRegistry.get_adapter("remove_retire_spec", :primary).as(InFlightProbeAdapter)
      adapter.database.scalar("SELECT 1")

      Grant::ConnectionRegistry.remove_connection("remove_retire_spec", :primary).should be_true
      adapter.retired?.should be_true
      adapter.connected?.should be_false
      Grant::HealthMonitorRegistry.get("remove_retire_spec:primary").should be_nil
    ensure
      Grant::ConnectionRegistry.clear_all
    end

    context "at the boundary" do
      it "returns false when removing a connection that was never established" do
        Grant::ConnectionRegistry.remove_connection("remove_never_registered", :primary).should be_false
      end
    end

    context "just past the boundary" do
      it "raises AdapterNotAvailableError when querying get_adapter after removing the connection" do
        Grant::ConnectionRegistry.establish_connection(
          database: "remove_then_get",
          adapter: InFlightProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary
        )
        Grant::ConnectionRegistry.remove_connection("remove_then_get", :primary).should be_true
        expect_raises(Grant::AdapterNotAvailableError) do
          Grant::ConnectionRegistry.get_adapter("remove_then_get", :primary)
        end
      ensure
        Grant::ConnectionRegistry.clear_all
      end
    end
  end

  describe ".clear_all" do
    it "marks every registered adapter retired, clears monitors, and closes pools" do
      Grant::ConnectionRegistry.clear_all
      Grant::ConnectionRegistry.establish_connection(
        database: "clear_retire_spec",
        adapter: InFlightProbeAdapter,
        url: "sqlite3::memory:",
        role: :primary
      )
      adapter = Grant::ConnectionRegistry.get_adapter("clear_retire_spec", :primary).as(InFlightProbeAdapter)
      adapter.database.scalar("SELECT 1")

      Grant::ConnectionRegistry.clear_all
      adapter.retired?.should be_true
      adapter.connected?.should be_false
      Grant::HealthMonitorRegistry.get("clear_retire_spec:primary").should be_nil
    end

    context "at the boundary" do
      it "is idempotent when called on an already empty registry" do
        Grant::ConnectionRegistry.clear_all
        Grant::ConnectionRegistry.clear_all
        Grant::ConnectionRegistry.adapter_names.should be_empty
      end
    end

    context "just past the boundary" do
      it "raises AdapterNotAvailableError when getting a connection after clear_all" do
        Grant::ConnectionRegistry.establish_connection(
          database: "clear_then_get",
          adapter: InFlightProbeAdapter,
          url: "sqlite3::memory:",
          role: :primary
        )
        Grant::ConnectionRegistry.clear_all
        expect_raises(Grant::AdapterNotAvailableError) do
          Grant::ConnectionRegistry.get_adapter("clear_then_get", :primary)
        end
      end
    end
  end
end

describe Grant::Adapter::Base do
  describe "#mark_retired!" do
    it "flips retired? from false to true without blocking direct adapter reuse" do
      adapter = InFlightProbeAdapter.new("adapter_retire_spec:primary", "sqlite3::memory:")
      adapter.retired?.should be_false

      adapter.mark_retired!
      adapter.retired?.should be_true
      adapter.open(&.scalar("SELECT 1")).should eq 1
    ensure
      adapter.try(&.disconnect!)
    end

    context "at the boundary" do
      it "is idempotent when called repeatedly" do
        adapter = InFlightProbeAdapter.new("adapter_retire_idem:primary", "sqlite3::memory:")
        adapter.mark_retired!
        adapter.mark_retired!
        adapter.retired?.should be_true
      end
    end

    context "just past the boundary" do
      it "causes HealthMonitor#verify! to refuse probing once the adapter is marked retired" do
        adapter = InFlightProbeAdapter.new("adapter_retire_monitor:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "adapter_retire_monitor", InFlightProbeAdapter, "sqlite3::memory:", :primary)
        monitor = Grant::HealthMonitor.new(adapter, spec)

        adapter.mark_retired!
        expect_raises(Grant::ConnectionFailed) { monitor.verify! }
        adapter.connected?.should be_false
      end
    end
  end
end

describe Grant::HealthMonitor do
  after_each do
    Grant::HealthMonitor.test_mode = true
  end

  describe "#stop" do
    it "stops background monitoring immediately even mid-probe and allows clean restart on a live adapter" do
      release = Channel(Nil).new(1)
      Grant::HealthMonitor.test_mode = false
      adapter = InFlightProbeAdapter.new("stop_monitor:primary", "sqlite3::memory:")
      adapter.database.scalar("SELECT 1")
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        "stop_monitor", InFlightProbeAdapter, "sqlite3::memory:", :primary,
        health_check_interval: 10.milliseconds, health_check_timeout: 10.seconds)
      monitor = Grant::HealthMonitor.new(adapter, spec)

      entered = Channel(Nil).new(1)
      finished = Channel(Nil).new(1)
      adapter.arm_in_flight_gate(entered, release, finished)

      monitor.start
      receive_within(entered, 5.seconds).should be_true

      # Stop wakes the waiting timer fiber immediately instead of waiting 10s
      # for health_check_timeout.
      monitor.stop
      wait_for_condition(1.second) { !monitor.monitoring? }.should be_true
      monitor.monitoring?.should be_false
      adapter.connected?.should be_true

      release.send(nil)
      receive_within(finished, 5.seconds).should be_true

      # Live monitor restarts cleanly on a fresh per-generation stop channel.
      monitor.start
      monitor.monitoring?.should be_true
      monitor.stop
      wait_for_condition(1.second) { !monitor.monitoring? }.should be_true
      monitor.monitoring?.should be_false
      monitor.check_health_now.should be_true
    ensure
      release.try(&.close)
      monitor.try(&.stop)
      adapter.try(&.disconnect!)
    end

    context "at the boundary" do
      it "is idempotent when called multiple times or before start" do
        adapter = InFlightProbeAdapter.new("stop_idle:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "stop_idle", InFlightProbeAdapter, "sqlite3::memory:", :primary)
        monitor = Grant::HealthMonitor.new(adapter, spec)

        monitor.stop
        monitor.stop
        monitor.monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "refuses to start a timer fiber after the adapter is marked retired" do
        Grant::HealthMonitor.test_mode = false
        adapter = InFlightProbeAdapter.new("stop_retired:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "stop_retired", InFlightProbeAdapter, "sqlite3::memory:", :primary,
          health_check_interval: 1.hour)
        monitor = Grant::HealthMonitor.new(adapter, spec)

        adapter.mark_retired!
        monitor.start
        monitor.monitoring?.should be_false
        expect_raises(Grant::ConnectionFailed) { monitor.verify! }
      end
    end
  end

  describe "#monitoring?" do
    it "reports true while the background timer fiber is alive and false after stop" do
      Grant::HealthMonitor.test_mode = false
      adapter = InFlightProbeAdapter.new("monitoring_state:primary", "sqlite3::memory:")
      spec = Grant::ConnectionRegistry::ConnectionSpec.new(
        "monitoring_state", InFlightProbeAdapter, "sqlite3::memory:", :primary,
        health_check_interval: 1.hour)
      monitor = Grant::HealthMonitor.new(adapter, spec)

      monitor.monitoring?.should be_false
      monitor.start
      monitor.monitoring?.should be_true
      monitor.stop
      wait_for_condition(1.second) { !monitor.monitoring? }.should be_true
      monitor.monitoring?.should be_false
    ensure
      monitor.try(&.stop)
    end

    context "at the boundary" do
      it "returns false before start is ever called" do
        adapter = InFlightProbeAdapter.new("monitoring_unstarted:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "monitoring_unstarted", InFlightProbeAdapter, "sqlite3::memory:", :primary)
        Grant::HealthMonitor.new(adapter, spec).monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "remains false when start is called on a retired adapter and verify! raises ConnectionFailed" do
        Grant::HealthMonitor.test_mode = false
        adapter = InFlightProbeAdapter.new("monitoring_retired:primary", "sqlite3::memory:")
        spec = Grant::ConnectionRegistry::ConnectionSpec.new(
          "monitoring_retired", InFlightProbeAdapter, "sqlite3::memory:", :primary)
        monitor = Grant::HealthMonitor.new(adapter, spec)

        adapter.mark_retired!
        monitor.start
        monitor.monitoring?.should be_false
        expect_raises(Grant::ConnectionFailed) { monitor.verify! }
      end
    end
  end
end
