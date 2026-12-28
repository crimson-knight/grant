# frozen_string_literal: true

require_relative "main_repair"
require "tmpdir"
require "yaml"
require "stringio"

def assert(value, label)
  raise label unless value
end

def rejected(label)
  yield
  raise "expected refusal: #{label}"
rescue MainRepair::Unreadable => e
  assert(e.message == label, "wrong reason: #{e.message}")
end

# Stand in at the API boundary. Keep real paths, pagination, JSON shapes
# and the last status per commit so consecutive events see earlier writes.
class Service < MainRepair::GitHub
  REPAIR = "a"*40
  OTHER = "b"*40
  attr_accessor :heads, :issues, :checks, :broken, :failed_write
  attr_reader :states, :writes, :reads

  def initialize
    @issues = [[],[{"number"=>8,"pull_request"=>{}}]]
    @heads = [[REPAIR,references(42)], [OTHER,references(99)]]
    @checks = [{"total_count"=>1,"check_runs"=>[check_record]}]
    @states, @writes, @reads = {}, [], []
  end

  def references(*numbers)
    {"totalCount"=>numbers.size,"nodes"=>numbers.map { |n| {"number"=>n,"repository"=>{"nameWithOwner"=>"crimson-knight/grant"}} }}
  end

  def check_record
    {"name"=>"Required test matrix","head_sha"=>REPAIR,"status"=>"completed","conclusion"=>"success",
     "app"=>{"slug"=>"github-actions"}}
  end

  def red
    @issues = [[],[{"number"=>42}]]
  end

  def request(*args)
    if args[0]=="--method"
      method, path = args.values_at(1,2)
      assert(method=="POST" && path.match?(%r{\Arepos/crimson-knight/grant/statuses/[a-f0-9]{40}\z}),"commit status only")
      sha=path.split("/").last
      raise MainRepair::Unreadable if sha==failed_write
      params = args.drop(3).each_slice(2).map { |flag,t| raise flag unless flag=="-f"; t.split("=",2) }.to_h
      assert(params.fetch("context")=="Main branch repair","status name")
      states[sha]={"state"=>params.fetch("state").upcase,"description"=>params.fetch("description")}
      writes << [sha,states[sha]]
      return {}
    end
    assert(args.last(2)==%w[--paginate --slurp],"all pages")
    case args.first
    when "graphql"
      assert(args[1]=="-f" && args[2].include?('baseRefName:"main"') && args[2].include?("states:OPEN") &&
             args[2].include?("excludeUserLinked:true") && args[2].include?('context(name:"Main branch repair")') &&
             args[2].include?('after:$endCursor') && args[2].include?("pageInfo { hasNextPage endCursor }"),"open main PRs and closing references")
      heads.each_with_index.map do |(sha,refs),i|
        record={"oid"=>sha,"status"=>{"context"=>states[sha]}}
        row={"number"=>i+1,"headRefOid"=>sha,"closingIssuesReferences"=>refs,
             "commits"=>{"nodes"=>[{"commit"=>record}]}}
        info = {"hasNextPage" => i + 1 < heads.size, "endCursor" => "cursor-#{i}"}
        {"data"=>{"repository"=>{"pullRequests"=>{"nodes"=>[row], "pageInfo"=>info}}}}
      end
    when "repos/crimson-knight/grant/issues?state=open&labels=main-red&per_page=100"
      raise MainRepair::Unreadable if broken==:issues
      issues
    when %r{\Arepos/crimson-knight/grant/commits/([a-f0-9]{40})/check-runs\?check_name=Required%20test%20matrix&filter=latest&per_page=100\z}
      reads << Regexp.last_match[1]
      raise MainRepair::Unreadable if broken==:checks
      checks
    else
      raise "unexpected read #{args.inspect}"
    end
  end

  def run(report="skipped")
    before = writes.length
    MainRepair.new(self).refresh(report)
    writes.length-before
  end

  def expect(sha, state, text)
    assert(states[sha]=={"state"=>state,"description"=>text},"expected #{state} #{text} on #{sha}, got #{states[sha].inspect}")
  end
end

