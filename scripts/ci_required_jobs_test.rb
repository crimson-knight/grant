# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"
require "yaml"
require_relative "ci_required_jobs"

def check(condition, why)
  raise why unless condition
end
def successful(name)
  {"name"=>name,"status"=>"completed","conclusion"=>"success"}
end
def green(selected)
  RequiredJobs.expected(selected, false).map do |name, steps|
    successful(name).merge("steps"=>steps.map { |step| successful(step) })
  end
end

full = CIMatrix::ALL.map { |key| [key.to_s, "true"] }.to_h
portable = full.transform_values { "false" }
[full, portable, portable.merge("pg"=>"true"), portable.merge("mysql"=>"true")].each do |chosen|
  rows = green(chosen)
  check(RequiredJobs.gaps(chosen, false, rows).empty?, "selected complete")
  rows.each do |row|
    name = row.fetch("name")
    check(RequiredJobs.gaps(chosen, false, rows-[row]).include?("#{name}: missing"), name)
    check(RequiredJobs.gaps(chosen, false, rows+[row]).include?("#{name}: ambiguous"), name)
    %w[skipped cancelled failure].each do |bad|
      row["conclusion"] = bad
      check(RequiredJobs.gaps(chosen, false, rows).include?("#{name}: #{bad}"), name)
      row["conclusion"] = "success"
    end
    row["status"] = "queued"
    check(RequiredJobs.gaps(chosen, false, rows).include?("#{name}: queued"), name)
    row["status"] = "completed"
    row["steps"].each do |step|
      step["conclusion"]="skipped"
      check(RequiredJobs.gaps(chosen,false,rows).include?("#{name} / #{step['name']}: skipped"), "skipped step")
      step["conclusion"]="success"
    end
    check(RequiredJobs.gaps(chosen,false,rows).empty?, "restored #{name}")
  end
end

skipped = successful("sqlite-spec (1.21.0, 1/6)").merge("conclusion"=>"skipped")
below = successful("below-minimum").merge("conclusion"=>"failure")
check(RequiredJobs.gaps(full,true,green(full)+[below]).empty?, "below-minimum is informational")
check(RequiredJobs.gaps(portable,false,green(portable)+[skipped]).empty?, "unselected skip")
tagged = green(full).each { |r| r["name"] = "full-matrix / #{r['name']}" }
check(RequiredJobs.gaps(full,true,tagged).empty?, "nested release")
full.each_key do |key|
  [nil, "false", "True", ""].each do |value|
    begin
      RequiredJobs.gaps(full.merge(key=>value),true,tagged)
      raise "accepted invalid #{key}"
    rescue ArgumentError => e
      check(e.message.include?(key), "expected selection reason")
    end
  end
end

# A second list, read from the workflow files: every job a selection starts,
# with each of its steps that runs a suite, a link check or a coverage share.
workflow = ->(file) { YAML.safe_load(File.read(".github/workflows/#{file}"), aliases: true).fetch("jobs") }
suite_step = %r{scripts/(?:spec-groups\.sh|coverage\.sh|check_\w+_linkage\.rb)}
listed = lambda do |file, known|
  # Every expression these names and conditions use; another kind raises here.
  term = lambda do |text|
    choice = text.match(/\A(\S+) == 'true'(?: && '(.*)' \|\| '(.*)')?\z/)
    next known.fetch(text) unless choice
    chosen = known.fetch(choice[1]) == "true"
    choice[2] ? choice[chosen ? 2 : 3] : chosen
  end
  runs = ->(part) { part["if"].nil? || part["if"].start_with?("always()", "${{ !cancelled()") || term.call(part["if"]) }
  workflow.call(file).flat_map do |key, job|
    next [] if %w[matrix-proof below-minimum].include?(key) || !runs.call(job)
    if job["uses"]
      input = job.dig("with", "full")
      inner = known.merge("inputs.full" => input && term.call(input[/\A\$\{\{ (.*) \}\}\z/, 1]))
      next listed.call(File.basename(job["uses"]), inner).map { |name, steps| ["#{key} / #{name}", steps] }
    end
    axes = job.dig("strategy", "matrix") || {}
    axes.values.reduce([[]]) { |rows, values| rows.product(values).map { |row, value| [*row, value] } }.map do |row|
      known = known.merge(axes.keys.zip(row).map { |axis, value| ["matrix.#{axis}", value.to_s] }.to_h,
                          "strategy.job-total" => axes.values.map(&:size).reduce(1, :*).to_s)
      name = (job["name"] || key).gsub(/\$\{\{ (.*?) \}\}/) { term.call($1) }
      [name, job.fetch("steps").select { |step| step["run"].to_s.match?(suite_step) && runs.call(step) }.map { |step| step.fetch("name") }]
    end
  end
