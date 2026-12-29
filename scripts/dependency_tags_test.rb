#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/dependency_tags_test.rb
#
# The rules are walked over every combination in memory. The script itself runs
# in a folder of its own, against small Git repositories that stand in for
# GitHub and a stand-in for the `shards` program.
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'dependency_tags'

class DependencyTagsTest < Minitest::Test
  PINNED = 'a' * 40
  OTHER = 'b' * 40
  URL = 'https://github.com/someone/driver.git'

  # What `git ls-remote --tags` prints, and the commit under v1.2.3 (nil: that
  # tag is missing).
  LISTINGS = {
    'no tag' => ['', nil],
    'a lightweight tag on the commit' => ["#{PINNED}\trefs/tags/v1.2.3\n", PINNED],
    'an annotated tag on the commit' => ["#{'c' * 40}\trefs/tags/v1.2.3\n#{PINNED}\trefs/tags/v1.2.3^{}\n", PINNED],
    'a lightweight tag on another commit' => ["#{OTHER}\trefs/tags/v1.2.3\n", OTHER],
    'an annotated tag on another commit' => ["#{PINNED}\trefs/tags/v1.2.3\n#{OTHER}\trefs/tags/v1.2.3^{}\n", OTHER],
    'only names that look like it' => ["#{PINNED}\trefs/tags/1.2.3\n#{PINNED}\trefs/tags/v1.2.30\n#{PINNED}\trefs/tags/old/v1.2.3\n", nil],
    'among others' => ["#{OTHER}\trefs/tags/v1.2.2\n#{PINNED}\trefs/tags/v1.2.3\n#{OTHER}\trefs/tags/v1.2.4\n", PINNED]
  }.freeze
  VERSIONS = [nil, '', '1.2.3', '~> 1.2', '>= 1.2.3', '1.2.3, < 2', '*', 'v1.2.3'].freeze

  def setup
    @root = Dir.mktmpdir
    @hub = File.join(@root, 'hub')
    FileUtils.mkdir_p([path('scripts'), @hub])
    FileUtils.cp(File.join(__dir__, 'dependency_tags.rb'), path('scripts'))
    # Notes the app it is asked to install; refuses when a file `refuse` waits.
    put('shards', "#!/bin/sh\necho \"shards $*\"\ncat shard.yml >> #{path('installed')}\n[ ! -e #{path('refuse')} ]\n")
    File.chmod(0o755, path('shards'))
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_every_combination_of_version_commit_source_and_tags
    cases = 0
    VERSIONS.product([nil, PINNED], [%w[github someone/driver], ['git', URL], [nil, nil]], [*LISTINGS.keys, nil]) do |version, commit, (source, address), listing|
      cases += 1
      text, tagged = LISTINGS[listing]
      wanted = expected(version, commit, source, listing, tagged)
      dependency = DependencyTags::Dependency.new('driver', source, address, version, commit)
      asked = 0
      actual = DependencyTags.fault(dependency) do
        asked += 1
        text && DependencyTags.tags(text)
      end
      where = [version, commit, source, listing].inspect
      wanted ? assert_equal(wanted, actual, where) : assert_nil(actual, where)
      assert_equal version == '1.2.3' && source ? 1 : 0, asked, where
    end
    assert_equal 384, cases
  end

  # The rules in the order in which a person would read shard.yml.
  def expected(version, commit, source, listing, tagged)
    return 'names no version' if [nil, ''].include?(version)
    return "names the version #{version}; name one exact version" if version != '1.2.3'
    return 'names no github or git source' if source.nil?
    return "the tags of #{URL} cannot be read" if listing.nil?
    return "#{URL} has no tag v1.2.3" if tagged.nil? && commit.nil?
    return "#{URL} has no tag v1.2.3 (shard.yml pins the commit #{PINNED})" if tagged.nil?
    return "the tag v1.2.3 is the commit #{OTHER}, and shard.yml pins #{PINNED}" if commit && tagged == OTHER
  end

  def test_both_kinds_of_tag_pass_and_the_driver_is_installed_by_its_version
    light = repository('light') { |git| git.call('tag', 'v0.10') }
    annotated = repository('driver') { |git| git.call('tag', '-a', 'v1.2.3', '-m', 'one') }
    shard("dependencies:\n  light:\n    github: someone/light\n    version: 0.10\n    commit: #{light}\n",
          "development_dependencies:\n  driver:\n    github: someone/driver\n    version: \"1.2.3\"\n    commit: #{annotated} # 1.2.3\n")
    assert_equal [0, "light 0.10: published as v0.10\ndriver 1.2.3: published as v1.2.3\nAn app with this Grant and driver 1.2.3 installs\n"], run_script
    app = YAML.safe_load(File.read(path('installed')))
    assert_equal({ 'grant' => { 'path' => File.realpath(@root) }, 'driver' => { 'github' => 'someone/driver', 'version' => '1.2.3' } }, app['dependencies'])
  end

  def test_every_driver_is_installed_on_its_own
    %w[one two].each { |name| repository(name) { |git| git.call('tag', 'v1.0.0') } }
    shard('', "development_dependencies:\n  one: {github: someone/one, version: 1.0.0}\n  two: {git: \"https://github.com/someone/two.git\", version: 1.0.0}\n")
    assert_equal [0, "one 1.0.0: published as v1.0.0\ntwo 1.0.0: published as v1.0.0\n" \
                     "An app with this Grant and one 1.0.0 installs\nAn app with this Grant and two 1.0.0 installs\n"], run_script
    assert_equal 2, File.read(path('installed')).scan('"grant"').size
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
    refute File.exist?(path('installed'))
  end

  def test_a_driver_that_does_not_install_with_this_grant
    repository('driver') { |git| git.call('tag', 'v1.0.0') }
    shard('', "development_dependencies:\n  driver: {github: someone/driver, version: 1.0.0}\n")
    put('refuse', '')
    assert_equal [1, "driver 1.0.0: published as v1.0.0\nshards install --skip-postinstall --skip-executables\n" \
                     "An app with this Grant and driver 1.0.0 does not install\n"], run_script
    FileUtils.rm(path('shards'))
    status, output = run_script
    assert_equal 1, status
    assert_match(/\ANo such file or directory.*name the program in SHARDS\nAn app with this Grant and driver 1\.0\.0 does not install\n\z/m, output.lines[1..-1].join)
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

  # The exit status, and what the script printed. Git reads @hub in place of GitHub.
  def run_script(*words)
    hub = { 'GIT_CONFIG_COUNT' => '1', 'GIT_CONFIG_KEY_0' => "url.file://#{@hub}/.insteadOf", 'GIT_CONFIG_VALUE_0' => 'https://github.com/' }
    output, status = Open3.capture2e({ 'SHARDS' => path('shards') }.merge(hub), RbConfig.ruby, path('scripts/dependency_tags.rb'), *words)
    [status.exitstatus, output]
  end
end
