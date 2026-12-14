#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/shared_server_specs_test.rb
#
# The naming and age rules run everywhere. The cleanup tests run against each
# server whose admin login is set (GRANT_PG_ADMIN_URL, GRANT_MYSQL_ADMIN_URL)
# and are skipped otherwise; they create and drop only runs of their own.
require 'digest'
require 'fileutils'
require 'minitest/autorun'
require 'minitest/mock'
require 'open3'
require 'rbconfig'
require 'securerandom'
require 'tmpdir'
require_relative 'shared_server_specs'

class SharedServerSpecsNamingTest < Minitest::Test
  NOW = Time.at(1_796_000_000)
  POOL_JOB_ID = '20261210T113216-b5b9dd'

  def test_a_real_pool_job_id_is_hashed_the_same_way_every_time
    part = SharedServerSpecs.job_part(POOL_JOB_ID)
    assert_equal Digest::SHA256.hexdigest(POOL_JOB_ID)[0, 6], part
    assert_equal part, SharedServerSpecs.job_part(POOL_JOB_ID.dup)
    refute_equal part, SharedServerSpecs.job_part('20261210T113216-b5b9de')
    assert_equal '000000', SharedServerSpecs.job_part(nil)
    assert_equal '000000', SharedServerSpecs.job_part('')
  end

  def test_the_full_job_id_goes_in_the_comment_with_only_printable_characters
    assert_equal "grant shared-server specs, cluster-pool job #{POOL_JOB_ID}", SharedServerSpecs.job_label(POOL_JOB_ID)
    assert_equal 'grant shared-server specs, cluster-pool job x--DROPy', SharedServerSpecs.job_label("x'-- DROP\\y")
    assert_equal 'grant shared-server specs, cluster-pool job none', SharedServerSpecs.job_label(nil)
    assert_equal 64 + 44, SharedServerSpecs.job_label('a' * 65).length
  end

  def test_a_run_name_is_exactly_the_mysql_user_name_limit
    name = SharedServerSpecs.run_name(POOL_JOB_ID, NOW, 'abc123')
    assert_equal "grant_spec_#{SharedServerSpecs.job_part(POOL_JOB_ID)}_0#{NOW.to_i.to_s(36)}_abc123", name
    assert_equal SharedServerSpecs::MAX_NAME_LENGTH, name.length
    assert_equal name, SharedServerSpecs.check_run_name(name)
    assert_equal 32, SharedServerSpecs.run_name(nil, Time.at(36**7 - 1), 'zzzzzz').length
  end

  def test_one_character_over_the_limit_is_refused
    over = "#{SharedServerSpecs.run_name(POOL_JOB_ID, NOW, 'abc123')}4"
    error = assert_raises(SharedServerSpecs::Error) { SharedServerSpecs.check_run_name(over) }
    assert_equal "run name #{over.inspect} is 33 characters, more than 32", error.message
    error = assert_raises(SharedServerSpecs::Error) { SharedServerSpecs.run_name(POOL_JOB_ID, NOW, 'abc1234') }
    assert_equal 'run name "grant_spec_' + SharedServerSpecs.job_part(POOL_JOB_ID) + '_0' + NOW.to_i.to_s(36) +
                 '_abc1234" is 33 characters, more than 32', error.message
    error = assert_raises(SharedServerSpecs::Error) { SharedServerSpecs.run_name(nil, Time.at(36**7), 'abc123') }
    assert_equal 'run name "grant_spec_000000_10000000_abc123" is 33 characters, more than 32', error.message
  end

  def test_a_database_name_at_63_characters_is_ours_and_at_64_is_not
    name = SharedServerSpecs.run_name(POOL_JOB_ID, NOW, 'abc123')
    at_limit = "#{name}_#{'a' * 30}"
    assert_equal 63, at_limit.length
    assert_equal name, SharedServerSpecs.run_of(at_limit)
    assert_nil SharedServerSpecs.run_of("#{at_limit}a")
    assert_operator "#{name}_grant_w6_c04_c01_hash_primary".length, :<=, 63
  end

  def test_two_runs_started_in_the_same_second_get_different_names
    first = SharedServerSpecs.run_name(POOL_JOB_ID, NOW, 'aaaaaa')
    second = SharedServerSpecs.run_name(POOL_JOB_ID, NOW, 'aaaaab')
    refute_equal first, second
    assert_equal [first, second], [first, second].map { |name| SharedServerSpecs.run_of(name) }
  end

  def test_the_random_part_is_six_base_36_characters_drawn_from_the_secure_generator
    draws = []
    SecureRandom.stub(:random_number, ->(limit) { assert_equal 36, limit; draws << 35; 35 }) do
      assert_equal 'zzzzzz', SharedServerSpecs.random_part
    end
    assert_equal 6, draws.length
    assert_match(/\A[0-9a-z]{6}\z/, SharedServerSpecs.random_part)
  end

  def test_run_of_finds_the_run_of_its_databases_and_nothing_else
    name = SharedServerSpecs.run_name('42', NOW)
    assert_equal name, SharedServerSpecs.run_of(name)
    assert_equal name, SharedServerSpecs.run_of("#{name}_m03_second_0a1b2c3d")
    assert_nil SharedServerSpecs.run_of('grant_spec_ABC_x')
    assert_nil SharedServerSpecs.run_of('grant_spec_')
    assert_nil SharedServerSpecs.run_of('grant_db')
    assert_nil SharedServerSpecs.run_of("#{name}-copy")
    assert_nil SharedServerSpecs.run_of(name.upcase)
    assert_nil SharedServerSpecs.run_of(%(#{name}_x" WITH (FORCE); DROP ROLE victim; --))
    assert_nil SharedServerSpecs.run_of("#{name}_x`; DROP USER victim; --")
    assert_nil SharedServerSpecs.run_of("#{name}_x\nDROP ROLE victim")
  end

  def test_a_run_is_stale_only_past_the_maximum_age
    name = SharedServerSpecs.run_name('42', NOW)
    assert_equal NOW, SharedServerSpecs.created_at(name)
    refute SharedServerSpecs.stale?(name, NOW + 3600, 3600)
    assert SharedServerSpecs.stale?(name, NOW + 3601, 3600)
    refute SharedServerSpecs.stale?('grant_db', NOW + 999_999, 0)
  end

  def test_ages
    assert_equal 0, SharedServerSpecs.parse_age('0')
    assert_equal 45, SharedServerSpecs.parse_age('45s')
    assert_equal 43_200, SharedServerSpecs.parse_age('12h')
    assert_equal 86_400, SharedServerSpecs.parse_age('1d')
    %w[-1 12x h].push('', nil).each do |text|
      error = assert_raises(SharedServerSpecs::Error) { SharedServerSpecs.parse_age(text) }
      assert_equal "an age is a number with s, m, h or d, not #{text.to_s.inspect}", error.message
    end
  end

  def test_the_run_url_keeps_the_server_and_tls_settings_and_drops_the_admin_socket
    pg = SharedServerSpecs::PostgresServer.new('pg', 'postgres://admin:s3cret@localhost:5432/postgres?host=/tmp&sslmode=verify-full')
    assert_equal 'postgres://run1:pw@localhost:5432/run1?sslmode=verify-full', pg.run_url('run1', 'pw')
    mysql = SharedServerSpecs::MysqlServer.new('mysql', 'mysql://root@localhost:3306?socket=/tmp/mysql.sock')
    assert_equal 'mysql://run1:pw@localhost:3306/run1', mysql.run_url('run1', 'pw')
  end

  def test_cleanup_refuses_a_name_it_did_not_make
    output, status = Open3.capture2e({ 'GRANT_PG_ADMIN_URL' => 'postgres://nobody@127.0.0.1:1/postgres' },
                                     RbConfig.ruby, SCRIPT, 'cleanup', 'grant_db')
    assert_equal 2, status.exitstatus
    assert_equal "shared_server_specs: cleanup takes a run name made by this script, not \"grant_db\"\n", output
  end

  def test_unknown_adapters_and_no_admin_login_are_refused
    output, status = Open3.capture2e({ 'GRANT_PG_ADMIN_URL' => nil, 'GRANT_MYSQL_ADMIN_URL' => nil },
                                     RbConfig.ruby, SCRIPT, 'list')
    assert_equal 2, status.exitstatus
    assert_equal "shared_server_specs: no adapter: set GRANT_PG_ADMIN_URL or GRANT_MYSQL_ADMIN_URL\n", output
    output, status = Open3.capture2e(RbConfig.ruby, SCRIPT, 'list', '--adapter', 'sqlite')
    assert_equal 2, status.exitstatus
    assert_equal "shared_server_specs: unknown adapter sqlite; use pg or mysql\n", output
  end

  SCRIPT = File.join(__dir__, 'shared_server_specs.rb')
end

# Names a server returns are untrusted: another account on a shared server can
# create a database whose name starts like one of our runs. These servers
# record every statement instead of running it.
module RecordingServer
  attr_reader :list_of_sql, :writes

  def initialize(adapter, url, rows)
    super(adapter, url)
    @rows = rows
    @list_of_sql = []
    @writes = []
  end

  private

  def query(sql)
    @list_of_sql << sql
    separator = adapter == 'pg' ? "\0" : "\n"
    @rows.map { |row| row + separator }.join
  end

  def run_sql(sql)
    @list_of_sql << sql
    @writes << sql
    @rows = [] if sql.match?(/DROP (ROLE|USER) IF EXISTS/)
    ''
  end
end

class RecordingPostgresServer < SharedServerSpecs::PostgresServer
  include RecordingServer
end

class RecordingMysqlServer < SharedServerSpecs::MysqlServer
  include RecordingServer
end

# An admin can list accounts even when schema_privileges silently hides grants.
class RestrictedMysqlServer < RecordingMysqlServer
  private

  def query(sql)
    rows = super
    raise SharedServerSpecs::Error, 'SELECT denied on mysql.db' if sql.include?('mysql.db')

    sql.include?('mysql.user') ? rows : ''
  end
end

class SharedServerSpecsOwnershipTest < Minitest::Test
  RUN = SharedServerSpecs.run_name('job', Time.at(1_796_000_000), 'abc123')
  FOREIGN = 'grant_w5_m04_t_56ab997c'

  def test_postgres_drops_every_owned_database_before_owned_objects_and_the_role
    server = RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', [FOREIGN, RUN])
    assert_equal [FOREIGN, RUN], server.drop(RUN)
    assert_equal <<~SQL.strip, server.writes.join("\n").strip
      SET ROLE "#{RUN}";
      DROP DATABASE IF EXISTS "#{FOREIGN}" WITH (FORCE);
      DROP DATABASE IF EXISTS "#{RUN}" WITH (FORCE);
      RESET ROLE;
      DROP OWNED BY "#{RUN}";
      DROP ROLE IF EXISTS "#{RUN}";
    SQL
  end

  def test_postgres_filters_the_catalog_by_owner_only
    server = RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', [RUN])
    server.drop(RUN)
    sql = server.list_of_sql.first
    assert_match(/JOIN pg_roles r ON r\.oid = d\.datdba/i, sql)
    assert_match(/WHERE r\.rolname = '#{RUN}'\s*;\s*\z/i, sql)
    refute_match(/starts_with|\bOR\b/i, sql)
  end

  def test_mysql_requires_schema_creation_grants_for_the_exact_run_account
    server = RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [RUN, "#{RUN}_extra", FOREIGN, FOREIGN])
    assert_equal [RUN, "#{RUN}_extra", FOREIGN], server.drop(RUN)
    sql = server.list_of_sql.first
    assert_match(/\ASELECT 1 FROM mysql\.db LIMIT 0;/i, sql)
    assert_match(/information_schema\.schema_privileges/i, sql)
    assert_includes sql, SharedServerSpecs.sql_literal("'#{RUN}'@'%'")
    assert_includes sql, "'CREATE'"
    assert_includes sql, SharedServerSpecs.sql_literal("#{RUN.gsub('_', '\\_')}\\_%")
    assert_includes sql, '$.existing_schemas'
    assert_equal <<~SQL.strip, server.writes.join("\n").strip
      DROP DATABASE IF EXISTS `#{RUN}`;
      DROP DATABASE IF EXISTS `#{RUN}_extra`;
      DROP DATABASE IF EXISTS `#{FOREIGN}`;
      DROP USER IF EXISTS '#{RUN}'@'%';
    SQL
  end

  def test_mysql_remembers_preexisting_schemas_across_a_kill
    digest = Digest::SHA256.hexdigest(FOREIGN)
    server = RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [digest])
    server.create(RUN, 'pw', 'test') {}
    assert_match(/SHA2\(schema_name, 256\).*information_schema.schemata/i, server.list_of_sql.first)
    assert_includes server.writes.first, %("existing_schemas":["#{digest}"])
    assert_includes server.writes.first, %("comment":"test")
    assert_match(/CREATE DATABASE/, server.writes.last)
  end

  def test_mysql_refuses_to_claim_an_existing_database_with_the_run_name
    server = RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [Digest::SHA256.hexdigest(RUN)])
    error = assert_raises(SharedServerSpecs::Error) { server.create(RUN, 'pw', 'test') { flunk 'claimed' } }
    assert_equal "database #{RUN} already exists", error.message
    assert_empty server.writes
  end

  def test_mysql_checks_grant_visibility_before_creating_a_database
    server = RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [])
    error = assert_raises(SharedServerSpecs::Error) { server.create(RUN, 'pw', 'test') {} }
    assert_equal "cannot verify schema grants for '#{RUN}'@'%'", error.message
    refute_includes server.writes.join, 'CREATE DATABASE'
  end

  def test_mysql_keeps_the_login_when_schema_grants_are_hidden
    server = RestrictedMysqlServer.new('mysql', 'mysql://a@localhost', [RUN])
    error = assert_raises(SharedServerSpecs::Error) { server.drop(RUN) }
    assert_equal "cannot verify schema grants for '#{RUN}'@'%': SELECT denied on mysql.db", error.message
    assert_empty server.writes
    assert_equal [RUN], server.list_of_runs
  end

  def test_cleanup_and_sweeps_report_hidden_grants_and_exit_nonzero
    name = SharedServerSpecs.run_name(nil, Time.at(1), 'abc123')
    [['cleanup', name], ['sweep'], ['run', '--', RbConfig.ruby, '-e', 'exit 0']].each do |action, *args|
      server = RestrictedMysqlServer.new('mysql', 'mysql://a@localhost', [name])
      _, err = capture_io do
        SharedServerSpecs.stub(:server_for, server) do
          assert_equal 3, SharedServerSpecs.main([action, '--adapter', 'mysql', '--older-than', '1s', *args])
        end
      end
      context = action == 'cleanup' ? "cleanup of #{name} failed" : "could not sweep #{name}"
      reason = "cannot verify schema grants for '#{name}'@'%': SELECT denied on mysql.db"
      assert_equal "shared_server_specs: mysql: #{context}: #{reason}\n", err
      assert_empty server.writes
      assert_equal [name], server.list_of_runs
    end
  end

  def test_client_failure_with_empty_stderr_names_the_command_and_exit_status
    server = SharedServerSpecs::PostgresServer.new('pg', 'postgres://a@localhost/postgres')
    _, _, status = Open3.capture3(RbConfig.ruby, '-e', 'exit 7')
    ['', "client detail\n"].each do |stdout|
      Open3.stub(:capture3, [stdout, '', status]) do
        error = assert_raises(SharedServerSpecs::Error) { server.list_of_runs }
        expected = stdout.empty? ? 'psql exited with status 7' : 'psql exited with status 7: client detail'
        assert_equal "pg: #{expected}", error.message
      end
    end
  end

  def test_one_and_63_byte_database_names_are_quoted
    names = ['a', 'z' * 63]
    pg = RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', names)
    mysql = RecordingMysqlServer.new('mysql', 'mysql://a@localhost', names)
    [pg, mysql].each { |server| assert_equal names, server.drop(RUN) }
    names.each do |name|
      assert_includes pg.writes.join, %(DROP DATABASE IF EXISTS "#{name}" WITH (FORCE);)
      assert_includes mysql.writes.join, "DROP DATABASE IF EXISTS `#{name}`;"
    end
  end

  def test_a_second_cleanup_only_reads_the_catalog
    [RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', [RUN]),
     RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [RUN])].each do |server|
      _, first = capture_io { assert_empty SharedServerSpecs.cleanup([server], RUN) }
      assert_equal "shared_server_specs: #{server.adapter}: dropped #{RUN} (databases: #{RUN})\n", first
      refute_empty server.writes
      server.writes.clear
      _, second = capture_io { assert_empty SharedServerSpecs.cleanup([server], RUN) }
      assert_equal "shared_server_specs: #{server.adapter}: nothing to drop for #{RUN}\n", second
      assert_empty server.writes
    end
  end

  def test_a_login_without_databases_still_needs_cleanup
    [RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', []),
     RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [])].each do |server|
      server.stub(:list_of_runs, [RUN]) do
        assert_empty server.drop(RUN)
        assert_match(/DROP (ROLE|USER) IF EXISTS/, server.writes.fetch(0))
      end
    end
  end