a,b = Service::REPAIR,Service::OTHER
green="No open main-red incident"
refuse="Only a verified repair of main-red #42 may merge"
proof="main-red #42 needs one successful Required test matrix on this head"
accepted="Verified repair of main-red #42"
original=$stdout
$stdout=StringIO.new
begin
  s=Service.new
  assert(s.run==2 && s.reads.empty?,"Healthy main")
  [a,b].each { |sha| s.expect(sha,"SUCCESS",green) }
  assert(s.run==0,"unchanged healthy status")
  s.red
  assert(s.run("success")==2 && s.reads==[a],"Two open pull requests")
  s.expect(a,"SUCCESS",accepted)
  s.expect(b,"FAILURE",refuse)
  assert(s.run==0,"unchanged incident")
  # A new PR can arrive after the red event. Its first status must
  # reflect the existing incident, with both earlier heads unchanged.
  c="c"*40
  s.heads << [c,s.references]
  assert(s.run==1 && s.writes.last.first==c,"head opened during incident")
  s.expect(a,"SUCCESS",accepted)
  s.expect(b,"FAILURE",refuse)
  s.expect(c,"FAILURE",refuse)
  s.checks[0]["check_runs"][0].update("status"=>"in_progress","conclusion"=>nil)
  assert(s.run==1,"matrix restarted")
  s.expect(a,"FAILURE",proof)
  s.checks[0]["check_runs"]=[s.check_record]
  assert(s.run==1,"matrix completed")
  s.expect(a,"SUCCESS",accepted)
  s.issues=[[]]
  assert(s.run("success")==3,"main green again")
  [a,b,c].each { |sha| s.expect(sha,"SUCCESS",green) }
  assert(s.run==0 && s.writes.size==10,"stable after recovery")
  assert(s.run("failure")==3,"report failure")
  [a,b,c].each { |sha| s.expect(sha,"FAILURE","Main test report did not finish") }
  assert(s.run("success")==3,"report recovery")

  s=Service.new
  s.red
  foreign=s.references(42)
  foreign["nodes"][0]["repository"]["nameWithOwner"]="another/grant"
  [nil,{},s.references,s.references(4),s.references(420),s.references(42,43),foreign,
   s.references(42).merge("totalCount"=>2)].each do |refs|
    s.heads=[[a,refs]]
    s.run
    s.expect(a,"FAILURE",refuse)
  end
  assert(s.reads.empty?,"Closing reference")
  s.heads=[[a,s.references(42)]]
  assert(s.run==1 && s.reads==[a],"closing reference edited on existing SHA")
  s.expect(a,"SUCCESS",accepted)
  s.heads << [a,s.references(43)]
  assert(s.run==1,"shared head")
  s.expect(a,"FAILURE",refuse)
  s.heads.shift
  s.heads=[[b,s.references(42)]]
  s.run
  assert(s.reads.last==b,"New head or shared head")
  s.expect(b,"FAILURE",proof)
  s.checks[0]["check_runs"][0]["head_sha"]=b
  s.run
  s.expect(b,"SUCCESS",accepted)

  s=Service.new
  s.red
  invalid=[[],[s.check_record,s.check_record],[nil],[{}]]
  {"name"=>["Required test matrix ","Required test",nil],"head_sha"=>[b,nil],
   "status"=>["queued","in_progress",nil],"conclusion"=>%w[skipped failure cancelled stale timed_out neutral]+[nil],
   "app"=>[nil,{},{"slug"=>"other"}]}.each do |field,values|
    values.each { |v| invalid << [s.check_record.merge(field=>v)] }
  end
  invalid.each do |records|
    s.checks=[{"total_count"=>records.size,"check_runs"=>records}]
    s.run
    s.expect(a,"FAILURE",proof)
    s.expect(b,"FAILURE",refuse)
  end
  s.checks=[{"total_count"=>2,"check_runs"=>[s.check_record]},{"total_count"=>2,"check_runs"=>[s.check_record]}]
  s.run
  s.expect(a,"FAILURE",proof)
  s.checks=[{"total_count"=>1,"check_runs"=>[s.check_record]}]
  assert(s.run==1,"Required test matrix")
  s.expect(a,"SUCCESS",accepted)
  s.broken=:checks
  s.run
  s.expect(a,"FAILURE","Cannot read Required test matrix for main-red #42")
  s.broken=nil
  [[],[{}],[{"total_count"=>2,"check_runs"=>[s.check_record]}],[{"total_count"=>0,"check_runs"=>nil}]].each do |pages|
    s.checks=pages
    s.run
    s.expect(a,"FAILURE","Cannot read Required test matrix for main-red #42")
  end
  s.issues=[[{"number"=>52}],[{"number"=>42}]]
  assert(s.run==2,"Multiple incidents")
  [a,b].each { |sha| s.expect(sha,"FAILURE","Multiple main-red issues: #42, #52") }
  s.broken=:issues
  rejected("Cannot read main-red issues") { s.run }
  [a,b].each { |sha| s.expect(sha,"FAILURE","Cannot read main-red issues") }
  s.broken=nil
  [nil,[],[nil],[[{}]],[[{"number"=>0}]],[[{"number"=>"42"}]]].each do |bad|
    s.issues=bad
    rejected("Cannot read main-red issues") { s.run }
  end
  s.issues=[[]]
  assert(s.run==2,"Unreadable evidence recovered")
  s.failed_write=a
  s.red
  rejected("Cannot write Main branch repair on #{a}") { s.run }
  s.expect(b,"FAILURE",refuse)
  s.failed_write=nil
  s.checks=[{"total_count"=>1,"check_runs"=>[s.check_record]}]
  assert(s.run==1,"write recovery")
  s.expect(a,"SUCCESS",accepted)
