#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/check_package_test.rb
require "fileutils"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "check_package"

class CheckPackageTest < Minitest::Test
  ROOTS = CheckPackage::EXPECTED_ROOTS

  def setup
    @tmp = File.realpath(Dir.mktmpdir("check_package_test_"))
    @source = File.join(@tmp, "source")
    @installed = File.join(@tmp, "installed")
    FileUtils.mkdir_p(File.join(@source, "scripts"))
    FileUtils.cp(File.join(__dir__, "check_package.rb"), File.join(@source, "scripts", "check_package.rb"))
    build_source_fixture
    build_expected_installed(@source, @installed)
  end

  def teardown
    restore_permissions(@tmp) if @tmp && Dir.exist?(@tmp)
    FileUtils.remove_entry(@tmp) if @tmp && Dir.exist?(@tmp)
  end

  # --- Pure comparison tests (values -> values) ---

  def test_compare_accepts_exact_retained_set_and_nested_root_names
    git_entries = {
      ".minecart-exclude" => blob_entry("100644", ROOTS.join("\n") + "\n"),
      "src/app.cr" => blob_entry("100644", "puts 1\n"),
      "src/spec/helper.cr" => blob_entry("100644", "# nested\n"),
      "spec_helper.cr" => blob_entry("100644", "# sibling\n"),
      "bin/tool.sh" => blob_entry("100755", "#!/bin/sh\n"),
      "link.txt" => blob_entry("120000", "src/app.cr"),
      "spec/app_spec.cr" => blob_entry("100644", "# excluded\n"),
      "docs/guide.md" => blob_entry("100644", "# excluded\n")
    }
    installed_entries = {
      ".minecart-exclude" => git_entries[".minecart-exclude"],
      "src" => tree_entry,
      "src/app.cr" => git_entries["src/app.cr"],
      "src/spec" => tree_entry,
      "src/spec/helper.cr" => git_entries["src/spec/helper.cr"],
      "spec_helper.cr" => git_entries["spec_helper.cr"],
      "bin" => tree_entry,
      "bin/tool.sh" => git_entries["bin/tool.sh"],
      "link.txt" => git_entries["link.txt"]
    }

    result = CheckPackage.compare(ROOTS, git_entries, installed_entries)
    assert result.ok?, result.error.to_s
    assert_equal 6, result.count
    expected_bytes = git_entries.reject { |path, _| %w[spec docs].include?(path.split("/", 2).first) }
                                .values.map(&:bytes).reduce(0, :+)
    assert_equal expected_bytes, result.bytes
    assert_nil result.error
  end

  def test_compare_refuses_rule_list_boundaries
    git_entries = { "src/a.cr" => blob_entry("100644", "a") }
    installed_entries = { "src" => tree_entry, "src/a.cr" => git_entries["src/a.cr"] }

    [
      [],
      ROOTS[0...-1],
      ROOTS + ["benchmarks"],
      ROOTS + [ROOTS.first],
      [ROOTS[1], ROOTS[0]] + ROOTS[2..-1]
    ].each do |bad_roots|
      result = CheckPackage.compare(bad_roots, git_entries, installed_entries)
      refute result.ok?
      assert_equal "package rule mismatch (wrong roots): .minecart-exclude", result.error
    end
  end

  def test_compare_refuses_every_development_root_kind
    git_entries = { "src/a.cr" => blob_entry("100644", "a") }
    base_installed = { "src" => tree_entry, "src/a.cr" => git_entries["src/a.cr"] }

    ROOTS.each do |root|
      [
        { root => tree_entry },
        { root => blob_entry("100644", "file") },
        { root => blob_entry("120000", "target") },
        { "#{root}/nested.txt" => blob_entry("100644", "nested") }
      ].each do |extra|
        result = CheckPackage.compare(ROOTS, git_entries, base_installed.merge(extra))
        refute result.ok?
        assert_equal "development root installed: #{root}", result.error
      end
    end
  end

  def test_compare_refuses_empty_retained_set_and_non_blob_git_entry
    only_excluded = { "spec/a_spec.cr" => blob_entry("100644", "x") }
    result = CheckPackage.compare(ROOTS, only_excluded, {})
    refute result.ok?
    assert_equal "runtime file mismatch (no retained files): .minecart-exclude", result.error

    gitlink = { "vendor/sub" => CheckPackage::Entry.new("commit", "160000", "a" * 40, 0) }
    result = CheckPackage.compare(ROOTS, gitlink, { "vendor" => tree_entry, "vendor/sub" => tree_entry })
    refute result.ok?
    assert_equal "runtime file mismatch (unsupported git entry): vendor/sub", result.error
  end

  def test_compare_refuses_missing_type_mode_content_and_extra_entries
    app = blob_entry("100644", "puts 1\n")
    git_entries = { "src/app.cr" => app }
    valid = { "src" => tree_entry, "src/app.cr" => app }

    missing = CheckPackage.compare(ROOTS, git_entries, { "src" => tree_entry })
    assert_refused "runtime file mismatch (missing): src/app.cr", missing

    dir_instead = CheckPackage.compare(ROOTS, git_entries, { "src" => tree_entry, "src/app.cr" => tree_entry })
    assert_refused "runtime file mismatch (not a file): src/app.cr", dir_instead

    wrong_mode = CheckPackage.compare(ROOTS, git_entries, { "src" => tree_entry, "src/app.cr" => blob_entry("100755", "puts 1\n") })
    assert_refused "runtime file mismatch (mode): src/app.cr", wrong_mode

    wrong_content = CheckPackage.compare(ROOTS, git_entries, { "src" => tree_entry, "src/app.cr" => blob_entry("100644", "puts 2\n") })
    assert_refused "runtime file mismatch (content): src/app.cr", wrong_content

    extra_file = CheckPackage.compare(ROOTS, git_entries, valid.merge("src/extra.cr" => blob_entry("100644", "x")))
    assert_refused "runtime file mismatch (extra file): src/extra.cr", extra_file

    extra_link = CheckPackage.compare(ROOTS, git_entries, valid.merge("extra_link" => blob_entry("120000", "src/app.cr")))
    assert_refused "runtime file mismatch (extra file): extra_link", extra_link

    extra_dir = CheckPackage.compare(ROOTS, git_entries, valid.merge("benchmarks" => tree_entry))
    assert_refused "runtime file mismatch (extra directory): benchmarks", extra_dir

    other_entry = CheckPackage::Entry.new("other", "010644", nil, 0)
    special_retained = CheckPackage.compare(ROOTS, git_entries, { "src" => tree_entry, "src/app.cr" => other_entry })
    assert_refused "runtime file mismatch (not a file): src/app.cr", special_retained

    special_extra = CheckPackage.compare(ROOTS, git_entries, valid.merge("extra_fifo" => other_entry))
    assert_refused "runtime file mismatch (extra file): extra_fifo", special_extra
  end

  # --- CLI operation-breaking inputs first ---

  def test_cli_refuses_missing_and_extra_arguments
    output, passed = run_script
    refute passed
    assert_equal "#{CheckPackage::USAGE}\n", output

    output, passed = run_script(@installed, @installed)
    refute passed
    assert_equal "#{CheckPackage::USAGE}\n", output
  end

  def test_cli_refuses_empty_missing_and_non_directory_installed_path
    output, passed = run_script("")
    refute passed
    assert_equal "installed directory missing: empty path\n", output

    missing = File.join(@tmp, "does-not-exist")
    output, passed = run_script(missing)
    refute passed
    assert_equal "installed directory not found: #{missing}\n", output

    regular_file = File.join(@tmp, "plain.txt")
    File.write(regular_file, "hello\n")
    output, passed = run_script(regular_file)
    refute passed
    assert_equal "installed path is not a directory: #{regular_file}\n", output

    nested_under_file = File.join(regular_file, "child")
    output, passed = run_script(nested_under_file)
    refute passed
    assert_equal "installed path is not a directory: #{nested_under_file}\n", output

    broken_link = File.join(@tmp, "broken-link")
    File.symlink(File.join(@tmp, "nowhere"), broken_link)
    output, passed = run_script(broken_link)
    refute passed
    assert_equal "installed directory not found: #{broken_link}\n", output

    nul_result = CheckPackage.run(@source, ["bad\0path"])
    refute nul_result.ok?
    assert_equal 'installed directory invalid: "bad\\u0000path"', nul_result.error
  end

  def test_cli_refuses_unreadable_installed_directory_and_file
    skip "chmod 000 does not block root" if Process.euid.zero?

    File.chmod(0o000, @installed)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "installed directory unreadable: #{@installed}\n", output
    File.chmod(0o755, @installed)

    src_dir = File.join(@installed, "src")
    File.chmod(0o000, src_dir)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "installed directory unreadable: #{src_dir}\n", output
    File.chmod(0o755, src_dir)

    app_file = File.join(@installed, "src", "app.cr")
    File.chmod(0o000, app_file)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (unreadable): src/app.cr\n", output
  end

  def test_cli_refuses_missing_symlinked_directory_unreadable_and_bad_encoding_rule_file
    rule = File.join(@source, ".minecart-exclude")

    File.delete(rule)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "package rule mismatch (missing): #{rule}\n", output

    other = File.join(@tmp, "external_rule")
    File.write(other, ROOTS.join("\n") + "\n")
    File.symlink(other, rule)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "package rule mismatch (symlink): #{rule}\n", output
    File.delete(rule)

    FileUtils.mkdir(rule)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "package rule mismatch (not a regular file): #{rule}\n", output
    Dir.rmdir(rule)

    File.binwrite(rule, "\xFF\xFE\n".b)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "package rule mismatch (invalid encoding): #{rule}\n", output

    unless Process.euid.zero?
      File.write(rule, ROOTS.join("\n") + "\n")
      File.chmod(0o000, rule)
      output, passed = run_script(@installed)
      refute passed
      assert_equal "package rule mismatch (unreadable): #{rule}\n", output
    end
  end

  def test_cli_refuses_non_git_source_directory
    non_git = File.join(@tmp, "non_git")
    FileUtils.mkdir_p(File.join(non_git, "scripts"))
    FileUtils.cp(File.join(__dir__, "check_package.rb"), File.join(non_git, "scripts", "check_package.rb"))
    File.write(File.join(non_git, ".minecart-exclude"), ROOTS.join("\n") + "\n")

    output, status = Open3.capture2e(RbConfig.ruby, File.join(non_git, "scripts", "check_package.rb"), @installed)
    refute status.success?
    assert_equal "cannot read source tree: #{non_git}\n", output
  end

  def test_cli_refuses_empty_installed_directory
    empty_dir = File.join(@tmp, "empty_installed")
    FileUtils.mkdir_p(empty_dir)

    output, passed = run_script(empty_dir)
    refute passed
    assert_equal "runtime file mismatch (missing): .minecart-exclude\n", output
  end

  # --- CLI business boundaries and golden copy ---

  def test_cli_accepts_exact_retained_copy_with_executable_symlink_and_nested_root_name
    output, passed = run_script(@installed)
    assert passed, output
    expected_bytes = retained_fixture_bytes
    assert_equal "6 retained files match Git (#{expected_bytes} bytes)\n", output
  end

  def test_cli_refuses_rule_list_missing_extra_and_reordered_root
    rule = File.join(@source, ".minecart-exclude")

    [
      ROOTS[0...-1],
      ROOTS + ["benchmarks"],
      [ROOTS[1], ROOTS[0]] + ROOTS[2..-1]
    ].each do |list|
      File.write(rule, list.join("\n") + "\n")
      output, passed = run_script(@installed)
      refute passed
      assert_equal "package rule mismatch (wrong roots): #{rule}\n", output
    end
  end

  def test_cli_refuses_reinstated_development_root_as_directory_empty_dir_file_or_symlink
    FileUtils.mkdir_p(File.join(@installed, "spec"))
    File.write(File.join(@installed, "spec", "reinstated_spec.cr"), "# back\n")
    output, passed = run_script(@installed)
    refute passed
    assert_equal "development root installed: spec\n", output
    FileUtils.rm_rf(File.join(@installed, "spec"))

    FileUtils.mkdir_p(File.join(@installed, "docs"))
    output, passed = run_script(@installed)
    refute passed
    assert_equal "development root installed: docs\n", output
    FileUtils.rm_rf(File.join(@installed, "docs"))

    File.write(File.join(@installed, "bench"), "regular file\n")
    output, passed = run_script(@installed)
    refute passed
    assert_equal "development root installed: bench\n", output
    File.delete(File.join(@installed, "bench"))

    File.symlink(File.join(@tmp, "missing-target"), File.join(@installed, ".github"))
    output, passed = run_script(@installed)
    refute passed
    assert_equal "development root installed: .github\n", output
  end

  def test_cli_refuses_missing_modified_mode_and_symlink_mismatches
    nested = File.join(@installed, "src", "spec", "helper.cr")
    saved_nested = File.binread(nested)
    File.delete(nested)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (missing): src/spec/helper.cr\n", output
    File.binwrite(nested, saved_nested)

    app = File.join(@installed, "src", "app.cr")
    saved_app = File.binread(app)
    File.write(app, "puts 2\n")
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (content): src/app.cr\n", output
    File.binwrite(app, saved_app)

    tool = File.join(@installed, "bin", "tool.sh")
    File.chmod(0o644, tool)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (mode): bin/tool.sh\n", output
    File.chmod(0o755, tool)

    File.chmod(0o755, app)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (mode): src/app.cr\n", output
    File.chmod(0o644, app)

    link = File.join(@installed, "link.txt")
    File.delete(link)
    File.symlink("other.cr", link)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (content): link.txt\n", output

    File.delete(link)
    File.write(link, "src/app.cr")
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (mode): link.txt\n", output
    File.delete(link)
    File.symlink("src/app.cr", link)

    # Replacing an intermediate directory with a symlink must not follow it.
    redirected = File.join(@tmp, "redirected_src")
    FileUtils.mv(File.join(@installed, "src"), redirected)
    File.symlink(redirected, File.join(@installed, "src"))
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (missing): src/app.cr\n", output
  end

  def test_cli_refuses_extra_file_extra_symlink_and_extra_empty_directory
    extra_file = File.join(@installed, "src", "extra.cr")
    File.write(extra_file, "# stray\n")
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (extra file): src/extra.cr\n", output
    File.delete(extra_file)

    extra_link = File.join(@installed, "extra_link")
    File.symlink("src/app.cr", extra_link)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (extra file): extra_link\n", output
    File.delete(extra_link)

    extra_dir = File.join(@installed, "benchmarks")
    FileUtils.mkdir_p(extra_dir)
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (extra directory): benchmarks\n", output
    Dir.rmdir(extra_dir)

    extra_dotfile = File.join(@installed, ".extra_hidden")
    File.write(extra_dotfile, "hidden\n")
    output, passed = run_script(@installed)
    refute passed
    assert_equal "runtime file mismatch (extra file): .extra_hidden\n", output
  end

  # --- Real repository rule file and subset ---

  def test_real_repository_rule_file_and_generated_subset
    repo = File.expand_path("..", __dir__)
    script = File.join(__dir__, "check_package.rb")
    subset = File.join(@tmp, "real_subset")
    FileUtils.mkdir_p(subset)

    archive_status = extract_git_head(repo, subset)
    assert archive_status, "failed to extract git HEAD for #{repo}"

    # Full checkout copy before trimming must be refused on the first root.
    full_output, full_status = Open3.capture2e(RbConfig.ruby, script, subset)
    refute full_status.success?
    assert_equal "development root installed: #{ROOTS.first}\n", full_output

    rule_path = File.join(repo, ".minecart-exclude")
    roots_to_remove = File.file?(rule_path) ? File.readlines(rule_path, chomp: true) : ROOTS
    roots_to_remove.each { |root| FileUtils.rm_rf(File.join(subset, root)) }

    output, status = Open3.capture2e(RbConfig.ruby, script, subset)
    assert status.success?, output
    assert_match(/\A\d+ retained files match Git \(\d+ bytes\)\n\z/, output)

    extra = File.join(subset, "extra_untracked_check.txt")
    File.write(extra, "extra\n")
    extra_output, extra_status = Open3.capture2e(RbConfig.ruby, script, subset)
    refute extra_status.success?
    assert_equal "runtime file mismatch (extra file): extra_untracked_check.txt\n", extra_output
  end

  # --- Smallest retained set and names outside ASCII ---

  def test_compare_accepts_one_retained_file
    app = blob_entry("100644", "puts 1\n")

    result = CheckPackage.compare(ROOTS, { "app.cr" => app }, { "app.cr" => app })

    assert result.ok?, result.error.to_s
    assert_equal 1, result.count
    assert_equal 7, result.bytes
    assert_nil result.error
  end

  def test_entry_path_joins_names_read_in_another_locale
    [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].each do |encoding|
      name = "caf\u00e9".dup.force_encoding(encoding)
      assert_equal "caf\u00e9", CheckPackage.entry_path(nil, name)
      assert_equal "caf\u00e9/caf\u00e9", CheckPackage.entry_path("caf\u00e9", name)
    end
  end

  def test_cli_accepts_nested_names_outside_ascii_in_the_c_locale
    put(@source, "caf\u00e9/caf\u00e9.cr", "puts 2\n")
    git(@source, "add", "-A")
    git(@source, "commit", "-q", "-m", "name outside ASCII")
    put(@installed, "caf\u00e9/caf\u00e9.cr", "puts 2\n")

    script = File.join(@source, "scripts", "check_package.rb")
    output, status = Open3.capture2e({ "LC_ALL" => "C" }, RbConfig.ruby, script, @installed)

    assert status.success?, output
    assert_equal "7 retained files match Git (#{retained_fixture_bytes + 7} bytes)\n", output
  end

  private

  def assert_refused(error, result)
    refute result.ok?
    assert_equal error, result.error
  end

  def blob_entry(mode, content)
    CheckPackage::Entry.new("blob", mode, CheckPackage.blob_sha1(content), content.bytesize)
  end

  def tree_entry
    CheckPackage::Entry.new("tree", "040000", nil, 0)
  end

  def build_source_fixture
    put(@source, ".minecart-exclude", ROOTS.join("\n") + "\n")
    put(@source, "src/app.cr", "puts 1\n")
    put(@source, "src/spec/helper.cr", "# nested spec stays\n")
    put(@source, "spec_helper.cr", "# sibling prefix stays\n")
    put(@source, "bin/tool.sh", "#!/bin/sh\necho ok\n")
    File.chmod(0o755, File.join(@source, "bin", "tool.sh"))
    File.symlink("src/app.cr", File.join(@source, "link.txt"))
    ROOTS.each { |root| put(@source, "#{root}/dev.txt", "dev #{root}\n") }

    git(@source, "init", "-q")
    git(@source, "add", "-A")
    git(@source, "commit", "-q", "-m", "fixture")
  end

  def build_expected_installed(source, dest)
    FileUtils.mkdir_p(dest)
    assert extract_git_head(source, dest), "failed to extract fixture HEAD"
    ROOTS.each { |root| FileUtils.rm_rf(File.join(dest, root)) }
  end

  def extract_git_head(repo, dest)
    archive, archive_err, archive_status = Open3.capture3("git", "-C", repo, "archive", "HEAD")
    return false unless archive_status.success? && archive_err.empty?

    _out, _err, tar_status = Open3.capture3("tar", "-x", "-C", dest, stdin_data: archive, binmode: true)
    tar_status.success?
  end

  def retained_fixture_bytes
    [
      ROOTS.join("\n") + "\n",
      "puts 1\n",
      "# nested spec stays\n",
      "# sibling prefix stays\n",
      "#!/bin/sh\necho ok\n",
      "src/app.cr"
    ].map(&:bytesize).reduce(0, :+)
  end

  def put(root, relative, content)
    path = File.join(root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
  end

  def git(repo, *arguments)
    identity = %w[-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null]
    output, status = Open3.capture2e("git", "-C", repo, *identity, *arguments)
    assert status.success?, output
    output
  end

  def run_script(*arguments)
    output, status = Open3.capture2e(RbConfig.ruby, File.join(@source, "scripts", "check_package.rb"), *arguments)
    [output, status.success?]
  end

  def restore_permissions(root)
    stack = [root]
    until stack.empty?
      path = stack.pop
      lstat = File.lstat(path)
      next if lstat.symlink?

      if lstat.directory?
        File.chmod(0o755, path)
        Dir.children(path).each { |child| stack << File.join(path, child) }
      else
        File.chmod(0o644, path)
      end
    end
  rescue SystemCallError
    nil
  end
end
