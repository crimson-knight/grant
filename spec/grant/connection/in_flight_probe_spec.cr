require "./pool_spec_support"
require "log/spec"

# Holds one health probe at a chosen point until the example lets it go.
class InFlightProbeGate
  @arrived = Channel(Nil).new(1)
  @open = Channel(Nil).new
  @finished = Channel(Nil).new(1)

  # Called by the probe to hold.
  def hold : Nil
    @arrived.send(nil)
    @open.receive?
  end

  # Called by the probe when its `verify!` ends.
  def finish : Nil
    @finished.send(nil)
  end

  # Waits until the probe is held here.
  def wait_for_arrival : Nil
    wait_for(@arrived, "no probe arrived at the gate")
  end

  # Lets the probe go and waits until its `verify!` has ended.
  def let_the_probe_finish : Nil
    open
    wait_for(@finished, "the probe did not end")
  end

  # A second call does nothing.
  def open : Nil
    @open.close
  end

  private def wait_for(signal : Channel(Nil), failure : String) : Nil
    select
    when signal.receive
    when timeout(5.seconds)
      fail("#{failure} within 5 seconds")
    end
  end
end

{% begin %}
  {% adapter_name = (env("CURRENT_ADAPTER") || "sqlite").capitalize %}

  # The adapter under test. It can hold its next probe, fail one after it has
  # asked the database, and raise when its pool has been closed.
  class InFlightProbeAdapter < Grant::Adapter::{{ adapter_name.id }}
    @next_gate = Atomic(InFlightProbeGate?).new(nil)
    @gate_while_connecting = Atomic(InFlightProbeGate?).new(nil)
    @failing_probes = Atomic(Bool).new(false)
    @disconnect_error : Exception?
    @during_disconnect : Proc(Nil)?

    # The pool that the last probe asked.
    getter probed_pool : DB::Database?

    def fail_probes : Nil
      @failing_probes.set(true)
    end

    def fail_disconnect(error : Exception = IO::Error.new("the socket is already gone")) : Nil
      @disconnect_error = error
    end

    # Runs the block once, at the end of the next `disconnect!`.
    def during_disconnect(&block : -> Nil) : Nil
      @during_disconnect = block
    end

    def repair_disconnect : Nil
      @disconnect_error = nil
    end

    # Holds the next probe before it asks for the pool.
    def hold_next_probe : InFlightProbeGate
      gate = InFlightProbeGate.new
      @next_gate.set(gate)
      gate
    end

    # Holds the next probe while it opens a connection of the current pool,
    # before the pool knows that connection.
    def hold_next_connecting_probe : InFlightProbeGate
      gate = InFlightProbeGate.new
      database.setup_connection { |_| gate.hold }
      @gate_while_connecting.set(gate)
      gate
    end

    def ping : Nil
      super
      raise IO::Error.new("connection refused") if @failing_probes.get
    ensure
      @probed_pool = @_database
    end

    def verify! : Nil
      gate = @next_gate.swap(nil)
      gate.try(&.hold)
      connecting = @gate_while_connecting.swap(nil)
      super
    ensure
      (gate || connecting).try(&.finish)
    end

    def disconnect! : Nil
      super
      work = @during_disconnect
      @during_disconnect = nil
      work.try(&.call)
      @disconnect_error.try { |error| raise error }
    end
  end
{% end %}

private def establish_probed(database : String, **options) : InFlightProbeAdapter
  Grant::ConnectionRegistry.establish_connection(
    **options, database: database, adapter: InFlightProbeAdapter, url: C02Support.url(database), role: :primary)
  probed_adapter(database)
end

# Checked in the background every 10 milliseconds.
private def establish_checked(database : String) : InFlightProbeAdapter
  establish_probed(database, health_check_interval: 10.milliseconds)
end

# Checked only when an example asks for it.
private def establish_quiet(database : String, **options) : InFlightProbeAdapter
  establish_probed(database, **options, health_check: false)
end

