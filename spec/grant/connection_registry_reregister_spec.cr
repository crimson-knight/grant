require "../spec_helper"
require "file_utils"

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

      # Six monitor intervals: a monitor still attached to the old adapter
      # would have probed it, and reopened its pool, several times by now.
      sleep 300.milliseconds

      replaced.connected?.should be_false
    ensure
      Grant::HealthMonitor.test_mode = true
      Grant::ConnectionRegistry.clear_all
      FileUtils.rm_rf(directory) if directory
    end
  end
end
