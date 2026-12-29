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
  FIELDS = [*SOURCES, 'version', 'commit'].freeze
  ONE_VERSION = /\A\d+(\.\d+)*(-[0-9A-Za-z.-]+)?\z/.freeze

  # The ways to write YAML's null, without quotes: `name:`, `name: ~`.
  NULLS = ['', '~', 'null', 'Null', 'NULL'].freeze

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
  # an unquoted `version: 0.10` stays 0.10. A block is a mapping, or it is left
  # out or null; every other shape is refused, as is a field that is not one text.
  # Any other field (`branch`, `tag`, `path`, another host) chooses code that
  # this check does not compare, so it is refused, as are two sources.
  def dependencies(shard, block)
    fields_of(shard[block], block).map do |name, value|
      fields = fields_of(value, "#{name} in #{block}")
      sources = SOURCES & fields.keys
      unknown = fields.keys - FIELDS
      unknown = sources if sources.size > 1
      raise Unreadable, "#{name} in #{block} names #{unknown.join(' and ')}; name one source (#{SOURCES.join(' or ')}), a version and, if wanted, a commit" unless unknown.empty?

      source = sources.first
      texts = [source, 'version', 'commit'].map do |key|
        raise Unreadable, "#{key} of #{name} in #{block} is not one text" if fields.key?(key) && !fields[key].is_a?(String)

        fields[key]
      end
      Dependency.new(name, source, *texts)
    end
  end

  def fields_of(value, where)
    return {} if value.nil?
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

  # A text, a Hash or an Array; nil for a null under a name. An alias (`*name`)
  # is refused, as nothing here would look up what it stands for.
  def value_of(node)
    case node
    when Psych::Nodes::Scalar then node.value
    when Psych::Nodes::Sequence then node.children.map { |child| value_of(child) }
    when Psych::Nodes::Mapping
      node.children.each_slice(2).each_with_object({}) do |(key, value), found|
        name = value_of(key)
        raise Unreadable, "shard.yml names #{name} twice in one place" if found.key?(name)

        found[name] = null?(value) ? nil : value_of(value)
      end
    else raise Unreadable, "shard.yml holds the alias #{node.anchor}; write out what it stands for"
    end
  end
  private_class_method :value_of

  # Quoted, the same letters are a text.
  def null?(node)
    node.is_a?(Psych::Nodes::Scalar) && node.plain && NULLS.include?(node.value)
  end
  private_class_method :null?
end

# Runs a program for a limited time.
module LimitedCommand
  Result = Struct.new(:output, :error, :success) do
    alias_method :success?, :success
  end

  # What a person, a closed terminal or a stopped job sends to end this script.
  INTERRUPTIONS = %w[INT TERM HUP].freeze

  module_function

  # What *words* printed and whether it succeeded, or nil when it was still
  # running after *seconds*. The program leads a process group, so that all that
  # it started ends with it, at the limit and when this script is interrupted.
  def run(*words, seconds:, env: {}, chdir: Dir.pwd)
    Tempfile.create('output') do |output|
      Tempfile.create('error') do |error|
        done = nil
        holding_interruptions do |interrupted|
          group = Process.spawn(env, *words, in: File::NULL, out: output.path, err: error.path, chdir: chdir, pgroup: true)
          leader = Process.detach(group)
          limit = now + seconds
          nil until leader.join(0.05) || interrupted.call || now > limit
          if leader.alive?
            end_group(group)
          else
            done = Result.new(output.read, error.read, leader.value.success?)
          end
        end
        return done
      end
    end
  end

  # An interruption while the block runs is only noted, so that it cannot come
  # between the start of a program and its end; the block can ask for it. It
  # ends this script after the block.
  def holding_interruptions
    noted = nil
    before = {}
    INTERRUPTIONS.each { |name| before[name] = trap(name) { noted ||= name } }
    yield -> { noted }
  ensure
    before.each { |name, handler| trap(name, handler) }
    raise SignalException, "SIG#{noted}" if noted
  end
  private_class_method :holding_interruptions

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
  private_class_method :now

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