ensure
  $stdout=original
end
puts "PASS healthy, incident, two heads, summary changes, recovery, exact references, ambiguity and failed reads or writes"

# Read every page before the first status write. Damage the last page with
# a valid first page still present to exercise the partial-result boundary.
class PullPages < Service
  attr_accessor :response

  def initialize
    super
    @response = Service.new.request("graphql","-f","query=#{MainRepair::GitHub::QUERY}","--paginate","--slurp")
  end

  def request(*args)
    return response if args.first == "graphql"
    super
  end

  def page(index)
    response.fetch(index).dig("data", "repository", "pullRequests")
  end
end

s = PullPages.new
assert(s.pulls.map(&:first) == [a, b], "two complete pages")
s.response = [s.response.last]
s.page(0)["pageInfo"]["endCursor"] = nil
s.page(0)["nodes"] = []
assert(s.pulls == [] && s.writes.empty?, "empty final page")

def reject_pages(label)
  service = PullPages.new
  yield service
  rejected("Cannot read open main pull requests") { service.run }
  assert(service.writes.empty? && service.reads.empty?, "partial evidence used: #{label}")
end

reject_pages("GraphQL errors with data") { |api| api.response.last["errors"] = [{"message" => "incomplete"}] }
reject_pages("missing continuation") { |api| api.response.pop }
reject_pages("previously final") { |api| api.page(0)["pageInfo"]["hasNextPage"] = false }
reject_pages("missing page info") { |api| api.page(1).delete("pageInfo") }
reject_pages("missing final flag") { |api| api.page(1)["pageInfo"].delete("hasNextPage") }
reject_pages("string final flag") { |api| api.page(1)["pageInfo"]["hasNextPage"] = "false" }
[nil, "", 1].each do |cursor|
  reject_pages("missing continuation cursor") { |api| api.page(0)["pageInfo"]["endCursor"] = cursor }
end
[nil, {}, [], {"data" => 7}, {"data" => {"repository" => {}}}].each do |broken|
  reject_pages("malformed page") { |api| api.response[1] = broken }
end
[nil, {}, "wrong", [nil], [{}]].each do |nodes|
  reject_pages("malformed pulls") { |api| api.page(1)["nodes"] = nodes }
end
[nil, 1, "a" * 39, "b" * 41, "z" * 40].each do |sha|
  reject_pages("invalid head") do |api|
    pr = api.page(1)["nodes"].first
    pr["headRefOid"] = pr.dig("commits", "nodes", 0, "commit")["oid"] = sha
  end
end
reject_pages("wrong commit") { |api| api.page(1)["nodes"].first.dig("commits","nodes",0,"commit")["oid"] = a }
[nil, [], [nil], [{}], [{"commit" => 1}], [{"commit" => {"oid" => b}}] * 2].each do |nodes|
  reject_pages("exactly one commit") { |api| api.page(1)["nodes"].first["commits"]["nodes"] = nodes }
end
reject_pages("invalid previous status") do |api|
  api.page(1)["nodes"].first.dig("commits", "nodes", 0, "commit", "status")["context"] = "SUCCESS"
