# frozen_string_literal: true

require_relative "main_red"
require "tmpdir"

# Test ancestry against real Git order, independent of the run timestamps.
Dir.mktmpdir do |dir|
  Dir.chdir(dir) do
    git = lambda do |*args|
      out, status = Open3.capture2("git", "-c", "user.name=AgentC", "-c", "user.email=agent_c@agentc.consulting", *args)
      raise unless status.success?
      out.strip
    end
    git.call("init", "-q")
    first, next_commit, tip = %w[first next tip].map do |label|
      git.call("commit", "-qm", label, "--allow-empty")
      git.call("rev-parse", "HEAD")
    end
    history = MainRed::GitHub.new
    raise unless history.newer(first, tip) == [tip, next_commit]
    raise unless history.newer(next_commit, tip) == [tip]
    raise unless history.newer(tip, tip).empty? && history.newer("0"*40, tip).empty?
    # Exercise the real command line with the service isolated. The
    # ineligible event must stop before a request. An old failure may
    # read a later main result but must leave the incident alone.
    stub = File.join(dir,"gh")
    File.write(stub, <<~'SH')
      #!/bin/bash
      printf '%s\n' "$*" >> calls
      case "$*" in
        'api repos/owner/repo/commits/main --jq .sha') echo "$TIP" ;;
        'api -X GET repos/owner/repo/actions/workflows/spec.yml/runs?'*)
          printf '{"head_sha":"%s","head_branch":"main","event":"push","conclusion":"success","id":90}\n' "$TIP" ;;
        'api -X GET repos/owner/repo/actions/runs/90/jobs?'*)
          echo '{"name":"Required test matrix","conclusion":"success"}' ;;
        *) exit 19 ;;
      esac
    SH
    File.chmod(0755,stub)
    env = {"PATH"=>"#{dir}:#{ENV.fetch('PATH')}","TIP"=>tip,"GITHUB_REPOSITORY"=>"owner/repo",
           "SOURCE_BRANCH"=>"main","SOURCE_REPO"=>"owner/repo","SOURCE_SHA"=>first,
           "SOURCE_ID"=>"82","FULL_RESULT"=>"failure","SOURCE_ATTEMPT"=>"1"}
    script = File.expand_path("main_red.rb",__dir__)
    ["pull_request","push"].each do |event|
      File.write("calls","")
      output,status = Open3.capture2e(env.merge("SOURCE_EVENT"=>event),RbConfig.ruby,script)
      calls=File.readlines("calls")
      raise "Reporter at the command line #{event}: #{output}" unless status.success? && output.empty?
      raise "ineligible reporter" if event=="pull_request" && !calls.empty?
      if event=="push"
        raise "old failure issued a write" unless calls.size==3 && calls[0].include?("commits/main") &&
              calls[1].include?("workflows/spec.yml/runs") && calls[2].include?("actions/runs/90/jobs")
      end
    end
  end
end

class Desk
  attr_reader :events
  attr_accessor :runs, :summary, :jobs, :labels, :neighbors
  def initialize
    @events = []
    @runs = []
    @summary = "success"
    @jobs = [{"name"=>"bad run", "conclusion"=>"failure"},{"name"=>"working", "conclusion"=>"success"}]
    @labels = [{"name"=>"main-red"}]
    @neighbors = []
  end

  def newer(_sha, current)
    ["b"*40, current]
  end

  def request(method, path, data = nil)
    case [method, path.split("?").first]
    when ["GET","issues"]
      @neighbors + (@open ? [{"number"=>17, "html_url"=>"https://github.com/o/r/issues/17"}] : [])
    when ["GET","labels"]
      @labels
    when ["POST","labels"]
      @events << [:label,data]
    when ["GET","actions/workflows/spec.yml/runs"]
      @runs
    when ["GET","actions/runs/99/jobs"]
      [{"name"=>"Required test matrix","conclusion"=>@summary}]
    when ["GET","actions/runs/73/jobs"], ["GET","actions/runs/73/attempts/1/jobs"]
      @jobs
    when ["POST","issues"]
      raise unless !@open && data.fetch("labels")==["main-red"] && data.fetch("assignees")==["owner"]
      @open = true
      @events << [:open,data]
    when ["POST","issues/17/comments"]
      @events << [:comment,data]
    when ["PATCH","issues/17"]
      raise unless data.fetch("state")=="closed"
      @open = false
      @events << [:close,data]
    else
      raise "unexpected #{method} #{path}"
    end
  end
