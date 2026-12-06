require "../spec_helper"
require "file_utils"

# Counts the file descriptors this process has open. /dev/fd lists them on
# both macOS and Linux.
private def open_file_handle_count : Int32
  Dir.children("/dev/fd").size
end

# Registers a SQLite connection to a new file and opens it, so its pool holds
# real file handles: the database file, its journal, and the directory scan.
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
describe "Grant::ConnectionRegistry handle release" do
  cycles = 40

  it "keeps the open file handle count flat across establish and clear_all cycles" do
    directory = File.tempname("grant-handle-release")
    Dir.mkdir_p(directory)
    Grant::ConnectionRegistry.clear_all
    baseline = open_file_handle_count

    cycles.times do |cycle|
      establish_open_sqlite_connection("handle_release_#{cycle}", directory)
      Grant::ConnectionRegistry.clear_all
    end

    open_file_handle_count.should be <= baseline
  ensure
    FileUtils.rm_rf(directory) if directory
  end

  it "keeps the open file handle count flat across establish and remove_connection cycles" do
    directory = File.tempname("grant-handle-release")
    Dir.mkdir_p(directory)
    Grant::ConnectionRegistry.clear_all
    baseline = open_file_handle_count

    cycles.times do |cycle|
      name = "handle_release_#{cycle}"
      establish_open_sqlite_connection(name, directory)
      Grant::ConnectionRegistry.remove_connection(name, :primary).should be_true
    end

    open_file_handle_count.should be <= baseline
  ensure
    Grant::ConnectionRegistry.clear_all
    FileUtils.rm_rf(directory) if directory
  end

  # The control: the same cycles with the pools left open show the count
  # does grow, so the two examples above would catch a registry that forgets
  # adapters without closing them.
  it "detects handles left open when pools are forgotten without closing" do
    directory = File.tempname("grant-handle-release")
    Dir.mkdir_p(directory)
    Grant::ConnectionRegistry.clear_all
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