end
singles = full.keys.map { |key| portable.merge(key => "true") }
[full, portable, *singles].each do |chosen|
  known = chosen.map { |key, value| ["needs.selection.outputs.#{key}", value] }.to_h
  real = listed.call("spec.yml", known)
  wanted = RequiredJobs.expected(chosen, false)
  check(real.size == real.to_h.size, "one name per job")
  check(real.to_h.keys.sort == wanted.keys.sort, "jobs of the workflow files: #{(real.to_h.keys - wanted.keys) + (wanted.keys - real.to_h.keys)}")
  real.each { |name, steps| check(steps.sort == wanted[name].sort, "steps of #{name}: #{steps} and #{wanted[name]}") }
end

# The gate as the workflow starts it, with a stand-in for gh.
Dir.mktmpdir do |dir|
  File.write("#{dir}/gh", %(#!/bin/sh\necho "$@" > "$GH_CALL"\ncat "$GH_ROWS"\nexit "$GH_STATUS"\n))
  File.chmod(0o755, "#{dir}/gh")
  gate_run = lambda do |rows, selection, event: "pull_request", status: 0|
    File.write("#{dir}/rows", rows.map { |row| "#{JSON.generate(row)}\n" }.join)
    File.write("#{dir}/output", "")
    out, err, result = Open3.capture3(
      { "PATH" => "#{dir}:#{ENV['PATH']}", "GH_ROWS" => "#{dir}/rows", "GH_CALL" => "#{dir}/call", "GH_STATUS" => status.to_s,
        "SELECTION" => JSON.generate(selection), "GITHUB_EVENT_NAME" => event, "GITHUB_REPOSITORY" => "o/r",
        "GITHUB_RUN_ID" => "7", "GITHUB_OUTPUT" => "#{dir}/output" },
      RbConfig.ruby, "scripts/ci_required_jobs.rb")
    [result.exitstatus, File.read("#{dir}/output"), out + err]
  end
  { "pull_request" => [full, portable], "push" => [full], "schedule" => [full] }.each do |event, choices|
    choices.each do |chosen|
      code, output, text = gate_run.call(green(chosen), chosen, event: event)
      check(code == 0 && output == "verified=true\n", "green #{event}: #{text}")
    end
  end
  check(File.read("#{dir}/call").include?("--paginate repos/o/r/actions/runs/7/jobs?filter=latest&per_page=100"), "reads this run's jobs")
  failed = green(full)
  failed.find { |row| row["name"] == "windows-engine" }["conclusion"] = "failure"
  unread = "cannot read this workflow's jobs"
  [
    [failed, full, {}, "windows-engine: failure"],
    [[], full, {}, "windows-engine: missing"],
    [green(full), full, { status: 1 }, unread],
    [green(full), full.merge("pg" => "false"), { event: "push" }, "full run omitted pg"],
    [green(portable), portable, { event: "workflow_dispatch" }, "full run omitted"],
    [green(full), {}, {}, "invalid selection for sqlite"],
  ].each do |rows, selection, how, reason|
    code, output, text = gate_run.call(rows, selection, **how)
    check(code == 1 && output.empty? && text.include?(reason) && !text.include?("passed"), "refused: #{reason}, got #{code} #{text}")
  end
end

spec = YAML.safe_load(File.read(".github/workflows/spec.yml"),aliases:true).fetch("jobs")
gate = spec.fetch("matrix-proof")
check(spec.fetch("below-minimum")["continue-on-error"] == true, "informational floor probe")
check(gate["name"] == RequiredJobs::SUMMARY, "named summary")
merger = YAML.safe_load(File.read(".github/workflows/coverage.yml"),aliases:true).fetch("jobs").fetch("coverage")
[gate,merger].each do |job|
  check(job["if"] == "always() && (github.event_name != 'pull_request' || !cancelled())", "cancel superseded PR, keep full runs")
end
check(merger["steps"].first["if"].include?("contains(needs.*.result, 'cancelled')") &&
      merger["steps"].first["run"] == "exit 1", "one canceled dependency fails a live coverage job")
check(gate["needs"].sort == (spec.keys-%w[matrix-proof below-minimum]).sort, "dependency list")
release = YAML.safe_load(File.read(".github/workflows/release.yml"),aliases:true).fetch("jobs")
meta = release.fetch("release-metadata")
check(meta["if"]=="always()", "release observes skipped calls")
probe = meta.fetch("steps").first.fetch("run")
[["success","true",true],["success","",false],["success","false",false],["cancelled","true",false],
 ["failure","true",false],["skipped","",false]].each do |state,proof,ok|
  _,_,status=Open3.capture3({"RESULT"=>state,"VERIFIED"=>proof},"bash","-e","-c",probe)
  check(status.success? == ok,"release #{state} #{proof}")
end
puts "Required matrix: selected jobs and steps, missing evidence and release cases passed"