end
puts "PASS complete pages, final flag, continuation, valid head, matching commit and no partial writes"

root=File.expand_path("..",__dir__)
read_workflow=lambda do |name|
  YAML.safe_load(File.read("#{root}/.github/workflows/#{name}.yml"),aliases:true)
end
workflow=read_workflow.call("main-red")
events=workflow["on"] || workflow.fetch(true)
assert(events.keys.sort==%w[issues workflow_run],"trusted triggers")
assert(events.fetch("workflow_run")=={"workflows"=>["spec","Pull request text"],"types"=>%w[in_progress completed]},"matrix rerun and completion")
assert(events.fetch("issues").fetch("types")==%w[opened reopened labeled unlabeled closed deleted transferred],"incident changes")
assert(workflow["permissions"]=={} && workflow.fetch("concurrency")=={"group"=>"grant-main-red","queue"=>"max"},"one writer at a time")
# Together both workflows start on every change of a pull request into main.
text=read_workflow.call("pull-request-text")
text_events=text["on"] || text.fetch(true)
assert(text["name"]=="Pull request text" && text_events=={"pull_request"=>{"branches"=>["main"],"types"=>%w[edited closed]}},"edited and closed pull requests")
notice={"runs-on"=>"ubuntu-24.04","timeout-minutes"=>5,"steps"=>[{"run"=>'echo "Main run report reads this pull request next."'}]}
assert(text["permissions"]=={} && text["jobs"]=={"notice"=>notice},"notice without permissions or source")
spec=read_workflow.call("spec")
spec_events=spec["on"] || spec.fetch(true)
# Without a filter spec starts for every base, path and change of the commits.
assert(spec["name"]=="spec" && spec_events.is_a?(Hash) && spec_events.fetch("pull_request",false).nil?,"opened, updated and reopened pull requests")
refused=Dir["#{root}/.github/workflows/*.{yml,yaml}"].reject do |file|
  content=YAML.safe_load(File.read(file),aliases:true)
  events=content["on"] || content.fetch(true)
  ![events].flatten(1).flat_map { |event| event.is_a?(Hash) ? event.keys : [event] }.include?("pull_request_target")
end
assert(refused==[],"GitHub refuses pull_request_target here: #{refused.join(', ')}")
report=workflow.fetch("jobs").fetch("report-main")
refresh=workflow.fetch("jobs").fetch("refresh-pulls")
assert(report["if"]==<<~'IF'.split.join(" "), "trusted reporter events")
  github.repository == 'crimson-knight/grant' &&
  github.event_name == 'workflow_run' && github.event.action == 'completed' &&
  github.event.workflow_run.head_branch == 'main' &&
  github.event.workflow_run.head_repository.full_name == github.repository &&
  (github.event.workflow_run.event == 'push' || github.event.workflow_run.event == 'schedule')
IF
assert(refresh["needs"]=="report-main" && refresh["if"].split.join(" ")==<<~'IF'.split.join(" "),"Trusted refresh")
  !cancelled() && github.repository == 'crimson-knight/grant' &&
  (needs.report-main.result != 'skipped' ||
   (github.event_name == 'workflow_run' && github.event.workflow_run.event == 'pull_request') ||
   (github.event_name == 'issues' && (github.event.label.name == 'main-red' ||
     contains(github.event.issue.labels.*.name, 'main-red'))))
IF
assert(report["permissions"]=={"contents"=>"read","actions"=>"read","issues"=>"write"},"report permissions")
assert(refresh["permissions"]=={"contents"=>"read","checks"=>"read","issues"=>"read","pull-requests"=>"read","statuses"=>"write"},"refresh permissions")
[[refresh,"main_repair"],[report,"main_red"]].each do |job,script|
  checkout,command=job.fetch("steps")
  assert(job["steps"].size==2 && !job.key?("env") && !job.key?("defaults"),"trusted job steps")
  assert(checkout["uses"]=="actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803","checked checkout")
  with={"ref"=>"refs/heads/main","persist-credentials"=>false}
  with.merge!(script=="main_red" ? {"fetch-depth"=>0,"filter"=>"blob:none"} : {"sparse-checkout"=>"scripts"})
  assert(checkout["with"]==with && command["run"]=="ruby scripts/#{script}.rb" && !command.key?("if"),"trusted #{script} source")
