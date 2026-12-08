#!/usr/bin/ruby
# frozen_string_literal: true

# Keeps the Grant pin of the install pages ("commit: <sha> # vX.Y.Z") on a
# released version and its own commit.
#
#   ruby scripts/install_pins.rb check         # CI: the pins name the current or the previous version
#   ruby scripts/install_pins.rb write vX.Y.Z  # after the tag is pushed: moves every pin to it
#
# The pages are the `allowed_text` entries of scripts/version_references.yml
# that hold a pin. Ruby 2.6 or later, standard library only.
require 'open3'
require 'yaml'
require_relative 'version_references'

class InstallPins
  PIN = /\Acommit: \h{40} # v(?<version>\S+)\z/.freeze

  def initialize(root)
    @root = root
    settings = YAML.safe_load(read(VersionReferences::SETTINGS_PATH))
    @entries = (settings['allowed_text'] || []).select { |entry| entry['text'].match?(PIN) }
    abort "#{VersionReferences::SETTINGS_PATH}: no install pins in `allowed_text`" if @entries.empty?
  end

  def check
    pins = @entries.map { |entry| entry['text'] }.uniq
    abort "The install pages show different pins: #{pins.join(', ')}" if pins.size > 1

    references = VersionReferences.new(@root)
    pinned = pins.first[PIN, :version]
    released = [references.current_version, references.previous_version].compact
    return puts("The install pages pin Grant #{pinned}.") if released.include?(pinned)

    abort "The install pages pin Grant #{pinned}; run `ruby scripts/install_pins.rb write v#{released.last}`"
  end

  def write(tag)
    version = git('show', "refs/tags/#{tag}:shard.yml")[/^version: (\S+)$/, 1]
    abort "#{tag} holds version #{version}" unless tag == "v#{version}"

    new_pin = "commit: #{git('rev-parse', "refs/tags/#{tag}^{commit}").strip} # #{tag}"
    old_pins = Regexp.union(@entries.map { |entry| entry['text'] }.uniq)
    [VersionReferences::SETTINGS_PATH, *@entries.map { |entry| entry['path'] }].uniq.each do |path|
      File.binwrite(File.join(@root, path), read(path).gsub(old_pins, new_pin))
    end
  end

  private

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

  install_pins = InstallPins.new(File.expand_path('..', __dir__))
  install_pins.write(tag) if command == 'write'
  InstallPins.new(File.expand_path('..', __dir__)).check
end
