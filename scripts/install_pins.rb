#!/usr/bin/ruby
# frozen_string_literal: true

# Keeps the Grant pins of the install pages ("commit: <sha> # vX.Y.Z") on a
# released version and its own commit.
#
#   ruby scripts/install_pins.rb check         # CI: the pins name the current or the previous version
#   ruby scripts/install_pins.rb write vX.Y.Z  # after the tag of the current version is pushed
#
# The pins are the `pins` entries of scripts/version_references.yml. `check`
# also requires every crystal-db version a pinned page shows (the Micrate
# page's shard.override.yml) to equal the one in shard.yml.
# Ruby 2.6 or later, standard library only.
require 'open3'
require 'yaml'
require_relative 'version_references'

class InstallPins
  PIN = /\Acommit: \h{40} # v(?<version>\S+)\z/.freeze
  CRYSTAL_DB = /github: crystal-lang\/crystal-db\n(?:[ \t]*#.*\n)*[ \t]+version: "?(?<version>[^"\s]+)"?/.freeze

  def initialize(root)
    @root = root
    @references = VersionReferences.new(root)
    settings = YAML.safe_load(read(VersionReferences::SETTINGS_PATH))
    @pins = settings['pins'] || []
    abort "#{VersionReferences::SETTINGS_PATH}: no `pins`" if @pins.empty?
    bad = @pins.map { |pin| pin['text'] }.reject { |text| text.match?(PIN) }
    abort "#{VersionReferences::SETTINGS_PATH}: `pins` must read \"commit: <sha> # vX.Y.Z\", not #{bad.join(', ')}" unless bad.empty?
  end

  def check
    texts = @pins.map { |pin| pin['text'] }.uniq
    abort "The install pages show different pins: #{texts.join(', ')}" if texts.size > 1

    pinned = texts.first[PIN, :version]
    released = [@references.current_version, @references.previous_version].compact
    abort "The install pages pin Grant #{pinned}; run `ruby scripts/install_pins.rb write v#{released.last}`" unless released.include?(pinned)

    check_crystal_db
    puts "The install pages pin Grant #{pinned}."
  end

  # Moves every pin to *tag*, which must be the tag of the current version.
  def write(tag)
    current = @references.current_version
    abort "#{tag} is not the current version; write takes v#{current}" unless tag == "v#{current}"

    version = git('show', "refs/tags/#{tag}:shard.yml")[/^version: (\S+)$/, 1]
    abort "#{tag} holds version #{version}" unless version == current

    new_pin = "commit: #{git('rev-parse', "refs/tags/#{tag}^{commit}").strip} # #{tag}"
    old_pins = Regexp.union(@pins.map { |pin| pin['text'] }.uniq)
    [VersionReferences::SETTINGS_PATH, *@pins.map { |pin| pin['path'] }].uniq.each do |path|
      File.binwrite(File.join(@root, path), read(path).gsub(old_pins, new_pin))
    end
  end

  private

  def check_crystal_db
    grant_db = read('shard.yml')[CRYSTAL_DB, :version]
    abort 'shard.yml: no crystal-db version' unless grant_db

    @pins.map { |pin| pin['path'] }.uniq.each do |path|
      read(path).scan(CRYSTAL_DB).flatten.each do |version|
        next if version == grant_db

        abort "#{path} pins crystal-db #{version}, and Grant's shard.yml pins #{grant_db}; make them equal"
      end
    end
  end

  def read(path)
    File.read(File.join(@root, path), encoding: 'UTF-8')
  end

  def git(*arguments)
    output, error, status = Open3.capture3('git', '-C', @root, *arguments)
    abort "git #{arguments.join(' ')} failed: #{error}" unless status.success?
    output
  end
end

if $PROGRAM_NAME == __FILE__
  command, tag = ARGV
  valid = (command == 'check' && ARGV.size == 1) || (command == 'write' && ARGV.size == 2)
  abort 'usage: ruby scripts/install_pins.rb check | write vX.Y.Z' unless valid

  root = File.expand_path('..', __dir__)
  begin
    InstallPins.new(root).write(tag) if command == 'write'
    InstallPins.new(root).check
  rescue VersionReferences::SettingsError => e
    abort e.message
  end
end
