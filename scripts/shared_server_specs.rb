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
# `run` names the run `grant_spec_<job>_<created>_<random>`, 32 characters
# (MySQL's user name limit):
#   <job>      the first 6 hex digits of the SHA-256 of POOL_JOB_ID (the
#              cluster-pool job id, kept in full in the comment on the run's
#              login, and on PostgreSQL its database too, since MySQL has no
#              database comments), or 000000 outside the pool;
#   <created>  the start time in seconds, base 36, 7 digits;
#   <random>   6 random base-36 characters, so two runs started in the same
#              second get different names.
# On each server it creates a login and a database of that name, then runs
# COMMAND with
#   PG_DATABASE_URL / PG_REPLICA_URL, MYSQL_DATABASE_URL / MYSQL_REPLICA_URL
#     pointing at that database as that login, and
#   GRANT_SPEC_DATABASE_PREFIX = "<name>_", for further spec databases.
# The run's databases (on PostgreSQL every database the login owns, on MySQL
# schemas covered by the run account's creation grants) and its login are dropped when
# COMMAND ends: passed, failed, or stopped by INT, TERM or HUP. COMMAND runs in
# this script's own process group, so cluster-pool's TERM at the time limit
# and its KILL 30 s later reach it as well. A stop signal is also passed on to
# COMMAND, and a COMMAND still running STOP_GRACE seconds after it is killed
# with its children, which leaves time to drop the run before the pool's KILL.
# Before it starts, a run sweeps runs older than GRANT_SHARED_DB_MAX_AGE, which
# is how a run stopped by KILL is cleaned up. Only exact run logins qualify.
# Database identifiers are checked separately and quoted before use.
#
# Admin logins (from the AgentC Secret Broker or CI secrets, never a file in
# the repository):
#   GRANT_PG_ADMIN_URL     postgres://USER:PASSWORD@HOST:PORT/postgres[?params]
#                          a role with CREATEROLE and CREATEDB
#   GRANT_MYSQL_ADMIN_URL  mysql://USER:PASSWORD@HOST:PORT[?params]
#                          a user with CREATE USER, SELECT on mysql.*, and
#                          ALL PRIVILEGES WITH GRANT OPTION on `grant\_spec\_%`.*
#                          (MySQL 8.0.21 or later, for the user comment)
# The run's URLs keep the admin URL's host, port and query parameters.
# psql and mysql must be on PATH. Passwords never appear in a command line or
# in this script's output.
#
# Environment:
#   POOL_JOB_ID              set by cluster-pool inside a job
#   GRANT_SHARED_DB_MAX_AGE  age past which a run counts as abandoned (default
#                            12h, longer than any spec job's time limit)

require 'digest'
require 'json'
require 'open3'
require 'securerandom'
require 'tmpdir'
require 'uri'

