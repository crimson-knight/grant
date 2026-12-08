require "log"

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
    @lifecycle_mutex = Mutex.new
    @check_fiber : Fiber?
    @running : Atomic(Bool) = Atomic(Bool).new(false)
    # Incremented on every `stop` so a background probe queued before `stop`
    # skips probing even if the monitor is later restarted.
    @stop_epoch : Atomic(UInt64) = Atomic(UInt64).new(0_u64)
    # True while a probe fiber is still working. At most one probe runs per
    # monitor, so an outage cannot pile up blocked fibers.
    @probing : Atomic(Bool) = Atomic(Bool).new(false)
    # Per-generation unbuffered channel closed by `stop` to wake both the timer
    # sleep and any in-progress `check_health` wait immediately.
    @stop_signal : Channel(Nil)? = nil

    def initialize(@adapter : Grant::Adapter::Base, @config : ConnectionRegistry::ConnectionSpec)
    end

    # Starts background health probes for `@adapter` unless `@@test_mode` is
    # enabled, `@adapter` is retired, or monitoring is already running.
    def start : Nil
      started = @lifecycle_mutex.synchronize do
        next false if @@test_mode || @adapter.retired? || @running.get

        @running.set(true)
        start_epoch = @stop_epoch.get
        stop_signal = Channel(Nil).new
        @stop_signal = stop_signal
        @check_fiber = spawn do
          loop do
            select
            when stop_signal.receive?
              break
            when timeout(@config.health_check_interval)
              break if @adapter.retired? || !@running.get || @stop_epoch.get != start_epoch
              check_health(from_background: true, expected_epoch: start_epoch, stop_signal: stop_signal)
            end
          end
        end
        true
      end

      Log.debug { "Started health monitoring for #{@adapter.name}" } if started
    end

    # Stops background health probes and closes the active stop signal so the
    # timer fiber and any in-progress `check_health` wait wake immediately.
    def stop : Nil
      stopped = @lifecycle_mutex.synchronize do
        @stop_epoch.add(1_u64)
        was_running = @running.swap(false)
        if signal = @stop_signal
          @stop_signal = nil
          signal.close
        end
        was_running
      end

      Log.debug { "Stopped health monitoring for #{@adapter.name}" } if stopped
    end

    def healthy? : Bool
      @healthy.get
    end

    # True while the timer fiber that `start` spawned is still running. After
    # `stop` it turns false once that fiber has woken and returned, and from
    # then on the monitor sends no more probes.
    def monitoring? : Bool
      fiber = @lifecycle_mutex.synchronize { @check_fiber }
      fiber ? !fiber.dead? : false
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

    private def check_health(from_background : Bool = false, expected_epoch : UInt64? = nil, stop_signal : Channel(Nil)? = nil) : Bool
      return false if probe_cancelled?(from_background, expected_epoch)
      Log.trace { "Checking health for #{@adapter.name}" }

      # A probe from an earlier check is still stuck: the connection is
      # unresponsive, and starting another fiber would only add to the pile.
      if @probing.swap(true)
        return false if probe_cancelled?(from_background, expected_epoch)
        record_result(false, "previous health check still running")
        return false
      end

      # Buffered so the probe fiber can always deliver its answer and exit, even
      # after this method gave up waiting. `nil` means the probe was skipped
      # because the monitor was stopped or its adapter retired before probing.
      channel = Channel(Bool?).new(1)

      spawn_probe do
        answered : Bool? = nil
        probed = false
        begin
          unless probe_cancelled?(from_background, expected_epoch)
            probed = true
            @adapter.verify!
            answered = true
          end
        rescue ex
          Log.warn { "Health check query failed for #{@adapter.name}: #{ex.message}" }
          answered = false
        ensure
          begin
            disconnect_retired_adapter if probed
          ensure
            @probing.set(false)
            channel.send(answered)
          end
        end
      end

      await_probe_result(channel, from_background, expected_epoch, stop_signal)
    end

    private def await_probe_result(channel : Channel(Bool?), from_background : Bool, expected_epoch : UInt64?, stop_signal : Channel(Nil)?) : Bool
      if stop_signal
        select
        when result = channel.receive
          record_probe_outcome(result, from_background, expected_epoch)
        when stop_signal.receive?
          false
        when timeout(@config.health_check_timeout)
          record_probe_timeout(from_background, expected_epoch)
        end
      else
        select
        when result = channel.receive
          record_probe_outcome(result, from_background, expected_epoch)
        when timeout(@config.health_check_timeout)
          record_probe_timeout(from_background, expected_epoch)
        end
      end
    end

    private def record_probe_outcome(result : Bool?, from_background : Bool, expected_epoch : UInt64?) : Bool
      return false if result.nil? || probe_cancelled?(from_background, expected_epoch)
      record_result(result, nil)
    end

    private def record_probe_timeout(from_background : Bool, expected_epoch : UInt64?) : Bool
      return false if probe_cancelled?(from_background, expected_epoch)
      record_result(false, "timed out (timeout: #{@config.health_check_timeout})")
    end

    private def probe_cancelled?(from_background : Bool, expected_epoch : UInt64?) : Bool
      return true if @adapter.retired?
      return false unless from_background
      !@running.get || (!expected_epoch.nil? && @stop_epoch.get != expected_epoch)
    end

    private def disconnect_retired_adapter : Nil
      return unless @adapter.retired?
      @adapter.disconnect!
    rescue ex : IO::Error | DB::Error | Grant::ErrorBase
      Log.warn { "Failed to close retired adapter #{@adapter.name} after in-flight health probe: #{ex.message}" }
    end

    # Runs the probe fiber on the caller's thread under `-Dpreview_mt` so
    # round-robin scheduling cannot strand probes on worker 0 (for example,
    # a GUI app's main thread parked in its event loop). Under Crystal's
    # default execution contexts, `spawn(same_thread: true)` is unsupported by
    # `Parallel::Scheduler`, so normal `spawn` runs inside the active context.
    {% if flag?(:preview_mt) && !flag?(:execution_context) %}
      private def spawn_probe(&block : ->) : Nil
        fiber = Fiber.new { block.call }
        fiber.set_current_thread
        fiber.enqueue
      end
    {% else %}
      private def spawn_probe(&block : ->) : Nil
        spawn { block.call }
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
      previous.try(&.stop)
      monitor.start unless HealthMonitor.test_mode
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