end

class SharedServerSpecsHostileNameTest < Minitest::Test
  RUN = SharedServerSpecs.run_name('job', Time.at(1_796_000_000), 'abc123')
  HOSTILE = [%(#{RUN}_x" WITH (FORCE); DROP ROLE victim; --), "#{RUN}_x`; DROP USER victim; --", "#{RUN}_X"].freeze

  def servers
    [RecordingPostgresServer.new('pg', 'postgres://a@127.0.0.1:1/postgres', ["#{RUN}_extra", *HOSTILE]),
     RecordingMysqlServer.new('mysql', 'mysql://a@127.0.0.1:1', ["#{RUN}_extra", *HOSTILE])]
  end

  def assert_unsafe_database(server)
    _, err = capture_io do
      error = assert_raises(SharedServerSpecs::Error) { server.drop(RUN) }
      assert_equal "unsafe database identifier for #{RUN}", error.message
    end
    assert_empty server.writes
    err
  end

  def test_a_hostile_name_read_back_stops_cleanup_before_any_drop_statement
    servers.each do |server|
      err = assert_unsafe_database(server)
      HOSTILE.each do |hostile|
        refute_includes server.list_of_sql.join, hostile
        assert_includes err, "#{server.adapter}: left #{hostile.inspect} alone: unsafe database identifier"
      end
      refute_match(/victim/, server.list_of_sql.join)
    end
  end

  def test_zero_byte_catalog_identifier_stops_the_entire_drop
    [[''], [RUN, '']].each do |rows|
      assert_unsafe_database(RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', rows))
      assert_unsafe_database(RecordingMysqlServer.new('mysql', 'mysql://a@localhost', rows))
    end
  end

  def test_catalog_identifiers_are_checked_without_trimming_or_splitting_a_name
    [" #{RUN}_extra", "#{RUN}_extra ", 'a' * 64, 'other"db', 'other`db'].each do |bad|
      [RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', [bad]),
       RecordingMysqlServer.new('mysql', 'mysql://a@localhost', [bad])].each do |server|
        assert_unsafe_database(server)
      end
    end
    server = RecordingPostgresServer.new('pg', 'postgres://a@localhost/postgres', ["#{RUN}_extra\nother"])
    assert_unsafe_database(server)
  end

  def test_a_hostile_run_name_is_refused_before_any_sql_runs
    servers.each do |server|
      [RUN.chop, RUN.upcase, "#{RUN}x", *HOSTILE].each do |hostile|
        expected = if hostile.length > 32
                     "run name #{hostile.inspect} is #{hostile.length} characters, more than 32"
                   else
                     "#{hostile.inspect} is not a run name made by this script"
                   end
        error = assert_raises(SharedServerSpecs::Error) { server.drop(hostile) }
        assert_equal expected, error.message
        error = assert_raises(SharedServerSpecs::Error) { server.create(hostile, 'pw', 'label') { flunk 'created' } }
        assert_equal expected, error.message
      end
      assert_empty server.list_of_sql
    end
  end

  def test_the_sweep_never_sends_a_hostile_name_to_a_server
    [RecordingPostgresServer.new('pg', 'postgres://a@127.0.0.1:1/postgres', HOSTILE),
     RecordingMysqlServer.new('mysql', 'mysql://a@127.0.0.1:1', HOSTILE)].each do |server|
      capture_io { SharedServerSpecs.sweep([server], 0, Time.now) }
      assert_equal 1, server.list_of_sql.length, 'only the listing query runs'
    end
  end

  def test_identifiers_are_quoted_even_so
    assert_equal '"a""b"', SharedServerSpecs.pg_identifier('a"b')
    assert_equal '`a``b`', SharedServerSpecs.mysql_identifier('a`b')
    backslash = '\\'
    assert_equal "'a''b#{backslash * 2}c'", SharedServerSpecs.sql_literal("a'b#{backslash}c")
  end
end

# Cleanup against a real server: after a pass, a failure, a TERM, and a KILL
# followed by `cleanup`, and the age sweep.
module SharedServerCleanupTests
  SCRIPT = File.join(__dir__, 'shared_server_specs.rb')

  # The command a run executes: it records the run name, creates a further
  # database the way the specs do, then exits with *code* or waits to be stopped.
  def run_command(mode)
    [RbConfig.ruby, '-ruri', '-e', <<~RUBY, adapter, @dir, mode]
      adapter, dir, mode = ARGV
      trap('TERM') {} if mode == 'ignore-term'
      url = URI.parse(ENV.fetch("\#{adapter.upcase}_DATABASE_URL"))
      prefix = ENV.fetch('GRANT_SPEC_DATABASE_PREFIX')
      File.write(File.join(dir, 'name'), prefix.chomp('_'))
      password = URI.decode_www_form_component(url.password)
      ok = if adapter == 'pg'
             system({ 'PGPASSWORD' => password }, 'psql', '-X', '-q', '-U', url.user, '-h', url.host, '-p', url.port.to_s,
                    '-d', url.path.delete_prefix('/'), '-c', %(CREATE DATABASE "\#{prefix}extra"))
           else
             system({ 'MYSQL_PWD' => password }, 'mysql', '-u', url.user, '-h', url.host, '-P', url.port.to_s,
                    '-e', "CREATE DATABASE `\#{prefix}extra`")
           end
      exit 9 unless ok
      File.write(File.join(dir, 'ready'), '')
      exit Integer(mode) unless %w[wait ignore-term].include?(mode)
      sleep 120
    RUBY
  end

  def setup
    skip "set #{admin_variable} to run the #{adapter} cleanup tests" if ENV.fetch(admin_variable, '').empty?
    @dir = Dir.mktmpdir
    @server = SharedServerSpecs.server_for(adapter)
  end

  def teardown
    FileUtils.rm_rf(@dir) if @dir
  end

  def admin_variable
    "GRANT_#{adapter.upcase}_ADMIN_URL"
  end

  def harness(*args)
    [RbConfig.ruby, SCRIPT, *args, '--adapter', adapter]
  end

  def run_name
    File.read(File.join(@dir, 'name'))
  end

  def left_of(name)
    @server.list_of_names.select { |left| SharedServerSpecs.run_of(left) == name }
  end

  def test_a_passing_run_leaves_nothing
    _, status = Open3.capture2e(*harness('run'), '--', *run_command('0'))
    assert_equal 0, status.exitstatus
    assert File.exist?(File.join(@dir, 'ready')), 'the run could not create its further database'
    assert_empty left_of(run_name)
  end

  def test_a_failing_run_leaves_nothing_and_keeps_its_exit_status
    _, status = Open3.capture2e(*harness('run'), '--', *run_command('7'))
    assert_equal 7, status.exitstatus
    assert File.exist?(File.join(@dir, 'ready'))
    assert_empty left_of(run_name)
  end

  def test_a_run_stopped_by_term_leaves_nothing
    pid = Process.spawn(*harness('run'), '--', *run_command('wait'), err: File::NULL)
    wait_for_ready(pid)
    refute_empty left_of(run_name)
    Process.kill('TERM', pid)
    _, status = Process.wait2(pid)
    assert_equal 143, status.exitstatus
    assert_empty left_of(run_name)
  end

  # cluster-pool starts a job in a process group of its own and ends it with
  # KILL to that group: the command goes too, and the next sweep removes the
  # run, leaving every name without our prefix alone.
  def test_a_run_killed_with_its_process_group_stops_its_command_and_is_swept
    pid = Process.spawn(*harness('run'), '--', *run_command('wait'), err: File::NULL, pgroup: true)
    wait_for_ready(pid)
    Process.kill('KILL', -pid)
    Process.wait(pid)
    name = run_name
    assert_equal [name, "#{name}_extra"].sort, left_of(name).sort
    assert_empty processes_of_this_test, 'the command outlived the KILL'
    decoys = create_decoys
    sleep 1.1
    output, status = Open3.capture2e(*harness('sweep', '--older-than', '1s'))
    assert_equal 0, status.exitstatus, output
    assert_empty left_of(name)
    assert_equal decoys.sort, (decoys & names_on_server).sort
  ensure
    drop_decoys(decoys) if decoys
  end

  def test_a_command_that_ignores_term_is_killed_and_the_run_still_leaves_nothing
    pid = Process.spawn(*harness('run'), '--', *run_command('ignore-term'), err: File::NULL)
    wait_for_ready(pid)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Process.kill('TERM', pid)
    _, status = Process.wait2(pid)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 143, status.exitstatus
    assert_operator elapsed, :<, 20
    assert_operator elapsed, :>=, SharedServerSpecs::STOP_GRACE
    assert_empty left_of(run_name)
    assert_empty processes_of_this_test
  end

  def test_a_run_whose_name_is_taken_drops_nothing_of_the_other_run
    taken = SharedServerSpecs.run_name('taken', Time.now)
    @server.create(taken, SecureRandom.hex(24), 'the other run') {}
    status = nil
    _, err = capture_subprocess_io do
      error = assert_raises(SharedServerSpecs::Error) do
        status = SharedServerSpecs.run([@server], [RbConfig.ruby, '-e', 'exit 0'], 12 * 3600, name: taken)
      end
      if adapter == 'mysql'
        assert_equal "database #{taken} already exists", error.message
      else
        # psql prefixes the server's error with the input file and line number.
        assert_equal %(role "#{taken}" already exists), error.message.split('ERROR:').last.strip
      end
    end
    assert_nil status
    refute_includes err, "dropped #{taken}"
    assert_equal [taken], left_of(taken)
  ensure
    @server&.drop(taken) if taken
  end

  def test_the_sweep_drops_runs_older_than_the_maximum_age_only
    stale = SharedServerSpecs.run_name("t#{SecureRandom.hex(3)}", Time.now - 3601)
    fresh = SharedServerSpecs.run_name("t#{SecureRandom.hex(3)}", Time.now)
    [stale, fresh].each { |name| @server.create(name, SecureRandom.hex(24), 'test') {} }
    output, status = Open3.capture2e(*harness('sweep', '--older-than', '1h'))
    assert_equal 0, status.exitstatus, output
    assert_empty left_of(stale)
    assert_equal [fresh], left_of(fresh)
  ensure
    @server&.drop(fresh) if fresh
    @server&.drop(stale) if stale
  end

  private

  def wait_for_ready(pid)
    200.times do
      return if File.exist?(File.join(@dir, 'ready'))
      flunk 'the run ended before its command was ready' if Process.wait(pid, Process::WNOHANG)

      sleep 0.1
    end
    flunk 'the run did not become ready within 20 s'
  end

  # Processes whose command line names this test's folder: the run's command.
  def processes_of_this_test
    out, = Open3.capture2('pgrep', '-f', @dir)
    out.split
  end

  def names_on_server
    sql = if adapter == 'pg'
            'SELECT datname FROM pg_database UNION SELECT rolname FROM pg_roles;'
          else
            'SELECT schema_name FROM information_schema.schemata UNION SELECT user FROM mysql.user;'
          end
    @server.send(:query_values, sql)
  end

  # Old, look-alike names that are not of the run form; the admin can create
  # databases under its own grant (grant\_spec\_% on MySQL).
  def create_decoys
    tag = SecureRandom.hex(3)
    decoys = ["grant_spec_decoy_#{tag}", "grant_spec_000000_0000000_#{tag}x"]
    quote = adapter == 'pg' ? :pg_identifier : :mysql_identifier
    @server.send(:run_sql, decoys.map { |decoy| "CREATE DATABASE #{SharedServerSpecs.send(quote, decoy)};" }.join("\n"))
    decoys
  end

  def drop_decoys(decoys)
    quote = adapter == 'pg' ? :pg_identifier : :mysql_identifier
    @server.send(:run_sql, decoys.map { |decoy| "DROP DATABASE IF EXISTS #{SharedServerSpecs.send(quote, decoy)};" }.join("\n"))
  end
end

class SharedServerPostgresCleanupTest < Minitest::Test
  include SharedServerCleanupTests

  def adapter
    'pg'
  end

  def test_cleanup_drops_a_foreign_name_and_keeps_a_prefixed_database_owned_by_the_admin
    name = SharedServerSpecs.run_name('owner', Time.now)
    foreign = "grant_w5_m04_t_#{SecureRandom.hex(4)}"
    neighbor = "#{name}_neighbor"
    created = false
    @server.create(name, SecureRandom.hex(24), 'test') { created = true }
    @server.send(:run_sql, %(CREATE DATABASE "#{foreign}" OWNER "#{name}";))
    @server.send(:run_sql, %(CREATE DATABASE "#{neighbor}";))
    made_neighbor = true
    @server.send(:run_sql, %(GRANT CONNECT ON DATABASE "#{neighbor}" TO "#{name}";))
    2.times do
      output, status = Open3.capture2e(*harness('cleanup', name))
      assert_equal 0, status.exitstatus, output
      assert_equal [neighbor], names_on_server & [name, foreign, neighbor]
    end
  ensure
    @server.send(:run_sql, %(DROP DATABASE IF EXISTS "#{neighbor}";)) if made_neighbor
    @server.drop(name) if created
  end
end

class SharedServerMysqlCleanupTest < Minitest::Test
  include SharedServerCleanupTests

  def adapter
    'mysql'
  end

  def test_cleanup_keeps_preexisting_schemas_and_drops_a_new_one_with_an_explicit_grant
    name = SharedServerSpecs.run_name('owner', Time.now)
    password = SecureRandom.hex(24)
    foreign = "grant_spec_foreign_#{SecureRandom.hex(4)}"
    neighbor = "#{name}_neighbor"
    @server.send(:run_sql, "CREATE DATABASE `#{neighbor}`;")
    made_neighbor = true
    created = false
    @server.create(name, password, 'test') { created = true }
    grant = SharedServerSpecs.mysql_identifier(foreign.gsub('_', '\\_'))
    @server.send(:run_sql, "GRANT ALL PRIVILEGES ON #{grant}.* TO '#{name}'@'%';")
    run = SharedServerSpecs::MysqlServer.new('mysql', @server.run_url(name, password))
    run.send(:run_sql, "CREATE DATABASE `#{foreign}`;")
    made_foreign = true
    2.times do
      output, status = Open3.capture2e(*harness('cleanup', name))
      assert_equal 0, status.exitstatus, output
      assert_equal [neighbor], names_on_server & [name, foreign, neighbor]
    end
  ensure
    @server.send(:run_sql, "DROP DATABASE IF EXISTS `#{foreign}`;") if made_foreign
    @server.send(:run_sql, "DROP DATABASE IF EXISTS `#{neighbor}`;") if made_neighbor
    @server.drop(name) if created
  end
end
