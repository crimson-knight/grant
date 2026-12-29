#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/dependency_tags_test.rb
#
# The rules are walked over every combination in memory. The script itself runs
# in a folder of its own, against small Git repositories that stand in for
# GitHub. A stand-in for the `shards` program records the apps; three tests run
# the real one, which SHARDS names (`shards` when unset).
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'shellwords'
require 'socket'
require 'tmpdir'
require_relative 'dependency_tags'

class DependencyTagsTest < Minitest::Test
  PINNED = 'a' * 40
  OTHER = 'b' * 40
  REAL_SHARDS = ENV['SHARDS'] || 'shards'
  URL = 'https://github.com/someone/driver.git'

  # What `git ls-remote --tags` prints for the version V, and the commit under
  # its tag (nil: that tag is missing).
  LISTINGS = {
    'no tag' => ['', nil],
    'a lightweight tag on the commit' => ["#{PINNED}\trefs/tags/vV\n", PINNED],
    'an annotated tag on the commit' => ["#{'c' * 40}\trefs/tags/vV\n#{PINNED}\trefs/tags/vV^{}\n", PINNED],
    'a lightweight tag on another commit' => ["#{OTHER}\trefs/tags/vV\n", OTHER],
    'an annotated tag on another commit' => ["#{PINNED}\trefs/tags/vV\n#{OTHER}\trefs/tags/vV^{}\n", OTHER],
    'only names that look like it' => [%w[V vV0 vV-rc old/vV v9].map { |name| "#{PINNED}\trefs/tags/#{name}\n" }.join, nil],
    'among others' => ["#{OTHER}\trefs/tags/v0.0.1\n#{PINNED}\trefs/tags/vV\n#{OTHER}\trefs/tags/v9\n", PINNED]
  }.freeze
  EXACT = %w[7 1.2.3 1.2.3-beta.1].freeze
  VERSIONS = [nil, '', *EXACT, '1.', '1.2.3-', '1.2.3-beta_1', "1.2.3\n", '~> 1.2', '>= 1.2.3', '1.2.3, < 2', '*', 'v1.2.3'].freeze

  def setup
    @root = Dir.mktmpdir('a folder ')
    @hub = File.join(@root, 'hub')
    FileUtils.mkdir_p([path('scripts'), path('installed'), @hub])
    FileUtils.cp(File.join(__dir__, 'dependency_tags.rb'), path('scripts'))
    # Keeps the shard.yml of each app it is asked to install, numbered in the
    # order of the installs; refuses when a file `refuse` waits.
    installer("echo \"shards $*\"\ncp shard.yml #{quoted('installed')}/$(ls #{quoted('installed')} | wc -l | tr -d ' ')\n[ ! -e #{quoted('refuse')} ] || { echo 'No version fits' >&2; exit 1; }\n")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_every_combination_of_version_commit_source_and_tags
    cases = 0
    VERSIONS.product([nil, PINNED], [%w[github someone/driver], ['git', URL], [nil, nil]], [*LISTINGS.keys, 'cannot be read']) do |version, commit, (source, address), listing|
      cases += 1
      text, tagged = LISTINGS[listing]
      wanted = expected(version, commit, source, listing, tagged)
      dependency = DependencyTags::Dependency.new('driver', source, address, version, commit)
      asked = 0
      actual = DependencyTags.fault(dependency) do
        asked += 1
        text ? DependencyTags.tags(text.gsub('V', version)) : listing
      end
      where = [version, commit, source, listing].inspect
      wanted ? assert_equal(wanted, actual, where) : assert_nil(actual, where)
      assert_equal EXACT.include?(version) && source ? 1 : 0, asked, where
    end
    assert_equal 672, cases
  end

  # The rules in the order in which a person would read shard.yml.
  def expected(version, commit, source, listing, tagged)
    return 'names no version' if [nil, ''].include?(version)
    return "names the version #{version}; name one exact version" unless EXACT.include?(version)
    return 'names no github or git source' if source.nil?
    return "the tags of #{URL} #{listing}" if listing == 'cannot be read'
    return "#{URL} has no tag v#{version}" if tagged.nil? && commit.nil?
    return "#{URL} has no tag v#{version} (shard.yml pins the commit #{PINNED})" if tagged.nil?
    return "the tag v#{version} is the commit #{OTHER}, and shard.yml pins #{PINNED}" if commit && tagged == OTHER
  end

  def test_both_kinds_of_tag_pass_and_the_driver_is_installed_by_its_version
    light = repository('light') { |git| git.call('tag', 'v0.10') }
    annotated = repository('driver') { |git| git.call('tag', '-a', 'v1.2.3', '-m', 'one') }
    shard("dependencies:\n  light:\n    github: someone/light\n    version: 0.10\n    commit: #{light}\n",
          "development_dependencies:\n  driver:\n    github: someone/driver\n    version: \"1.2.3\"\n    commit: #{annotated} # 1.2.3\n")
    assert_equal [0, "light 0.10: published as v0.10\ndriver 1.2.3: published as v1.2.3\nAn app with this Grant and driver 1.2.3 installs\n"], run_script
    assert_equal [{ 'grant' => { 'path' => File.realpath(@root) }, 'driver' => { 'github' => 'someone/driver', 'version' => '1.2.3' } }], apps
  end

  def test_every_driver_is_installed_on_its_own
    %w[one two].each { |name| repository(name) { |git| git.call('tag', 'v1.0.0') } }
    shard('', "development_dependencies:\n  one: {github: someone/one, version: 1.0.0}\n  two: {git: \"https://github.com/someone/two.git\", version: 1.0.0}\n")
    assert_equal [0, "one 1.0.0: published as v1.0.0\ntwo 1.0.0: published as v1.0.0\n" \
                     "An app with this Grant and one 1.0.0 installs\nAn app with this Grant and two 1.0.0 installs\n"], run_script
    grant = { 'path' => File.realpath(@root) }
    assert_equal [{ 'grant' => grant, 'one' => { 'github' => 'someone/one', 'version' => '1.0.0' } },
                  { 'grant' => grant, 'two' => { 'git' => 'https://github.com/someone/two.git', 'version' => '1.0.0' } }], apps
  end

  def test_every_fault_is_named_and_nothing_is_installed
    commit = repository('driver') { |git| git.call('tag', 'v1.0.0') }
    pinned = 'd' * 40
    shard("dependencies:\n  bare:\n  moved: {github: someone/driver, version: 1.0.0, commit: #{pinned}}\n  gone: {github: someone/gone, version: 1.0.0}\n",
          "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.1, commit: #{commit}}\n")
    status, output = run_script
    assert_equal 1, status
    assert_includes output, "bare: names no version\n" \
                            "moved 1.0.0: the tag v1.0.0 is the commit #{commit}, and shard.yml pins #{pinned}\n" \
                            "gone 1.0.0: the tags of https://github.com/someone/gone.git cannot be read\n" \
                            "driver 1.0.1: https://github.com/someone/driver.git has no tag v1.0.1 (shard.yml pins the commit #{commit})\n"
    assert_empty apps
  end

  def test_a_driver_that_does_not_install_with_this_grant
    repository('driver') { |git| git.call('tag', 'v1.0.0') }
    shard('', "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    put('refuse', '')
    assert_equal [1, "driver 1.0.0: published as v1.0.0\nshards install --skip-postinstall --skip-executables\nNo version fits\n" \
                     "An app with this Grant and driver 1.0.0 does not install\n"], run_script
    installer("kill -KILL $$\n")
    assert_equal [1, "driver 1.0.0: published as v1.0.0\nAn app with this Grant and driver 1.0.0 does not install\n"], run_script
    FileUtils.rm(path('shards'))
    status, output = run_script
    assert_equal 1, status
    assert_match(/\ANo such file or directory.*name the program in SHARDS\nAn app with this Grant and driver 1\.0\.0 does not install\n\z/m, output.lines[1..-1].join)
  end

  def test_a_prerelease_needs_its_own_tag
    repository('driver') { |git| %w[v1.2.3 v1.2.3-beta.1].each { |tag| git.call('tag', tag) } }
    driver = ->(version) { shard('', "development_dependencies:\n  driver: {github: someone/driver, version: #{version}}\n") }
    driver.call('1.2.3-beta.1')
    assert_equal [0, "driver 1.2.3-beta.1: published as v1.2.3-beta.1\nAn app with this Grant and driver 1.2.3-beta.1 installs\n"], run_script
    driver.call('1.2.3-beta.2')
    assert_equal [1, "driver 1.2.3-beta.2: https://github.com/someone/driver.git has no tag v1.2.3-beta.2\n"], run_script
    driver.call('1.2.3-beta_1')
    assert_equal [1, "driver 1.2.3-beta_1: names the version 1.2.3-beta_1; name one exact version\n"], run_script
  end

  # Every shape that YAML can give a value, and whether it is null, a mapping
  # or anything else.
  SHAPES = {
    'nothing' => ['', :null],
    'a tilde' => [' ~', :null],
    'null' => [' null', :null],
    'Null' => [' Null', :null],
    'NULL' => [' NULL', :null],
    'an empty mapping' => [' {}', :mapping],
    'a mapping' => [' {github: someone/driver, version: 1.0.0}', :mapping],
    'an empty text' => [' ""', :other],
    'a quoted tilde' => [' "~"', :other],
    'a quoted null' => [' "null"', :other],
    'null in single quotes' => [" 'null'", :other],
    'null as a block of text' => [" |-\n    null", :other],
    'null marked as a text' => [' !!str null', :other],
    'a word' => [' mysql', :other],
    'a number' => [' 1.0', :other],
    'an empty list' => [' []', :other],
    'a list' => [' [null]', :other],
    'an alias' => [' *one', :alias]
  }.freeze
  LINKED = [:stopped, 'shard.yml holds the alias one; write out what it stands for'].freeze

  # The runtime block and the development block, as a whole, as one dependency
  # and as each field of a dependency, in every shape.
  def test_every_shape_of_a_block_a_dependency_and_a_field
    cases = 0
    %w[dependencies development_dependencies].product(SHAPES.values) do |block, (yaml, kind)|
      start = "a: &one {}\n#{block}:"
      other = "does not hold names with their values"
      whole = { null: [], mapping: yaml == ' {}' ? [] : [:stopped, "github in #{block} #{other}"], other: [:stopped, "#{block} #{other}"], alias: LINKED }
      assert_equal whole[kind], read("#{start}#{yaml}\n", block), start + yaml
      one = { null: [[nil, nil, nil]], mapping: yaml == ' {}' ? [[nil, nil, nil]] : [['someone/driver', '1.0.0', nil]],
              other: [:stopped, "driver in #{block} #{other}"], alias: LINKED }
      assert_equal one[kind], read("#{start}\n  driver:#{yaml}\n", block), start + yaml
      cases += 2
      %w[github version commit].each_with_index do |field, place|
        text = { ' ""' => '', ' "~"' => '~', ' mysql' => 'mysql', ' 1.0' => '1.0' }.fetch(yaml, 'null')
        fields = %w[a/b 1.2.3 c].each_with_index.map { |value, index| index == place ? text : value }
        lines = %w[github version commit].zip(['a/b', '1.2.3', 'c']).map { |name, value| "    #{name}:#{name == field ? yaml.gsub("\n", "\n  ") : " #{value}"}\n" }
        wanted = kind == :other && !yaml.include?('[') ? [fields] : [:stopped, "#{field} of driver in #{block} is not one text"]
        assert_equal kind == :alias ? LINKED : wanted, read("#{start}\n  driver:\n#{lines.join}", block), field + yaml
        cases += 1
      end
    end
    assert_equal 180, cases
  end

  # The other fields that shards reads, and two sources at once.
  def test_a_field_that_chooses_other_code_stops_the_release
    others = %w[path gitlab bitbucket codeberg hg fossil branch tag].map { |field| [field, "    #{field}: x\n"] }
    [*others, ['github and git', "    git: x\n"]].product(%w[dependencies development_dependencies]) do |(named, line), block|
      driver = "#{block}:\n  driver:\n    github: a/b\n    version: 1.2.3\n    commit: c\n"
      assert_equal [['a/b', '1.2.3', 'c']], read(driver, block)
      assert_equal [:stopped, "driver in #{block} names #{named}; name one source (github or git), a version and, if wanted, a commit"], read(driver + line, block)
    end
  end

  # The address, version and commit of each dependency, or why it stopped.
  def read(text, block)
    DependencyTags.dependencies(DependencyTags.read_shard(text), block).map { |found| [found.address, found.version, found.commit] }
  rescue DependencyTags::Unreadable => e
    [:stopped, e.message]
  end

  def test_a_shard_that_cannot_be_read_stops_the_release_and_an_empty_block_does_not
    %w[dependencies development_dependencies].each do |block|
      ['', "#{block}:\n"].each do |empty|
        shard(empty)
        assert_equal [0, ''], run_script, empty
      end
      shard("#{block}: \"null\"\n")
      assert_equal [1, "#{block} does not hold names with their values\n"], run_script
      shard("#{block}:\n  driver:\n#{block}:\n")
      assert_equal [1, "shard.yml names #{block} twice in one place\n"], run_script
    end
    ['', "- name: grant\n", 'grant', '~'].each do |text|
      put('shard.yml', text)
      assert_equal [1, "shard.yml does not hold names with their values\n"], run_script, text
    end
  end

  # Git prints a list and fails, or something ends it.
  def test_a_list_of_tags_counts_only_when_git_succeeds
    shard('', "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    ['exit 1', 'kill -KILL $$'].each do |end_of_git|
      program('git', "printf '#{PINNED}\\trefs/tags/v1.0.0\\n'\n#{end_of_git}\n")
      assert_equal [1, "\ndriver 1.0.0: the tags of #{URL} cannot be read\n"], run_script(settings: { 'PATH' => "#{@root}:#{ENV['PATH']}" }), end_of_git
    end
    assert_empty apps
  end

  # Git and the installer write down what they are told about Git.
  def test_git_gives_up_a_silent_repository_after_a_minute_or_after_the_time_of_the_caller
    shard('', "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    note = "echo \"$GIT_HTTP_LOW_SPEED_LIMIT $GIT_HTTP_LOW_SPEED_TIME $GIT_TERMINAL_PROMPT\" >> #{quoted('told')}\n"
    program('git', "#{note}printf '#{PINNED}\\trefs/tags/v1.0.0\\n'\n")
    installer(note)
    [[nil, nil, '1 60 0'], ['', '', '1 60 0'], [nil, '7', '1 7 0'], ['5', nil, '5 60 0'], ['5', '7', '5 7 0']].each do |limit, time, told|
      settings = { 'PATH' => "#{@root}:#{ENV['PATH']}", 'GIT_HTTP_LOW_SPEED_LIMIT' => limit, 'GIT_HTTP_LOW_SPEED_TIME' => time, 'GIT_TERMINAL_PROMPT' => '1' }
      assert_equal 0, run_script(settings: settings).first
      assert_equal [told, told], File.read(path('told')).lines.map(&:chomp)
      FileUtils.rm(path('told'))
    end
  end

  # The server takes each connection and never answers. The real Git gives up
  # after one second here, first in the script and then in the real installer.
  def test_a_repository_that_stays_silent_is_given_up
    server = TCPServer.new('127.0.0.1', 0)
    address = "http://127.0.0.1:#{server.addr[1]}/base.git"
    second = { 'GIT_HTTP_LOW_SPEED_TIME' => '1' }
    shard('', "development_dependencies:\n  base: {git: \"#{address}\", version: 1.0.0}\n")
    status, output = run_script(settings: second)
    assert_equal 1, status, output
    assert_includes output, 'Operation too slow'
    assert output.end_with?("base 1.0.0: the tags of #{address} cannot be read\n"), output

    published('driver', "dependencies:\n  base: {git: \"#{address}\", version: 1.0.0}\n", '1.0.0')
    shard('', "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    status, output = run_script(shards: REAL_SHARDS, settings: second)
    assert_equal 1, status, output
    assert_includes output, 'Operation too slow'
    assert output.end_with?("An app with this Grant and driver 1.0.0 does not install\n"), output
  ensure
    server&.close
  end

  # Both use the real installer. Grant pins one commit of `base`, as it does for
  # Beryl. The driver pins the same commit, or asks for a later version.
  def test_the_real_installer_takes_a_driver_that_fits_this_grant
    base = published('base', '', '1.0.0', '2.0.0')
    published('driver', "dependencies:\n  base: {github: someone/base, version: 1.0.0, commit: #{base['1.0.0']}}\n", '1.0.0')
    shard("dependencies:\n  base: {github: someone/base, version: 1.0.0, commit: #{base['1.0.0']}}\n",
          "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    assert_equal [0, "base 1.0.0: published as v1.0.0\ndriver 1.0.0: published as v1.0.0\nAn app with this Grant and driver 1.0.0 installs\n"],
                 run_script(shards: REAL_SHARDS)
  end

  def test_the_real_installer_refuses_a_driver_that_asks_for_another_version
    base = published('base', '', '1.0.0', '2.0.0')
    published('driver', "dependencies:\n  base: {github: someone/base, version: 2.0.0}\n", '1.0.0')
    shard("dependencies:\n  base: {github: someone/base, version: 1.0.0, commit: #{base['1.0.0']}}\n",
          "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    status, output = run_script(shards: REAL_SHARDS)
    assert_equal 1, status, output
    assert_match(/base.*2\.0\.0/, output)
    assert output.end_with?("An app with this Grant and driver 1.0.0 does not install\n"), output
  end

  def test_a_shard_without_dependencies
    shard('', "development_dependencies:\n")
    assert_equal [0, ''], run_script
    assert_equal [1, "usage: ruby scripts/dependency_tags.rb\n"], run_script('more')
  end

  private

  def path(name)
    File.join(@root, name)
  end

  def put(name, text)
    File.write(path(name), text)
  end

  def quoted(name)
    Shellwords.escape(path(name))
  end

  def installer(text)
    program('shards', text)
  end

  def program(name, text)
    put(name, "#!/bin/sh\n#{text}")
    File.chmod(0o755, path(name))
  end

  # What each app asked the stand-in installer for, in the order of the installs.
  def apps
    Dir.children(path('installed')).sort_by(&:to_i).map { |name| YAML.safe_load(File.read(path("installed/#{name}")))['dependencies'] }
  end

  def shard(*blocks)
    put('shard.yml', "name: grant\nversion: 1.0.0\n\n#{blocks.join("\n")}")
  end

  # A repository with one commit, which stands in for
  # https://github.com/someone/NAME.git. Answers with the commit.
  def repository(name)
    folder = File.join(@hub, 'someone', "#{name}.git")
    FileUtils.mkdir_p(folder)
    git = lambda do |*words|
      output, status = Open3.capture2e('git', '-C', folder, '-c', 'user.name=Test', '-c', 'user.email=test@example.com', '-c', 'tag.gpgSign=false',
                                       '-c', 'commit.gpgSign=false', '-c', 'core.hooksPath=/dev/null', *words)
      assert status.success?, output
      output.strip
    end
    git.call('init', '-q')
    git.call('commit', '-q', '--allow-empty', '-m', name)
    yield git
    git.call('rev-parse', 'HEAD')
  end

  # A repository of a shard with a tag for each version. Answers with the commits.
  def published(name, blocks, *versions)
    commits = {}
    repository(name) do |git|
      versions.each do |version|
        File.write(File.join(@hub, 'someone', "#{name}.git", 'shard.yml'), "name: #{name}\nversion: #{version}\n#{blocks}")
        git.call('add', 'shard.yml')
        git.call('commit', '-q', '-m', version)
        git.call('tag', "v#{version}")
        commits[version] = git.call('rev-parse', 'HEAD')
      end
    end
    commits
  end

  # The exit status or the signal that ended the script, and what it printed. Git
  # reads @hub in place of GitHub, and the real installer keeps its copies in
  # @root. *settings* are environment variables; Git's own are unset otherwise.
  def run_script(*words, shards: path('shards'), settings: {})
    git = { 'GIT_CONFIG_COUNT' => '1', 'GIT_CONFIG_KEY_0' => "url.file://#{@hub}/.insteadOf", 'GIT_CONFIG_VALUE_0' => 'https://github.com/',
            'GIT_HTTP_LOW_SPEED_LIMIT' => nil, 'GIT_HTTP_LOW_SPEED_TIME' => nil, 'GIT_TERMINAL_PROMPT' => nil }
    start = [RbConfig.ruby, path('scripts/dependency_tags.rb'), *words]
    Open3.popen2e({ 'SHARDS' => shards, 'SHARDS_CACHE_PATH' => path('cache') }.merge(git, settings), *start, pgroup: true) do |_, output, script|
      # A test fails here when the script waits for ever.
      Process.kill(:KILL, -script.pid) unless script.join(120)
      ended = script.value
      [ended.exitstatus || "ended by SIG#{Signal.signame(ended.termsig)}", output.read]
    end
  end
end
