# frozen_string_literal: true

require "open3"

# These outputs add work to the common PR jobs. Names on both sides of a
# rename matter, including a driver deleted on this branch.
module CIMatrix
  ALL = %i[sqlite mysql pg minimum coverage].freeze
  module_function

  def for_paths(paths)
    return ALL if paths.any? { |p| p.start_with?(".github/workflows/", "scripts/ci_", "scripts/spec-groups", "scripts/main_red") }

    work = []
    paths.each do |path|
      work << :minimum if path == "scripts/crystal-floor.sh"
      work << :coverage if path == ".coverage-floor" || path.start_with?("scripts/coverage")
      work << :pg if path.start_with?("scripts/pg-")
      work << :mysql if path.start_with?("scripts/mysql-")
      next unless path.start_with?("src/", "spec/")

      if path.match?(%r{\A(?:src|spec)/adapter/(?:base|error_translator|placeholder_scanner|pool_support|registry|server_version)(?:_spec)?\.cr\z})
        work.concat(%i[sqlite mysql pg])
      end
      if %w[src/grant/sqlite_engine.cr src/grant/sqlite_version_check.cr src/grant/regex/sqlite_regexp_function.cr].include?(path)
        work << :sqlite
      end
      %i[sqlite mysql pg].each do |db|
        driver = db == :sqlite ? "sqlite3" : db.to_s
        adapter = path.start_with?("src/adapter/#{db}", "spec/adapter/#{db}")
        assembler = path == "src/grant/query/assemblers/#{db}.cr"
        named_driver = path.match?(%r{\A(?:src|spec)/grant/drivers/#{driver}(?:/|\.cr\z)})
        named_spec = path.start_with?("spec/") && path.match?(%r{/(?:#{db}|#{driver})(?:[./_]|$)})
        work << db if adapter || assembler || named_driver || named_spec
      end
      work << :pg if path.match?(%r{/(?:postgres(?:ql)?|psql)(?:[./_]|$)})
    end
    work.uniq
  end

  def git(*args)
    out, _, status = Open3.capture3("git", *args)
    raise ArgumentError unless status.success?
    out
  end

  def choose(event, base, head)
    return ALL unless event == "pull_request"
    raise ArgumentError unless [base, head].all? { |sha| sha.match?(/\A[0-9a-f]{40}\z/) }

    ancestor = git("merge-base", base, head).strip
    paths = git("diff", "--no-renames", "--name-only", "-z", ancestor, head).split("\0")
    selected = for_paths(paths)
    if paths.include?("shard.yml")
      constraints = [ancestor, head].map { |sha| git("show", "#{sha}:shard.yml").lines.grep(/^crystal:/) }
      selected |= [:minimum] if constraints.first != constraints.last || constraints.first.size != 1
    end
    selected
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    work = CIMatrix.choose(ENV["EVENT_NAME"], ENV["BASE_SHA"].to_s, ENV["HEAD_SHA"].to_s)
    CIMatrix::ALL.each { |option| puts "#{option}=#{work.include?(option)}" }
    warn "Additional full suites: #{work.empty? ? 'none' : work.join(', ')}"
  rescue ArgumentError, SystemCallError
    warn "cannot compare pull request revisions"
    exit 2
  end
end
