require "./pool_spec_support"

# An adapter whose health probe fails on demand and can be made to hang,
# standing in for a database that goes down and comes back. While a gate is
# set, every probe blocks until the example sends on it.
class C02FlakyAdapter < Grant::Adapter::Sqlite
  @failing = Atomic(Bool).new(false)
  property probe_gate : Channel(Nil)? = nil
  @probes : Int32 = 0
  @probe_mutex = Mutex.new
  @probe_threads = [] of Thread

  def failing? : Bool
    @failing.get
  end

  def failing=(value : Bool) : Bool
    @failing.set(value)
    value
  end

  def probes : Int32
    @probe_mutex.synchronize { @probes }
  end

  def probe_threads : Array(Thread)
    @probe_mutex.synchronize { @probe_threads.dup }
  end

  def ping : Nil
    @probe_mutex.synchronize do
      @probes += 1
      @probe_threads << Thread.current
    end
    if gate = @probe_gate
      gate.receive
    end
    raise IO::Error.new("connection refused") if failing?
  end
end

private def flaky_spec(**options) : Grant::ConnectionRegistry::ConnectionSpec
  Grant::ConnectionRegistry::ConnectionSpec.new(
    "c02_flaky", C02FlakyAdapter, "sqlite3::memory:", :writing, **options)
end

private def wait_until(timeout : Time::Span, &) : Nil
  deadline = Time.instant + timeout
  until yield
    break if Time.instant > deadline
    sleep 10.milliseconds
  end
end

