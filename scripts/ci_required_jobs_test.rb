# frozen_string_literal: true

require "yaml"
require "open3"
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
