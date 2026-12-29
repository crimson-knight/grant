#!/usr/bin/ruby
# frozen_string_literal: true

# Each change brings its changelog entry as a file of its own, so that two open
# pull requests never edit the same lines of CHANGELOG.md.
#
#   ruby scripts/changelog.rb check
#       Fail unless every file in docs/unreleased/ is an entry and the
#       "## Unreleased" section of CHANGELOG.md holds only its pointer line.
#   ruby scripts/changelog.rb release YYYY-MM-DD
#       Move the entries into a new section for the version in shard.yml, by
#       issue number, and delete their files.
#   ruby scripts/changelog.rb released
#       Fail when an entry still waits: a tag is made without one.
#
# docs/unreleased/README.md describes an entry file.

require 'date'

module Changelog
  # What stops a command, in words for its author.
  class Refused < StandardError; end

  POINTER = 'The entries of the next release are the files in `docs/unreleased/`.'
  OPEN_SECTION = "\n## Unreleased\n\n#{POINTER}\n\n"
  OPEN_SECTION_ALONE = /#{Regexp.escape(OPEN_SECTION)}(?=## |\z)/.freeze
  ENTRY_NAME = /\A([1-9][0-9]*)(?:-[a-z0-9]+)*\.md\z/.freeze

  module_function

  # The reason why this file is no entry, or nil when it is one.
  def fault_in_entry(name, text)
    return "#{name}: name it ISSUE.md or ISSUE-word.md" unless name.match?(ENTRY_NAME)
    return "#{name}: is not UTF-8" unless text.valid_encoding?
    return "#{name}: starts with \"- \"" unless text.start_with?('- ')
    return "#{name}: ends with one line break" unless text.match?(/[^\s]\n\z/)
    return "#{name}: indents every line below a \"- \" line by two spaces" unless text.lines.all? { |line| line.match?(/\A(?:- |  |\n)/) }

    nil
  end

  # The reasons why these files and this changelog are not ready.
  def list_of_faults(changelog, entries)
    faults = entries.sort.map { |name, text| fault_in_entry(name, text) }.compact
    unless changelog.match?(OPEN_SECTION_ALONE) && changelog.scan(/^## Unreleased/).size == 1
      faults << "CHANGELOG.md: keep \"## Unreleased\" with only its line \"#{POINTER}\"; an entry is a file in docs/unreleased/"
    end
    faults
  end

  # CHANGELOG.md with the entries in a section for *version*.
  def released(changelog, entries, version:, date:, floor:)
    faults = list_of_faults(changelog, entries)
    raise Refused, faults.join("\n") unless faults.empty?
    raise Refused, 'docs/unreleased/ has no entry to release' if entries.empty?
    raise Refused, "CHANGELOG.md already has a section for #{version}" if changelog.match?(/^## \[?v?#{Regexp.escape(version)}\]?(?:\s|$)/)

    body = entries.sort_by { |name, _| [name[ENTRY_NAME, 1].to_i, name] }.map(&:last).join
    section = "## #{version} (#{date})\n\nMinimum Crystal: #{floor}\n\n#{body}\n"
    changelog.sub(OPEN_SECTION_ALONE) { OPEN_SECTION + section }
  end

  # A date as it stands in a heading; the calendar has to know it.
  def date(text)
    raise Refused, 'usage: ruby scripts/changelog.rb release YYYY-MM-DD' unless text.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.strptime(text, '%Y-%m-%d').to_s
  rescue ArgumentError
    raise Refused, "#{text} is no date"
  end

  # The repository at *root*: reads the files, and writes what `released` says.
  class Repository
    def initialize(root)
      @root = root
    end

    def check
      faults = Changelog.list_of_faults(changelog, entries)
      raise Refused, faults.join("\n") unless faults.empty?

      "#{entries.size} changelog entries wait in docs/unreleased/"
    end

    def released
      check
      raise Refused, "waiting in docs/unreleased/: #{entries.keys.sort.join(', ')}" unless entries.empty?

      'no changelog entry waits'
    end

    def release(date)
      waiting = entries
      version = shard_value(/^version: *"?([0-9A-Za-z.+-]+)"?$/, 'version')
      floor = shard_value(/^crystal: *["']?>= *([0-9]+\.[0-9]+\.[0-9]+)/, 'crystal: ">= X.Y.Z"')
      text = Changelog.released(changelog, waiting, version: version, date: Changelog.date(date), floor: floor)
      # Whole or not at all; the entry files go only after the section is there.
      File.write("#{path('CHANGELOG.md')}.new", text)
      File.rename("#{path('CHANGELOG.md')}.new", path('CHANGELOG.md'))
      waiting.each_key { |name| File.delete(path('docs/unreleased', name)) }
      "#{waiting.size} entries are now in the section for #{version}"
    end

    private

    def path(*parts)
      File.join(@root, *parts)
    end

    def read(*parts)
      File.read(path(*parts), encoding: 'UTF-8')
    end

    def changelog
      read('CHANGELOG.md')
    end

    def entries
      names = Dir.exist?(path('docs/unreleased')) ? Dir.children(path('docs/unreleased')) : []
      (names - ['README.md']).map { |name| [name, read('docs/unreleased', name)] }.to_h
    end

    def shard_value(pattern, label)
      read('shard.yml')[pattern, 1] || raise(Refused, "shard.yml has no #{label}")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  repository = Changelog::Repository.new(File.expand_path('..', __dir__))
  begin
    case ARGV.first
    when 'check' then puts repository.check
    when 'release' then puts repository.release(ARGV[1])
    when 'released' then puts repository.released
    else raise Changelog::Refused, 'usage: ruby scripts/changelog.rb check | release YYYY-MM-DD | released'
    end
  rescue Changelog::Refused => e
    warn e.message
    exit 1
  end
end
