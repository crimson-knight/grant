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

  USAGE = 'usage: ruby scripts/changelog.rb check | release YYYY-MM-DD | released'
  FOLDER = 'docs/unreleased'
  POINTER = "The entries of the next release are the files in `#{FOLDER}/`."
  OPEN_SECTION = "\n## Unreleased\n\n#{POINTER}\n\n"
  OPEN_SECTION_ALONE = /#{Regexp.escape(OPEN_SECTION)}(?=## |\z)/.freeze
  ENTRY_NAME = /\A([1-9][0-9]*)(?:-[a-z0-9]+)*\.md\z/.freeze

  module_function

  # The rule that this file breaks, or nil when it is an entry.
  def fault_in_entry(name, text)
    return "#{name}: name it ISSUE.md or ISSUE-word.md" unless name.valid_encoding? && name.match?(ENTRY_NAME)
    return "#{name}: is not UTF-8" unless text.valid_encoding?
    return "#{name}: starts with \"- \"" unless text.start_with?('- ')
    return "#{name}: ends with one line break" unless text.end_with?("\n") && !text.end_with?("\n\n")
    return "#{name}: has no space at the end of a line" if text.match?(/[^\S\n]$/)
    return "#{name}: indents every line below a \"- \" line by two spaces" unless text.lines.all? { |line| line.match?(/\A(?:- |  |\n)/) }

    nil
  end

  # The reasons why these files and this changelog are not ready.
  def list_of_faults(changelog, entries)
    faults = entries.sort.map { |name, text| fault_in_entry(name, text) }.compact
    unless changelog.match?(OPEN_SECTION_ALONE) && changelog.scan(/^## Unreleased/).size == 1
      faults << "CHANGELOG.md: keep \"## Unreleased\" with only its line \"#{POINTER}\"; an entry is a file in #{FOLDER}/"
    end
    faults
  end

  # CHANGELOG.md with the entries in a section for *version*.
  def released(changelog, entries, version:, date:, floor:)
    faults = list_of_faults(changelog, entries)
    raise Refused, faults.join("\n") unless faults.empty?
    raise Refused, "#{FOLDER}/ has no entry to release" if entries.empty?
    raise Refused, "CHANGELOG.md already has a section for #{version}" if changelog.match?(/^## \[?v?#{Regexp.escape(version)}\]?(?:\s|$)/)

    body = entries.sort_by { |name, _| [name[ENTRY_NAME, 1].to_i, name] }.map(&:last).join
    section = "## #{version} (#{date})\n\nMinimum Crystal: #{floor}\n\n#{body}\n"
    changelog.sub(OPEN_SECTION_ALONE) { OPEN_SECTION + section }
  end

  # A date as it stands in a heading; the calendar has to know it.
  def date(text)
    raise Refused, USAGE unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.strptime(text, '%Y-%m-%d').to_s
  rescue ArgumentError
    raise Refused, "#{text} is no date"
  end

  # The version in this shard.yml.
  def version(shard)
    shard_value(shard, 'version')[/\A[0-9A-Za-z.+-]+\z/] || raise(Refused, 'shard.yml has no version')
  end

  # The `>=` bound of `crystal:`, as `scripts/crystal-floor.sh floor` reads it.
  def floor(shard)
    shard_value(shard, 'crystal')[/.*>=\s*([0-9]+\.[0-9]+\.[0-9]+)/, 1] || raise(Refused, 'shard.yml has no crystal: ">= X.Y.Z"')
  end

  # The value of a top-level key without its quotes, or an empty text.
  def shard_value(shard, key)
    shard[/^#{key}:[ \t]*['"]?([^'"\n]*)['"]?[ \t]*$/, 1].to_s.strip
  end

  # "1 entry waits", "2 entries wait".
  def count(entries, one, many)
    "#{entries.size} #{entries.size == 1 ? one : many}"
  end

  # The repository at *root*: reads the files, and writes what `released` says.
  class Repository
    def initialize(root)
      @root = root
    end

    # Runs the command that *words* name, and returns what it says.
    def run(words)
      case words.first
      when 'check' then return check if words.size == 1
      when 'released' then return released if words.size == 1
      when 'release' then return release(words.last) if words.size == 2
      end
      raise Refused, USAGE
    end

    def check
      faults = Changelog.list_of_faults(read('CHANGELOG.md'), entries)
      raise Refused, faults.join("\n") unless faults.empty?

      "#{Changelog.count(entries, 'changelog entry waits', 'changelog entries wait')} in #{FOLDER}/"
    end

    def released
      check
      raise Refused, "waiting in #{FOLDER}/: #{entries.keys.sort.join(', ')}" unless entries.empty?

      'no changelog entry waits'
    end

    def release(date)
      waiting = entries
      shard = read('shard.yml')
      version = Changelog.version(shard)
      write(Changelog.released(read('CHANGELOG.md'), waiting, version: version, date: Changelog.date(date), floor: Changelog.floor(shard)))
      waiting.each_key { |name| delete("#{FOLDER}/#{name}") }
      "#{Changelog.count(waiting, 'entry is', 'entries are')} now in the section for #{version}"
    end

    private

    def path(name)
      File.join(@root, name)
    end

    # The files that wait, by name. A folder among them is refused here.
    def entries
      names = attempt(FOLDER, 'read') { Dir.children(path(FOLDER), encoding: 'UTF-8') } - ['README.md']
      names.map { |name| [name, contents("#{FOLDER}/#{name}")] }.to_h
    end

    def read(name)
      text = contents(name)
      raise Refused, "#{name}: is not UTF-8" unless text.valid_encoding?

      text
    end

    def contents(name)
      attempt(name, 'read') { File.read(path(name), encoding: 'UTF-8') }
    end

    # Whole or not at all; the entry files go only after the section is there.
    def write(changelog)
      attempt('CHANGELOG.md', 'written') do
        File.write(path('CHANGELOG.md.new'), changelog)
        File.rename(path('CHANGELOG.md.new'), path('CHANGELOG.md'))
      end
    end

    def delete(name)
      attempt(name, 'deleted; CHANGELOG.md has its text') { File.delete(path(name)) }
    end

    def attempt(name, action)
      yield
    rescue Errno::ENOENT
      raise Refused, "#{name}: is missing"
    rescue SystemCallError
      raise Refused, "#{name}: cannot be #{action}"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    puts Changelog::Repository.new(File.expand_path('..', __dir__)).run(ARGV)
  rescue Changelog::Refused => e
    warn e.message
    exit 1
  end
end
