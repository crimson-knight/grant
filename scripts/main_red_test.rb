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
  end
end

class Desk
  attr_reader :events
  attr_accessor :runs, :summary
  def initialize
    @events = []
    @runs = []
    @summary = "success"
  end

  def newer(_sha, current)
    ["b"*40, current]
  end

  def request(method, path, data = nil)
    case [method, path.split("?").first]
    when ["GET","issues"]
      @open ? [{"number"=>17, "html_url"=>"https://github.com/o/r/issues/17"}] : []
    when ["GET","labels"]
      [{"name"=>"main-red"}]
    when ["GET","actions/workflows/spec.yml/runs"]
      @runs
    when ["GET","actions/runs/99/jobs"]
      [{"name"=>"Required test matrix","conclusion"=>@summary}]
    when ["GET","actions/runs/73/jobs"], ["GET","actions/runs/73/attempts/1/jobs"]
      [{"name"=>"bad run", "conclusion"=>"failure"},{"name"=>"working", "conclusion"=>"success"}]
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
puts "Main failure opens once, reports a repeat, closes on success, reopens a new incident"
