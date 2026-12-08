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
    put('page.md', "grant:\n  #{OLD_PIN}\n\nAgain: #{OLD_PIN}\n")
    release('1.1.0', '1.0.0')
    git('init', '-q')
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

  def test_write_moves_every_pin_to_the_commit_of_an_annotated_tag
    commit_and_tag('v1.1.0')
    output, passed = run_script('write', 'v1.1.0')
    assert passed, output
    new_pin = "commit: #{git('rev-parse', 'HEAD').strip} # v1.1.0"
    assert_equal "grant:\n  #{new_pin}\n\nAgain: #{new_pin}\n", File.read(File.join(@root, 'page.md'))
    assert_includes File.read(File.join(@root, 'scripts/version_references.yml')), new_pin
  end

  def test_write_refuses_a_tag_that_is_missing_or_holds_another_version
    commit_and_tag('v1.2.0')
    %w[v1.2.0 v9.9.9].each { |tag| refute run_script('write', tag).last }
    assert_includes File.read(File.join(@root, 'page.md')), OLD_PIN
  end

  private

  def put(path, text)
    File.write(File.join(@root, path), text)
  end

  def release(current, *earlier)
    put('shard.yml', "name: sample\nversion: #{current}\n")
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
