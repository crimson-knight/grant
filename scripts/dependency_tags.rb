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
  ONE_VERSION = /\A\d+(\.\d+)*(-[0-9A-Za-z.-]+)?\z/.freeze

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
  # with the commit of each, or nil when they cannot be read; it runs only for
  # one exact version from a known source.
  def fault(dependency)
    return 'names no version' if dependency.version.to_s.empty?
    return "names the version #{dependency.version}; name one exact version" unless dependency.version.match?(ONE_VERSION)
    return "names no #{SOURCES.join(' or ')} source" if dependency.source.nil?

    tags = yield
    return "the tags of #{dependency.url} cannot be read" if tags.nil?

    tagged = tags[dependency.tag]
    pinned = " (shard.yml pins the commit #{dependency.commit})" if dependency.commit
    return "#{dependency.url} has no tag #{dependency.tag}#{pinned}" if tagged.nil?
    return if dependency.commit.nil? || dependency.commit == tagged

    "the tag #{dependency.tag} is the commit #{tagged}, and shard.yml pins #{dependency.commit}"
  end

  # The dependencies in one block of shard.yml. Every value is read as text, so
  # an unquoted `version: 0.10` stays 0.10.
  def dependencies(shard, block)
    listed = shard[block]
    return [] unless listed.is_a?(Hash)

    listed.map do |name, fields|
      fields = {} unless fields.is_a?(Hash)
      source = SOURCES.find { |key| fields.key?(key) }
      Dependency.new(name, source, fields[source], fields['version'], fields['commit'])
    end
  end

  # Tag names with their commits, from the lines of `git ls-remote --tags`. An
  # annotated tag has a second line, `refs/tags/NAME^{}`, with its commit.
  def tags(listing)
    lines = listing.lines.map { |line| line.chomp.split("\t", 2) }
    found = lines.map { |commit, ref| [ref.delete_prefix('refs/tags/'), commit] }.to_h
    peeled, plain = found.partition { |name, _| name.end_with?('^{}') }
    plain.to_h.merge(peeled.map { |name, commit| [name.delete_suffix('^{}'), commit] }.to_h)
  end

  def read_shard(text)
    text_of(YAML.parse(text).root)
  end

  def text_of(node)
    case node
    when Psych::Nodes::Mapping then node.children.each_slice(2).map { |key, value| [key.value, text_of(value)] }.to_h
    when Psych::Nodes::Scalar then node.value
    end
  end
  private_class_method :text_of
end

class DependencyTagsCheck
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

  # nil when the tags cannot be read.
  def published_tags(dependency)
    listing, error, status = Open3.capture3({ 'GIT_TERMINAL_PROMPT' => '0' }, 'git', 'ls-remote', '--tags', '--', dependency.url)
    return DependencyTags.tags(listing) if status.success?

    warn error
  end

  # An empty app that asks for the Grant in this folder and for *driver* by its
  # version alone, as an app does.
  def install(driver)
    Dir.mktmpdir do |app|
      wanted = { 'grant' => { 'path' => @root }, driver.name => { driver.source => driver.address, 'version' => driver.version } }
      # JSON is YAML too.
      File.write(File.join(app, 'shard.yml'), JSON.pretty_generate('name' => 'release_check_app', 'version' => '0.1.0', 'dependencies' => wanted))
      output, status = install_in(app)
      abort "#{output}An app with this Grant and #{driver.name} #{driver.version} does not install" unless status

      puts "An app with this Grant and #{driver.name} #{driver.version} installs"
    end
  end

  def install_in(app)
    output, status = Open3.capture2e(ENV['SHARDS'] || 'shards', 'install', '--skip-postinstall', '--skip-executables', chdir: app)
    [output, status.success?]
  rescue Errno::ENOENT => e
    ["#{e.message}; name the program in SHARDS\n", false]
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: ruby scripts/dependency_tags.rb' unless ARGV.empty?

  $stdout.sync = true
  DependencyTagsCheck.new(File.expand_path('..', __dir__)).run
end