end
assert(refresh["steps"].last["env"]=={"GH_TOKEN"=>'${{ github.token }}',"REPORT_RESULT"=>'${{ needs.report-main.result }}'},"refresh environment")
selection=read_workflow.call("spec").fetch("jobs").fetch("selection")
selection_lines=selection["steps"].flat_map { |s| s["run"].to_s.lines.map(&:strip) }
assert(selection_lines.include?("ruby scripts/main_repair_test.rb"),"exercise status decision")
assert(selection_lines.include?("ruby scripts/main_repair_states_test.rb"),"exercise reused status transitions")
puts "PASS event wiring, trusted main source, read and publication roles"

# The only executable used as gh in this test is a local service double.
Dir.mktmpdir("main-repair-") do |tmp|
  File.write("#{tmp}/gh",<<~'SH')
    #!/bin/bash
    echo "$1 $2" >> "$LOG"
    if [[ -n "$API_ERROR" ]]; then printf '%s\n' "$API_ERROR" >&2; exit 19; fi
    case "$*" in
      "api graphql "*) cat "$DATA" ;;
      "api repos/crimson-knight/grant/issues?"*) echo '[[]]' ;;
      "api --method POST repos/crimson-knight/grant/statuses/"*) echo '{}' ;;
      *) exit 19 ;;
    esac
  SH
  File.chmod(0755,"#{tmp}/gh")
  data=Service.new.request("graphql","-f","query=#{MainRepair::GitHub::QUERY}","--paginate","--slurp")
  File.write("#{tmp}/input",JSON.generate(data))
  env={"PATH"=>"#{tmp}:/usr/bin:/bin","LOG"=>"#{tmp}/calls","DATA"=>"#{tmp}/input",
       "GITHUB_REPOSITORY"=>"crimson-knight/grant","GITHUB_REF"=>"refs/heads/main","REPORT_RESULT"=>"skipped"}
  cli=lambda do |extra|
    File.write(env["LOG"],"")
    out,rc=Open3.capture2e(env.merge(extra),RbConfig.ruby,File.join(__dir__,"main_repair.rb"))
    [rc.exitstatus,out,File.readlines(env["LOG"]).map(&:strip)]
  end
  [{"GITHUB_REPOSITORY"=>"another/grant"},{"GITHUB_REPOSITORY"=>nil},
   {"GITHUB_REF"=>"refs/heads/next"},{"GITHUB_REF"=>nil}].each do |changed|
    code,out,calls=cli.call(changed)
    assert(code==1 && out.strip=="expected the Grant default branch" && calls.empty?,"other source")
  end
  code,out,calls=cli.call({})
  assert(code==0 && out.lines.size==2 && out.lines.all? { |s| s.include?("success: No open main-red incident") } &&
         calls.size==4 && calls.count("api --method")==2,"command writes both heads: #{out}")
  ["failure","cancelled","unknown",nil].each do |report|
    code,out,calls = cli.call("REPORT_RESULT"=>report)
    assert(code == 0 && calls.count("api --method") == 2 &&
           out.lines.map(&:strip) == [a,b].map { |sha| "#{sha} failure: Main test report did not finish" },
           "unfinished report result #{report.inspect}")
  end
  reason = "MainRepair::Unreadable: Cannot read open main pull requests\n"
  ["truncated", "null", "[]", "[{}]", JSON.generate(data.first(1))].each do |bytes|
    File.write("#{tmp}/input",bytes)
    code,out,calls = cli.call({})
    assert(code == 1 && out == reason && calls == ["api graphql"],"malformed response: #{code} #{out.inspect}")
  end
  ["HTTP 403\nextra line", "x" * 239, "y" * 240, "z" * 241].each do |detail|
    code,out,calls = cli.call("API_ERROR" => detail)
    first = detail.lines.first.strip[0,240]
    assert(code == 1 && out == "gh api failed (19): #{first}\n#{reason}" && calls == ["api graphql"],
           "bounded diagnostic: #{code} #{out.inspect}")
  end
  File.write("#{tmp}/input",JSON.generate(data))
  code,out,calls = cli.call({})
  assert(code == 0 && calls.count("api --method") == 2 && out.lines.size == 2, "recovered command")
end
puts "PASS main-only command, two statuses and malformed output"
