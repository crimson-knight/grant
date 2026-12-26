# frozen_string_literal: true

require_relative "main_red"

class Desk
  attr_reader :events
  def initialize
    @events = []
  end

  def request(method, path, data = nil)
    case [method, path.split("?").first]
    when ["GET","issues"]
      @open ? [{"number"=>17, "html_url"=>"https://github.com/o/r/issues/17"}] : []
    when ["GET","labels"]
      [{"name"=>"main-red"}]
    when ["GET","actions/runs/73/jobs"]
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
  raise unless MainRed.current?(event, "main", "o/r", "o/r", sha, sha)
  raise if MainRed.current?(event, "main", "o/r", "o/r", sha, "b"*40)
  raise if MainRed.current?(event, "other", "o/r", "o/r", sha, sha)
  raise if MainRed.current?(event, "main", "o/r", "fork/r", sha, sha)
end
raise if MainRed.current?("pull_request", "main", "o/r", "o/r", sha, sha)
raise if MainRed.current?(nil, "main", "o/r", "o/r", sha, sha)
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
