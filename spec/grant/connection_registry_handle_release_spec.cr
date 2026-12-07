require "../spec_helper"
require "file_utils"

# Counts the file descriptors this process has open. /dev/fd lists them on
# both macOS and Linux.
private def open_file_handle_count : Int32
  Dir.children("/dev/fd").size
end

# Registers a SQLite connection to a new file and opens it, so its pool holds
# real file handles (four per connection, measured on macOS).
private def establish_open_sqlite_connection(name : String, directory : String) : Grant::Adapter::Base
  Grant::ConnectionRegistry.establish_connection(
    database: name,
    adapter: Grant::Adapter::Sqlite,
    url: "sqlite3:#{File.join(directory, "#{name}.sqlite3")}",
    role: :primary
  )
  adapter = Grant::ConnectionRegistry.get_adapter(name, :primary)
  adapter.database.scalar("SELECT 1")
  adapter
end

# A spec suite calls `clear_all` once per example and each example opens a
# fresh database. If clearing forgot adapters without closing their pools, a
# suite of a few hundred examples ran out of file handles ("Too many open
# files" at macOS's default of 256). Grant issue #181.
# The count may rise by one or two during the run for reasons outside Grant:
# on macOS the Crystal runtime opens a semaphore for each thread it starts.
# A leak adds four handles per cycle, 160 over the run, so the margin below
# cannot hide one. A warm-up cycle before the baseline starts those threads.
HANDLE_COUNT_MARGIN = 2

private def warm_up_connection_cycle(directory : String) : Nil
  establish_open_sqlite_connection("handle_release_warm_up", directory)
  Grant::ConnectionRegistry.clear_all
end

describe Grant::ConnectionRegistry do
  cycles = 40

  describe ".clear_all" do
    it "keeps the open file handle count flat across establish and clear_all cycles" do
      directory = File.tempname("grant-handle-release")
      Dir.mkdir_p(directory)
      Grant::ConnectionRegistry.clear_all
      warm_up_connection_cycle(directory)
      baseline = open_file_handle_count

      cycles.times do |cycle|
        establish_open_sqlite_connection("handle_release_#{cycle}", directory)
        Grant::ConnectionRegistry.clear_all
      end

      open_file_handle_count.should be <= baseline + HANDLE_COUNT_MARGIN
    ensure
      Grant::ConnectionRegistry.clear_all
      FileUtils.rm_rf(directory) if directory
    end
  end

  describe ".remove_connection" do
    it "keeps the open file handle count flat across establish and remove_connection cycles" do
      directory = File.tempname("grant-handle-release")
      Dir.mkdir_p(directory)
      Grant::ConnectionRegistry.clear_all
      warm_up_connection_cycle(directory)
      baseline = open_file_handle_count

      cycles.times do |cycle|
        name = "handle_release_#{cycle}"
        establish_open_sqlite_connection(name, directory)
        Grant::ConnectionRegistry.remove_connection(name, :primary).should be_true
      end

      open_file_handle_count.should be <= baseline + HANDLE_COUNT_MARGIN
    ensure
      Grant::ConnectionRegistry.clear_all
      FileUtils.rm_rf(directory) if directory
    end
  end

  # The control: the same cycles with the pools left open show the count
  # does grow, so the two examples above would catch a registry that forgets
  # adapters without closing them.
  it "detects handles left open when pools are forgotten without closing" do
    directory = File.tempname("grant-handle-release")
    Dir.mkdir_p(directory)
    Grant::ConnectionRegistry.clear_all
    warm_up_connection_cycle(directory)
    baseline = open_file_handle_count
    forgotten = [] of DB::Database

    cycles.times do |cycle|
      forgotten << DB.open("sqlite3:#{File.join(directory, "forgotten_#{cycle}.sqlite3")}").tap(&.scalar("SELECT 1"))
    end

    open_file_handle_count.should be >= baseline + cycles
  ensure
    forgotten.try(&.each(&.close))
    FileUtils.rm_rf(directory) if directory
  end
end
