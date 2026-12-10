#!/usr/bin/ruby
# frozen_string_literal: true

# Runs Grant's specs against PostgreSQL and MySQL servers that other work also
# uses (the Mac Studio's, for one), in databases and logins made for this run
# only, and removes them when the run ends.
#
# Usage:
#   scripts/shared_server_specs.rb run [--adapter pg] [--adapter mysql] -- COMMAND...
#   scripts/shared_server_specs.rb cleanup NAME [--adapter pg] [--adapter mysql]
#   scripts/shared_server_specs.rb sweep [--older-than 12h] [--adapter pg] [--adapter mysql]
#   scripts/shared_server_specs.rb list [--adapter pg] [--adapter mysql]
#
# `run` names the run `grant_spec_<job>_<created>`: <job> is POOL_JOB_ID (the
# cluster-pool job id) when it is 1 to 10 letters and digits, otherwise a short
# hash of it, or a random id outside the pool; <created> is the start time in
# seconds, base 36. On each server it creates a login and a database of that
# name, then runs COMMAND with
#   PG_DATABASE_URL / PG_REPLICA_URL, MYSQL_DATABASE_URL / MYSQL_REPLICA_URL
#     pointing at that database as that login, and
#   GRANT_SPEC_DATABASE_PREFIX = "<name>_", which the specs put in front of
#     every further database they create.
# The run's databases (on PostgreSQL every database the login owns, on MySQL
# every database named <name> or <name>_*) and its login are dropped when
# COMMAND ends: passed, failed, or stopped by INT, TERM or HUP (cluster-pool
# sends TERM at the time limit, then KILL 30 s later). Before it starts, a run
# sweeps runs older than GRANT_SHARED_DB_MAX_AGE, which is how a run stopped
# by KILL is cleaned up. Only names this script makes are ever dropped.
#
# Admin logins (from the AgentC Secret Broker or CI secrets, never a file in
# the repository):
#   GRANT_PG_ADMIN_URL     postgres://USER:PASSWORD@HOST:PORT/postgres[?params]
#                          a role with CREATEROLE and CREATEDB
#   GRANT_MYSQL_ADMIN_URL  mysql://USER:PASSWORD@HOST:PORT[?params]
#                          a user with CREATE USER, SELECT on mysql.user, and
#                          ALL PRIVILEGES WITH GRANT OPTION on `grant\_spec\_%`.*
# The run's URLs keep the admin URL's host, port and query parameters.
# psql and mysql must be on PATH. Passwords never appear in a command line or
# in this script's output.
#
# Environment:
#   POOL_JOB_ID              set by cluster-pool inside a job
#   GRANT_SHARED_DB_MAX_AGE  age past which a run counts as abandoned (default
#                            12h, longer than any spec job's time limit)

require 'digest'
require 'open3'
require 'securerandom'
require 'tmpdir'
require 'uri'

