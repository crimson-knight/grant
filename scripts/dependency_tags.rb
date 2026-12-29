#!/usr/bin/ruby
# frozen_string_literal: true

# Checks that an app can install what a Grant release asks for:
#
#   ruby scripts/dependency_tags.rb
#
# 1. Every dependency in shard.yml names one version, and that version has a
#    published tag. When the dependency also names a commit, the tag stands on it.
# 2. An app that asks for this Grant and for a driver by its version installs,
#    once for each development dependency (the drivers an app adds itself).
#
# Each question to a repository and each install ends after a time limit, with
# every program it started.
#
# scripts/crystal-floor.sh release-check runs it. Step 2 uses the program named
# by the environment variable SHARDS (`shards` when unset).
# Ruby 2.6 or later, standard library only.
require 'json'
require 'tempfile'
require 'tmpdir'
require 'yaml'

module DependencyTags
  # The keys of shard.yml that hold a source this script can ask for tags.
  SOURCES = %w[github git].freeze
  ONE_VERSION = /\A\d+(\.\d+)*(-[0-9A-Za-z.-]+)?\z/.freeze

  # How a block or a dependency without content reads: `name:`, `name: ~`.
  NO_CONTENT = ['', '~', 'null'].freeze

  # A part of shard.yml that has another shape than a list of dependencies.
  class Unreadable < StandardError; end

  Dependency = Struct.new(:name, :source, :address, :version, :commit) do
    def url
      source == 'github' ? "https://github.com/#{address}.git" : address
    end

    def tag
      "v#{version}"
    end
  end

  module_function

  # What is wrong with *dependency*, or nil. The block gives its published tags
  # with the commit of each, or a text that says why there are none to read; it
  # runs only for one exact version from a known source.
  def fault(dependency)
    return 'names no version' if dependency.version.to_s.empty?
    return "names the version #{dependency.version}; name one exact version" unless dependency.version.match?(ONE_VERSION)
    return "names no #{SOURCES.join(' or ')} source" if dependency.source.nil?

    tags = yield
    return "the tags of #{dependency.url} #{tags}" if tags.is_a?(String)

    tagged = tags[dependency.tag]
    pinned = " (shard.yml pins the commit #{dependency.commit})" if dependency.commit
    return "#{dependency.url} has no tag #{dependency.tag}#{pinned}" if tagged.nil?
    return if dependency.commit.nil? || dependency.commit == tagged

    "the tag #{dependency.tag} is the commit #{tagged}, and shard.yml pins #{dependency.commit}"
  end

  # The dependencies in one block of shard.yml. Every value is read as text, so
  # an unquoted `version: 0.10` stays 0.10. A block that is left out or empty
  # has none; a block, or a field of a dependency, of another shape is refused.
  def dependencies(shard, block)
    fields_of(shard.fetch(block, ''), block).map do |name, value|
      fields = fields_of(value, "#{name} in #{block}")
      source = SOURCES.find { |key| fields.key?(key) }
      texts = [source, 'version', 'commit'].map do |key|
        raise Unreadable, "#{key} of #{name} in #{block} is not one text" unless [NilClass, String].include?(fields[key].class)

        fields[key]
      end
      Dependency.new(name, source, *texts)
    end
  end

  def fields_of(value, where)
    return {} if NO_CONTENT.include?(value)
    raise Unreadable, "#{where} does not hold names with their values" unless value.is_a?(Hash)

    value
  end
  private_class_method :fields_of

  # Tag names with their commits, from the lines of `git ls-remote --tags`. An
  # annotated tag has a second line, `refs/tags/NAME^{}`, with its commit.
  def tags(listing)
    lines = listing.lines.map { |line| line.chomp.split("\t", 2) }
    found = lines.map { |commit, ref| [ref.delete_prefix('refs/tags/'), commit] }.to_h
    peeled, plain = found.partition { |name, _| name.end_with?('^{}') }
    plain.to_h.merge(peeled.map { |name, commit| [name.delete_suffix('^{}'), commit] }.to_h)
  end

  def read_shard(text)
    document = YAML.parse(text)
    shard = document && value_of(document.root)
    raise Unreadable, 'shard.yml does not hold names with their values' unless shard.is_a?(Hash)

    shard
  end

  # A text, a Hash or an Array. An alias (`*name`) is refused, as nothing here
  # would look up what it stands for.
  def value_of(node)
    case node
    when Psych::Nodes::Scalar then node.value
    when Psych::Nodes::Sequence then node.children.map { |child| value_of(child) }
    when Psych::Nodes::Mapping
      node.children.each_slice(2).each_with_object({}) do |(key, value), found|
        name = value_of(key)
        raise Unreadable, "shard.yml names #{name} twice in one place" if found.key?(name)

        found[name] = value_of(value)
      end
    else raise Unreadable, "shard.yml holds the alias #{node.anchor}; write out what it stands for"
    end
  end
  private_class_method :value_of
