# frozen_string_literal: true

require "json"
require "open3"

# Runs only after a main push. The caller serializes reports. A late result
# from an older head must not close or reopen the current head's incident.
module MainRed
  class GitHub
    def request(method, path, data = nil)
      args = ["gh", "api", "-X", method, "repos/#{ENV.fetch('GITHUB_REPOSITORY')}/#{path}"]
      if data
        args.concat(["--input", "-"])
      else
        args.concat(["--paginate", "--jq", "(if type == \"array\" then .[] else .jobs[] end) | @json"])
      end
      out, err, status = Open3.capture3(*args, stdin_data: data ? JSON.generate(data) : "")
      abort "GitHub #{method} #{path} failed: #{err}" unless status.success?
      out.lines.map { |line| JSON.parse(line) } unless data
    end
  end

  def self.report(api, repo, sha, id, result)
    return unless %w[success failure].include?(result)
    issue = api.request("GET", "issues?state=open&labels=main-red&per_page=100").find { |r| !r["pull_request"] }
    link = "https://github.com/#{repo}/actions/runs/#{id}"
    if result == "success"
      if issue
        api.request("PATCH", "issues/#{issue.fetch('number')}", "state" => "closed")
        puts "Full main run passed at #{sha}. Closed #{issue['html_url']}"
      end
      return
    end

    jobs = api.request("GET", "actions/runs/#{id}/jobs?filter=latest&per_page=100")
    names = jobs.select { |job| %w[failure timed_out action_required].include?(job["conclusion"]) }
    abort "no failing job was returned for the failed run" if names.empty?
    body = "Commit "+sha+"\n\n[Full run](#{link})\n\n"+names.map { |job| "- "+job.fetch("name") }.join("\n")
    if issue
      api.request("POST", "issues/#{issue.fetch('number')}/comments", "body" => body)
    else
      unless api.request("GET", "labels?per_page=100").any? { |label| label["name"] == "main-red" }
        api.request("POST", "labels", "name" => "main-red", "color" => "b60205")
      end
      api.request("POST", "issues", "title"=>"Full test run failed on main", "body"=>body,
                  "labels"=>["main-red"], "assignees"=>[repo.split("/").first])
    end
  end
end

if $PROGRAM_NAME == __FILE__
  repo = ENV.fetch("GITHUB_REPOSITORY")
  sha = ENV.fetch("GITHUB_SHA")
  abort "expected a push to main" unless ENV["GITHUB_EVENT_NAME"] == "push" && ENV["GITHUB_REF"] == "refs/heads/main"
  current, status = Open3.capture2("gh", "api", "repos/#{repo}/commits/main", "--jq", ".sha")
  abort "cannot confirm the main head" unless status.success? && !current.strip.empty?
  exit if current.strip != sha
  MainRed.report(MainRed::GitHub.new, repo, sha, ENV.fetch("GITHUB_RUN_ID"), ENV.fetch("FULL_RESULT"))
end