end

sha = "a"*40
%w[push schedule].each do |event|
  raise unless MainRed.eligible?(event, "main", "o/r", "o/r", sha)
  raise if MainRed.eligible?(event, "other", "o/r", "o/r", sha)
  raise if MainRed.eligible?(event, "main", "o/r", "fork/r", sha)
end
raise if MainRed.eligible?("pull_request", "main", "o/r", "o/r", sha)
raise if MainRed.eligible?(nil, "main", "o/r", "o/r", sha)
["", "a"*39, "a"*41, "A"*40, "#{sha}\n"].each do |bad|
  raise "commit #{bad.size}" if MainRed.eligible?("push", "main", "o/r", "o/r", bad)
end
late = Desk.new
arrive = ->(result) { MainRed.report(late,"owner/repo",sha,"73",result,current: "c"*40,attempt: "1") }
arrive.call("failure")
raise unless late.events.map(&:first)==[:open]
arrive.call("success")
raise unless late.events.map(&:first)==[:open]
later = {"head_sha"=>"b"*40,"head_branch"=>"main","event"=>"schedule","conclusion"=>"success","id"=>99}
late.runs = [later.merge("event"=>"pull_request"),later.merge("head_sha"=>"d"*40)]
arrive.call("failure")
raise unless late.events.size==2
late.runs = [later]
late.summary="skipped"
arrive.call("failure")
raise unless late.events.size==3
late.summary="success"
arrive.call("failure")
raise unless late.events.size==3
late.runs = [later.merge("event"=>"push")]
arrive.call("failure")
raise unless late.events.size==3
MainRed.report(late,"owner/repo","c"*40,"99","success")
raise unless late.events.map(&:first)==[:open,:comment,:comment,:close]
desk = Desk.new
def report(desk,result)
  MainRed.report(desk,"owner/repo","a"*40,"73",result)
end
report(desk,"success")
raise unless desk.events.empty?
report(desk,"failure")
raise unless desk.events.map(&:first)==[:open]
report(desk,"failure")
raise unless desk.events.map(&:first)==[:open,:comment]
desk.events.each do |_,data|
  body=data.fetch("body")
  raise unless body.include?("https://github.com/owner/repo/actions/runs/73") && body.include?("a"*40)
  raise unless body.include?("bad run") && !body.include?("working")
end
report(desk,"cancelled")
raise unless desk.events.size==2
report(desk,"success")
report(desk,"success")
raise unless desk.events.map(&:first)==[:open,:comment,:close]
report(desk,"failure")
raise unless desk.events.map(&:first)==[:open,:comment,:close,:open]

# Results other than failure that also mean the full run did not pass.
%w[startup_failure timed_out].each do |result|
  desk = Desk.new
  desk.jobs = []
  report(desk,result)
  raise result unless desk.events.map(&:first)==[:open] && desk.events[0][1]["body"].end_with?("\n- spec workflow (failed before a job reported)")
end
# A job at its time limit is recorded as cancelled. The floor probe may fail.
desk = Desk.new
desk.jobs = %w[slow:cancelled late:timed_out held:action_required broken:failure below-minimum:failure fine:success off:skipped].map do |job|
  %w[name conclusion].zip(job.split(":")).to_h
end
report(desk,"failure")
raise unless desk.events[0][1]["body"].end_with?("\n\n- slow\n- late\n- held\n- broken")
# A pull request with the label is no incident. A missing label is made first.
desk = Desk.new
desk.neighbors = [{"number"=>5, "pull_request"=>{}}]
desk.labels = [{"name"=>"bug"}]
report(desk,"success")
raise unless desk.events.empty?
report(desk,"failure")
raise unless desk.events.map(&:first)==[:label,:open] && desk.events[0][1]["name"]=="main-red"
puts "Main failure opens once, reports a repeat, closes on success, reopens a new incident"