module SharedServerSpecs
  PREFIX = 'grant_spec_'
  # A run name, then nothing or "_" and the rest of a further database's name.
  NAME_PATTERN = /\Agrant_spec_[0-9a-f]{6}_[0-9a-z]{7}_[0-9a-z]{6}(?:_[a-z0-9_]*)?\z/.freeze
  JOB_DIGITS = 6
  TIME_DIGITS = 7
  RANDOM_DIGITS = 6
  # MySQL user names are at most 32 characters; every run name is exactly that long.
  MAX_NAME_LENGTH = 32
  # PostgreSQL identifiers are at most 63 bytes (MySQL database names 64 characters).
  MAX_DATABASE_NAME_LENGTH = 63
  DEFAULT_MAX_AGE = 12 * 3600
  # Seconds a stopped COMMAND gets before it is killed; cluster-pool sends KILL 30 s after TERM.
  STOP_GRACE = 15
  ADAPTERS = %w[pg mysql].freeze
  STOP_SIGNALS = %w[INT TERM HUP].freeze

  class Error < StandardError; end

  # The run's job part: the same for every run of one pool job.
  def self.job_part(job_id)
    return '0' * JOB_DIGITS if job_id.nil? || job_id.empty?

    Digest::SHA256.hexdigest(job_id)[0, JOB_DIGITS]
  end

  # The comment stored on the run's login (and on PostgreSQL its database): the full job id, printable characters only.
  def self.job_label(job_id)
    id = job_id.to_s.gsub(/[^A-Za-z0-9._:-]/, '')[0, 64]
    "grant shared-server specs, cluster-pool job #{id.empty? ? 'none' : id}"
  end

  def self.random_part
    Array.new(RANDOM_DIGITS) { SecureRandom.random_number(36).to_s(36) }.join
  end

  def self.run_name(job_id, now, random = random_part)
    created = now.to_i.to_s(36).rjust(TIME_DIGITS, '0')
    check_run_name("#{PREFIX}#{job_part(job_id)}_#{created}_#{random}")
  end

  # Returns *name* when it is a run name of the exact form; raises otherwise.
  def self.check_run_name(name)
    text = name.to_s
    if text.length > MAX_NAME_LENGTH
      raise Error, "run name #{text.inspect} is #{text.length} characters, more than #{MAX_NAME_LENGTH}"
    end
    raise Error, "#{text.inspect} is not a run name made by this script" unless run_of(text) == text

    text
  end

  # The run a database or login name belongs to, or nil when this script did not make it.
  def self.run_of(name)
    text = name.to_s
    return nil unless text.length <= MAX_DATABASE_NAME_LENGTH && NAME_PATTERN.match?(text)

    text[0, MAX_NAME_LENGTH]
  end

  def self.created_at(name)
    run = run_of(name)
    run && Time.at(run.split('_')[3].to_i(36))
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
    "'#{text.gsub('\\') { '\\\\' }.gsub("'", "''")}'"
  end

  def self.pg_identifier(identifier)
    %("#{identifier.gsub('"', '""')}")
  end

  def self.mysql_identifier(identifier)
    "`#{identifier.gsub('`', '``')}`"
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
      query_values(names_sql).select { |name| SharedServerSpecs.run_of(name) }.uniq
    end

    # A surviving database with a similar name says nothing about the login.
    def list_of_runs
      query_values(logins_sql).select { |name| SharedServerSpecs.run_of(name) == name }.uniq.sort
    end

    # Check the entire catalog before writing. Return nil for a missing run
    # and an empty array when only the login needed removal.
    def drop(name)
      SharedServerSpecs.check_run_name(name)
      databases = databases_for(name).uniq
      return nil if databases.empty? && !list_of_runs.include?(name)

      unsafe = databases.reject do |database|
        database.bytesize <= MAX_DATABASE_NAME_LENGTH && /\A[a-z0-9_]+\z/.match?(database)
      end
      unsafe.each { |other| SharedServerSpecs.say "#{adapter}: left #{other.inspect} alone: unsafe database identifier" }
      raise Error, "unsafe database identifier for #{name}" unless unsafe.empty?

      statements = drop_databases_sql(name, databases)
      statements << drop_login_sql(name)
      run_sql(statements.join("\n"))
      databases
    end

    private

    def run_sql(sql)
      command = client_command
      output, error, status = Open3.capture3(environment, *command, stdin_data: sql)
      return output if status.success?
      raise Error, "#{adapter}: #{error.strip}" unless error.strip.empty?

      reason = status.exitstatus ? "exited with status #{status.exitstatus}" : "received signal #{status.termsig}"
      detail = output.strip
      message = "#{adapter}: #{command.first} #{reason}"
      raise Error, detail.empty? ? message : "#{message}: #{detail}"
    end

    def query(sql)
      run_sql(sql)
    end

    # psql -0 delimits records with NUL. mysql -B escapes embedded newlines.
    def query_values(sql)
      separator = adapter == 'pg' ? "\0" : "\n"
      query(sql).each_line(separator).map { |row| row.delete_suffix(separator) }
    end
  end

  class PostgresServer < Server
    # Creates the run's role in one transaction (afterward it exists or it does
    # not), yields once the role is the run's own, then creates its database.
    def create(name, password, label)
      role = SharedServerSpecs.pg_identifier(SharedServerSpecs.check_run_name(name))
      run_sql(<<~SQL)
        BEGIN;
        CREATE ROLE #{role} LOGIN CREATEDB PASSWORD #{SharedServerSpecs.sql_literal(password)};
        GRANT #{role} TO CURRENT_USER;
        COMMENT ON ROLE #{role} IS #{SharedServerSpecs.sql_literal(label)};
        COMMIT;
      SQL
      yield
      run_sql(<<~SQL)
        CREATE DATABASE #{role} OWNER #{role};
        COMMENT ON DATABASE #{role} IS #{SharedServerSpecs.sql_literal(label)};
      SQL
    end

    private

    def databases_for(name)
      query_values(<<~SQL)
        SELECT d.datname FROM pg_database d JOIN pg_roles r ON r.oid = d.datdba
        WHERE r.rolname = #{SharedServerSpecs.sql_literal(name)};
      SQL
    end

    # Use the owner's privileges for the drops, so a database reassigned
    # between discovery and execution is protected even under a superuser admin.
    def drop_databases_sql(name, databases)
      return [] if databases.empty?

      statements = ["SET ROLE #{SharedServerSpecs.pg_identifier(name)};"]
      databases.each do |database|
        statements << "DROP DATABASE IF EXISTS #{SharedServerSpecs.pg_identifier(database)} WITH (FORCE);"
      end
      statements << 'RESET ROLE;'
    end

    def drop_login_sql(name)
      role = SharedServerSpecs.pg_identifier(name)
      "DROP OWNED BY #{role};\nDROP ROLE IF EXISTS #{role};"
    end

    def logins_sql
      "SELECT rolname FROM pg_roles WHERE starts_with(rolname, 'grant_spec_')"
    end

    def names_sql
      "#{logins_sql} UNION SELECT datname FROM pg_database WHERE starts_with(datname, 'grant_spec_');"
    end

    def environment
      { 'PGPASSWORD' => @password, 'PGCONNECT_TIMEOUT' => '10' }
    end

    def client_command
      url = @admin.dup
      url.user = nil
      url.password = nil
      ['psql', '-X', '-q', '-A', '-t', '-0', '-v', 'ON_ERROR_STOP=1', '-U', URI.decode_www_form_component(@admin.user.to_s),
       '-d', url.to_s, '-f', '-']
    end
  end

  class MysqlServer < Server
    # Creates the run's user (one statement), yields once the user is the run's
    # own, then creates its grants and database. The grants name the databases
    # with their underscores escaped: MySQL decides whether the admin may grant
    # by matching that text against the admin's own `grant\_spec\_%` grant, and
    # an unescaped name does not match.
    def create(name, password, label)
      user = "#{SharedServerSpecs.sql_literal(SharedServerSpecs.check_run_name(name))}@'%'"
      pattern = name.gsub('_', '\\_')
      # A later grant cannot establish that a preexisting schema was ours.
      # Keep the baseline on the account so a sweep after KILL can use it too.
      existing = query_values('SELECT SHA2(schema_name, 256) FROM information_schema.schemata;')
      raise Error, "database #{name} already exists" if existing.include?(Digest::SHA256.hexdigest(name))

      attributes = JSON.generate(comment: label, existing_schemas: existing)
      run_sql("CREATE USER #{user} IDENTIFIED BY #{SharedServerSpecs.sql_literal(password)} " \
              "ATTRIBUTE #{SharedServerSpecs.sql_literal(attributes)};\n")
      yield
      run_sql(<<~SQL)
        GRANT ALL PRIVILEGES ON #{SharedServerSpecs.mysql_identifier(pattern)}.* TO #{user};
        GRANT ALL PRIVILEGES ON #{SharedServerSpecs.mysql_identifier("#{pattern}\\_%")}.* TO #{user};
      SQL
      raise Error, "cannot verify schema grants for #{user}" if query_values(grants_sql(name)).empty?

      run_sql("CREATE DATABASE #{SharedServerSpecs.mysql_identifier(name)};")
    end

    private

    def grants_sql(name)
      <<~SQL
        SELECT table_schema FROM information_schema.schema_privileges
        WHERE CAST(grantee AS BINARY) = #{SharedServerSpecs.sql_literal("'#{name}'@'%'")}
          AND privilege_type = 'CREATE'
      SQL
    end

    # Accept exact schema grants (including escaped underscores) and only
    # the wildcard issued by create. Accounts from before the snapshot was
    # recorded can only establish their original, run-prefixed scope.
    def databases_for(name)
      wildcard = "#{name.gsub('_', '\\_')}\\_%"
      prefix_match = "CAST(LEFT(s.schema_name, #{name.length + 1}) AS BINARY) = #{SharedServerSpecs.sql_literal("#{name}_")}"
      # schema_privileges can silently hide other users' grants. Check access
      # to the underlying table in the same session, without adding result rows.
      query_values(<<~SQL)
        SELECT 1 FROM mysql.db LIMIT 0;
        SELECT DISTINCT s.schema_name FROM information_schema.schemata s
        JOIN (#{grants_sql(name)}) p
          ON CAST(p.table_schema AS BINARY) IN (s.schema_name, REPLACE(s.schema_name, '_', CONCAT(CHAR(92), '_')))
          OR (CAST(p.table_schema AS BINARY) = #{SharedServerSpecs.sql_literal(wildcard)} AND #{prefix_match})
        JOIN information_schema.user_attributes u
          ON CAST(u.user AS BINARY) = #{SharedServerSpecs.sql_literal(name)} AND u.host = '%'
        WHERE COALESCE(
          JSON_CONTAINS(u.attribute, JSON_QUOTE(SHA2(s.schema_name, 256)), '$.existing_schemas') = 0,
          CAST(s.schema_name AS BINARY) = u.user OR #{prefix_match}
        );
      SQL
    rescue Error => e
      raise Error, "cannot verify schema grants for '#{name}'@'%': #{e.message}"
    end

    def drop_databases_sql(_name, databases)
      databases.map { |database| "DROP DATABASE IF EXISTS #{SharedServerSpecs.mysql_identifier(database)};" }
    end

    def drop_login_sql(name)
      "DROP USER IF EXISTS #{SharedServerSpecs.sql_literal(name)}@'%';"
    end

    def logins_sql
      "SELECT user FROM mysql.user WHERE host = '%' AND LEFT(user, 11) = 'grant_spec_'"
    end

    def names_sql
      "#{logins_sql} UNION SELECT schema_name FROM information_schema.schemata WHERE LEFT(schema_name, 11) = 'grant_spec_';"
    end

    def environment
      {}
    end

    def run_sql(sql)
      Dir.mktmpdir('grant-mysql') do |dir|
        @options_file = File.join(dir, 'client.cnf')
        File.open(@options_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.write("[client]\nuser=#{option_value(URI.decode_www_form_component(@admin.user.to_s))}\n" \
                     "password=#{option_value(@password)}\n")
        end
        super
      end
    end

    # *text* as a double-quoted option-file value, with \ and " escaped.
    def option_value(text)
      %("#{text.gsub('\\') { '\\\\' }.gsub('"') { '\\"' }}")
    end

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

  # A login alone is still a successful drop. Only a missing run is a no-op.
  def self.drop_run(server, name, action)
    dropped = server.drop(name)
    if dropped
      say "#{server.adapter}: #{action} #{name} (databases: #{dropped.empty? ? 'none' : dropped.join(', ')})"
    else
      say "#{server.adapter}: nothing to drop for #{name}"
    end
  end
  private_class_method :drop_run

  # Try every stale run and report whether all drops succeeded.
  def self.sweep(servers, max_age, now = Time.now)
    success = true
    servers.each do |server|
      server.list_of_runs.select { |run| stale?(run, now, max_age) }.each do |run|
        drop_run(server, run, 'swept')
      rescue Error => e
        say "#{server.adapter}: could not sweep #{run}: #{e.message}"
        success = false
      end
    end
    success
  end

  # Drops run *name* on every server; returns the servers where something was left.
  def self.cleanup(servers, name)
    servers.reject do |server|
      drop_run(server, name, 'dropped')
      !server.list_of_runs.include?(name)
    rescue Error => e
      say "#{server.adapter}: cleanup of #{name} failed: #{e.message}"
      false
    end
  end

  # *pid* and every process below it.
  def self.process_tree(pid)
    output, = Open3.capture2('ps', '-A', '-o', 'pid=', '-o', 'ppid=')
    children = Hash.new { |hash, key| hash[key] = [] }
    output.lines.each do |line|
      child, parent = line.split.map(&:to_i)
      children[parent] << child
    end
    tree = [pid]
    tree.each { |member| tree.concat(children[member]) }
    tree
  end

  def self.monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # Waits for *child*; once *stopped_at* (a block giving the time of the first
  # stop signal, or nil) is STOP_GRACE seconds past, kills it and everything below it.
  def self.wait_for(child)
    loop do
      _, status = Process.wait2(child, Process::WNOHANG)
      return status if status

      stopped_at = yield
      if stopped_at && monotonic_now - stopped_at > STOP_GRACE
        say "the command did not stop within #{STOP_GRACE} s; killing it"
        process_tree(child).each do |pid|
          Process.kill('KILL', pid)
        rescue Errno::ESRCH
          nil
        end
        return Process.wait2(child).last
      end
      sleep 0.1
    end
  end

  def self.run(servers, command, max_age, name: nil)
    return 3 unless sweep(servers, max_age)

    job_id = ENV.fetch('POOL_JOB_ID', nil)
    name = check_run_name(name || run_name(job_id, Time.now))
    label = job_label(job_id)
    child = nil
    stopped_by = nil
    stopped_at = nil
    previous_handlers = STOP_SIGNALS.map do |signal|
      [signal, Signal.trap(signal) do
        stopped_by ||= signal
        stopped_at ||= monotonic_now
        Process.kill(signal, child) if child
      rescue Errno::ESRCH
        nil
      end]
    end
    owned = []
    status = nil

    begin
      environment = { 'GRANT_SPEC_DATABASE_PREFIX' => "#{name}_" }
      servers.each do |server|
        break if stopped_by

        password = SecureRandom.hex(24)
        begin
          server.create(name, password, label) { owned << server }
        rescue Error
          raise unless stopped_by

          break
        end
        url = server.run_url(name, password)
        environment["#{server.adapter.upcase}_DATABASE_URL"] = url
        environment["#{server.adapter.upcase}_REPLICA_URL"] = url
        say "#{server.adapter}: created #{name} (#{label})"
      end
      unless stopped_by
        child = Process.spawn(environment, *command)
        # A signal that arrived while spawn ran found no child to pass on to.
        begin
          Process.kill(stopped_by, child) if stopped_by
        rescue Errno::ESRCH
          nil
        end
        status = wait_for(child) { stopped_at }
      end
    ensure
      STOP_SIGNALS.each { |signal| Signal.trap(signal, 'IGNORE') }
      left = cleanup(owned, name)
      say "left behind on #{left.map(&:adapter).join(', ')}: run `#{$PROGRAM_NAME} cleanup #{name}`" unless left.empty?
      previous_handlers.each { |signal, handler| Signal.trap(signal, handler || 'DEFAULT') }
    end
    return 128 + Signal.list.fetch(stopped_by) if stopped_by
    return 3 unless left.empty?

    status.exitstatus || (128 + status.termsig.to_i)
  end

  def self.main(argv)
    action = argv.shift
    command = []
    if (separator = argv.index('--'))
      command = argv[(separator + 1)..-1]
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
      sweep(servers, max_age) ? 0 : 3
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
