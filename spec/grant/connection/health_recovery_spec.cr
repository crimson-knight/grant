require "./pool_spec_support"

# An adapter whose health probe fails on demand and can be made to hang,
# standing in for a database that goes down and comes back. While a gate is
# set, every probe blocks until the example sends on it.
class C02FlakyAdapter < Grant::Adapter::Sqlite
  @failing = Atomic(Bool).new(false)
  @probe_gate : Channel(Nil)? = nil
  @probes : UInt32 = 0_u32
  @probe_mutex = Mutex.new
  @probe_threads = [] of Thread

  def failing? : Bool
    @failing.get
  end

  def failing=(value : Bool) : Bool
    @failing.set(value)
    value
  end

  def probe_gate : Channel(Nil)?
    @probe_mutex.synchronize { @probe_gate }
  end

  def probe_gate=(value : Channel(Nil)?) : Channel(Nil)?
    @probe_mutex.synchronize { @probe_gate = value }
  end

  def probes : UInt32
    @probe_mutex.synchronize { @probes }
  end

  def probe_threads : Array(Thread)
    @probe_mutex.synchronize { @probe_threads.dup }
  end

  def ping : Nil
    gate = @probe_mutex.synchronize do
      @probes += 1_u32
      @probe_threads << Thread.current
      @probe_gate
    end
    if gate
      gate.receive
    end
    raise IO::Error.new("connection refused") if failing?
  end
end

{% if flag?(:preview_mt) && !flag?(:execution_context) %}
  private class C02WorkerSlotProbe < Grant::HealthMonitor
    def advance(current : UInt16, count : UInt16) : {UInt16, UInt16}
      advance_worker_slot(current, count)
    end

    def claim(count : UInt16) : UInt16
      claim_background_worker_slot(count)
    end
  end
{% end %}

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

      wait_until(10.seconds) { adapter.probes >= 12_u32 }
      monitor.stop
      wait_until(10.seconds) { !monitor.monitoring? }

      adapter.probes.should be >= 12_u32
      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        adapter.probe_threads.uniq.size.should eq 1
      {% end %}
    end

    it "schedules background timer fibers off the main thread in exact round-robin order under -Dpreview_mt" do
      Grant::HealthMonitor.test_mode = false
      adapters = Array.new(12) { |i| C02FlakyAdapter.new("c02_flaky_bg_#{i}:writing", "sqlite3::memory:") }
      monitors = adapters.map do |adapter|
        Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 5.milliseconds))
      end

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
        main_thread : Thread? = nil
        Thread.each do |thread|
          if thread.name.nil? && thread.scheduler?
            main_thread = thread
            break
          end
        end
        main_thread.should_not be_nil

        expected_workers = ENV["CRYSTAL_WORKERS"]?.presence.try(&.to_u8?) || 4_u8
        monitor_threads = adapters.map do |adapter|
          threads = adapter.probe_threads.uniq
          threads.size.should eq 1
          threads.first
        end

        if expected_workers == 1_u8
          monitor_threads.uniq.should eq [main_thread]
        else
          monitor_threads.should_not contain(main_thread)
          expected_background = (expected_workers - 1_u8).to_i
          if expected_background == 1
            monitor_threads.uniq.size.should eq 1
          else
            first_cycle = monitor_threads[0, expected_background]
            first_cycle.uniq.size.should eq expected_background
            monitor_threads[expected_background].should eq first_cycle[0]
            monitor_threads.each_with_index do |thread, idx|
              thread.should eq first_cycle[idx % expected_background]
            end
          end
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

      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        it "rotates background worker slots cleanly across smallest, three-worker, and UInt16::MAX rollovers" do
          probe = C02WorkerSlotProbe.new(C02FlakyAdapter.new("c02_slot:writing", "sqlite3::memory:"), flaky_spec)

          # Smallest valid worker count (CRYSTAL_WORKERS=2 -> 1 background worker).
          probe.advance(0_u16, 1_u16).should eq({0_u16, 0_u16})

          # Three background workers (CRYSTAL_WORKERS=4): picks 1-3 visit 0, 1, 2
          # and pick 4 returns to 0 with no repeated slot across rollover.
          cursor = 0_u16
          picks = Array(UInt16).new(4) do
            slot, cursor = probe.advance(cursor, 3_u16)
            slot
          end
          picks.should eq [0_u16, 1_u16, 2_u16, 0_u16]
          cursor.should eq 1_u16

          # Cursor just before, at, and after rollover at count = 3.
          probe.advance(1_u16, 3_u16).should eq({1_u16, 2_u16})
          probe.advance(2_u16, 3_u16).should eq({2_u16, 0_u16})
          probe.advance(0_u16, 3_u16).should eq({0_u16, 1_u16})

          # Cursor already at or above count (for example if worker count shrinks).
          probe.advance(3_u16, 3_u16).should eq({0_u16, 1_u16})
          probe.advance(UInt16::MAX, 3_u16).should eq({0_u16, 1_u16})

          # Largest valid worker count (UInt16::MAX): just before, at, and after rollover.
          max_count = UInt16::MAX
          probe.advance(max_count - 2_u16, max_count).should eq({max_count - 2_u16, max_count - 1_u16})
          probe.advance(max_count - 1_u16, max_count).should eq({max_count - 1_u16, 0_u16})
          probe.advance(0_u16, max_count).should eq({0_u16, 1_u16})

          # Atomic CAS claiming rotates cleanly through all three slots and wraps back to the first.
          claimed = Array.new(6) { probe.claim(3_u16) }
          claimed[0, 3].uniq.size.should eq 3
          claimed[3, 3].should eq claimed[0, 3]
        end
      {% end %}
    end

    context "just past the boundary" do
      it "does not start a timer fiber when test_mode is enabled" do
        Grant::HealthMonitor.test_mode = true
        adapter = C02FlakyAdapter.new("c02_flaky_bg:writing", "sqlite3::memory:")
        monitor = Grant::HealthMonitor.new(adapter, flaky_spec(health_check_interval: 5.milliseconds))

        monitor.start
        monitor.monitoring?.should be_false
      end

      {% if flag?(:preview_mt) && !flag?(:execution_context) %}
        it "rejects a zero background worker count" do
          probe = C02WorkerSlotProbe.new(C02FlakyAdapter.new("c02_slot:writing", "sqlite3::memory:"), flaky_spec)

          expect_raises(ArgumentError, "worker count must be at least 1") do
            probe.advance(0_u16, 0_u16)
          end
          expect_raises(ArgumentError, "worker count must be at least 1") do
            probe.claim(0_u16)
          end
        end
      {% end %}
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