module SharedServerSpecs
  PREFIX = 'grant_spec_'
  NAME_PATTERN = /\Agrant_spec_([a-z0-9]{1,10})_([0-9a-z]{1,7})(?:_|\z)/
  JOB_PATTERN = /\A[A-Za-z0-9]{1,10}\z/
  # MySQL user names are at most 32 characters.
  MAX_NAME_LENGTH = 32
  DEFAULT_MAX_AGE = 12 * 3600
  ADAPTERS = %w[pg mysql].freeze
  STOP_SIGNALS = %w[INT TERM HUP].freeze

  class Error < StandardError; end

  # The run's job part: the pool job id when it fits, otherwise a hash of it.
  def self.job_part(job_id)
    return "l#{SecureRandom.hex(4)}" if job_id.nil? || job_id.empty?
    return job_id.downcase if job_id.match?(JOB_PATTERN)

    "h#{Digest::SHA256.hexdigest(job_id)[0, 9]}"
  end

  def self.run_name(job_id, now)
    name = "#{PREFIX}#{job_part(job_id)}_#{now.to_i.to_s(36)}"
    raise Error, "run name #{name} is longer than #{MAX_NAME_LENGTH}" if name.length > MAX_NAME_LENGTH

    name
  end

  # The run a database or login name belongs to, or nil when this script did not make it.
  def self.run_of(name)
    match = NAME_PATTERN.match(name)
    match && "#{PREFIX}#{match[1]}_#{match[2]}"
  end

  def self.created_at(name)
    match = NAME_PATTERN.match(name)
    match && Time.at(match[2].to_i(36))
  end

  # True when *name* is one of ours and its run started more than *max_age* seconds before *now*.
  def self.stale?(name, now, max_age)
    started = created_at(name)
    !started.nil? && now - started > max_age
  end

  def self.parse_age(text)
    match = /\A(\d+)([smhd]?)\z/.match(text.to_s)
    raise Error, "an age is a number with s, m, h or d, not #{text.to_s.inspect}" unless match

    match[1].to_i * { '' => 1, 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400 }.fetch(match[2])
  end

  def self.sql_literal(text)
    "'#{text.gsub("'", "''")}'"
  end

  # One server, reached through its admin login.
  class Server
    attr_reader :adapter

    def initialize(adapter, admin_url)
      @adapter = adapter
      @admin = URI.parse(admin_url)
      @password = URI.decode_www_form_component(@admin.password.to_s)
    end

    # The URL the specs use for run *name*, logging in with *password*.
    def run_url(name, password)
      url = @admin.dup
      url.user = name
      url.password = password
      url.path = "/#{name}"
      params = URI.decode_www_form(@admin.query.to_s).reject { |key, _| ADMIN_ONLY_PARAMS.include?(key) }
      url.query = params.empty? ? nil : URI.encode_www_form(params)
      url.to_s
    end

    # Query parameters that say how the admin reaches the server (a local
    # socket); the run's login connects over TCP with its password.
    ADMIN_ONLY_PARAMS = %w[host socket].freeze

    def list_of_names
      (query(names_sql).lines.map(&:strip).reject(&:empty?).select { |name| SharedServerSpecs.run_of(name) }).uniq
    end

    def list_of_runs
      list_of_names.map { |name| SharedServerSpecs.run_of(name) }.uniq.sort
    end

    private

    def run_sql(sql)
      output, status = Open3.capture2e(environment, *client_command, stdin_data: sql)
      raise Error, "#{adapter}: #{output.strip}" unless status.success?

      output
    end
    alias query run_sql
  end

  class PostgresServer < Server
    def create(name, password)
      run_sql(<<~SQL)
        CREATE ROLE "#{name}" LOGIN CREATEDB PASSWORD #{SharedServerSpecs.sql_literal(password)};
        GRANT "#{name}" TO CURRENT_USER;
        CREATE DATABASE "#{name}" OWNER "#{name}";
      SQL
    end

    # Drops every database run *name* owns or named, then its role.
    def drop(name)
      databases = query(<<~SQL).lines.map(&:strip).reject(&:empty?)
        SELECT d.datname FROM pg_database d LEFT JOIN pg_roles r ON r.oid = d.datdba
        WHERE r.rolname = #{SharedServerSpecs.sql_literal(name)}
           OR d.datname = #{SharedServerSpecs.sql_literal(name)}
           OR starts_with(d.datname, #{SharedServerSpecs.sql_literal("#{name}_")});
      SQL
      statements = databases.map { |database| %(DROP DATABASE IF EXISTS "#{database}" WITH (FORCE);) }
      statements << %(DROP ROLE IF EXISTS "#{name}";)
      run_sql(statements.join("\n"))
      databases
    end

    private

    def names_sql
      "SELECT rolname FROM pg_roles WHERE starts_with(rolname, 'grant_spec_') " \
        "UNION SELECT datname FROM pg_database WHERE starts_with(datname, 'grant_spec_');"
    end

    def environment
      { 'PGPASSWORD' => @password, 'PGCONNECT_TIMEOUT' => '10' }
    end

    def client_command
      url = @admin.dup
      url.user = nil
      url.password = nil
      ['psql', '-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-U', URI.decode_www_form_component(@admin.user.to_s),
       '-d', url.to_s, '-f', '-']
    end
  end

  class MysqlServer < Server
    # The grants name the databases with their underscores escaped: MySQL
    # decides whether the admin may grant by matching that text against the
    # admin's own `grant\_spec\_%` grant, and an unescaped name does not match.
    def create(name, password)
      pattern = name.gsub('_', '\\_')
      run_sql(<<~SQL)
        CREATE USER '#{name}'@'%' IDENTIFIED BY #{SharedServerSpecs.sql_literal(password)};
        CREATE DATABASE `#{name}`;
        GRANT ALL PRIVILEGES ON `#{pattern}`.* TO '#{name}'@'%';
        GRANT ALL PRIVILEGES ON `#{pattern}\\_%`.* TO '#{name}'@'%';
      SQL
    end

    # Drops every database named for run *name*, then its user.
    def drop(name)
      databases = query(<<~SQL).lines.map(&:strip).reject(&:empty?)
        SELECT schema_name FROM information_schema.schemata
        WHERE schema_name = #{SharedServerSpecs.sql_literal(name)}
           OR LEFT(schema_name, #{name.length + 1}) = #{SharedServerSpecs.sql_literal("#{name}_")};
      SQL
      statements = databases.map { |database| "DROP DATABASE IF EXISTS `#{database}`;" }
      statements << "DROP USER IF EXISTS '#{name}'@'%';"
      run_sql(statements.join("\n"))
      databases
    end

    private

    def names_sql
      "SELECT user FROM mysql.user WHERE LEFT(user, 11) = 'grant_spec_' " \
        "UNION SELECT schema_name FROM information_schema.schemata WHERE LEFT(schema_name, 11) = 'grant_spec_';"
    end

    def environment
      {}
    end

    def run_sql(sql)
      Dir.mktmpdir('grant-mysql') do |dir|
        @options_file = File.join(dir, 'client.cnf')
        File.open(@options_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.write("[client]\nuser=#{URI.decode_www_form_component(@admin.user.to_s)}\npassword=\"#{@password}\"\n")
        end
        super
      end
    end
    alias query run_sql

    def client_command
      command = ['mysql', "--defaults-extra-file=#{@options_file}", '-N', '-B', '--connect-timeout=10',
                 '-h', @admin.host, '-P', (@admin.port || 3306).to_s]
      params = URI.decode_www_form(@admin.query.to_s).to_h
      command << "--socket=#{params['socket']}" if params['socket']
      command << "--ssl-mode=#{params['ssl-mode'].upcase.tr('-', '_')}" if params['ssl-mode']
      command
    end
  end

  def self.server_for(adapter)
    variable = "GRANT_#{adapter.upcase}_ADMIN_URL"
    url = ENV.fetch(variable, '')
    raise Error, "set #{variable} (from the AgentC Secret Broker or CI secrets) to use #{adapter}" if url.empty?

    adapter == 'pg' ? PostgresServer.new(adapter, url) : MysqlServer.new(adapter, url)
  end

  def self.say(message)
    warn "shared_server_specs: #{message}"
  end

  def self.sweep(servers, max_age, now = Time.now)
    servers.each do |server|
      server.list_of_runs.select { |run| stale?(run, now, max_age) }.each do |run|
        dropped = server.drop(run)
        say "#{server.adapter}: swept #{run} (databases: #{dropped.join(', ').then { |text| text.empty? ? 'none' : text }})"
      end
    end
  end

  # Drops run *name* on every server; returns the servers where something was left.
  def self.cleanup(servers, name)
    servers.reject do |server|
      dropped = server.drop(name)
      say "#{server.adapter}: dropped #{name} (databases: #{dropped.empty? ? 'none' : dropped.join(', ')})"
      server.list_of_names.none? { |left| run_of(left) == name }
    rescue Error => e
      say "#{server.adapter}: cleanup of #{name} failed: #{e.message}"
      false
    end
  end

  def self.run(servers, command, max_age)
    sweep(servers, max_age)
    name = run_name(ENV.fetch('POOL_JOB_ID', nil), Time.now)
    child = nil
    stopped_by = nil
    STOP_SIGNALS.each do |signal|
      Signal.trap(signal) do
        stopped_by ||= signal
        Process.kill(signal, -child) if child
      rescue Errno::ESRCH
        nil
      end
    end

    begin
      environment = { 'GRANT_SPEC_DATABASE_PREFIX' => "#{name}_" }
      servers.each do |server|
        password = SecureRandom.hex(24)
        server.create(name, password)
        url = server.run_url(name, password)
        environment["#{server.adapter.upcase}_DATABASE_URL"] = url
        environment["#{server.adapter.upcase}_REPLICA_URL"] = url
        say "#{server.adapter}: created #{name}"
      end
      unless stopped_by
        child = Process.spawn(environment, *command, pgroup: true)
        # A signal that arrived while spawn ran found no child to pass on to.
        begin
          Process.kill(stopped_by, -child) if stopped_by
        rescue Errno::ESRCH
          nil
        end
        _, status = Process.wait2(child)
      end
    ensure
      STOP_SIGNALS.each { |signal| Signal.trap(signal, 'IGNORE') }
      left = cleanup(servers, name)
      say "left behind on #{left.map(&:adapter).join(', ')}: run `#{$PROGRAM_NAME} cleanup #{name}`" unless left.empty?
    end
    return 128 + Signal.list.fetch(stopped_by) if stopped_by
    return 3 unless left.empty?

    status.exitstatus || (128 + status.termsig.to_i)
  end

  def self.main(argv)
    action = argv.shift
    command = []
    if (separator = argv.index('--'))
      command = argv[(separator + 1)..]
      argv = argv[0...separator]
    end
    adapters = []
    max_age = parse_age(ENV.fetch('GRANT_SHARED_DB_MAX_AGE', '12h'))
    positional = []
    until argv.empty?
      case (word = argv.shift)
      when '--adapter' then adapters << argv.shift.to_s
      when '--older-than' then max_age = parse_age(argv.shift)
      else positional << word
      end
    end
    adapters = ADAPTERS.select { |adapter| !ENV.fetch("GRANT_#{adapter.upcase}_ADMIN_URL", '').empty? } if adapters.empty?
    unknown = adapters - ADAPTERS
    raise Error, "unknown adapter #{unknown.first}; use pg or mysql" unless unknown.empty?
    raise Error, 'no adapter: set GRANT_PG_ADMIN_URL or GRANT_MYSQL_ADMIN_URL' if adapters.empty?

    servers = adapters.uniq.map { |adapter| server_for(adapter) }
    case action
    when 'run'
      raise Error, 'run needs a command after --' if command.empty?

      run(servers, command, max_age)
    when 'cleanup'
      name = positional.first.to_s
      raise Error, "cleanup takes a run name made by this script, not #{name.inspect}" unless run_of(name) == name

      cleanup(servers, name).empty? ? 0 : 3
    when 'sweep'
      sweep(servers, max_age)
      0
    when 'list'
      servers.each { |server| server.list_of_runs.each { |run| puts "#{server.adapter} #{run}" } }
      0
    else
      raise Error, 'usage: shared_server_specs.rb run|cleanup|sweep|list (see the comment at the top)'
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    exit SharedServerSpecs.main(ARGV.dup)
  rescue SharedServerSpecs::Error => e
    SharedServerSpecs.say(e.message)
    exit 2
  end
end
