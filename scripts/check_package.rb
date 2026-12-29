#!/usr/bin/ruby
# frozen_string_literal: true

# Verifies that an installed copy of Grant omits every development root declared
# in `.minecart-exclude` and matches every retained file in Git HEAD by type,
# mode, and bytes, with no extra files, symlinks, or directories.
#
#   ruby scripts/check_package.rb INSTALLED_DIRECTORY
#
# Ruby 2.6 or later, standard library only.
require "digest/sha1"
require "open3"
require "set"

module CheckPackage
  EXPECTED_ROOTS = %w[bench docs examples spec scripts .github spec_disabled active_record_analysis].freeze
  RULE_FILE = ".minecart-exclude"
  USAGE = "usage: ruby scripts/check_package.rb INSTALLED_DIRECTORY"

  Entry = Struct.new(:type, :mode, :digest, :bytes)
  Result = Struct.new(:ok, :count, :bytes, :error) do
    def ok?
      ok
    end
  end

  module_function

  def fail_with(error)
    Result.new(false, 0, 0, error)
  end

  # Pure comparison from values to values: compares the declared rule lines,
  # the Git HEAD tree entries, and the installed tree entries.
  def compare(rule_lines, git_entries, installed_entries, roots: EXPECTED_ROOTS, rule_path: RULE_FILE)
    return fail_with("package rule mismatch (wrong roots): #{rule_path}") unless rule_lines == roots

    roots.each do |root|
      present = installed_entries.key?(root) || installed_entries.each_key.any? { |p| p.start_with?("#{root}/") }
      return fail_with("development root installed: #{root}") if present
    end

    retained = git_entries.reject { |relative, _| roots.include?(relative.split("/", 2).first) }
    return fail_with("runtime file mismatch (no retained files): #{rule_path}") if retained.empty?

    expected_dirs = Set.new
    count = 0
    bytes = 0
    retained.keys.sort.each do |relative|
      expected = retained[relative]
      return fail_with("runtime file mismatch (unsupported git entry): #{relative}") unless expected.type == "blob"

      parts = relative.split("/")
      (1...parts.length).each { |index| expected_dirs.add(parts[0, index].join("/")) }

      actual = installed_entries[relative]
      return fail_with("runtime file mismatch (missing): #{relative}") if actual.nil?
      return fail_with("runtime file mismatch (not a file): #{relative}") unless actual.type == "blob"
      return fail_with("runtime file mismatch (mode): #{relative}") unless actual.mode == expected.mode
      return fail_with("runtime file mismatch (content): #{relative}") unless actual.digest == expected.digest

      count += 1
      bytes += actual.bytes
    end

    installed_entries.keys.sort.each do |relative|
      next if retained.key?(relative)

      if installed_entries[relative].type == "tree"
        next if expected_dirs.include?(relative)

        return fail_with("runtime file mismatch (extra directory): #{relative}")
      end
      return fail_with("runtime file mismatch (extra file): #{relative}")
    end

    Result.new(true, count, bytes, nil)
  end

  def blob_sha1(content)
    Digest::SHA1.hexdigest("blob #{content.bytesize}\0".b + content.b)
  end

  def read_rule(source)
    rule = File.join(source, RULE_FILE)
    lstat = File.lstat(rule)
    return [nil, "package rule mismatch (symlink): #{rule}"] if lstat.symlink?
    return [nil, "package rule mismatch (not a regular file): #{rule}"] unless lstat.file?

    text = File.binread(rule).force_encoding(Encoding::UTF_8)
    return [nil, "package rule mismatch (invalid encoding): #{rule}"] unless text.valid_encoding?

    [text.lines(chomp: true), nil]
  rescue Errno::ENOENT
    [nil, "package rule mismatch (missing): #{rule}"]
  rescue SystemCallError
    [nil, "package rule mismatch (unreadable): #{rule}"]
  end

  def read_git_tree(source)
    output, _err, status = Open3.capture3("git", "-C", source, "ls-tree", "-rz", "HEAD")
    return [nil, "cannot read source tree: #{source}"] unless status.success?

    entries = {}
    output.b.split("\0".b).each do |record|
      next if record.empty?

      metadata, relative = record.split("\t".b, 2)
      return [nil, "cannot read source tree: #{source}"] unless metadata && relative

      mode, type, digest = metadata.force_encoding(Encoding::UTF_8).split(" ", 3)
      entries[relative.force_encoding(Encoding::UTF_8)] = Entry.new(type, mode, digest, 0)
    end
    [entries, nil]
  rescue SystemCallError
    [nil, "cannot read source tree: #{source}"]
  end

  def read_installed_entry(full, lstat)
    if lstat.symlink?
      content = File.readlink(full).b
      Entry.new("blob", "120000", blob_sha1(content), content.bytesize)
    elsif lstat.directory?
      Entry.new("tree", "040000", nil, 0)
    elsif lstat.file?
      content = File.binread(full)
      mode = (lstat.mode & 0o100).zero? ? "100644" : "100755"
      Entry.new("blob", mode, blob_sha1(content), content.bytesize)
    else
      Entry.new("other", format("%06o", lstat.mode), nil, 0)
    end
  end

  def read_installed_tree(installed, roots: EXPECTED_ROOTS)
    entries = {}
    stack = [[installed, nil]]
    until stack.empty?
      dir, prefix = stack.pop
      begin
        names = Dir.children(dir).sort
      rescue SystemCallError
        return [nil, "installed directory unreadable: #{prefix ? File.join(installed, prefix) : installed}"]
      end

      names.each do |name|
        relative = entry_path(prefix, name)
        full = File.join(dir, name)
        begin
          lstat = File.lstat(full)
          entries[relative] = read_installed_entry(full, lstat)
        rescue SystemCallError
          return [nil, "runtime file mismatch (unreadable): #{relative}"]
        end
        stack << [full, relative] if lstat.directory? && !(prefix.nil? && roots.include?(name))
      end
    end
    [entries, nil]
  end

  def resolve_installed(arg)
    return [nil, "installed directory missing: empty path"] if arg.nil? || arg.empty?

    installed = File.realpath(arg)
    return [nil, "installed path is not a directory: #{arg}"] unless File.directory?(installed)

    [installed, nil]
  rescue Errno::ENOENT
    [nil, "installed directory not found: #{arg}"]
  rescue Errno::ENOTDIR
    [nil, "installed path is not a directory: #{arg}"]
  rescue ArgumentError
    [nil, "installed directory invalid: #{arg.inspect}"]
  rescue SystemCallError
    [nil, "installed directory unreadable: #{arg}"]
  end

  def run(source, argv)
    return fail_with(USAGE) unless argv.size == 1

    installed, error = resolve_installed(argv.first)
    return fail_with(error) if error

    rule_lines, error = read_rule(source)
    return fail_with(error) if error

    git_entries, error = read_git_tree(source)
    return fail_with(error) if error

    installed_entries, error = read_installed_tree(installed)
    return fail_with(error) if error

    compare(rule_lines, git_entries, installed_entries, rule_path: File.join(source, RULE_FILE))
  end

  # Joins bytes, so the locale that names were read in cannot matter.
  def entry_path(prefix, name)
    path = prefix ? "#{prefix}/".b + name.b : name.b
    path.force_encoding(Encoding::UTF_8)
  end
end

if $PROGRAM_NAME == __FILE__
  result = CheckPackage.run(File.expand_path("..", __dir__), ARGV)
  abort result.error unless result.ok?
  puts "#{result.count} retained files match Git (#{result.bytes} bytes)"
end
