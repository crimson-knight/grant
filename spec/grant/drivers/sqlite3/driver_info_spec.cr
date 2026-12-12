{% skip_file unless (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}

require "../../../spec_helper"

# Opens a driver connection to a fresh in-memory database on *engine*, runs
# the block, and restores the engine the suite runs on.
private def with_engine_connection(engine : Symbol, &)
  Grant.settings.sqlite_engine = engine
  connection = DB.connect("sqlite3://%3Amemory%3A").as(Grant::SQLite3::Connection)
  begin
    yield connection
  ensure
    connection.close
    Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
  end
end

# Opens a connection on *engine*, closes it, and runs the block on the
# closed connection.
private def with_closed_engine_connection(engine : Symbol, &)
  closed_connection = with_engine_connection(engine) { |connection| connection }
  yield closed_connection
end

describe Grant::SQLite3::Connection do
  {% for engine in [:libsqlite3, :grant] %}
    context "on the {{engine.id}} engine" do
      describe "#driver_name" do
        context "golden behavior" do
          it "returns sqlite3, a name the driver registers" do
            with_engine_connection({{engine}}) do |connection|
              connection.driver_name.should eq("sqlite3")
              DB.driver_class(connection.driver_name).should eq(Grant::SQLite3::Driver)
            end
          end
        end

        context "at the boundary" do
          it "returns sqlite3 for a connection opened through Grant's own scheme" do
            Grant.settings.sqlite_engine = {{engine}}
            begin
              DB.connect("#{Grant::SQLite3::Driver::GRANT_ONLY_SCHEME}://%3Amemory%3A", &.driver_name.should(eq("sqlite3")))
            ensure
              Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
            end
          end
        end

        context "just past the boundary" do
          it "returns sqlite3 once the connection is closed" do
            with_closed_engine_connection({{engine}}, &.driver_name.should(eq("sqlite3")))
          end

          it "gives no connection, and so no name, for a database file that cannot open" do
            Grant.settings.sqlite_engine = {{engine}}
            begin
              expect_raises(DB::ConnectionRefused) do
                DB.connect("sqlite3:#{File.join(File.tempname("grant_missing_directory"), "file.db")}")
              end
            ensure
              Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
            end
          end
        end
      end

      describe "#server_name" do
        context "golden behavior" do
          it "returns SQLite" do
            with_engine_connection({{engine}}) do |connection|
              connection.server_name.should eq("SQLite")
            end
          end
        end

        context "at the boundary" do
          it "returns SQLite for a connection to a database file" do
            path = File.tempname("grant_driver_info", ".sqlite3")
            Grant.settings.sqlite_engine = {{engine}}
            begin
              DB.connect("sqlite3:#{path}", &.server_name.should(eq("SQLite")))
            ensure
              Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
              File.delete(path) if File.exists?(path)
            end
          end
        end

        context "just past the boundary" do
          it "returns SQLite once the connection is closed, not the driver name" do
            with_closed_engine_connection({{engine}}) do |connection|
              connection.server_name.should_not eq("sqlite3")
              connection.server_name.should eq("SQLite")
            end
          end
        end
      end

      describe "#server_version" do
        context "golden behavior" do
          it "returns the version sqlite_version() reports" do
            with_engine_connection({{engine}}) do |connection|
              connection.server_version.should eq(connection.scalar("SELECT sqlite_version()"))
            end
          end
        end

        context "at the boundary" do
          it "returns a version at or above the SQLite Grant requires" do
            with_engine_connection({{engine}}) do |connection|
              reported_version = connection.server_version || fail "server_version is nil"
              major, minor, patch = reported_version.split('.').map(&.to_i)
              (major * 1_000_000 + minor * 1_000 + patch).should be >= Grant::SQLiteVersionCheck::MINIMUM_VERSION
            end
          end
        end

        context "just past the boundary" do
          it "returns the same version once the connection is closed" do
            open_version = with_engine_connection({{engine}}, &.server_version)
            with_closed_engine_connection({{engine}}) do |connection|
              connection.server_version.should_not be_nil
              connection.server_version.should eq(open_version)
            end
          end
        end
      end
    end
  {% end %}
end

describe Grant::SQLite3::Engine::Database do
  describe "#sqlite_version" do
    context "golden behavior" do
      it "returns the linked C library's version on the C engine and the version Grant's engine follows on Grant's" do
        c_library_version = with_engine_connection(:libsqlite3, &.engine_database.sqlite_version)
        grant_engine_version = with_engine_connection(:grant, &.engine_database.sqlite_version)
        c_library_version.should eq(Grant::SQLiteVersionCheck.version_string)
        grant_engine_version.should eq(Grant::SQLiteEngine::Query::Session::SQLITE_VERSION)
      end
    end

    context "at the boundary" do
      it "returns Grant's engine version for a database file Grant's engine opened" do
        path = File.tempname("grant_driver_info", ".sqlite3")
        begin
          code, database = Grant::SQLite3::Engine::GrantEngine.new.open(path)
          code.should eq(Grant::SQLite3::Engine::OK_CODE)
          database.sqlite_version.should eq(Grant::SQLiteEngine::Query::Session::SQLITE_VERSION)
          database.close
        ensure
          File.delete(path) if File.exists?(path)
        end
      end
    end

    context "just past the boundary" do
      it "returns Grant's engine version from a database whose open failed" do
        code, database = Grant::SQLite3::Engine::GrantEngine.new.open(File.join(File.tempname("grant_missing_directory"), "file.db"))
        code.should_not eq(Grant::SQLite3::Engine::OK_CODE)
        database.should be_a(Grant::SQLite3::Engine::GrantEngine::FailedDatabase)
        database.sqlite_version.should eq(Grant::SQLiteEngine::Query::Session::SQLITE_VERSION)
      end
    end
  end
end
