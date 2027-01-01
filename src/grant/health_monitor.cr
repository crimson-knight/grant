require "log"
require "./settings"

module Grant
  # Monitors database connection health
  class HealthMonitor
    Log = ::Log.for("grant.health_monitor")

    # Test mode flag to disable background operations
    class_property test_mode : Bool = false

    @adapter : Grant::Adapter::Base
    @config : ConnectionRegistry::ConnectionSpec
    @healthy : Atomic(Bool) = Atomic(Bool).new(true)
    @last_check_timestamp : Atomic(Int64) = Atomic(Int64).new(Time.utc.to_unix)
    @check_fiber : Fiber?
    @running : Atomic(Bool) = Atomic(Bool).new(false)
    # True while a probe fiber is still working. At most one probe runs per
    # monitor, so an outage cannot pile up blocked fibers.
    @probing : Atomic(Bool) = Atomic(Bool).new(false)
    @stop_signal = Channel(Nil).new(1)

    def initialize(@adapter : Grant::Adapter::Base, @config : ConnectionRegistry::ConnectionSpec)
    end

    # Starts the background health-probe timer fiber unless `test_mode` is
    # enabled, `Grant.settings.health_checks_enabled?` is `false`, the
    # connection's `health_check?` option is `false`, or monitoring is already
    # running.
    #
    # Under `-Dpreview_mt`, background placement needs `CRYSTAL_WORKERS` of 2
    # or more; with 1 the timer runs on the main thread, so a GUI app should
    # use at least 2 workers or Crystal's default execution contexts.
    def start : Nil
      return if @@test_mode || !Grant.settings.health_checks_enabled? || !@config.health_check?
      return if @running.swap(true)

      @check_fiber = spawn_timer do
        loop do
          select
          when @stop_signal.receive
            break
          when timeout(@config.health_check_interval)
            break unless @running.get
            check_health
          end
        end
      end

      Log.debug { "Started health monitoring for #{@adapter.name}" }
    end

    def stop
      return unless @running.swap(false)

      select
      when @stop_signal.send(nil)
      else
      end
      Log.debug { "Stopped health monitoring for #{@adapter.name}" }
    end

    def healthy? : Bool
      @healthy.get
    end

    # True while the timer fiber that `start` spawned is still running. After
    # `stop` it turns false once that fiber has woken and returned, and from
    # then on the monitor sends no more probes.
    def monitoring? : Bool
      if fiber = @check_fiber
        !fiber.dead?
      else
        false
      end
    end

    def last_check_time : Time
      Time.unix(@last_check_timestamp.get)
    end

    # Probes the adapter now and returns whether it answered.
    def check_health_now : Bool
      check_health
    end

    # Probes the adapter now and raises `Grant::ConnectionFailed` when it did
    # not answer.
    def verify! : Nil
      return if check_health
      raise Grant::ConnectionFailed.new("Connection #{@adapter.name} failed its health check")
    end

    private def check_health : Bool
      Log.trace { "Checking health for #{@adapter.name}" }

      # A probe from an earlier check is still stuck: the connection is
      # unresponsive, and starting another fiber would only add to the pile.
      if @probing.swap(true)
        record_result(false, "previous health check still running")
        return false
      end

      # Buffered so the probe fiber can always deliver its answer and exit, even
      # after this method gave up waiting.
      channel = Channel(Bool).new(1)

      spawn_probe do
        answered = begin
          @adapter.verify!
          true
        rescue ex
          Log.warn { "Health check query failed for #{@adapter.name}: #{ex.message}" }
          false
        end
        @probing.set(false)
        channel.send(answered)
      end

      select
      when result = channel.receive
        record_result(result, nil)
      when timeout(@config.health_check_timeout)
        record_result(false, "timed out (timeout: #{@config.health_check_timeout})")
      end
    end

    {% if flag?(:preview_mt) && !flag?(:execution_context) %}
      @@next_worker_slot = Atomic(UInt16).new(0_u16)

      # Computes the background worker slot to select and the next cursor value
      # within `0...count` so rollover at `count - 1` advances cleanly to `0`
      # without repeating slot `0`.
      private def advance_worker_slot(current : UInt16, count : UInt16) : {UInt16, UInt16}
        raise ArgumentError.new("worker count must be at least 1") if count == 0_u16

        slot = current < count ? current : (current % count)
        next_slot = slot + 1_u16 == count ? 0_u16 : slot + 1_u16
        {slot, next_slot}
      end

      # Atomically claims the next round-robin slot in `0...count` via
      # compare-and-set so the cursor stays bounded and never wraps across an
      # integer width boundary.
      private def claim_background_worker_slot(count : UInt16) : UInt16
        loop do
          current = @@next_worker_slot.get
          slot, next_slot = advance_worker_slot(current, count)
          _, swapped = @@next_worker_slot.compare_and_set(current, next_slot)
          return slot if swapped
        end
      end

      # Picks a non-main `-Dpreview_mt` scheduler worker (`CRYSTAL-MT-*`) in
      # round-robin order so timer fibers avoid worker 0 (the main thread).
      # Returns `nil` when `CRYSTAL_WORKERS=1` leaves only the main thread.
      private def pick_background_worker_thread : Thread?
        workers = [] of Thread
        Thread.each do |thread|
          if thread.name.try(&.starts_with?("CRYSTAL-MT-")) && thread.scheduler?
            workers << thread
          end
        end
        return nil if workers.empty?

        count = workers.size.clamp(1, UInt16::MAX.to_i).to_u16
        slot = claim_background_worker_slot(count)
        workers[slot.to_i]
      end

      # Starts the background timer fiber on a worker thread rather than
      # worker 0 (the main thread) under `-Dpreview_mt`, falling back to
      # `spawn` when `CRYSTAL_WORKERS=1` leaves only the main thread.
      private def spawn_timer(&block : ->) : Fiber
        if target = pick_background_worker_thread
          fiber = Fiber.new(&block)
          fiber.set_current_thread(target)
          fiber.enqueue
          fiber
        else
          spawn(&block)
        end
      end

      # Runs the probe fiber on the caller's thread under `-Dpreview_mt` so
      # round-robin scheduling cannot strand probes on worker 0 (for example,
      # a GUI app's main thread parked in its event loop). Under Crystal's
      # default execution contexts, `spawn(same_thread: true)` is unsupported
      # by `Parallel::Scheduler`, so normal `spawn` runs inside the active
      # context.
      private def spawn_probe(&block : ->) : Nil
        fiber = Fiber.new(&block)
        fiber.set_current_thread
        fiber.enqueue
      end
    {% else %}
      private def spawn_timer(&block : ->) : Fiber
        spawn(&block)
      end

      private def spawn_probe(&block : ->) : Nil
        spawn(&block)
      end
    {% end %}

    private def record_result(result : Bool, failure : String?) : Bool
      previous_health = @healthy.swap(result)
      @last_check_timestamp.set(Time.utc.to_unix)

      if previous_health && !result
        Log.error { "Connection #{@adapter.name} became unhealthy#{failure ? ": #{failure}" : ""}" }
      elsif !previous_health && result
        Log.info { "Connection #{@adapter.name} recovered and is now healthy" }
      end

      result
    end

    # Get health status summary
    def status : NamedTuple(healthy: Bool, last_check: Time, adapter: String)
      {
        healthy:    @healthy.get,
        last_check: Time.unix(@last_check_timestamp.get),
        adapter:    @adapter.name,
      }
    end
  end

  # Manages health monitors for all connections.
  #
  # Reads (`get`, the health predicates) see an immutable hash that writers
  # replace, so resolving an adapter never waits on a lock.
  class HealthMonitorRegistry
    @@monitors = {} of String => HealthMonitor
    @@mutex = Mutex.new

    def self.register(key : String, adapter : Grant::Adapter::Base, config : ConnectionRegistry::ConnectionSpec)
      previous = nil
      monitor = HealthMonitor.new(adapter, config)
      @@mutex.synchronize do
        previous = @@monitors[key]?
        updated = @@monitors.dup
        updated[key] = monitor
        @@monitors = updated
      end

      # Stop the old monitor and start the new one outside the lock.
      # `HealthMonitor#start` skips spawning when test mode, global health
      # checks, or the connection's own `health_check` option disables probes.
      previous.try(&.stop)
      monitor.start
    end

    def self.unregister(key : String)
      removed = nil
      @@mutex.synchronize do
        removed = @@monitors[key]?
        if removed
          updated = @@monitors.dup
          updated.delete(key)
          @@monitors = updated
        end
      end
      removed.try(&.stop)
    end

    def self.get(key : String) : HealthMonitor?
      @@monitors[key]?
    end

    def self.all_healthy? : Bool
      @@monitors.each_value.all?(&.healthy?)
    end

    def self.healthy_connections : Array(String)
      @@monitors.select { |_, monitor| monitor.healthy? }.keys
    end

    def self.unhealthy_connections : Array(String)
      @@monitors.reject { |_, monitor| monitor.healthy? }.keys
    end

    def self.status : Array(NamedTuple(key: String, healthy: Bool, last_check: Time))
      @@monitors.map do |key, monitor|
        {
          key:        key,
          healthy:    monitor.healthy?,
          last_check: monitor.last_check_time,
        }
      end
    end

    def self.clear
      stopped = @@mutex.synchronize do
        current = @@monitors
        @@monitors = {} of String => HealthMonitor
        current
      end
      stopped.each_value(&.stop)
    end
  end
end