describe Grant::HealthMonitor do
  after_each do
    Grant::ConnectionRegistry.clear_all
    Grant::HealthMonitor.test_mode = true
  end

  it "flips to unhealthy when the probe fails and back when it recovers" do
    adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
    monitor = Grant::HealthMonitor.new(adapter, flaky_spec)

    monitor.check_health_now.should be_true
    monitor.healthy?.should be_true

    adapter.failing = true
    monitor.check_health_now.should be_false
    monitor.healthy?.should be_false
    monitor.status[:healthy].should be_false
    expect_raises(Grant::ConnectionFailed) { monitor.verify! }

    adapter.failing = false
    monitor.check_health_now.should be_true
    monitor.healthy?.should be_true
    monitor.verify!
  end

  it "treats a probe that outlives health_check_timeout as unhealthy" do
    adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
    gate = Channel(Nil).new
    adapter.probe_gate = gate
    monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_timeout: 50.milliseconds))

    # The probe cannot answer until the gate opens, so only the timeout ends the check.
    monitor.check_health_now.should be_false
    monitor.healthy?.should be_false
    gate.send(nil)
  end

  it "leaves no fiber behind after a probe times out and starts no second probe while one is stuck" do
    adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
    gate = Channel(Nil).new
    adapter.probe_gate = gate
    monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_timeout: 30.milliseconds))

    # Five checks while the first probe is stuck at the gate: one probe fiber.
    5.times { monitor.check_health_now.should be_false }
    adapter.probes.should eq 1

    # Once the probe can answer, it delivers into the buffered channel and
    # exits; until then every check reports it as still running. The next
    # check starts the second probe, which answers at once.
    adapter.probe_gate = nil
    gate.send(nil)
    wait_until(10.seconds) { monitor.check_health_now }
    monitor.healthy?.should be_true
    adapter.probes.should eq 2
  end

  it "recovers on the background timer and stops probing once stopped" do
    Grant::HealthMonitor.test_mode = false
    adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
    adapter.failing = true
    monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 20.milliseconds))
    monitor.start

    wait_until(10.seconds) { !monitor.healthy? }
    monitor.healthy?.should be_false

    adapter.failing = false
    wait_until(10.seconds) { monitor.healthy? }
    monitor.healthy?.should be_true

    # Once its timer fiber has finished, nothing is left that could probe.
    monitor.stop
    wait_until(10.seconds) { !monitor.monitoring? }
    monitor.monitoring?.should be_false
    probes_at_stop = adapter.probes
    5.times { Fiber.yield }
    adapter.probes.should eq probes_at_stop
  end

  it "reports monitoring? from start until the timer fiber has stopped" do
    Grant::HealthMonitor.test_mode = false
    adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
    monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 1.hour))
    monitor.monitoring?.should be_false

    monitor.start
    monitor.monitoring?.should be_true

    monitor.stop
    wait_until(10.seconds) { !monitor.monitoring? }
    monitor.monitoring?.should be_false
    adapter.probes.should eq 0
  end

  it "routes get_adapter away from an unhealthy connection and back once it recovers" do
    Grant::ConnectionRegistry.establish_connection(
      database: "c02_health", adapter: C02Support.adapter_class, url: C02Support.url("c02_health"), role: :primary)
    Grant::ConnectionRegistry.establish_connection(
      database: "c02_health", adapter: C02FlakyAdapter, url: "sqlite3::memory:", role: :writing)
    flaky = Grant::ConnectionRegistry.get_adapter("c02_health", :writing).as(C02FlakyAdapter)
    primary = Grant::ConnectionRegistry.get_adapter("c02_health", :primary)
    flaky.same?(primary).should be_false

    flaky.failing = true
    expect_raises(Grant::ConnectionFailed) { Grant::ConnectionRegistry.verify!("c02_health", :writing) }
    Grant::ConnectionRegistry.health_status.find! { |row| row[:key] == "c02_health:writing" }[:healthy].should be_false
    Grant::ConnectionRegistry.get_adapter("c02_health", :writing).same?(primary).should be_true

    flaky.failing = false
    Grant::ConnectionRegistry.verify!("c02_health", :writing)
    Grant::ConnectionRegistry.get_adapter("c02_health", :writing).same?(flaky).should be_true
    C02Support.cleanup
  end

  it "reports connected? without raising when the connection is down or missing" do
    Grant::ConnectionRegistry.establish_connection(
      database: "c02_health", adapter: C02FlakyAdapter, url: "sqlite3::memory:", role: :writing)
    flaky = Grant::ConnectionRegistry.get_adapter("c02_health", :writing).as(C02FlakyAdapter)

    Grant::ConnectionRegistry.connected?("c02_health", :writing).should be_true
    flaky.failing = true
    Grant::ConnectionRegistry.connected?("c02_health", :writing).should be_false
    Grant::ConnectionRegistry.connected?("c02_health", :reading).should be_false
  end

  describe "#check_health_now" do
    it "runs probes on the calling thread under -Dpreview_mt" do
      adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
      monitor = Grant::HealthMonitor.new(adapter, flaky_spec)

      caller_thread = Thread.current
      20.times { monitor.check_health_now.should be_true }
      adapter.probes.should eq 20

      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        adapter.probe_threads.uniq.should eq [caller_thread]
      {% end %}
    end

    context "at the boundary" do
      it "returns true on the first probe after an adapter recovers" do
        adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
        adapter.failing = true
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec)

        monitor.check_health_now.should be_false
        adapter.failing = false
        monitor.check_health_now.should be_true
      end
    end

    context "just past the boundary" do
      it "returns false when a probe outlives health_check_timeout" do
        adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
        gate = Channel(Nil).new
        adapter.probe_gate = gate
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_timeout: 30.milliseconds))

        monitor.check_health_now.should be_false
        gate.send(nil)
      end
    end
  end

  describe "#start" do
    it "keeps background timer probes on a single thread under -Dpreview_mt" do
      Grant::HealthMonitor.test_mode = false
      adapter = C02FlakyAdapter.new("c02_flaky_bg:writing", "sqlite3::memory:")
      monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 5.milliseconds))
      monitor.start

      wait_until(10.seconds) { adapter.probes >= 12 }
      monitor.stop
      wait_until(10.seconds) { !monitor.monitoring? }

      adapter.probes.should be >= 12
      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        adapter.probe_threads.uniq.size.should eq 1
      {% end %}
    end

    it "places background timer fibers on worker threads rather than the main thread under -Dpreview_mt" do
      Grant::HealthMonitor.test_mode = false
      main_thread = Thread.current
      adapters = Array(C02FlakyAdapter).new(16) { |i| C02FlakyAdapter.new("c02_flaky_mt_#{i}:writing", "sqlite3::memory:") }
      monitors = adapters.map { |adapter| Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 5.milliseconds)) }

      begin
        monitors.each(&.start)
        wait_until(10.seconds) { adapters.all? { |adapter| adapter.probe_threads.size >= 2 } }
      ensure
        monitors.each(&.stop)
        wait_until(10.seconds) { monitors.none?(&.monitoring?) }
      end

      adapters.each(&.probe_threads.size.should(be >= 2))
      monitors.each(&.monitoring?.should(be_false))
      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        expected_workers = ENV["CRYSTAL_WORKERS"]?.presence.try(&.to_i?) || 4
        adapters.each do |adapter|
          threads = adapter.probe_threads.uniq
          threads.size.should eq 1
          threads.should_not contain(main_thread) if expected_workers > 1
        end
        if expected_workers > 2
          adapters.flat_map(&.probe_threads).uniq.size.should be > 1
        end
      {% end %}
    end

    context "at the boundary" do
      it "ignores a second start call while already monitoring" do
        Grant::HealthMonitor.test_mode = false
        adapter = C02FlakyAdapter.new("c02_flaky_bg:writing", "sqlite3::memory:")
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 1.hour))

        monitor.start
        monitor.start
        monitor.monitoring?.should be_true

        monitor.stop
        wait_until(10.seconds) { !monitor.monitoring? }
        monitor.monitoring?.should be_false
      end
    end

    context "just past the boundary" do
      it "does not start a timer fiber when test_mode is enabled" do
        Grant::HealthMonitor.test_mode = true
        adapter = C02FlakyAdapter.new("c02_flaky_bg:writing", "sqlite3::memory:")
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 5.milliseconds))

        monitor.start
        monitor.monitoring?.should be_false
      end
    end
  end

  describe "#verify!" do
    it "succeeds when the connection answers" do
      adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
      monitor = Grant::HealthMonitor.new(adapter, flaky_spec)

      monitor.verify!.should be_nil
      monitor.healthy?.should be_true
    end

    context "at the boundary" do
      it "succeeds immediately once a failing adapter recovers" do
        adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
        adapter.failing = true
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec)

        monitor.check_health_now.should be_false
        adapter.failing = false
        monitor.verify!.should be_nil
      end
    end

    context "just past the boundary" do
      it "raises Grant::ConnectionFailed when the probe fails" do
        adapter = C02FlakyAdapter.new("c02_flaky:writing", "sqlite3::memory:")
        adapter.failing = true
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec)

        expect_raises(Grant::ConnectionFailed) { monitor.verify! }
      end
    end
  end
end
