# frozen_string_literal: true

require "open3"
require "yaml"

# These outputs add work to the common PR jobs. A file under src/ or spec/
# belongs to each database that its path or its code names, before or after the
# change, so a deleted driver and a branch that went away both count.
module CIMatrix
  ALL = %i[sqlite mysql pg minimum coverage].freeze
  DATABASES = %i[sqlite mysql pg].freeze

  # The words that name a database, in any letter case and inside a longer name
  # (SqliteHold, libsqlite3). "pg" is short, so it has to begin a word or a hump
  # of a CamelCase name: pg_dump, PGSSLMODE and usesPg, but not jpg.
  WORDS = {
    sqlite: /sqlite/i,
    mysql: /mysql|mariadb|innodb/i,
    pg: /postgres|psql|pgsql|libpq|(?<![A-Za-z])pg|(?-i:(?<=[a-z])P[Gg])/i
  }.freeze

  # Code that asks its adapter what the database can do has an answer for each
  # one, also when it names only one of them or none. The last line reopens the
  # base class of the three adapters.
  ASKS = /\bsupports_\w+\?|\b[Dd]ialect\b|\b(?:database|server)_version\b|
          \.(?:sqlite|mysql|postgres|pg)\?|\bDbType\b|
          \bclass\ Grant::Adapter::Base\b/x

  # Compiled into every suite, or the SQL, literals, types and column values that
  # each database reads or returns in its own way.
  SHARED = %w[
    src/grant/converters.cr
    src/grant/adapter/ src/grant/query/assembler/ src/grant/query/assemblers/base.cr
    src/grant/aggregations.cr src/grant/sanitization.cr src/grant/schema/column_info.cr
    src/grant/schema/table_definition_constraints.cr src/grant/decimal128.cr
    src/grant/columns.cr src/grant/type.cr src/grant/result.cr src/grant/serializers/jsonb.cr
    spec/spec_helper.cr spec/spec_models.cr spec/mocks/ spec/support/
  ].freeze
  # sqlite-engine-spec always runs every spec on Grant's own engine.
  ENGINE = "src/grant/sqlite_engine/"
  # The shard entries a database reaches: its driver, or what every driver uses.
  SHARDS = { "mysql" => [:mysql], "db" => DATABASES, "beryl" => DATABASES, "mica" => DATABASES }.freeze

  module_function

  def named(text)
    WORDS.select { |_, word| text.match?(word) }.keys
  end

  # The text without its comments. A line that could hold a string or a regex
  # around the "#" stays whole: a word too many costs a suite, a word too few
  # misses a database.
  def code(text)
    heredocs = []
    in_string = false
    text.lines.map do |line|
      if heredocs.any?
        heredocs.shift if line.match?(/\A\s*#{heredocs.first}\b/)
        next line
      end
      start = in_string ? nil : line.index(/(?:\A|(?<=\s))#(?!\{)/)
      line = "#{line[0...start]}\n" if start && plain?(line[0...start])
      in_string ^= quotes(line).odd?
      heredocs = line.scan(/<<-'?(\w+)/).flatten
      line
    end.join
  end

  def plain?(before)
    quotes(before).even? && !before.match?(%r{[%/`]})
  end

  def quotes(line)
    line.gsub(/'(?:\\.|[^\\'])'/, "").gsub(/\\./, "").count('"')
  end

  # The databases of one file under src/ or spec/, given its text at each revision.
  def databases(path, texts)
    in_path = named(path)
    return DATABASES if path.start_with?(*SHARED) && !path.start_with?("spec/support/sqlite_engine/")
    return DATABASES if in_path.empty? && %w[src/adapter spec/adapter].include?(File.dirname(path))

    # Documents hold no code; only their place says whose they are.
    code = path.match?(/\.md\z|\/LICENSE\z/) ? "" : texts.map { |text| code(text.dup.force_encoding("UTF-8").scrub) }.join("\n")
    return named(code) - [:sqlite] if path.start_with?(ENGINE)
    # A database's own adapter or driver answers for that database alone.
    return DATABASES if code.match?(ASKS) && !path.start_with?("src/adapter/", "src/grant/drivers/")

    in_path | named(code)
  end

  # *files* maps each changed path to its text at the revisions that have it.
  def for_files(files)
    return ALL if files.keys.any? { |p| p.start_with?(".github/workflows/", "scripts/ci_", "scripts/spec-groups", "scripts/main_red", "scripts/main_repair") }

    files.flat_map do |path, texts|
      next [:minimum] if path == "scripts/crystal-floor.sh"
      next [:coverage] if path == ".coverage-floor" || path.start_with?("scripts/coverage")
      next [:pg] if path.start_with?("scripts/pg-")
      next [:mysql] if path.start_with?("scripts/mysql-")

      path.start_with?("src/", "spec/") ? databases(path, texts) : []
    end.uniq
  end

  # What a changed shard.yml or shard.lock reaches. Each side is the file's
  # text, or nil where the file is missing.
  def for_shards(before, after)
    entries = [before, after].map do |text|
      file = YAML.safe_load(text.to_s) || {}
      file.values_at("dependencies", "development_dependencies", "shards").compact.reduce({}, :merge)
    end
    SHARDS.flat_map { |name, work| entries.first[name] == entries.last[name] ? [] : work }.uniq
  end

  def git(*args)
    out, _, status = Open3.capture3("git", *args)
    raise ArgumentError unless status.success?
    out
  end

  def choose(event, base, head)
    return ALL unless event == "pull_request"
    raise ArgumentError unless [base, head].all? { |sha| sha.match?(/\A[0-9a-f]{40}\z/) }
    raise ArgumentError if base == head

    ancestor = git("merge-base", base, head).strip
    changes = git("diff", "--no-renames", "--name-status", "-z", ancestor, head).split("\0").each_slice(2)
    sides = changes.to_h do |status, path|
      read = path.start_with?("src/", "spec/", "shard.")
      [path, [(git("show", "#{ancestor}:#{path}") if read && status != "A"),
              (git("show", "#{head}:#{path}") if read && status != "D")]]
    end
    selected = for_files(sides.transform_values(&:compact))
    %w[shard.yml shard.lock].each { |name| selected |= for_shards(*sides[name]) if sides[name] }
    if sides["shard.yml"]
      constraints = sides["shard.yml"].map { |text| text.to_s.lines.grep(/^crystal:/) }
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
  rescue ArgumentError, SystemCallError, Psych::Exception
    warn "cannot compare pull request revisions"
    exit 2
  end
end