private def probed_adapter(database : String) : InFlightProbeAdapter
  adapter = Grant::ConnectionRegistry.get_adapter(database, :primary)
  adapter.as?(InFlightProbeAdapter) ||
    fail("the adapter under \"#{database}:primary\" is a #{adapter.class}, not an InFlightProbeAdapter")
end

# Runs the block while the next probe of *adapter* is held, then lets the probe
# end.
private def during_a_probe(adapter : InFlightProbeAdapter, &) : Nil
  gate = adapter.hold_next_probe
  gate.wait_for_arrival
  yield
  gate.let_the_probe_finish
ensure
  gate.try(&.open)
end

# The probe opened a pool of its own after the first one was closed, and that
# pool is closed as well.
private def expect_probed_pool_closed(adapter : InFlightProbeAdapter, first_pool : DB::Database) : Nil
  probed_pool = adapter.probed_pool || fail("the probe asked no pool")
  probed_pool.same?(first_pool).should be_false
  probed_pool.pool.stats.open_connections.should eq 0
  first_pool.pool.stats.open_connections.should eq 0
  adapter.connected?.should be_false
end

private def expect_close_warning(database : String, message : String? = "the socket is already gone", &) : Nil
  Log.capture("grant") do |logs|
    yield
    entry = logs.check(:warn, /Could not close every connection of #{database}:primary/).entry
    entry.exception.try(&.message).should eq message
  end
end

private def begin_probe_example : Nil
  Grant::ConnectionRegistry.clear_all
  Grant::HealthMonitor.test_mode = false
end

private def end_probe_example : Nil
  Grant::ConnectionRegistry.clear_all
  Grant::HealthMonitor.test_mode = true
end

describe Grant::ConnectionRegistry do
  before_each { begin_probe_example }
  after_each { end_probe_example }
  after_all { C02Support.cleanup }

  describe ".establish_connection" do
    it "an eager replacement during a probe leaves the old pool closed" do
      replaced = establish_checked("probe_eager")
      first_pool = replaced.database
      during_a_probe(replaced) { establish_checked("probe_eager") }
      expect_probed_pool_closed(replaced, first_pool)
      probed_adapter("probe_eager").same?(replaced).should be_false
      probed_adapter("probe_eager").active?.should be_true
      probed_adapter("probe_eager").connected?.should be_true
    end

    it "a lazy replacement during a probe leaves the old pool closed" do
      replaced = establish_checked("probe_lazy")
      first_pool = replaced.database
      during_a_probe(replaced) do
        Grant::ConnectionRegistry.establish_connection(
          database: "probe_lazy", adapter: InFlightProbeAdapter,
          url_provider: -> { C02Support.url("probe_lazy") }, role: :primary)
      end
      Grant::HealthMonitorRegistry.get("probe_lazy:primary").should be_nil
      expect_probed_pool_closed(replaced, first_pool)
      probed_adapter("probe_lazy").same?(replaced).should be_false
      probed_adapter("probe_lazy").active?.should be_true
    end

    context "at the boundary" do
      it "a probe that is still connecting at the replacement closes its connection" do
        replaced = establish_quiet("probe_connecting", initial_pool_size: 0)
        first_pool = replaced.database
        gate = replaced.hold_next_connecting_probe
        spawn { replaced.active? }
        gate.wait_for_arrival
        first_pool.pool.stats.in_flight_connections.should eq 1

        establish_quiet("probe_connecting")
        gate.let_the_probe_finish

        replaced.probed_pool.should be_nil
        first_pool.pool.stats.open_connections.should eq 0
        replaced.connected?.should be_false
      ensure
        gate.try(&.open)
      end
    end

    context "just past the boundary: closing the old pool raises" do
      it "a replacement logs the error and leaves the new connection usable" do
        replaced = establish_quiet("probe_refusing")
        replaced.active?.should be_true
        replaced.fail_disconnect

        expect_close_warning("probe_refusing") { establish_quiet("probe_refusing") }

        replacement = probed_adapter("probe_refusing")
        replacement.same?(replaced).should be_false
        replacement.open(&.scalar("SELECT 1")).should eq 1
      end

      it "a probe that ends after the replacement logs the error and still answers" do
        replaced = establish_quiet("probe_late_refusing")
        monitor = Grant::HealthMonitorRegistry.get("probe_late_refusing:primary") || fail("no monitor is registered")
        establish_quiet("probe_late_refusing")
        replaced.fail_disconnect

        expect_close_warning("probe_late_refusing") { monitor.check_health_now.should be_true }
      end
    end
  end

  describe ".remove_connection" do
    it "a removal during a probe leaves the pool closed" do
      removed = establish_checked("probe_remove")
      first_pool = removed.database
      during_a_probe(removed) { Grant::ConnectionRegistry.remove_connection("probe_remove", :primary).should be_true }
      expect_probed_pool_closed(removed, first_pool)
    end

    context "at the boundary" do
      it "a new check interval and then a removal during a probe leave the pool closed" do
        removed = establish_checked("probe_interval")
        first_pool = removed.database
        during_a_probe(removed) do
          Grant::ConnectionRegistry.configure_database("probe_interval", health_check_interval: 1.hour)
          Grant::ConnectionRegistry.remove_connection("probe_interval", :primary).should be_true
        end
        expect_probed_pool_closed(removed, first_pool)
      end
    end

    context "just past the boundary: closing the pool raises" do
      it "a removal logs the error and returns true" do
        removed = establish_quiet("probe_remove_refusing")
        removed.active?.should be_true
        removed.fail_disconnect
        expect_close_warning("probe_remove_refusing") do
          Grant::ConnectionRegistry.remove_connection("probe_remove_refusing", :primary).should be_true
        end
        Grant::ConnectionRegistry.connection_exists?("probe_remove_refusing", :primary).should be_false
      end

      it "a removal logs an error of the database driver" do
        removed = establish_quiet("probe_driver_error")
        failure = expect_raises(Grant::ErrorBase) { removed.open(&.scalar("SELECT 1 FROM no_such_table")) }
        driver_error = failure.cause || fail("the driver's error is missing")
        removed.fail_disconnect(driver_error)
        expect_close_warning("probe_driver_error", driver_error.message) do
          Grant::ConnectionRegistry.remove_connection("probe_driver_error", :primary).should be_true
        end
      end

      it "a removal raises an error that does not come from the database" do
        removed = establish_quiet("probe_other_error")
        removed.fail_disconnect(ArgumentError.new("a mistake in the adapter"))
        expect_raises(ArgumentError, "a mistake in the adapter") do
          Grant::ConnectionRegistry.remove_connection("probe_other_error", :primary)
        end
      end
    end
  end

  describe ".clear_all" do
    it "clear_all during the probes of two connections leaves both pools closed" do
      first = establish_checked("probe_clear_one")
      second = establish_checked("probe_clear_two")
      first_pool = first.database
      second_pool = second.database
      during_a_probe(first) do
        during_a_probe(second) { Grant::ConnectionRegistry.clear_all }
      end
      expect_probed_pool_closed(first, first_pool)
      expect_probed_pool_closed(second, second_pool)
    end

    context "at the boundary: verify! of a connection without a monitor" do
      it "clear_all during the check leaves the pool closed" do
        removed = establish_quiet("probe_verify")
        first_pool = removed.database
        Grant::HealthMonitorRegistry.clear
        gate = removed.hold_next_probe
        spawn { Grant::ConnectionRegistry.verify!("probe_verify", :primary) }
        gate.wait_for_arrival
        Grant::ConnectionRegistry.clear_all
        gate.let_the_probe_finish
        expect_probed_pool_closed(removed, first_pool)
      ensure
        gate.try(&.open)
      end
    end

    context "just past the boundary: closing one pool raises" do
      it "clear_all logs the error and closes the other pools" do
        refusing = establish_quiet("probe_clear_refusing")
        other = establish_quiet("probe_clear_other")
        {refusing.active?, other.active?}.should eq({true, true})
        refusing.fail_disconnect
        expect_close_warning("probe_clear_refusing") { Grant::ConnectionRegistry.clear_all }
        other.connected?.should be_false
      end
    end
  end
end

describe Grant::Adapter::Base do
  before_each { begin_probe_example }
  after_each { end_probe_example }
  after_all { C02Support.cleanup }

  describe "#verify!" do
    it "leaves the pool of a registered connection open" do
      adapter = establish_quiet("probe_registered")
      pool = adapter.database
      adapter.verify!
      adapter.database.same?(pool).should be_true
      pool.pool.stats.open_connections.should be > 0
    end

    context "at the boundary: a reference to a removed connection" do
      it "answers each time and leaves no pool open" do
        removed = establish_quiet("probe_reference")
        first_pool = removed.database
        Grant::ConnectionRegistry.remove_connection("probe_reference", :primary)
        2.times do
          removed.verify!
          expect_probed_pool_closed(removed, first_pool)
        end
      end

      it "a check that begins and ends while the pool closes leaves no pool open" do
        removed = establish_quiet("probe_during_close")
        first_pool = removed.database
        removed.during_disconnect { removed.verify! }
        Grant::ConnectionRegistry.remove_connection("probe_during_close", :primary)
        expect_probed_pool_closed(removed, first_pool)
      end
    end

    context "just past the boundary: the database of a removed connection does not answer" do
      it "raises and leaves no pool open" do
        removed = establish_quiet("probe_failing")
        first_pool = removed.database
        Grant::ConnectionRegistry.remove_connection("probe_failing", :primary)
        removed.fail_probes
        expect_raises(Grant::ConnectionFailed, "Could not reach probe_failing:primary: connection refused") { removed.verify! }
        expect_probed_pool_closed(removed, first_pool)
      end
    end
  end

  describe "#disconnect!" do
    it "closes a connection that was still being opened, and the next use opens a new pool" do
      adapter = establish_quiet("probe_opening", initial_pool_size: 0)
      first_pool = adapter.database
      gate = adapter.hold_next_connecting_probe
      spawn { adapter.active? }
      gate.wait_for_arrival
      adapter.disconnect!
      gate.let_the_probe_finish
      first_pool.pool.stats.open_connections.should eq 0
      adapter.open(&.scalar("SELECT 1")).should eq 1
      adapter.database.same?(first_pool).should be_false
    ensure
      gate.try(&.open)
    end

    context "at the boundary" do
      it "disconnect_all! during a probe keeps the connection registered and the probe's pool open" do
        adapter = establish_checked("probe_disconnect")
        during_a_probe(adapter) { Grant::ConnectionRegistry.disconnect_all! }
        adapter.connected?.should be_true
        probed_adapter("probe_disconnect").same?(adapter).should be_true
        adapter.open(&.scalar("SELECT 1")).should eq 1
      end

      it "closes the pool that a statement opened on a reference to a removed connection" do
        removed = establish_quiet("probe_statement")
        Grant::ConnectionRegistry.remove_connection("probe_statement", :primary)
        removed.open(&.scalar("SELECT 1")).should eq 1
        reopened = removed.database
        removed.open(&.scalar("SELECT 2")).should eq 2
        removed.database.same?(reopened).should be_true
        reopened.pool.stats.open_connections.should be > 0
        removed.disconnect!
        reopened.pool.stats.open_connections.should eq 0
      end
    end

    context "just past the boundary: closing the pool raises" do
      it "still raises, unlike a removal" do
        adapter = establish_quiet("probe_disconnect_refusing")
        adapter.fail_disconnect
        expect_raises(IO::Error, "the socket is already gone") { adapter.disconnect! }
        expect_raises(IO::Error, "the socket is already gone") { Grant::ConnectionRegistry.disconnect_all! }
      ensure
        adapter.try(&.repair_disconnect)
      end
    end
  end
end
