#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/install_pins_test.rb
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'

class InstallPinsTest < Minitest::Test
  OLD_PIN = "commit: #{'a' * 40} # v1.0.0"
  DB_BLOCK = "  db:\n    github: crystal-lang/crystal-db\n    version: 0.14.0\n"

  def setup
    @root = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@root, 'scripts'))
    %w[install_pins.rb version_references.rb].each { |name| FileUtils.cp(File.join(__dir__, name), File.join(@root, 'scripts')) }
    put('scripts/version_references.yml', <<~YAML)
      source: {path: shard.yml, text: "\\nversion: {version}\\n"}
      previous: {path: CHANGELOG.md, text: "\\n## {version}"}
      allowed_text:
        - {path: page.md, text: "#{OLD_PIN}"}
    YAML
    put('scripts/install_pins.yml', "pins:\n  - {path: page.md, text: \"#{OLD_PIN}\"}\n")
    put('page.md', "grant:\n  #{OLD_PIN}\n\nAgain: #{OLD_PIN}\n\n#{DB_BLOCK}")
    git('init', '-q')
    # The commit the pins name: a release whose shard.yml asks for crystal-db 0.14.0.
    release('1.0.0')
    git('add', '.')
    git('commit', '-q', '-m', 'v1.0.0')
    pin_to(git('rev-parse', 'HEAD').strip, 'v1.0.0')
    release('1.1.0', '1.0.0')
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_check_accepts_the_current_and_the_previous_version
    assert run_script('check').last
    release('1.0.0')
    assert run_script('check').last
  end

  def test_check_names_the_release_the_pins_skipped
    release('1.2.0', '1.1.0', '1.0.0')
    output, passed = run_script('check')
    refute passed
    assert_includes output, 'write v1.1.0'
  end

  def test_check_compares_crystal_db_with_the_pinned_release_not_the_working_tree
    put('shard.yml', File.read(File.join(@root, 'shard.yml')).sub('0.14.0', '0.15.0'))
    assert run_script('check').last
    put('page.md', File.read(File.join(@root, 'page.md')).sub('version: 0.14.0', 'version: 0.13.0'))
    output, passed = run_script('check')
    refute passed
    assert_includes output, 'page.md pins crystal-db 0.13.0, and the Grant release it pins asks for 0.14.0'
  end

  def test_check_requires_each_pin_in_allowed_text
    put('scripts/version_references.yml', File.read(File.join(@root, 'scripts/version_references.yml')).sub(/  - \{path: page.md.*\n/, ''))
    output, passed = run_script('check')
    refute passed
    assert_includes output, '`allowed_text` lacks the pins page.md'
  end

  def test_write_moves_every_pin_to_the_commit_of_an_annotated_tag
    commit_and_tag('v1.1.0')
    output, passed = run_script('write', 'v1.1.0')
    assert passed, output
    new_pin = "commit: #{git('rev-parse', 'HEAD').strip} # v1.1.0"
    assert_equal "grant:\n  #{new_pin}\n\nAgain: #{new_pin}\n\n#{DB_BLOCK}", File.read(File.join(@root, 'page.md'))
    %w[scripts/version_references.yml scripts/install_pins.yml].each { |path| assert_includes File.read(File.join(@root, path)), new_pin }
  end

  def test_write_refuses_any_tag_but_the_current_version
    commit_and_tag('v1.1.0')
    git('tag', '-a', 'v1.0.0', '-m', 'older')
    %w[v1.0.0 v9.9.9].each do |tag|
      output, passed = run_script('write', tag)
      refute passed
      assert_includes output, 'write takes v1.1.0'
    end
    assert_includes File.read(File.join(@root, 'page.md')), @pin
  end

  def test_write_refuses_a_tag_whose_shard_yml_holds_another_version
    commit_and_tag('v1.1.0')
    release('1.2.0', '1.1.0', '1.0.0')
    git('add', '.')
    git('commit', '-q', '-m', 'next')
    git('tag', '-f', '-a', 'v1.2.0', '-m', 'v1.2.0', 'HEAD~1')
    output, passed = run_script('write', 'v1.2.0')
    refute passed
    assert_includes output, 'v1.2.0 holds version 1.1.0'
  end

  private

  # Points every pin at *commit*.
  def pin_to(commit, tag)
    pin = "commit: #{commit} # #{tag}"
    %w[page.md scripts/version_references.yml scripts/install_pins.yml].each do |path|
      put(path, File.read(File.join(@root, path)).gsub(@pin || OLD_PIN, pin))
    end
    @pin = pin
  end

  def put(path, text)
    File.write(File.join(@root, path), text)
  end

  def release(current, *earlier)
    put('shard.yml', "name: sample\nversion: #{current}\ndependencies:\n#{DB_BLOCK}")
    put('CHANGELOG.md', "# Changelog\n#{[current, *earlier].map { |version| "\n## #{version}\n" }.join}")
  end

  def commit_and_tag(tag)
    git('add', '.')
    git('commit', '-q', '-m', 'release')
    git('tag', '-a', tag, '-m', tag)
  end

  def git(*arguments)
    identity = %w[-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null]
    output, status = Open3.capture2e('git', '-C', @root, *identity, *arguments)
    assert status.success?, output
    output
  end

  def run_script(*arguments)
    output, status = Open3.capture2e(RbConfig.ruby, File.join(@root, 'scripts/install_pins.rb'), *arguments)
    [output, status.success?]
  end
end
