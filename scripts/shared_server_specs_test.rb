#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/shared_server_specs_test.rb
#
# The naming and age rules run everywhere. The cleanup tests run against each
# server whose admin login is set (GRANT_PG_ADMIN_URL, GRANT_MYSQL_ADMIN_URL)
# and are skipped otherwise; they create and drop only runs of their own.
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'securerandom'
require 'tmpdir'
require_relative 'shared_server_specs'

class SharedServerSpecsNamingTest < Minitest::Test
  NOW = Time.at(1_796_000_000)

  def test_job_ids_of_one_to_ten_letters_and_digits_are_kept_lowercased
    assert_equal 'a', SharedServerSpecs.job_part('a')
    assert_equal '1796591499', SharedServerSpecs.job_part('1796591499')
    assert_equal 'ab12', SharedServerSpecs.job_part('AB12')
  end

  def test_job_ids_one_step_outside_are_hashed
    eleven = SharedServerSpecs.job_part('17965914990')
    assert_match(/\Ah[0-9a-f]{9}\z/, eleven)
    assert_match(/\Ah[0-9a-f]{9}\z/, SharedServerSpecs.job_part('ab-c'))
    assert_equal eleven, SharedServerSpecs.job_part('17965914990')
  end

  def test_a_run_outside_the_pool_gets_a_random_job_part
    assert_match(/\Al[0-9a-f]{8}\z/, SharedServerSpecs.job_part(nil))
    assert_match(/\Al[0-9a-f]{8}\z/, SharedServerSpecs.job_part(''))
  end

  def test_the_longest_run_name_fits_a_mysql_user_name
    name = SharedServerSpecs.run_name('a' * 10, NOW)
    assert_equal "grant_spec_#{'a' * 10}_#{NOW.to_i.to_s(36)}", name
    assert_operator name.length, :<=, SharedServerSpecs::MAX_NAME_LENGTH
    assert_operator SharedServerSpecs.run_name('a' * 11, NOW).length, :<=, SharedServerSpecs::MAX_NAME_LENGTH
  end

  def test_run_of_finds_the_run_of_its_databases_and_nothing_else
    name = SharedServerSpecs.run_name('42', NOW)
    assert_equal name, SharedServerSpecs.run_of(name)
    assert_equal name, SharedServerSpecs.run_of("#{name}_m03_second_0a1b2c3d")
    assert_nil SharedServerSpecs.run_of('grant_spec_ABC_x')
    assert_nil SharedServerSpecs.run_of('grant_spec_')
    assert_nil SharedServerSpecs.run_of('grant_db')
    assert_nil SharedServerSpecs.run_of("#{name}-copy")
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
    assert_includes output, 'cleanup takes a run name made by this script, not "grant_db"'
  end

  def test_unknown_adapters_and_no_admin_login_are_refused
    output, status = Open3.capture2e({ 'GRANT_PG_ADMIN_URL' => nil, 'GRANT_MYSQL_ADMIN_URL' => nil },
                                     RbConfig.ruby, SCRIPT, 'list')
    assert_equal 2, status.exitstatus
    assert_includes output, 'no adapter: set GRANT_PG_ADMIN_URL or GRANT_MYSQL_ADMIN_URL'
    output, status = Open3.capture2e(RbConfig.ruby, SCRIPT, 'list', '--adapter', 'sqlite')
    assert_equal 2, status.exitstatus
    assert_includes output, 'unknown adapter sqlite; use pg or mysql'
  end

  SCRIPT = File.join(__dir__, 'shared_server_specs.rb')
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
      exit Integer(mode) unless mode == 'wait'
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

  def test_a_run_stopped_by_kill_is_removed_by_cleanup
    pid = Process.spawn(*harness('run'), '--', *run_command('wait'), err: File::NULL)
    wait_for_ready(pid)
    Process.kill('KILL', pid)
    Process.wait(pid)
    name = run_name
    assert_equal [name, "#{name}_extra"].sort, left_of(name).sort
    stop_the_orphaned_command
    output, status = Open3.capture2e(*harness('cleanup', name))
    assert_equal 0, status.exitstatus, output
    assert_empty left_of(name)
  end

  def test_the_sweep_drops_runs_older_than_the_maximum_age_only
    stale = SharedServerSpecs.run_name("t#{SecureRandom.hex(3)}", Time.now - 3601)
    fresh = SharedServerSpecs.run_name("t#{SecureRandom.hex(3)}", Time.now)
    [stale, fresh].each { |name| @server.create(name, SecureRandom.hex(24)) }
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

  # A KILL leaves the run's command (its own process group) running.
  def stop_the_orphaned_command
    out, = Open3.capture2('pgrep', '-f', @dir)
    out.split.each { |pid| Process.kill('TERM', Integer(pid)) rescue Errno::ESRCH }
  end
end

class SharedServerPostgresCleanupTest < Minitest::Test
  include SharedServerCleanupTests

  def adapter
    'pg'
  end
end

class SharedServerMysqlCleanupTest < Minitest::Test
  include SharedServerCleanupTests

  def adapter
    'mysql'
  end
end
