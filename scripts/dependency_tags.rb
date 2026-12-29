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
# A repository that stays silent over HTTP for a minute is given up, here and in
# the install: Git has a limit for that. Any other program that hangs ends with
# the job of the release workflow, or by hand.
#
# scripts/crystal-floor.sh release-check runs it. Step 2 uses the program named
# by the environment variable SHARDS (`shards` when unset).
# Ruby 2.6 or later, standard library only.
require 'json'
require 'open3'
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

class DependencyTagsCheck
  # Git gives up a transfer that stays under 1 byte a second for 60 seconds.
  SILENCE = { 'GIT_HTTP_LOW_SPEED_LIMIT' => '1', 'GIT_HTTP_LOW_SPEED_TIME' => '60' }.freeze

  def initialize(root)
    @root = root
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

  # What Git is told here and, through the installer, in the install. A limit
  # that the caller has set stays. Git asks for no password.
  def for_git
    SILENCE.select { |name, _| ENV[name].to_s.empty? }.merge('GIT_TERMINAL_PROMPT' => '0')
  end

  # The tags with their commits, or a text that says why there are none to read.
  def published_tags(dependency)
    listing, error, status = Open3.capture3(for_git, 'git', 'ls-remote', '--tags', '--', dependency.url)
    return DependencyTags.tags(listing) if status.success?

    warn error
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
    output, status = Open3.capture2e(for_git, ENV['SHARDS'] || 'shards', 'install', '--skip-postinstall', '--skip-executables', chdir: app)
    [output, ('does not install' unless status.success?)]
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
