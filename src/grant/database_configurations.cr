require "yaml"
require "../adapter/registry"
require "./connection_registry"

module Grant
  # Raised when a database configuration file or lookup is invalid, or when a
  # value in the hash of `Grant::ConnectionRegistry.establish_connections` has
  # the wrong type.
  class DatabaseConfigurationError < Grant::ErrorBase
  end

  # One named database of one environment: the typed equivalent of an entry in
  # `database.yml`.
  struct DatabaseConfig
    getter name : String
    getter env : String
    # The `adapter:` key, or the URL scheme when the entry has none.
    getter adapter_name : String
    getter url : String
    getter pool_size : Int32
    getter? replica : Bool
    getter? database_tasks : Bool
    # The logical database a replica reads for; `name` for a primary.
    getter database : String

    def initialize(@name, @env, @adapter_name, @url, @pool_size = 25, @replica = false,
                   @database_tasks = true, database : String? = nil)
      @database = database || @name
    end

    # The adapter class for `adapter_name`. Resolved on use, so a file can
    # describe environments whose adapter this build does not require (a
    # SQLite-only test build loading a PostgreSQL production entry); raises
    # `Grant::UnknownAdapterError` when the adapter is not required.
    def adapter : Grant::Adapter::Base.class
      Grant::Adapter::Registry.for_scheme(adapter_name)
    end

    # The adapter class, or `nil` when it is not required in this build.
    def adapter? : Grant::Adapter::Base.class | Nil
      Grant::Adapter::Registry.for_scheme?(adapter_name)
    end

    # The connection role this entry registers under.
    def role : Symbol
      replica? ? :reading : :writing
    end

    # The URL scheme, or `nil` if it has none.
    def scheme : String?
      Grant::Adapter::Registry.scheme_of(url)
    end

    # The URL with any credentials replaced, safe to log.
    def redacted_url : String
      Grant::Adapter::Registry.redact(url)
    end
  end

  # Declarative, per-environment multi-database configuration.
  #
  # ```yaml
  # production:
  #   primary:
  #     url: postgres://localhost/app
  #     pool: 10
  #   primary_replica:
  #     url: postgres://replica/app
  #     replica: true          # registered under the reading role of "primary"
  #   analytics:
  #     url: sqlite3:./analytics.db
  #     database_tasks: false
  # ```
  #
  # A file with one database per environment, the two-tier form of a plain
  # Rails `database.yml`, names no database: it is the `primary` one.
  #
  # ```yaml
  # production:
  #   adapter: postgres
  #   url: postgres://localhost/app
  #   pool: 10
  # ```
  #
  # The adapter comes from the entry's `adapter:` key or, without one, from
  # the URL scheme (`Grant::Adapter::Registry`). For the *current* environment
  # `DATABASE_URL` replaces the url of the primary entry and `<NAME>_DATABASE_URL`
  # (for example `ANALYTICS_DATABASE_URL`) that of the named entry; both
  # create the entry when the file lacks it. The environment is read through
  # the `env_lookup` proc so tests and apps decide where values come from.
  class DatabaseConfigurations
    # The file shape of one entry.
    struct Entry
      include YAML::Serializable

      getter url : String?
      getter adapter : String?
      getter pool : Int32 = 25
      getter replica : Bool = false
      getter database_tasks : Bool = true
      # Logical database this replica belongs to; defaults to the name without
      # a `_replica` suffix.
      getter replica_of : String?
      # The database file (SQLite) of an entry written without a `url:`.
      getter database : String?

      def initialize(@url = nil, @adapter = nil, @pool = 25, @replica = false,
                     @database_tasks = true, @replica_of = nil, @database = nil)
      end
    end

    alias Source = Hash(String, Hash(String, Entry))

    PRIMARY_NAME = "primary"

    # Reads the process environment; the default for `env_lookup`.
    PROCESS_ENV = ->(key : String) { ENV[key]? }

    getter env : String
    getter configs : Array(DatabaseConfig)

    # Builds the configurations of *source* for the *env* environment.
    def self.load(source : Source, env : String, env_lookup : Proc(String, String?) = PROCESS_ENV) : DatabaseConfigurations
      new(source, env, env_lookup)
    end

    # Loads a YAML file shaped like the example above.
    def self.load(path : String, env : String, env_lookup : Proc(String, String?) = PROCESS_ENV) : DatabaseConfigurations
      parse(File.read(path), env, env_lookup)
    end

    # Loads YAML text: environments of named databases (three tiers) or of
    # one database written directly (two tiers; it is named `primary`).
    def self.parse(yaml : String, env : String, env_lookup : Proc(String, String?) = PROCESS_ENV) : DatabaseConfigurations
      load(source_from_yaml(yaml), env, env_lookup)
    rescue ex : YAML::ParseException
      raise DatabaseConfigurationError.new("Invalid database configuration: #{ex.message}", cause: ex)
    end

    # The typed source of *yaml*. An environment whose values are all scalars is
    # one database; one with mappings is a set of named databases.
    private def self.source_from_yaml(yaml : String) : Source
      source = Source.new
      document = YAML.parse(yaml).as_h? || raise DatabaseConfigurationError.new(
        "Invalid database configuration: the file must map environments to databases")
      document.each do |env_name, body|
        mapping = body.as_h? || raise DatabaseConfigurationError.new(
          "Invalid database configuration: #{env_name.as_s?.inspect} must be a mapping")
        if mapping.values.any?(&.as_h?)
          source[env_name.as_s] = Hash(String, Entry).from_yaml(body.to_yaml)
        else
          source[env_name.as_s] = {PRIMARY_NAME => Entry.from_yaml(body.to_yaml)}
        end
      end
      source
    end

    def initialize(source : Source, @env : String, env_lookup : Proc(String, String?) = PROCESS_ENV)
      @configs = [] of DatabaseConfig
      source.each do |env_name, entries|
        entries = with_url_overrides(entries, env_lookup) if env_name == @env
        entries.each { |name, entry| @configs << build(env_name, name, entry) }
      end
      unless source.has_key?(@env)
        entries = with_url_overrides({} of String => Entry, env_lookup)
        entries.each { |name, entry| @configs << build(@env, name, entry) }
      end
    end

    # The configurations the database tasks run against for *env*: primaries
    # whose `database_tasks` is not `false`, as ActiveRecord's
    # `configs_for(include_hidden: false)`.
    def task_configs(env : String = @env) : Array(DatabaseConfig)
      configs_for(env: env, include_replicas: false).select(&.database_tasks?)
    end

    # The configurations matching the given filters, in file order.
    # `replica: true` returns only replicas, `false` only primaries.
    def configs_for(env : String? = nil, name : String? = nil, include_replicas : Bool = true) : Array(DatabaseConfig)
      @configs.select do |config|
        (env.nil? || config.env == env) &&
          (name.nil? || config.name == name) &&
          (include_replicas || !config.replica?)
      end
    end

    # The single configuration named *name* for *env* (the current environment
    # by default) or `nil`.
    def find_db_config(name : String, env : String = @env) : DatabaseConfig?
      configs_for(env: env, name: name).first?
    end

    # As `find_db_config`, raising `DatabaseConfigurationError` when absent.
    def db_config(name : String, env : String = @env) : DatabaseConfig
      find_db_config(name, env) || raise DatabaseConfigurationError.new(
        "No database configuration named #{name.inspect} for #{env.inspect}")
    end

    # The primary (non-replica) configuration of logical database *database*
    # for the current environment, or its replica when *replica* is true.
    def config_for_database(database : String, replica : Bool = false) : DatabaseConfig?
      @configs.find { |config| config.env == @env && config.database == database && config.replica? == replica }
    end

    # Registers the current environment's connections with
    # `Grant::ConnectionRegistry`. Primaries register under the writing role,
    # replicas under the reading role of their database with increasing replica
    # indexes. Returns the configurations that were registered.
    #
    # Raises `DatabaseConfigurationError`, before registering any of them, when
    # an entry's `pool:` is below 1.
    def establish_connections : Array(DatabaseConfig)
      configs_for(env: @env).each do |config|
        next if config.pool_size >= 1
        raise DatabaseConfigurationError.new(
          "Database #{config.name.inspect} in #{@env.inspect}: pool must be at least 1 (got #{config.pool_size})")
      end

      replica_counts = Hash(String, Int32).new(0)
      configs_for(env: @env).each do |config|
        index = 0
        if config.replica?
          index = replica_counts[config.database]
          replica_counts[config.database] = index + 1
        end
        Grant::ConnectionRegistry.establish_connection(
          database: config.database, adapter: config.adapter, url: config.url,
          role: config.role, pool_size: config.pool_size, replica_index: index)
      end
      configs_for(env: @env)
    end

    private def with_url_overrides(entries : Hash(String, Entry), env_lookup : Proc(String, String?)) : Hash(String, Entry)
      merged = entries.dup
      primary = merged.keys.find { |name| name == PRIMARY_NAME } ||
                merged.each.find { |(_, entry)| !entry.replica }.try(&.first) || PRIMARY_NAME
      names = merged.keys
      names << primary unless names.includes?(primary)
      names.each do |name|
        url = env_lookup.call("#{name.upcase}_DATABASE_URL")
        url ||= env_lookup.call("DATABASE_URL") if name == primary
        next unless url
        next if url.empty?

        existing = merged[name]?
        # The override's scheme picks the adapter, as with DATABASE_URL in
        # ActiveRecord; the file's `adapter:` key only survives a scheme-less URL.
        adapter_name = Grant::Adapter::Registry.scheme_of(url) ? nil : existing.try(&.adapter)
        merged[name] = if existing
                         Entry.new(url, adapter_name, existing.pool, existing.replica,
                           existing.database_tasks, existing.replica_of, existing.database)
                       else
                         Entry.new(url: url)
                       end
      end
      merged
    end

    # `sqlite3:<database>` for an entry that names a SQLite file and no url.
    private def sqlite_url(entry : Entry) : String?
      file = entry.database || return
      return unless entry.adapter.try(&.downcase.starts_with?("sqlite"))

      "sqlite3:#{file}"
    end

    private def build(env_name : String, name : String, entry : Entry) : DatabaseConfig
      url = entry.url || sqlite_url(entry) || raise DatabaseConfigurationError.new(
        "Database #{name.inspect} in #{env_name.inspect} has no url")
      adapter_name = entry.adapter || Grant::Adapter::Registry.scheme_of(url) || raise Grant::UnknownAdapterError.new(
        "Database #{name.inspect} in #{env_name.inspect} has no adapter key and " \
        "#{Grant::Adapter::Registry.redact(url).inspect} has no URL scheme")
      # Only the current environment must be connectable in this build; other
      # environments may name adapters that were never required.
      Grant::Adapter::Registry.for_scheme(adapter_name) if env_name == @env
      database = if entry.replica
                   entry.replica_of || name.chomp("_replica")
                 else
                   name
                 end
      DatabaseConfig.new(name, env_name, adapter_name.downcase, url, entry.pool, entry.replica,
        entry.database_tasks, database)
    end
  end

  @@configurations : DatabaseConfigurations?

  # The configurations set by `Grant.configurations=`; raises when none.
  def self.configurations : DatabaseConfigurations
    @@configurations || raise DatabaseConfigurationError.new(
      "Grant.configurations is not set; load one with Grant::DatabaseConfigurations.load")
  end

  # Whether `Grant.configurations=` was called.
  def self.configurations? : DatabaseConfigurations?
    @@configurations
  end

  def self.configurations=(value : DatabaseConfigurations?)
    @@configurations = value
  end

  module ConnectionManagement
    module ClassMethods
      # The `Grant::DatabaseConfig` of the database this model is using: the
      # replica's when the reading role is active and one is configured.
      def connection_db_config : Grant::DatabaseConfig
        configurations = Grant.configurations
        database = current_database
        if Grant::ConnectionManagement.reading_role?(current_role)
          if replica = configurations.config_for_database(database, replica: true)
            return replica
          end
        end
        configurations.config_for_database(database) || raise Grant::DatabaseConfigurationError.new(
          "No database configuration for database #{database.inspect}")
      end
    end
  end
end
