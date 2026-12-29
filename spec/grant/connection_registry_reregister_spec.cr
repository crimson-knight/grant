require "../spec_helper"
require "file_utils"

# Counts the sweeps of its `PoolReaper`.
class ReregisterSweptAdapter < Grant::Adapter::Sqlite
  @sweeps = Atomic(UInt32).new(0_u32)

  def sweeps : UInt32
    @sweeps.get
  end

  def forget_sweeps : Nil
    @sweeps.set(0_u32)
  end

  def close_idle_connections(keep : Int32 = 0) : Int32
    @sweeps.add(1_u32)
    super
  end
end

# Registering over a connection closes the adapter it replaces. When the new
# registration is lazy (`url_provider:`), the old adapter's health monitor and
# pool reaper must stop as well: a monitor left running probes the closed
# adapter on its next tick, which reopens its pool, and nothing references that
# adapter any more, so not even `clear_all` closes it again.
describe Grant::ConnectionRegistry do
  describe ".establish_connection over an open connection with a lazy url_provider" do
    it "leaves the replaced adapter closed while health monitoring runs" do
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
        health_check_interval: 50.milliseconds,
        idle_timeout: 50.milliseconds
      )
      replaced = Grant::ConnectionRegistry.get_adapter("reregister", :primary)
      replaced.database.scalar("SELECT 1")

      Grant::ConnectionRegistry.establish_connection(
        database: "reregister",
        adapter: Grant::Adapter::Sqlite,
        url_provider: -> { "sqlite3:#{second_path}" },
        role: :primary,
        health_check_interval: 50.milliseconds,
        idle_timeout: 50.milliseconds
      )

      # A monitor still attached to the old adapter reopens its pool on its
      # next probe (every 50 ms here). Watch for a full second, so a slow runner
      # cannot let a regression through. The idle timeout starts a reaper too,
      # so the replacement path runs with one; a reaper never opens a pool, so
      # this check cannot see one left running. The next example can.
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

    it "stops the replaced adapter's pool reaper" do
      Grant::ConnectionRegistry.clear_all
      Grant::HealthMonitor.test_mode = false
      Grant::ConnectionRegistry.establish_connection(
        database: "reregister_reaper", adapter: ReregisterSweptAdapter, url: "sqlite3::memory:", role: :primary,
        health_check: false, idle_timeout: 20.milliseconds, reaping_frequency: 20.milliseconds)
      adapter = Grant::ConnectionRegistry.get_adapter("reregister_reaper", :primary)
      replaced = adapter.as?(ReregisterSweptAdapter) || fail("the registered adapter is a #{adapter.class}")
      deadline = Time.instant + 5.seconds
      until replaced.sweeps > 0
        fail("no reaper swept the first connection within 5 seconds") if Time.instant > deadline
        sleep 5.milliseconds
      end

      Grant::ConnectionRegistry.establish_connection(
        database: "reregister_reaper", adapter: ReregisterSweptAdapter,
        url_provider: -> { "sqlite3::memory:" }, role: :primary)

      # A sweep already at work may still end, so the watch begins 50 ms later.
      # Fifteen sweeps would fit into it.
      sleep 50.milliseconds
      replaced.forget_sweeps
      sleep 300.milliseconds
      replaced.sweeps.should eq 0
    ensure
      Grant::HealthMonitor.test_mode = true
      Grant::ConnectionRegistry.clear_all
    end
  end
end
