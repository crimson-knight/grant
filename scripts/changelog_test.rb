#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/changelog_test.rb
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'changelog'

class ChangelogTest < Minitest::Test
  POINTER = 'The entries of the next release are the files in `docs/unreleased/`.'
  HEAD = "# Changelog\n\n## Unreleased\n\n#{POINTER}\n\n"
  OLDER = "## 1.0.0 (2026-01-02)\n\nMinimum Crystal: 1.19.0\n\n- #7: Older \\1 text.\n"

  def setup
    @root = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@root, 'scripts'))
    FileUtils.cp(File.join(__dir__, 'changelog.rb'), File.join(@root, 'scripts'))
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
    assert_equal [true, "3 entries are now in the section for 1.1.0\n"], run_script('release', '2026-03-04')
    assert_equal "#{HEAD}## 1.1.0 (2026-03-04)\n\nMinimum Crystal: 1.20.1\n\n- #20: First.\n- #20: Second, \\0 and é.\n" \
                 "  - Its part.\n- #100: Third.\n\n#{OLDER}", File.read(File.join(@root, 'CHANGELOG.md'), encoding: 'UTF-8')
    assert_equal ['README.md'], Dir.children(File.join(@root, 'docs/unreleased'))
    assert_equal ['CHANGELOG.md', 'docs', 'scripts', 'shard.yml'], Dir.children(@root).sort
    assert_equal [true, "no changelog entry waits\n"], run_script('released')
  end

  def test_two_releases_one_after_the_other
    put('docs/unreleased/1.md', "- #1: One.\n")
    assert run_script('release', '2026-03-04').first
    put('shard.yml', "version: 1.1.1\ncrystal: \">= 1.20.1, < 2.0.0\"\n")
    put('docs/unreleased/2.md', "- #2: Two.\n")
    assert run_script('release', '2026-03-05').first
    headings = File.read(File.join(@root, 'CHANGELOG.md')).scan(/^## .*/)
    assert_equal ['## Unreleased', '## 1.1.1 (2026-03-05)', '## 1.1.0 (2026-03-04)', '## 1.0.0 (2026-01-02)'], headings
  end

  def test_a_refused_release_changes_nothing
    put('docs/unreleased/1.md', "- #1: One.\n")
    put('docs/unreleased/2.md', "Two.\n")
    { ['release', '2026-03-04'] => '2.md: starts with', ['release', '2026-02-30'] => 'is no date', ['release'] => 'usage',
      ['release', '4 March'] => 'usage', ['released'] => '2.md: starts with', ['check'] => '2.md: starts with', [] => 'usage' }.each do |words, message|
      before = files
      ok, output = run_script(*words)
      refute ok, words.inspect
      assert_includes output, message
      assert_equal before, files
    end
  end

  def test_refuses_a_version_that_is_released_and_a_release_without_entries
    ok, output = run_script('release', '2026-03-04')
    refute ok
    assert_includes output, 'no entry to release'
    put('docs/unreleased/1.md', "- #1: One.\n")
    put('shard.yml', "version: 1.0.0\ncrystal: \">= 1.20.1, < 2.0.0\"\n")
    ok, output = run_script('release', '2026-03-04')
    refute ok
    assert_includes output, 'already has a section for 1.0.0'
  end

  def test_released_names_the_entries_that_wait
    put('docs/unreleased/9.md', "- #9: Nine.\n")
    assert_equal [true, "1 changelog entries wait in docs/unreleased/\n"], run_script('check')
    ok, output = run_script('released')
    refute ok
    assert_includes output, 'waiting in docs/unreleased/: 9.md'
  end

  def test_a_shard_without_a_version_or_a_floor
    put('docs/unreleased/1.md', "- #1: One.\n")
    put('shard.yml', "crystal: \">= 1.20.1, < 2.0.0\"\n")
    assert_includes run_script('release', '2026-03-04').last, 'shard.yml has no version'
    put('shard.yml', "version: 1.1.0\n")
    assert_includes run_script('release', '2026-03-04').last, 'shard.yml has no crystal'
  end

  # Every file name beside every text: each part is right or wrong on its own.
  def test_an_entry_is_one_exactly_when_its_name_and_its_text_are_right
    names = { '1.md' => true, '465-drop-table.md' => true, '465.markdown' => false, '0.md' => false, '465-.md' => false,
              '465_a.md' => false, 'drop.md' => false, '.DS_Store' => false, "465.md\n" => false }
    texts = { "- a\n" => true, "- a\n  b\n" => true, "- a\n\n  b\n- c\n" => true, '' => false, "- a" => false, "- a\n\n" => false,
              "-a\n" => false, "a\n" => false, "- a\nb\n" => false, "- a\n## 9.9.9\n" => false, "- a \n" => false, "- \xff\n" => false }
    cases = names.to_a.product(texts.to_a)
    cases.each do |(name, name_is_right), (text, text_is_right)|
      fault = Changelog.fault_in_entry(name, text)
      assert_equal name_is_right && text_is_right, fault.nil?, "#{name.inspect} with #{text.inspect}: #{fault.inspect}"
    end
    assert_equal 108, cases.size
  end

  def test_the_open_section_holds_only_its_pointer
    { HEAD => true, HEAD.sub('## Unreleased', '## Next') => false, HEAD.sub("#{POINTER}\n\n", '') => false,
      "#{HEAD}- #8: An entry in the old place.\n\n" => false, HEAD.sub(POINTER, "#{POINTER}\n- #8: Text.") => false, HEAD * 2 => false }.each do |head, right|
      assert_equal right, Changelog.list_of_faults(head + OLDER, {}).empty?, head
    end
  end

  def test_the_repository_itself
    assert_match(/changelog entries wait/, Changelog::Repository.new(File.expand_path('..', __dir__)).check)
  end

  private

  def put(name, text)
    FileUtils.mkdir_p(File.dirname(File.join(@root, name)))
    File.write(File.join(@root, name), text)
  end

  def files
    Dir.glob(File.join(@root, '**/*')).select { |name| File.file?(name) }.map { |name| [name, File.binread(name)] }.to_h
  end

  # Whether the script ended well, and what it printed.
  def run_script(*words)
    output, status = Open3.capture2e(RbConfig.ruby, File.join(@root, 'scripts/changelog.rb'), *words)
    [status.success?, output.force_encoding('UTF-8')]
  end
end
