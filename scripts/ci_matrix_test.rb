# frozen_string_literal: true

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

[
  [[], []],
  [%w[README.md src/grant/base.cr], []],
  [%w[src/adapter/base.cr], [:sqlite, :mysql, :pg]],
  [%w[src/adapter/error_translator.cr], [:sqlite, :mysql, :pg]],
  [%w[src/adapter/placeholder_scanner.cr], [:sqlite, :mysql, :pg]],
  [%w[src/adapter/pool_support.cr], [:sqlite, :mysql, :pg]],
  [%w[src/adapter/registry.cr], [:sqlite, :mysql, :pg]],
  [%w[src/adapter/server_version.cr], [:sqlite, :mysql, :pg]],
  [%w[spec/adapter/base_spec.cr], [:sqlite, :mysql, :pg]],
  [%w[spec/adapter/error_translator_spec.cr], [:sqlite, :mysql, :pg]],
  [%w[spec/adapter/placeholder_scanner_spec.cr], [:sqlite, :mysql, :pg]],
  [%w[spec/adapter/pool_support_spec.cr], [:sqlite, :mysql, :pg]],
  [%w[spec/adapter/registry_spec.cr], [:sqlite, :mysql, :pg]],
  [%w[spec/adapter/server_version_spec.cr], [:sqlite, :mysql, :pg]],
  [%w[src/grant/query/assemblers/mysql.cr], [:mysql]],
  [%w[src/grant/query/assemblers/pg.cr], [:pg]],
  [%w[src/grant/query/assemblers/sqlite.cr], [:sqlite]],
  [%w[src/grant/query/assemblers/base.cr], []],
  [%w[src/grant/sqlite_engine.cr], [:sqlite]],
  [%w[src/grant/sqlite_version_check.cr], [:sqlite]],
  [%w[src/grant/regex/sqlite_regexp_function.cr], [:sqlite]],
  [%w[src/adapter/sqlite.cr], [:sqlite]],
  [%w[spec/adapter/sqlite_pragmas_spec.cr], [:sqlite]],
  [%w[src/grant/drivers/sqlite3/open.cr], [:sqlite]],
  [%w[spec/grant/drivers/sqlite3/upstream/a_spec.cr], [:sqlite]],
  [%w[src/grant/drivers/sqlite30/a.cr], []],
  [%w[src/adapter/pg.cr], [:pg]],
  [%w[spec/adapter/pg_placeholder_spec.cr], [:pg]],
  [%w[src/grant/drivers/pg/pg.cr], [:pg]],
  [%w[spec/grant/drivers/pg/upstream/pg/a_spec.cr], [:pg]],
  [%w[spec/grant/converters/pg_numeric_spec.cr], [:pg]],
  [%w[src/adapter/mysql_test_helpers.cr], [:mysql]],
  [%w[spec/adapter/mysql_spec.cr], [:mysql]],
  [%w[spec/grant/drivers/mysql/a_spec.cr], [:mysql]],
  [%w[src/adapter/sqlite.cr spec/adapter/mysql_spec.cr], [:mysql, :sqlite]],
  [%w[scripts/crystal-floor.sh], [:minimum]],
  [%w[.coverage-floor], [:coverage]],
  [%w[.github/workflows/spec.yml], CIMatrix::ALL],
  [%w[scripts/spec-groups.sh], CIMatrix::ALL],
].each do |paths, expected|
  assert(CIMatrix.for_paths(paths).sort == expected.sort, "selection for #{paths}")
end

Dir.mktmpdir do |path|
  Dir.chdir(path) do
    git = lambda do |*args|
      out, err, ok = Open3.capture3("git", "-c", "user.name=AgentC", "-c", "user.email=agent_c@agentc.consulting", *args)
      raise err unless ok.success?
      out.strip
    end
    git.call("init", "-q")
    Dir.mkdir("spec")
    File.write("shard.yml", "crystal: '>= 1.19.0'\n")
    File.write("spec/mysql_spec.cr", "# example\n")
    git.call("add", ".")
    git.call("commit", "-qm", "base")
    base = git.call("rev-parse", "HEAD")
    git.call("mv", "spec/mysql_spec.cr", "spec/pg_spec.cr")
    File.write("shard.yml", "crystal: '>= 1.20.0'\n")
    git.call("commit", "-qam", "rename and move the floor")
    head = git.call("rev-parse", "HEAD")
    assert(CIMatrix.choose("pull_request", base, head).sort == [:minimum, :mysql, :pg], "rename and floor")
    assert(CIMatrix.choose("pull_request", head, head).empty?, "empty change")
    ["push", "workflow_dispatch", "schedule", ""].each do |event|
      assert(CIMatrix.choose(event, "", "") == CIMatrix::ALL, "full #{event}")
    end
    [["",head], [base,""], [base,"0"*40], ["HEAD",head]].each do |a,b|
      env = {"EVENT_NAME"=>"pull_request", "BASE_SHA"=>a, "HEAD_SHA"=>b}
      out, err, status = Open3.capture3(env, RbConfig.ruby, selector)
      assert(status.exitstatus == 2 && out.empty? && err.strip == "cannot compare pull request revisions", "bad revisions")
    end
  end
end

links = spec.fetch("link-checks")
%w[gmp zlib sqlite3 pcre2].each do |name|
  check = links["steps"].find { |s| s["run"] == "ruby scripts/check_#{name}_linkage.rb" }
  assert(check && !check["if"] && !links["if"], "always check #{name}")
end
%w[formatting lint windows-type-check windows-engine below-minimum sqlite-engine-spec mysql-spec psql-spec].each do |name|
  assert(!spec.fetch(name).key?("if"), "always run #{name}")
end
%w[sqlite-engine-spec sqlite-spec mysql-spec psql-spec].each do |name|
  assert(spec.fetch(name).dig("strategy","matrix","shard") == (1..6).to_a, "six shares #{name}")
end
assert(spec.fetch("sqlite-spec").fetch("if").include?("outputs.sqlite"), "C SQLite selection")
%w[mysql pg].each do |db|
  list = spec.fetch(db=="mysql" ? "mysql-spec" : "psql-spec").fetch("steps")
  assert(list.any? { |s| s.dig("env","SPEC_GROUP_PROGRAM") == "reuse" && s["if"].to_s.include?("outputs.#{db}") }, "reuse #{db}")
end
assert(spec.fetch("minimum-crystal").dig("with","full").include?("outputs.minimum"), "floor selection")
floor = jobs.call("minimum-crystal").fetch("type-check")
assert(floor.dig("strategy","matrix","adapter") == %w[sqlite mysql pg], "all databases")
assert(floor.fetch("steps").any? { |s| s["run"].to_s.include?("spec-groups.sh") && s["run"].include?("matrix.adapter") && s.dig("env","SPEC_GROUP_PROGRAM") == "check" }, "check each adapter")
assert(spec.fetch("coverage").fetch("if").include?("outputs.coverage"), "coverage selection")
assert(jobs.call("release").fetch("full-matrix").fetch("uses") == "./.github/workflows/spec.yml", "tagged matrix")
assert(jobs.call("release").fetch("release-metadata").fetch("needs").include?("full-matrix"), "release needs verified result")
assert(spec.values.none? { |v| v.dig("permissions","issues") == "write" }, "read-only spec jobs")
assert(jobs.call("main-red").select { |_,v| v.dig("permissions","issues") == "write" }.keys == ["report-main"], "one reporter")
puts "Grant matrix, release and link checks passed"