end

# Runs a program for a limited time.
module LimitedCommand
  Result = Struct.new(:output, :error, :success) do
    alias_method :success?, :success
  end

  module_function

  # What *words* printed and whether it succeeded, or nil when it was still
  # running after *seconds*. The program leads a process group, so that at the
  # limit, or when this script is interrupted, all that it started ends with it.
  def run(*words, seconds:, env: {}, chdir: Dir.pwd)
    Tempfile.create('output') do |output|
      Tempfile.create('error') do |error|
        group = Process.spawn(env, *words, in: File::NULL, out: output.path, err: error.path, chdir: chdir, pgroup: true)
        begin
          leader = Process.detach(group)
          done = leader.join(seconds)
          return done && Result.new(output.read, error.read, leader.value.success?)
        ensure
          end_group(group) unless done
        end
      end
    end
  end

  # Asks first, so that a program can remove its unfinished files. A signal can
  # miss a program that is just being started, so it is sent until none is left.
  def end_group(group)
    [:TERM, :KILL].each do |signal|
      100.times do
        Process.kill(signal, -group)
        sleep 0.02
      end
    end
  rescue Errno::ESRCH, Errno::EPERM
    nil # No program of the group is left.
  end
  private_class_method :end_group
end

class DependencyTagsCheck
  # The limits for one repository's tags and for one install, in seconds.
  def initialize(root, tags_within: 60, install_within: 300)
    @root = root
    @tags_within = tags_within
    @install_within = install_within
    @shard = DependencyTags.read_shard(File.read(File.join(root, 'shard.yml'), encoding: 'UTF-8'))
    @drivers = DependencyTags.dependencies(@shard, 'development_dependencies')
  end

  def run
    all = DependencyTags.dependencies(@shard, 'dependencies') + @drivers
    faults = all.map do |dependency|
      fault = DependencyTags.fault(dependency) { published_tags(dependency) }
      puts "#{dependency.name} #{dependency.version}: published as #{dependency.tag}" unless fault
      "#{dependency.name} #{dependency.version}".strip + ": #{fault}" if fault
    end.compact
    abort faults.join("\n") unless faults.empty?

    @drivers.each { |driver| install(driver) }
  end

  private

  # The tags with their commits, or a text that says why there are none to read.
  def published_tags(dependency)
    listing = LimitedCommand.run('git', 'ls-remote', '--tags', '--', dependency.url, seconds: @tags_within, env: { 'GIT_TERMINAL_PROMPT' => '0' })
    return "did not come within #{@tags_within} seconds" if listing.nil?
    return DependencyTags.tags(listing.output) if listing.success?

    warn listing.error
    'cannot be read'
  end

  # An empty app that asks for the Grant in this folder and for *driver* by its
  # version alone, as an app does.
  def install(driver)
    Dir.mktmpdir do |app|
      wanted = { 'grant' => { 'path' => @root }, driver.name => { driver.source => driver.address, 'version' => driver.version } }
      # JSON is YAML too.
      File.write(File.join(app, 'shard.yml'), JSON.pretty_generate('name' => 'release_check_app', 'version' => '0.1.0', 'dependencies' => wanted))
      output, fault = install_in(app)
      abort "#{output}An app with this Grant and #{driver.name} #{driver.version} #{fault}" if fault

      puts "An app with this Grant and #{driver.name} #{driver.version} installs"
    end
  end

  # What the installer printed, and what went wrong, if anything did.
  def install_in(app)
    done = LimitedCommand.run(ENV['SHARDS'] || 'shards', 'install', '--skip-postinstall', '--skip-executables', seconds: @install_within, chdir: app)
    return ['', "did not install within #{@install_within} seconds"] if done.nil?

    [done.output + done.error, ('does not install' unless done.success?)]
  rescue Errno::ENOENT => e
    ["#{e.message}; name the program in SHARDS\n", 'does not install']
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: ruby scripts/dependency_tags.rb' unless ARGV.empty?

  $stdout.sync = true
  begin
    DependencyTagsCheck.new(File.expand_path('..', __dir__)).run
  rescue DependencyTags::Unreadable => e
    abort e.message
  end
end
