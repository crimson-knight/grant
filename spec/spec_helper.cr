require "mysql"
require "../src/grant/drivers/pg/pg"
require "../src/grant/drivers/sqlite3/sqlite3"
# The suite runs every SQLite spec on either engine (GRANT_SQLITE_ENGINE
# below), so it compiles Grant's own engine in, as an app that requires
# `grant/adapter/sqlite/grant_engine` has it.
require "../src/grant/drivers/sqlite3/grant_engine"

# The suite runs with BigDecimal support compiled in, as an app that requires
# `grant/big_decimal` has it. `spec/grant/big_decimal_opt_in_spec.cr` and
# `scripts/check_gmp_linkage.rb` build programs on the default path.
require "../src/grant/big_decimal"

# Enable test mode for HealthMonitor to prevent background fibers in tests
require "../src/grant"
Grant::HealthMonitor.test_mode = true

# GRANT_SQL_CAPTURE names a file that receives every statement a SQLite
# connection prepares, one per line (scripts/capture_sql_corpus.sh sets it).
GRANT_SQL_CAPTURE_IO = if capture_path = ENV["GRANT_SQL_CAPTURE"]?
                         File.open(capture_path, "a").tap(&.sync = true)
                       end
Grant.settings.sqlite_statement_capture = GRANT_SQL_CAPTURE_IO

# GRANT_SQLITE_ENGINE=grant runs the SQLite specs on Grant's own engine
# instead of libsqlite3 (scripts/spec-groups.sh passes the environment on).
GRANT_SQLITE_ENGINE = ENV["GRANT_SQLITE_ENGINE"]? == "grant" ? :grant : :libsqlite3
Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE

CURRENT_ADAPTER = ENV["CURRENT_ADAPTER"]? || "sqlite"
ADAPTER_URL     = ENV["#{CURRENT_ADAPTER.upcase}_DATABASE_URL"]? || if CURRENT_ADAPTER == "sqlite"
  "sqlite3:./grant_green.db"
else
  raise "Set #{CURRENT_ADAPTER.upcase}_DATABASE_URL to run the #{CURRENT_ADAPTER} specs"
end
ADAPTER_REPLICA_URL = ENV["#{CURRENT_ADAPTER.upcase}_REPLICA_URL"]? || ADAPTER_URL

# Goes in front of the name of every further database a spec creates on the
# server. scripts/shared_server_specs.rb sets it to its run name plus "_", so
# that on a server other work shares, the run can find and drop all of them.
SPEC_DATABASE_PREFIX = ENV["GRANT_SPEC_DATABASE_PREFIX"]? || ""

case CURRENT_ADAPTER
when "pg"
  Grant::Connections << Grant::Adapter::Pg.new(name: CURRENT_ADAPTER, url: ADAPTER_URL)
  Grant::Connections << {name: "pg_with_replica", writer: ADAPTER_URL, reader: ADAPTER_REPLICA_URL, adapter_type: Grant::Adapter::Pg}
when "mysql"
  Grant::Connections << Grant::Adapter::Mysql.new(name: CURRENT_ADAPTER, url: ADAPTER_URL)
  Grant::Connections << {name: "mysql_with_replica", writer: ADAPTER_URL, reader: ADAPTER_REPLICA_URL, adapter_type: Grant::Adapter::Mysql}
when "sqlite"
  Grant::Connections << Grant::Adapter::Sqlite.new(name: CURRENT_ADAPTER, url: ADAPTER_URL)
  Grant::Connections << {name: "sqlite_with_replica", writer: ADAPTER_URL, reader: ADAPTER_REPLICA_URL, adapter_type: Grant::Adapter::Sqlite}
else
  raise "Unknown adapter #{CURRENT_ADAPTER}"
end

require "spec"
require "../src/adapter/**"
require "./spec_models"
require "./mocks/**"

Spec.before_suite do
  Grant.settings.default_timezone = Grant::TIME_ZONE
  {% if flag?(:spec_logs) %}
    ::Log.builder.bind(
      # source: "spec.client",
      source: "*",
      level: ::Log::Severity::Trace,
      backend: ::Log::IOBackend.new(STDOUT, dispatcher: :sync),
    )
  {% end %}
end

Spec.before_each do
  # I have no idea why this is needed, but it is.
  Grant.settings.default_timezone = Grant::TIME_ZONE
end

{% if (env("CURRENT_ADAPTER") || "sqlite") == "mysql" && !flag?(:issue_473) %}
  Spec.after_each do
    # https://github.com/amberframework/granite/issues/473
    Grant::Connections["mysql"].not_nil![:writer].try &.database.pool.close
  end
{% end %}

# Several registry specs intentionally clear all connections. Restore the
# adapter-backed defaults after each example so later files do not resolve
# their default model connection through whichever fixture registered last.
private def restore_default_spec_connections
  adapter_type = case CURRENT_ADAPTER
                 when "pg"
                   Grant::Adapter::Pg
                 when "mysql"
                   Grant::Adapter::Mysql
                 else
                   Grant::Adapter::Sqlite
                 end

  unless Grant::ConnectionRegistry.connection_exists?(CURRENT_ADAPTER, :primary)
    Grant::ConnectionRegistry.establish_connection(
      database: CURRENT_ADAPTER,
      adapter: adapter_type,
      url: ADAPTER_URL,
      role: :primary
    )
  end

  replica_database = "#{CURRENT_ADAPTER}_with_replica"
  unless Grant::ConnectionRegistry.connection_exists?(replica_database, :writing)
    Grant::ConnectionRegistry.establish_connection(
      database: replica_database,
      adapter: adapter_type,
      url: ADAPTER_URL,
      role: :writing
    )
  end

  if ADAPTER_REPLICA_URL != ADAPTER_URL && !Grant::ConnectionRegistry.connection_exists?(replica_database, :reading)
    Grant::ConnectionRegistry.establish_connection(
      database: replica_database,
      adapter: adapter_type,
      url: ADAPTER_REPLICA_URL,
      role: :reading
    )
  end
end

private def restore_default_spec_runtime_state
  # Specs can change process-wide settings and fiber-local tenancy in addition
  # to clearing connections. Restore them before the next file's before_all.
  Grant.settings.default_timezone = Grant::TIME_ZONE
  Grant.settings.index_hint_mode = :warn
  Grant.settings.in_clause_limit = 1000
  Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
  Grant.settings.sqlite_statement_capture = GRANT_SQL_CAPTURE_IO
  Grant::Tenant.clear
  Grant::HealthMonitor.test_mode = true
  Grant.settings.health_checks_enabled = true

  # Drop every class's contexts (connected_to leftovers and connecting_to that
  # a failed example never reset), not only those Grant::Base owns.
  Fiber.current.grant_connection_state = nil
  restore_default_spec_connections
  Grant::ConnectionRegistry.default_database = CURRENT_ADAPTER

  Log.builder.clear
  {% if flag?(:spec_logs) %}
    Log.builder.bind(
      source: "*",
      level: Log::Severity::Trace,
      backend: Log::IOBackend.new(STDOUT, dispatcher: :sync),
    )
  {% end %}
end

Spec.before_each do
  restore_default_spec_runtime_state
end

Spec.after_each do
  restore_default_spec_runtime_state
end
