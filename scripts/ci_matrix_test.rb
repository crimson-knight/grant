# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "open3"
require "yaml"

selector = File.expand_path("ci_matrix.rb", __dir__)
workflows = File.expand_path("../.github/workflows", __dir__)
jobs = ->(file) { YAML.safe_load(File.read("#{workflows}/#{file}.yml"), aliases: true).fetch("jobs") }
spec = jobs.call("spec")
raise "missing matrix decision" unless spec.key?("selection")
require_relative "ci_matrix"

def assert(condition, label)
  raise label unless condition
end

all = CIMatrix::DATABASES
select = ->(path, *texts) { CIMatrix.for_files(path => texts) }

# One line for each word that counts, then the ways it can stand in the code.
{
  "db = SQLite3.open" => [:sqlite],
  "MYSQL_LIMIT = 64" => [:mysql],
  %(fork = "MariaDB") => [:mysql],
  "engine InnoDB" => [:mysql],
  "name = :postgresql" => [:pg],
  "`psql -c`" => [:pg],
  %(lib "libpgsql") => [:pg],
  "@[Link(ldflags: %q(-llibpq))]" => [:pg],
  "PG::Connection.new" => [:pg],
  "run pg_dump" => [:pg],
  "ENV[PGSSLMODE]" => [:pg],
  "in_pg = 1" => [:pg],
  "scratchPg = usesPG" => [:pg],
  "jpg = epg + JPG + UPGRADE" => [],
  "mysql = sqlite" => [:sqlite, :mysql],
  "# mysql" => [],
  "  # mysql" => [],
  "limit = 64 # mysql" => [],
  "limit = 'a' # mysql" => [],
  %(name = "x" # mysql) => [],
  %(quote = '"' # mysql) => [],
  %(name = "x # mysql") => [:mysql],
  %(name = "x) + "\n" + %( # mysql") => [:mysql],
  %(name = "\#{mysql}") => [:mysql],
  "\#{mysql}" => [:mysql],
  "<<-SQL\n  # mysql\n  SQL" => [:mysql],
  "<<-SQL\n  x\n  SQL\n# mysql" => [],
  "%w[x # mysql]" => [:mysql],
}.each do |line, expected|
  assert(select.call("src/grant/new.cr", line).sort == expected.sort, "words in: #{line}")
  assert(select.call("spec/grant/new_spec.cr", line).sort == expected.sort, "words in a spec: #{line}")
  # The file gained these words, and the file lost them.
  ["", line].permutation.each { |sides| assert(select.call("src/grant/new.cr", *sides).sort == expected.sort, "sides of: #{line}") }
  assert(select.call("docs/new.md", line).empty?, "only src and spec")
end

# A file that asks what the database can do has an answer for each one.
["adapter.supports_insert_returning?", "in dialect", "Dialect", "conn.database_version", "server_version", "if adapter.mysql?",
 "in .sqlite?", "x.postgres?", "x.pg?", "DbType.new(1)", "abstract class Grant::Adapter::Base"].each do |line|
  assert(select.call("src/grant/new.cr", line).sort == all.sort, "asks: #{line}")
  assert(select.call("src/grant/new.cr", "# #{line}").empty?, "a comment asks nothing: #{line}")
  own = %w[sqlite postgres pg].find { |name| line.include?(".#{name}?") }
  assert(select.call("src/adapter/mysql.cr", line).sort == ([:mysql] | CIMatrix.named(own.to_s)).sort, "own adapter: #{line}")
end

# The words of a path, the places all databases share, and the other suites.
{
  [:sqlite, :mysql, :pg] => %w[
    src/adapter/base.cr src/adapter/error_translator.cr src/adapter/placeholder_scanner.cr src/adapter/pool_support.cr
    src/adapter/registry.cr src/adapter/server_version.cr spec/adapter/adapter_matrix_doc_spec.cr
    spec/adapter/adapters_spec.cr spec/adapter/capabilities_spec.cr spec/adapter/placeholder_rewrite_spec.cr
    spec/adapter/test_helpers_spec.cr src/grant/query/assemblers/base.cr src/grant/adapter/schema.cr
    src/grant/columns.cr src/grant/type.cr src/grant/result.cr src/grant/aggregations.cr src/grant/sanitization.cr
    src/grant/schema/column_info.cr src/grant/schema/table_definition_constraints.cr src/grant/decimal128.cr
    src/grant/serializers/jsonb.cr src/grant/converters.cr spec/spec_helper.cr spec/spec_models.cr spec/support/real_sqlite_shards.cr
  ] + Dir["src/grant/query/assembler/*.cr"] + Dir["spec/mocks/*.cr"],
  [:mysql] => %w[
    spec/grant/schema/w6b_mysql_live_spec.cr spec/grant/schema/w6b_advisory_lock_mysql_spec.cr
    src/grant/query/assemblers/mysql.cr src/adapter/mysql_test_helpers.cr spec/adapter/mysql_spec.cr
    scripts/mysql-auth-test.sh
  ],
  [:pg] => %w[
    spec/grant/sharding/w6_pg_shards_integration_spec.cr spec/grant/types/w6b_pg_array_helpers_spec.cr
    src/grant/query/assemblers/pg.cr src/adapter/pg.cr spec/adapter/pg_placeholder_spec.cr src/grant/drivers/pg/pg.cr
    src/grant/drivers/pg/LICENSE spec/grant/drivers/pg/upstream/pg/connection_spec.cr
    spec/grant/converters/pg_numeric_spec.cr scripts/pg-tls-test-servers.sh
  ],
  [:sqlite] => %w[
    spec/grant/schema/w6b_add_timestamps_sqlite_spec.cr spec/grant/schema/w6b_change_column_default_sqlite_spec.cr
    spec/grant/perf/w6_sqlite_time_parse_spec.cr src/grant/query/assemblers/sqlite.cr src/grant/sqlite_engine.cr
    src/grant/sqlite_version_check.cr src/grant/regex/sqlite_regexp_function.cr src/adapter/sqlite.cr
    spec/adapter/sqlite_pragmas_spec.cr src/grant/drivers/sqlite3/sqlite3.cr
    spec/grant/drivers/sqlite3/upstream/connection_spec.cr
  ] + Dir["spec/support/sqlite_engine/*.cr"].first(1),
  [:minimum] => %w[scripts/crystal-floor.sh],
  [:coverage] => %w[.coverage-floor scripts/coverage.sh scripts/coverage-groups.sh],
  CIMatrix::ALL => %w[
    .github/workflows/spec.yml .github/workflows/coverage.yml scripts/spec-groups.sh scripts/ci_matrix.rb
    scripts/ci_required_jobs.rb scripts/ci_spec_program.rb scripts/main_red.rb scripts/main_repair.rb scripts/main_repair_test.rb
  ],
  [] => %w[README.md docs/RELEASING.md src/grant/phase4_roadmap.md src/grant/sqlite_engine/pager.cr],
}.each do |expected, paths|
  assert(paths.any?, "no example for #{expected}")
  paths.each do |path|
    assert(File.file?(path), "fixture path missing: #{path}")
    assert(select.call(path, "").sort == expected.sort, "path: #{path}")
  end
end
assert(CIMatrix.for_files("src/adapter/sqlite.cr" => [""], "spec/adapter/mysql_spec.cr" => [""]).sort == %i[mysql sqlite], "two paths")
assert(CIMatrix.for_files({}).empty?, "no path")
assert(select.call("src/grant/sqlite_engine/pager.cr", "SQLite and MySQL").sort == %i[mysql], "another database in the engine")

# Every tracked file, against a matcher that shares no code with the rule: a
# database in the path, or in a line before its first comment sign, runs.
walk = {
  sqlite: %w[sqlite], mysql: %w[mysql mariadb innodb], pg: %w[postgres psql pgsql libpq]
}
names = lambda do |text|
  found = walk.select { |_, words| words.any? { |word| text.downcase.include?(word) } }.keys
  text.match?(/(?:\b|_|\d)pg|[a-z]Pg/) || text.match?(/(?:\b|_|\d)P[Gg]|[a-z]PG/) ? found | [:pg] : found
end
exceptions = {
  "src/grant/sqlite_engine/" => "sqlite-engine-spec always runs the whole suite on this engine",
  "src/grant/phase4_roadmap.md" => "a document, compiled into nothing"
}
used = []
checked = 0
tracked, err, status = Open3.capture3("git", "ls-files", "-z", "--", "src", "spec")
assert(status.success? && !tracked.empty?, "missing tracked paths: #{err}")
tracked.split("\0").each do |path|
  text = File.binread(path).force_encoding("UTF-8").scrub
  expected = names.call(path) | names.call(text.lines.map { |line| line.sub(/(?:\A|\s)#(?!\{).*/m, "") }.join("\n"))
  missed = expected - select.call(path, text)
  checked += 1 if expected.any?
  next if missed.empty?
  reason = exceptions.keys.find { |place| path.start_with?(place) }
  assert(reason, "#{path} names #{missed.join(' and ')} and runs no such suite")
  assert(missed == [:sqlite], "only SQLite is left out of #{path}") if reason == "src/grant/sqlite_engine/"
  used |= [reason]
end
assert(checked > 800, "the walk found only #{checked} files")
assert(used.sort == exceptions.keys.sort, "an exception that no file needs: #{exceptions.keys - used}")
puts "Checked #{checked} tracked files that name a database"

# Two real driver changes: the pin alone, and the pin with a spec for all three.
{ "2306a344a61f94fde408fae97d1d606609b12672" => [:mysql], "28781af6a5c980a2389cab02e489187a1c95f0e5" => all }.each do |commit, expected|
  before = CIMatrix.git("rev-parse", "#{commit}^").strip
  assert(CIMatrix.choose("pull_request", before, commit).sort == expected.sort, "driver change #{commit}")
end

Dir.mktmpdir do |path|
  Dir.chdir(path) do
    git = lambda do |*args|
      out, err, ok = Open3.capture3("git", "-c", "user.name=AgentC", "-c", "user.email=agent_c@agentc.consulting", *args)
      raise err unless ok.success?
      out.strip
    end
    # Commits *files* on top of *parent*; nil deletes one.
    commit = lambda do |parent, files|
      git.call("checkout", "-q", "--detach", parent) if parent
      files.each do |name, text|
        FileUtils.mkdir_p(File.dirname(name))
        text ? File.write(name, text) : File.delete(name)
      end
      git.call("add", "-A")
      git.call("commit", "-qm", "change", "--allow-empty")
      git.call("rev-parse", "HEAD")
    end
    shard = <<~YAML
      name: grant
      version: 0.1.0
      crystal: '>= 1.19.0'
      dependencies:
        db: {github: a/db, version: 1.0.0}
        beryl: {github: a/beryl, version: 1.0.0}
        mica: {github: a/mica, version: 1.0.0}
        other: {github: a/other, version: 1.0.0}
      development_dependencies:
        mysql: {github: a/mysql, version: 1.0.0}
    YAML
    lock = "version: 2.0\nshards:\n  mysql: {version: 1.0.0}\n  other: {version: 1.0.0}\n"
    git.call("init", "-q")
    base = commit.call(nil, "shard.yml" => shard, "shard.lock" => lock, "spec/mysql_spec.cr" => "# example\n",
                            "src/a.cr" => "MYSQL = 1\nB = 2\n", "src/b.cr" => "B = 2\n")
    bump = ->(text, name) { text.sub(/(#{name}:.*version: )1/, '\12') }
    [
      [{}, []],
      [{ "src/b.cr" => "B = 3\n" }, []],
      [{ "src/a.cr" => "B = 2\n" }, [:mysql]],
      [{ "src/a.cr" => nil }, [:mysql]],
      [{ "src/a.cr" => nil, "src/c.cr" => "MYSQL = 1\nB = 2\n" }, [:mysql]],
      [{ "src/c.cr" => "PG::Connection\n" }, [:pg]],
      [{ "src/ü b.cr" => "PG::Connection\n" }, [:pg]],
      [{ "spec/mysql_spec.cr" => nil, "spec/pg_spec.cr" => "# example\n", "shard.yml" => shard.sub("1.19", "1.20") }, [:minimum, :mysql, :pg]],
      [{ "shard.yml" => bump.call(shard, "mysql") }, [:mysql]],
      [{ "shard.lock" => bump.call(lock, "mysql") }, [:mysql]],
      [{ "shard.yml" => bump.call(shard, "db") }, all],
      [{ "shard.yml" => bump.call(shard, "beryl") }, all],
      [{ "shard.yml" => bump.call(shard, "mica") }, all],
      [{ "shard.yml" => bump.call(shard, "other"), "shard.lock" => bump.call(lock, "other") }, []],
      [{ "shard.yml" => "# mysql\n#{shard}".sub("0.1.0", "0.1.1") }, []],
      [{ "shard.yml" => shard.lines[0..-2].join }, [:mysql]],
      [{ "shard.lock" => nil }, [:mysql]],
      [{ "shard.yml" => shard.sub(/^crystal.*\n/, "") }, [:minimum]],
      [{ "shard.yml" => nil }, [:minimum] + all],
    ].each do |files, expected|
      head = commit.call(base, files)
      assert(CIMatrix.choose("pull_request", base, head).sort == expected.sort, "selection for #{files}")
    end
    # No constraint on either side is a missing floor, not an equal one.
    bare = commit.call(base, "shard.yml" => "name: grant\n")
    assert(CIMatrix.choose("pull_request", bare, commit.call(bare, "shard.yml" => "name: other\n")) == [:minimum], "missing floor")
    # The base moved on after the branch: its own changes are not the branch's.
    head = commit.call(base, "src/b.cr" => "B = 3\n")
    moved = commit.call(base, "src/pg.cr" => "PG = 1\n")
    assert(CIMatrix.choose("pull_request", moved, head).empty?, "a base that moved on")
    ["push", "workflow_dispatch", "schedule", ""].each do |event|
      assert(CIMatrix.choose(event, "", "") == CIMatrix::ALL, "full #{event}")
    end
    run = lambda do |a, b|
      Open3.capture3({ "EVENT_NAME" => "pull_request", "BASE_SHA" => a, "HEAD_SHA" => b }, RbConfig.ruby, selector)
    end
    out, err, status = run.call(base, head)
    assert(status.success? && out == CIMatrix::ALL.map { |name| "#{name}=false\n" }.join && err.include?("none"), "40 characters")
    git.call("checkout", "-q", "--orphan", "unrelated")
    unrelated = commit.call(nil, "src/b.cr" => "B = 4\n")
    broken = commit.call(base, "shard.yml" => "name: [\n")
    # Git alone would accept these two: a tag may have a name of 41 digits.
    ["#{base}0", "#{head}0"].each_with_index { |name, index| git.call("tag", name, [base, head][index]) }
    [[head, head], ["", head], [base, ""], [base, "0" * 40], ["HEAD", head], [base[0, 39], head], ["#{base}0", head],
     [base, head[0, 39]], [base, "#{head}0"], [base, unrelated], [base, broken]].each do |a, b|
      out, err, status = run.call(a, b)
      assert(status.exitstatus == 2 && out.empty? && err.strip == "cannot compare pull request revisions", "revisions #{a} #{b}")
    end
  end
end

assert(select.call("src/grant/converters.cr","struct PgNumeric").sort == all.sort, "Shared converters")
assert(select.call("src/grant/converters_other.cr","struct PgNumeric") == [:pg], "neighboring converter")
selection = spec.fetch("selection")
entry = selection.fetch("steps").find { |step| step["id"] == "select" }
assert(entry["env"] == {
  "EVENT_NAME"=>'${{ github.event_name }}',
  "BASE_SHA"=>'${{ github.event.pull_request.base.sha }}',
  "HEAD_SHA"=>'${{ github.event.pull_request.head.sha }}'
}, "Revision wiring")
assert(entry["run"] == 'ruby scripts/ci_matrix.rb >> "$GITHUB_OUTPUT"', "selection entry")
assert(selection["outputs"] == {
  "sqlite"=>'${{ steps.select.outputs.sqlite }}', "mysql"=>'${{ steps.select.outputs.mysql }}',
  "pg"=>'${{ steps.select.outputs.pg }}', "minimum"=>'${{ steps.select.outputs.minimum }}',
  "coverage"=>'${{ steps.select.outputs.coverage }}'
}, "five selection outputs")

mysql = spec.fetch("mysql-spec")
image = "mysql:8.4.13@sha256:8c233bad33d520a7aae1c1e619c3a9775f4a1ba2d463d692fada04ec7f40be00"
{"mysql84-primary"=>"3308:3306","mysql84-replica"=>"3309:3306"}.each do |key,ports|
  service = mysql.fetch("services").fetch(key)
  assert(service["image"] == "${{ needs.selection.outputs.mysql == 'true' && '#{image}' || '' }}", "Older servers #{key} image")
  assert(service["ports"] == [ports], "older #{key} address")
end
reuse = mysql.fetch("steps").find { |step| step.dig("env","SPEC_GROUP_PROGRAM") == "reuse" }.fetch("env")
assert(reuse["MYSQL_DATABASE_URL"] == "mysql://grant:password@127.0.0.1:3308/grant_db?ssl-mode=required", "older MySQL primary")
assert(reuse["MYSQL_REPLICA_URL"] == "mysql://grant:password@127.0.0.1:3309/grant_replica_db?ssl-mode=required", "older MySQL replica")
pg = spec.fetch("psql-spec").fetch("steps")
image = "postgres:17.12@sha256:87c8b42f423b45d5247e6aa8fdb2e7762fec164c68a50fe3eb07e7bfcaf4dbcf"
tools = pg.find { |step| step["name"] == "Use the older server's pg_dump and psql" }
servers = pg.find { |step| step["name"] == "Start the older TLS servers" }
assert([tools,servers].all? { |step| step["if"] == "needs.selection.outputs.pg == 'true'" }, "older PG selection")
assert(tools.dig("env","PG_IMAGE") == image, "older PG client image")
assert(servers["run"] == %Q(scripts/pg-tls-test-servers.sh "#{image}" "$RUNNER_TEMP/pg17-tls" >> "$GITHUB_ENV"), "older PG server image")
helper = File.read(File.join(__dir__, "pg-tls-test-servers.sh"))
["localhost:5432/grant_db","localhost:5433/grant_replica_db","GRANT_PG_TLS_PORT=5433","GRANT_PG_TLS12_PORT=5434"].each do |address|
  assert(helper.include?(address), "older PG address #{address}")
end

links = spec.fetch("link-checks")
%w[gmp zlib sqlite3 pcre2].each do |name|
  check = links["steps"].find { |s| s["run"] == "ruby scripts/check_#{name}_linkage.rb" }
  assert(check && !check["if"] && !links["if"], "always check #{name}")
end
%w[formatting lint windows-type-check preview-mt-health-spec windows-engine below-minimum sqlite-engine-spec mysql-spec psql-spec].each do |name|
  assert(!spec.fetch(name).key?("if"), "always run #{name}")
end
%w[sqlite-engine-spec sqlite-spec mysql-spec psql-spec].each do |name|
  assert(spec.fetch(name).dig("strategy","matrix","shard") == (1..6).to_a, "six shares #{name}")
end
assert(spec.fetch("sqlite-engine-spec")["steps"].any? { |s| s["run"].to_s.include?("spec-groups.sh") && s["run"].end_with?("/6 sqlite") && s.dig("env","GRANT_SQLITE_ENGINE") == "grant" }, "the whole suite on Grant's engine")
assert(spec.fetch("sqlite-spec").fetch("if").include?("outputs.sqlite"), "C SQLite selection")
# The limit of every step that runs a slice; nil for a step without one.
slice_limits = ->(job) { job["steps"].select { |s| s["run"].to_s.include?("spec-groups.sh") }.map { |s| s["timeout-minutes"] } }
%w[sqlite-engine-spec sqlite-spec minimum-crystal].each do |name|
  job = name == "minimum-crystal" ? jobs.call(name).fetch(name) : spec.fetch(name)
  assert(job["timeout-minutes"] == 45, "job budget #{name}")
  assert(slice_limits.call(job) == [40], "suite budget #{name}")
end
%w[mysql pg].each do |db|
  job = spec.fetch(db=="mysql" ? "mysql-spec" : "psql-spec")
  list = job.fetch("steps")
  assert(job["timeout-minutes"] == "${{ needs.selection.outputs.#{db} == 'true' && 85 || 45 }}", "job budget #{db}")
  assert(slice_limits.call(job) == [40,40], "two suite budgets #{db}")
  assert(list.any? { |s| s.dig("env","SPEC_GROUP_PROGRAM") == "reuse" && s["if"].to_s.include?("outputs.#{db}") }, "reuse #{db}")
end
assert(spec.fetch("minimum-crystal").dig("with","full").include?("outputs.minimum"), "floor selection")
floor = jobs.call("minimum-crystal").fetch("type-check")
assert(floor.dig("strategy","matrix","adapter") == %w[sqlite mysql pg], "all databases")
assert(floor["timeout-minutes"] == 90, "type-check budget")
assert(floor.fetch("steps").any? { |s| s["run"].to_s.include?("spec-groups.sh") && s["run"].include?("matrix.adapter") && s.dig("env","SPEC_GROUP_PROGRAM") == "check" }, "check each adapter")
assert(spec.fetch("coverage").fetch("if").include?("outputs.coverage"), "coverage selection")
assert(jobs.call("coverage").fetch("coverage")["timeout-minutes"] == 10, "coverage merge budget")
assert(jobs.call("coverage").fetch("scripts")["timeout-minutes"] == 12, "coverage scripts budget")
assert(jobs.call("release").fetch("full-matrix").fetch("uses") == "./.github/workflows/spec.yml", "tagged matrix")
assert(jobs.call("release").fetch("release-metadata").fetch("needs").include?("full-matrix"), "release needs verified result")
assert(spec.values.none? { |v| v.dig("permissions","issues") == "write" }, "read-only spec jobs")
assert(jobs.call("main-red").select { |_,v| v.dig("permissions","issues") == "write" }.keys == ["report-main"], "one reporter")
puts "Grant matrix, release and link checks passed"
