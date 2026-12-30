#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/changelog_test.rb
#
# Runs the script, and scripts/crystal-floor.sh release-check, in a small
# repository of its own.
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'changelog'
require_relative 'version_references'

class ChangelogTest < Minitest::Test
  POINTER = 'The entries of the next release are the files in `docs/unreleased/`.'
  HEAD = "# Changelog\n\n## Unreleased\n\n#{POINTER}\n\n"
  OLDER = "## 1.0.0 (2026-01-02)\n\nMinimum Crystal: 1.19.0\n\n- #7: Older \\1 text.\n"
  OPEN_SECTION_FAULT = "CHANGELOG.md: keep \"## Unreleased\" with only its line \"#{POINTER}\"; an entry is a file in docs/unreleased/"
  USAGE = 'usage: ruby scripts/changelog.rb check | release YYYY-MM-DD | released'
  RELEASE = ['release', '2026-03-04'].freeze

  def setup
    @root = Dir.mktmpdir
    FileUtils.mkdir_p(path('scripts'))
    %w[changelog.rb crystal-floor.sh dependency_tags.rb].each { |name| FileUtils.cp(File.join(__dir__, name), path('scripts')) }
    put('CHANGELOG.md', HEAD + OLDER)
    put('shard.yml', "name: grant\nversion: 1.1.0\ncrystal: \">= 1.20.1, < 2.0.0\"\n")
    put('docs/unreleased/README.md', "# About\n")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_release_moves_the_entries_by_issue_number
    put('docs/unreleased/100.md', "- #100: Third.\n")
    put('docs/unreleased/20-b.md', "- #20: Second, \\0 and é.\n  - Its part.\n")
    put('docs/unreleased/20-a.md', "- #20: First.\n")
    assert_equal [0, "3 entries are now in the section for 1.1.0\n"], run_script(*RELEASE)
    assert_equal "#{HEAD}## 1.1.0 (2026-03-04)\n\nMinimum Crystal: 1.20.1\n\n- #20: First.\n- #20: Second, \\0 and é.\n" \
                 "  - Its part.\n- #100: Third.\n\n#{OLDER}", File.read(path('CHANGELOG.md'), encoding: 'UTF-8')
    assert_equal ['README.md'], Dir.children(path('docs/unreleased'))
    assert_equal ['CHANGELOG.md', 'docs', 'scripts', 'shard.yml'], Dir.children(@root).sort
    assert_equal [0, "no changelog entry waits\n"], run_script('released')
  end

  def test_two_releases_one_after_the_other
    put('docs/unreleased/1.md', "- #1: One.\n")
    assert_equal [0, "1 entry is now in the section for 1.1.0\n"], run_script(*RELEASE)
    put('shard.yml', "version: 1.1.1\ncrystal: \">= 1.20.1, < 2.0.0\"\n")
    put('docs/unreleased/2.md', "- #2: Two.\n")
    assert_equal [0, "1 entry is now in the section for 1.1.1\n"], run_script('release', '2026-03-05')
    headings = File.read(path('CHANGELOG.md')).scan(/^## .*/)
    assert_equal ['## Unreleased', '## 1.1.1 (2026-03-05)', '## 1.1.0 (2026-03-04)', '## 1.0.0 (2026-01-02)'], headings
  end

  def test_check_counts_the_entries_that_wait
    assert_equal [0, "0 changelog entries wait in docs/unreleased/\n"], run_script('check')
    put('docs/unreleased/9.md', "- #9: Nine.\n")
    assert_equal [0, "1 changelog entry waits in docs/unreleased/\n"], run_script('check')
    put('docs/unreleased/10.md', "- #10: Ten.\n")
    assert_equal [0, "2 changelog entries wait in docs/unreleased/\n"], run_script('check')
    assert_refused 'waiting in docs/unreleased/: 10.md, 9.md', 'released'
  end

  def test_words_that_are_no_command
    put('docs/unreleased/1.md', "- #1: One.\n")
    [[], [''], ['other'], %w[check more], %w[released more], ['release'], [*RELEASE, 'more'], ['release', '4 March'],
     ['release', ''], ['release', "2026-03-04\n"]].each { |words| assert_refused USAGE, *words }
    assert_refused '2026-02-30 is no date', 'release', '2026-02-30'
  end

  def test_every_command_names_every_fault
    put('docs/unreleased/1.md', "- #1: One.\n")
    put('docs/unreleased/2.md', "Two.\n")
    put('docs/unreleased/three.md', "- #3: Three.\n")
    put('CHANGELOG.md', OLDER)
    faults = "2.md: starts with \"- \"\nthree.md: name it ISSUE.md or ISSUE-word.md\n#{OPEN_SECTION_FAULT}"
    [['check'], ['released'], RELEASE].each { |words| assert_refused faults, *words }
  end

  def test_a_release_without_an_entry
    assert_refused 'docs/unreleased/ has no entry to release', *RELEASE
  end

  def test_a_version_that_has_a_section
    put('docs/unreleased/1.md', "- #1: One.\n")
    put('shard.yml', "version: 1.0.0\ncrystal: \">= 1.20.1, < 2.0.0\"\n")
    ['## 1.0.0 (2026-01-02)', '## 1.0.0', '## v1.0.0', '## [1.0.0] - 2026-01-02'].each do |heading|
      put('CHANGELOG.md', "#{HEAD}#{heading}\n")
      assert_refused 'CHANGELOG.md already has a section for 1.0.0', *RELEASE
    end
    put('CHANGELOG.md', "#{HEAD}## 1.0.0-beta.1\n\n## 11.0.0\n\n## 1.0.01\n")
    assert_equal [0, "1 entry is now in the section for 1.0.0\n"], run_script(*RELEASE)
  end

  # `release` and `release-check` read shard.yml in their own languages: what
  # one writes, the other accepts, for every way to write the two lines.
  def test_release_check_accepts_what_release_wrote
    versions = ['1.1.0', '"1.1.0"', "'1.1.0'"]
    floors = ['">= 1.20.1, < 2.0.0"', "'>= 1.20.1'", '">=1.20.1"', '"< 2.0.0, >= 1.20.1"', "\">= 1.20.1, < 2.0.0\"  "]
    versions.product(floors).each do |version, floor|
      put('CHANGELOG.md', HEAD + OLDER)
      put('shard.yml', "name: grant\nversion: #{version}\ncrystal: #{floor}\n")
      put('docs/unreleased/1.md', "- #1: One.\n")
      assert_equal [0, "1 entry is now in the section for 1.1.0\n"], run_script(*RELEASE), [version, floor].inspect
      assert_equal [0, "no changelog entry waits\ntag v1.1.0 matches shard.yml version 1.1.0; CHANGELOG.md declares Minimum Crystal: 1.20.1\n"],
                   release_check('v1.1.0'), [version, floor].inspect
    end
  end

  def test_release_check_refuses_a_tag_while_an_entry_waits
    put('CHANGELOG.md', "#{HEAD}## 1.1.0 (2026-03-04)\n\nMinimum Crystal: 1.20.1\n\n#{OLDER}")
    put('docs/unreleased/1.md', "- #1: One.\n")
    before = files
    assert_equal [1, "waiting in docs/unreleased/: 1.md\n::error::the release left changelog entries out\n"], release_check('v1.1.0')
    assert_equal before, files
  end

  def test_release_check_refuses_a_tag_while_an_app_cannot_install_a_dependency
    put('CHANGELOG.md', "#{HEAD}## 1.1.0 (2026-03-04)\n\nMinimum Crystal: 1.20.1\n\n#{OLDER}")
    put('shard.yml', "version: 1.1.0\ncrystal: \">= 1.20.1\"\ndependencies:\n  other:\n    github: someone/other\n")
    before = files
    assert_equal [1, "no changelog entry waits\nother: names no version\n::error::an app cannot install what shard.yml asks for\n"], release_check('v1.1.0')
    assert_equal before, files
  end

  def test_a_shard_without_a_version_or_a_floor
    put('docs/unreleased/1.md', "- #1: One.\n")
    crystal = 'crystal: ">= 1.20.1, < 2.0.0"'
    { "#{crystal}\n" => 'shard.yml has no version', "version:\n#{crystal}\n" => 'shard.yml has no version',
      "version: one two\n#{crystal}\n" => 'shard.yml has no version', '' => 'shard.yml has no version',
      "version: 1.1.0\n" => 'shard.yml has no crystal: ">= X.Y.Z"', "version: 1.1.0\ncrystal: \"< 2.0.0\"\n" => 'shard.yml has no crystal: ">= X.Y.Z"',
      "version: 1.1.0\ncrystal: \">= 1.20\"\n" => 'shard.yml has no crystal: ">= X.Y.Z"' }.each do |shard, message|
      put('shard.yml', shard)
      assert_refused message, *RELEASE
    end
  end

  def test_a_file_that_is_missing_or_unreadable
    put('docs/unreleased/1.md', "- #1: One.\n")
    { 'CHANGELOG.md' => [['check'], ['released'], RELEASE], 'shard.yml' => [RELEASE] }.each do |name, commands|
      text = File.binread(path(name))
      put(name, "\xff\n")
      commands.each { |words| assert_refused "#{name}: is not UTF-8", *words }
      File.delete(path(name))
      commands.each { |words| assert_refused "#{name}: is missing", *words }
      Dir.mkdir(path(name))
      commands.each { |words| assert_refused "#{name}: cannot be read", *words }
      Dir.rmdir(path(name))
      put(name, text)
    end
  end

  def test_a_folder_among_the_entries_and_a_missing_folder
    FileUtils.mkdir_p(path('docs/unreleased/1.md'))
    [['check'], ['released'], RELEASE].each { |words| assert_refused 'docs/unreleased/1.md: cannot be read', *words }
    FileUtils.remove_entry(path('docs/unreleased'))
    [['check'], ['released'], RELEASE].each { |words| assert_refused 'docs/unreleased: is missing', *words }
  end

  def test_a_changelog_that_cannot_be_written
    put('docs/unreleased/1.md', "- #1: One.\n")
    Dir.mkdir(path('CHANGELOG.md.new'))
    assert_refused 'CHANGELOG.md: cannot be written', *RELEASE
  end

  # The one refusal after a change: the section is there, so its text is safe.
  def test_an_entry_file_that_cannot_be_deleted
    skip 'root may delete every file' if Process.uid.zero?
    put('docs/unreleased/1.md', "- #1: One.\n")
    File.chmod(0o555, path('docs/unreleased'))
    assert_equal [1, "docs/unreleased/1.md: cannot be deleted; CHANGELOG.md has its text\n"], run_script(*RELEASE)
    assert_includes File.read(path('CHANGELOG.md')), "\n- #1: One.\n"
    assert_refused 'CHANGELOG.md already has a section for 1.1.0', *RELEASE
  ensure
    File.chmod(0o755, path('docs/unreleased'))
  end

  # Every file name beside every text: each part is right or wrong on its own,
  # and a file with two faults names the first one.
  def test_an_entry_is_one_exactly_when_its_name_and_its_text_are_right
    names = { '1.md' => true, '465-drop-table.md' => true, '465.markdown' => false, '0.md' => false, '465-.md' => false, '465_a.md' => false,
              'drop.md' => false, '.DS_Store' => false, "465.md\n" => false, '465-é.md' => false, "465-\xff.md" => false }
    start = 'starts with "- "'
    ending = 'ends with one line break'
    space = 'has no space at the end of a line'
    indent = 'indents every line below a "- " line by two spaces'
    texts = { "- a\n" => nil, "- a\n  b\n" => nil, "- a\n\n  b\n- c\n" => nil, "- \xff\n" => 'is not UTF-8',
              '' => start, "-a\n" => start, "a\n" => start, "\n- a\n" => start, '- a' => ending, "- a\n\n" => ending,
              "- a \n" => space, "- a \n- b\n" => space, "- a\t\n" => space, "- a\r\n" => space, "- a\n  \n  b\n" => space, "- \n" => space,
              "- a\nb\n" => indent, "- a\n b\n" => indent, "- a\n## 9.9.9\n" => indent }
    cases = names.to_a.product(texts.to_a)
    cases.each do |(name, name_is_right), (text, text_fault)|
      fault = name_is_right ? text_fault : 'name it ISSUE.md or ISSUE-word.md'
      expected = fault && "#{name}: #{fault}"
      assert expected == Changelog.fault_in_entry(name, text), "#{name.inspect} with #{text.inspect}: #{Changelog.fault_in_entry(name, text).inspect}"
    end
    assert_equal 209, cases.size
  end

  def test_the_open_section_holds_only_its_pointer
    { HEAD => [], HEAD.sub('## Unreleased', '## Next') => [OPEN_SECTION_FAULT], HEAD.sub("#{POINTER}\n\n", '') => [OPEN_SECTION_FAULT],
      "#{HEAD}- #8: An entry in the old place.\n\n" => [OPEN_SECTION_FAULT], HEAD.sub(POINTER, "#{POINTER}\n- #8: Text.") => [OPEN_SECTION_FAULT],
      HEAD * 2 => [OPEN_SECTION_FAULT], '' => [OPEN_SECTION_FAULT] }.each do |head, faults|
      assert_equal faults, Changelog.list_of_faults(head + OLDER, {}), head
    end
    assert_equal [], Changelog.list_of_faults(HEAD, {}), 'no release yet'
  end

  def test_the_repository_itself
    assert_match(/\A\d+ changelog entr(y waits|ies wait) in docs\/unreleased\/\z/, Changelog::Repository.new(this_repository).run(['check']))
  end

  # An entry tells which versions a fault was in; any other page of docs/ gets
  # its versions from scripts/version_references.yml.
  def test_an_entry_may_name_the_current_and_the_previous_version
    settings = VersionReferences.new(this_repository)
    (settings.paths + ['scripts/version_references.yml']).each { |name| put(name, File.binread(File.join(this_repository, name))) }
    versions = [settings.current_version, settings.previous_version]
    text = "- #1: Apps on Grant #{versions.last} kept the row, as in #{versions.first}.\n"
    put('docs/unreleased/1.md', text)
    assert_empty VersionReferences.new(@root).problems
    put('docs/advanced/1.md', text)
    assert_equal ['docs/advanced/1.md'] * 2, VersionReferences.new(@root).problems.map(&:path)
  end

  private

  def this_repository
    File.expand_path('..', __dir__)
  end

  def path(name)
    File.join(@root, name)
  end

  def put(name, text)
    FileUtils.mkdir_p(File.dirname(path(name)))
    File.binwrite(path(name), text)
  end

  # Every file with its bytes, and every folder.
  def files
    Dir.glob(path('**/*'), File::FNM_DOTMATCH).map { |name| [name, File.file?(name) ? File.binread(name) : :folder] }.to_h
  end

  # The script ends with 1, prints *message* alone, and changes no file.
  def assert_refused(message, *words)
    before = files
    assert_equal [1, "#{message}\n"], run_script(*words), words.inspect
    assert_equal before, files, words.inspect
  end

  def run_script(*words)
    output_of(RbConfig.ruby, path('scripts/changelog.rb'), *words)
  end

  def release_check(tag)
    output_of('bash', path('scripts/crystal-floor.sh'), 'release-check', tag)
  end

  # The exit status, and what the program printed.
  def output_of(*command)
    output, status = Open3.capture2e(*command)
    [status.exitstatus, output.force_encoding('UTF-8')]
  end
end
